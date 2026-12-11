import Foundation
import simd

#if canImport(Metal)
import Metal

enum G31MetalError: LocalizedError {
    case metalUnavailable
    case libraryCompilationFailed(String)
    case pipelineCreationFailed(String)
    case textureAllocationFailed
    case commandBufferFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .metalUnavailable: return "Metal GPU device is unavailable."
        case .libraryCompilationFailed(let msg): return "G3.1 Metal shader compilation failed: \(msg)"
        case .pipelineCreationFailed(let name): return "Failed to build Metal pipeline '\(name)'."
        case .textureAllocationFailed: return "Failed to allocate Metal tile textures."
        case .commandBufferFailed(let msg): return "Metal GPU command buffer failed: \(msg)"
        case .cancelled: return "Rendering was cancelled."
        }
    }
}

struct G31MetalClippingStats: Equatable {
    let highlightClippedPercent: Double
    let shadowClippedPercent: Double
}

/// Reusable GPU tile texture pool for bounded-memory 12MP tiled Metal rendering.
/// For 4032-wide 12MP with tileRows=256 and halo=45 (stripH=346), peak pool footprint is ~82 MB.
final class G31MetalTilePool {
    private let device: MTLDevice
    private var width = 0
    private var maxStripH = 0
    private var maxOutH = 0

    var inRec2020: MTLTexture?
    var yOrig: MTLTexture?
    var zTex: MTLTexture?       // rg32Float: r = Z, g = Z^2
    var rgScratchA: MTLTexture? // rg32Float: H-pass / intermediate
    var rgScratchB: MTLTexture? // rg32Float: V-pass / AB / MinMax
    var rgScratchC: MTLTexture? // rg32Float: AB input when reading mean_I_II
    var zFine: MTLTexture?      // r32Float
    var zBase: MTLTexture?      // r32Float
    var yMC: MTLTexture?        // r32Float
    var outU8: MTLTexture?      // rgba8Unorm (output tile height)
    var outF32: MTLTexture?     // rgba32Float (optional parity/float output)

    init(device: MTLDevice) {
        self.device = device
    }

    func ensureAllocated(width w: Int, stripHeight sh: Int, outHeight oh: Int, needMicro: Bool, needFloatOut: Bool) throws {
        let dimsChanged = (w != width || sh > maxStripH || oh > maxOutH)
        if dimsChanged {
            purge()
            width = w
            maxStripH = sh
            maxOutH = oh
        }

        func makeTex(_ format: MTLPixelFormat, _ h: Int, storage: MTLStorageMode = .private, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            desc.storageMode = storage
            desc.usage = usage
            guard let tex = device.makeTexture(descriptor: desc) else {
                throw G31MetalError.textureAllocationFailed
            }
            return tex
        }

        if inRec2020 == nil {
            // Shared storage allows both direct CIContext GPU render AND CPU upload for parity tests.
            inRec2020 = try makeTex(.rgba32Float, maxStripH, storage: .shared, usage: [.shaderRead, .shaderWrite])
        }
        if needMicro {
            if yOrig == nil { yOrig = try makeTex(.r32Float, maxStripH) }
            if zTex == nil { zTex = try makeTex(.rg32Float, maxStripH) }
            if rgScratchA == nil { rgScratchA = try makeTex(.rg32Float, maxStripH) }
            if rgScratchB == nil { rgScratchB = try makeTex(.rg32Float, maxStripH) }
            if rgScratchC == nil { rgScratchC = try makeTex(.rg32Float, maxStripH) }
            if zFine == nil { zFine = try makeTex(.r32Float, maxStripH) }
            if zBase == nil { zBase = try makeTex(.r32Float, maxStripH) }
            if yMC == nil { yMC = try makeTex(.r32Float, maxStripH) }
        }
        if needFloatOut {
            if outF32 == nil { outF32 = try makeTex(.rgba32Float, maxOutH, storage: .shared, usage: [.shaderRead, .shaderWrite]) }
        } else {
            if outU8 == nil { outU8 = try makeTex(.rgba8Unorm, maxOutH, storage: .shared, usage: [.shaderRead, .shaderWrite]) }
        }
    }

    var estimatedPoolBytes: Int {
        func bytes(_ tex: MTLTexture?, bpp: Int) -> Int {
            guard let t = tex else { return 0 }
            return t.width * t.height * bpp
        }
        return bytes(inRec2020, bpp: 16)
            + bytes(yOrig, bpp: 4)
            + bytes(zTex, bpp: 8)
            + bytes(rgScratchA, bpp: 8)
            + bytes(rgScratchB, bpp: 8)
            + bytes(rgScratchC, bpp: 8)
            + bytes(zFine, bpp: 4)
            + bytes(zBase, bpp: 4)
            + bytes(yMC, bpp: 4)
            + bytes(outU8, bpp: 4)
            + bytes(outF32, bpp: 16)
    }

    func purge() {
        inRec2020 = nil
        yOrig = nil
        zTex = nil
        rgScratchA = nil
        rgScratchB = nil
        rgScratchC = nil
        zFine = nil
        zBase = nil
        yMC = nil
        outU8 = nil
        outF32 = nil
        width = 0
        maxStripH = 0
        maxOutH = 0
    }
}

/// Native Swift/Metal implementation of the frozen PureRAW Signature G3.1 & V2 Neutral rendering engine.
/// All internal arithmetic executes strictly in 32-bit IEEE-754 float (zero Float16 shortcuts).
final class G31MetalRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let tilePool: G31MetalTilePool

    private let psoExtractLogLuma: MTLComputePipelineState
    private let psoBoxRGH: MTLComputePipelineState
    private let psoBoxRGV: MTLComputePipelineState
    private let psoGuidedAB: MTLComputePipelineState
    private let psoGuidedApply: MTLComputePipelineState
    private let psoMinMaxH: MTLComputePipelineState
    private let psoMinMaxV: MTLComputePipelineState
    private let psoMicroFinish: MTLComputePipelineState
    private let psoDevelopG31F32: MTLComputePipelineState
    private let psoDevelopG31U8: MTLComputePipelineState
    private let psoDevelopV2NeutralF32: MTLComputePipelineState
    private let psoDevelopV2NeutralU8: MTLComputePipelineState

    // 16-byte-aligned scalar uniforms shared verbatim with MSL.
    private struct BoxUniforms {
        var width: Int32
        var height: Int32
        var radius: Int32
        var eps: Float
    }

    private struct MicroUniforms {
        var width: Int32
        var height: Int32
        var gain: Float
        var exposureScale: Float
    }

    private struct DevelopUniforms {
        var outWidth: Int32
        var outHeight: Int32
        var fullWidth: Int32
        var fullHeight: Int32
        var rowStart: Int32
        var haloTop: Int32
        var useMicroY: Int32
        var applyVignette: Int32

        var exposureScale: Float
        var grey: Float
        var slope: Float
        var toe: Float

        var shoulder: Float
        var blackAnchor: Float
        var shadowFade: Float
        var highlightFade: Float

        var knee: Float
        var vignetteStops: Float
        var splitShadowA: Float
        var splitShadowB: Float

        var splitHighlightA: Float
        var splitHighlightB: Float
        var splitActive: Int32
        var outputEncodedSRGB: Int32
    }

    private struct SplineUniforms {
        // 12 sectors x 4 coefficients (xyz = hueDeg, chromaDelta, densityStops; w = 0)
        var q0: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var q1: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var q2: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var q3: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                 SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)

        init(coefs: [G31ProfileParameters.SplineSectorCoefs]) {
            func s4(_ v: SIMD3<Float>) -> SIMD4<Float> { SIMD4<Float>(v.x, v.y, v.z, 0) }
            q0 = (s4(coefs[0].q0), s4(coefs[1].q0), s4(coefs[2].q0), s4(coefs[3].q0),
                  s4(coefs[4].q0), s4(coefs[5].q0), s4(coefs[6].q0), s4(coefs[7].q0),
                  s4(coefs[8].q0), s4(coefs[9].q0), s4(coefs[10].q0), s4(coefs[11].q0))
            q1 = (s4(coefs[0].q1), s4(coefs[1].q1), s4(coefs[2].q1), s4(coefs[3].q1),
                  s4(coefs[4].q1), s4(coefs[5].q1), s4(coefs[6].q1), s4(coefs[7].q1),
                  s4(coefs[8].q1), s4(coefs[9].q1), s4(coefs[10].q1), s4(coefs[11].q1))
            q2 = (s4(coefs[0].q2), s4(coefs[1].q2), s4(coefs[2].q2), s4(coefs[3].q2),
                  s4(coefs[4].q2), s4(coefs[5].q2), s4(coefs[6].q2), s4(coefs[7].q2),
                  s4(coefs[8].q2), s4(coefs[9].q2), s4(coefs[10].q2), s4(coefs[11].q2))
            q3 = (s4(coefs[0].q3), s4(coefs[1].q3), s4(coefs[2].q3), s4(coefs[3].q3),
                  s4(coefs[4].q3), s4(coefs[5].q3), s4(coefs[6].q3), s4(coefs[7].q3),
                  s4(coefs[8].q3), s4(coefs[9].q3), s4(coefs[10].q3), s4(coefs[11].q3))
        }
    }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let dev = device, let queue = dev.makeCommandQueue() else {
            throw G31MetalError.metalUnavailable
        }
        self.device = dev
        self.commandQueue = queue
        self.tilePool = G31MetalTilePool(device: dev)

        let lib: MTLLibrary
        do {
            lib = try dev.makeLibrary(source: Self.metalSource, options: nil)
        } catch {
            throw G31MetalError.libraryCompilationFailed(error.localizedDescription)
        }

        func makePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = lib.makeFunction(name: name) else {
                throw G31MetalError.pipelineCreationFailed(name)
            }
            return try dev.makeComputePipelineState(function: fn)
        }

        self.psoExtractLogLuma = try makePSO("g31_extract_log_luma")
        self.psoBoxRGH = try makePSO("g31_box_rg_h")
        self.psoBoxRGV = try makePSO("g31_box_rg_v")
        self.psoGuidedAB = try makePSO("g31_guided_ab")
        self.psoGuidedApply = try makePSO("g31_guided_apply")
        self.psoMinMaxH = try makePSO("g31_minmax_h")
        self.psoMinMaxV = try makePSO("g31_minmax_v")
        self.psoMicroFinish = try makePSO("g31_micro_finish")
        self.psoDevelopG31F32 = try makePSO("g31_develop_fused_f32")
        self.psoDevelopG31U8 = try makePSO("g31_develop_fused_u8")
        self.psoDevelopV2NeutralF32 = try makePSO("v2_neutral_fused_f32")
        self.psoDevelopV2NeutralU8 = try makePSO("v2_neutral_fused_u8")
    }

    private func dispatch2D(_ enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width: Int, height: Int) {
        let tw = pso.threadExecutionWidth
        let th = max(1, pso.maxTotalThreadsPerThreadgroup / tw)
        let tg = MTLSize(width: tw, height: th, depth: 1)
        let groups = MTLSize(width: (width + tw - 1) / tw, height: (height + th - 1) / th, depth: 1)
        enc.setComputePipelineState(pso)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
    }

    /// Encodes all G3.1 Guided-Filter microcontrast + fused creative passes for one tile strip
    /// assuming `tilePool.inRec2020` already contains `[0..<stripH]` of linear Rec.2020/D65 RGB.
    func encodeTile(
        commandBuffer: MTLCommandBuffer,
        profile: G31ProfileParameters,
        width: Int,
        stripH: Int,
        outH: Int,
        fullHeight: Int,
        rowStart: Int,
        haloTop: Int,
        ev: Double,
        iso: Double,
        apply2DEffects: Bool,
        outputFloat: Bool,
        outputEncodedSRGB: Bool,
        clipCounterBuffer: MTLBuffer?
    ) throws {
        guard let inTex = tilePool.inRec2020 else { throw G31MetalError.textureAllocationFailed }
        let exposureScale = Float(pow(2.0, ev))
        let useMicro = !profile.profileID.isV2Neutral && apply2DEffects && profile.microcontrast.amount > 0.0

        if useMicro {
            guard let yOrig = tilePool.yOrig,
                  let zTex = tilePool.zTex,
                  let rgA = tilePool.rgScratchA,
                  let rgB = tilePool.rgScratchB,
                  let rgC = tilePool.rgScratchC,
                  let zFine = tilePool.zFine,
                  let zBase = tilePool.zBase,
                  let yMC = tilePool.yMC else {
                throw G31MetalError.textureAllocationFailed
            }

            let longEdge = max(width, fullHeight)
            let scale = Double(longEdge) / 4032.0
            let rLo = max(1, Int(rint(scale * profile.microcontrast.sigmaLo)))
            let rHi = max(3, Int(rint(scale * profile.microcontrast.sigmaHi)))
            let isoAtten = min(1.0, sqrt(160.0 / iso))
            let gain = Float(profile.microcontrast.amount * isoAtten)

            guard let enc = commandBuffer.makeComputeCommandEncoder() else {
                throw G31MetalError.commandBufferFailed("Unable to create compute encoder.")
            }

            // 1. Extract Y and (Z, Z^2)
            var mu = MicroUniforms(width: Int32(width), height: Int32(stripH), gain: gain, exposureScale: exposureScale)
            enc.setTexture(inTex, index: 0)
            enc.setTexture(yOrig, index: 1)
            enc.setTexture(zTex, index: 2)
            enc.setBytes(&mu, length: MemoryLayout<MicroUniforms>.stride, index: 0)
            dispatch2D(enc, pso: psoExtractLogLuma, width: width, height: stripH)

            func encodeGuided(radius: Int, eps: Float, dst: MTLTexture) {
                var bu = BoxUniforms(width: Int32(width), height: Int32(stripH), radius: Int32(radius), eps: eps)
                // mean(Z, Z^2): zTex -> rgA (H) -> rgB (V)
                enc.setTexture(zTex, index: 0)
                enc.setTexture(rgA, index: 1)
                enc.setBytes(&bu, length: MemoryLayout<BoxUniforms>.stride, index: 0)
                dispatch2D(enc, pso: psoBoxRGH, width: width, height: stripH)

                enc.setTexture(rgA, index: 0)
                enc.setTexture(rgB, index: 1)
                enc.setBytes(&bu, length: MemoryLayout<BoxUniforms>.stride, index: 0)
                dispatch2D(enc, pso: psoBoxRGV, width: width, height: stripH)

                // (a, b): rgB -> rgC
                enc.setTexture(rgB, index: 0)
                enc.setTexture(rgC, index: 1)
                enc.setBytes(&bu, length: MemoryLayout<BoxUniforms>.stride, index: 0)
                dispatch2D(enc, pso: psoGuidedAB, width: width, height: stripH)

                // mean(a, b): rgC -> rgA (H) -> rgB (V)
                enc.setTexture(rgC, index: 0)
                enc.setTexture(rgA, index: 1)
                enc.setBytes(&bu, length: MemoryLayout<BoxUniforms>.stride, index: 0)
                dispatch2D(enc, pso: psoBoxRGH, width: width, height: stripH)

                enc.setTexture(rgA, index: 0)
                enc.setTexture(rgB, index: 1)
                enc.setBytes(&bu, length: MemoryLayout<BoxUniforms>.stride, index: 0)
                dispatch2D(enc, pso: psoBoxRGV, width: width, height: stripH)

                // meanA * Z + meanB -> dst
                enc.setTexture(zTex, index: 0)
                enc.setTexture(rgB, index: 1)
                enc.setTexture(dst, index: 2)
                enc.setBytes(&bu, length: MemoryLayout<BoxUniforms>.stride, index: 0)
                dispatch2D(enc, pso: psoGuidedApply, width: width, height: stripH)
            }

            // 2. Fine & Base Guided Filters
            encodeGuided(radius: rLo, eps: 0.012, dst: zFine)
            encodeGuided(radius: rHi, eps: 0.18, dst: zBase)

            // 3. Broad support window erode/dilate (rHi): zTex -> rgA (H) -> rgB (V)
            var mmU = BoxUniforms(width: Int32(width), height: Int32(stripH), radius: Int32(rHi), eps: 0)
            enc.setTexture(zTex, index: 0)
            enc.setTexture(rgA, index: 1)
            enc.setBytes(&mmU, length: MemoryLayout<BoxUniforms>.stride, index: 0)
            dispatch2D(enc, pso: psoMinMaxH, width: width, height: stripH)

            enc.setTexture(rgA, index: 0)
            enc.setTexture(rgB, index: 1)
            enc.setBytes(&mmU, length: MemoryLayout<BoxUniforms>.stride, index: 0)
            dispatch2D(enc, pso: psoMinMaxV, width: width, height: stripH)

            // 4. Combine into yMC
            enc.setTexture(yOrig, index: 0)
            enc.setTexture(zTex, index: 1)
            enc.setTexture(zFine, index: 2)
            enc.setTexture(zBase, index: 3)
            enc.setTexture(rgB, index: 4)
            enc.setTexture(yMC, index: 5)
            enc.setBytes(&mu, length: MemoryLayout<MicroUniforms>.stride, index: 0)
            dispatch2D(enc, pso: psoMicroFinish, width: width, height: stripH)

            enc.endEncoding()
        }

        // 5. Fused photographic development + gamut + sRGB OETF pass
        guard let enc = commandBuffer.makeComputeCommandEncoder() else {
            throw G31MetalError.commandBufferFailed("Unable to create develop compute encoder.")
        }
        var du = DevelopUniforms(
            outWidth: Int32(width),
            outHeight: Int32(outH),
            fullWidth: Int32(width),
            fullHeight: Int32(fullHeight),
            rowStart: Int32(rowStart),
            haloTop: Int32(haloTop),
            useMicroY: useMicro ? 1 : 0,
            applyVignette: (apply2DEffects && profile.vignetteStops > 0.0) ? 1 : 0,
            exposureScale: exposureScale,
            grey: Float(profile.tone.grey),
            slope: Float(profile.tone.slope),
            toe: Float(profile.tone.toe),
            shoulder: Float(profile.tone.shoulder),
            blackAnchor: Float(profile.tone.blackAnchor),
            shadowFade: Float(profile.shadowFade),
            highlightFade: Float(profile.highlightFade),
            knee: Float(profile.knee),
            vignetteStops: Float(profile.vignetteStops),
            splitShadowA: Float(profile.splitTone.shadowA),
            splitShadowB: Float(profile.splitTone.shadowB),
            splitHighlightA: Float(profile.splitTone.highlightA),
            splitHighlightB: Float(profile.splitTone.highlightB),
            splitActive: profile.splitTone.isActive ? 1 : 0,
            outputEncodedSRGB: outputEncodedSRGB ? 1 : 0
        )

        let outTex: MTLTexture
        if outputFloat {
            guard let t = tilePool.outF32 else { throw G31MetalError.textureAllocationFailed }
            outTex = t
        } else {
            guard let t = tilePool.outU8 else { throw G31MetalError.textureAllocationFailed }
            outTex = t
        }

        let resolvedClipBuf: MTLBuffer? = outputFloat ? nil : (clipCounterBuffer ?? device.makeBuffer(length: 8, options: .storageModeShared))
        enc.setTexture(inTex, index: 0)
        if profile.profileID.isV2Neutral {
            enc.setTexture(outTex, index: 1)
            enc.setBytes(&du, length: MemoryLayout<DevelopUniforms>.stride, index: 0)
            if let clipBuf = resolvedClipBuf {
                enc.setBuffer(clipBuf, offset: 0, index: 1)
            }
            dispatch2D(enc, pso: outputFloat ? psoDevelopV2NeutralF32 : psoDevelopV2NeutralU8, width: width, height: outH)
        } else {
            // Bind yMC (or dummy inTex when microcontrast is off; shader only samples when useMicroY != 0)
            enc.setTexture(useMicro ? tilePool.yMC : inTex, index: 1)
            enc.setTexture(outTex, index: 2)
            var su = SplineUniforms(coefs: profile.splineCoefs)
            enc.setBytes(&du, length: MemoryLayout<DevelopUniforms>.stride, index: 0)
            enc.setBytes(&su, length: MemoryLayout<SplineUniforms>.stride, index: 1)
            if let clipBuf = resolvedClipBuf {
                enc.setBuffer(clipBuf, offset: 0, index: 2)
            }
            dispatch2D(enc, pso: outputFloat ? psoDevelopG31F32 : psoDevelopG31U8, width: width, height: outH)
        }
        enc.endEncoding()
    }

    /// Runs the Metal GPU pipeline on an in-memory row-major H x W x 3 Float32 linear Rec.2020 array.
    /// Used directly by cross-platform 79-fixture parity tests (both 1D pointwise and 2D tiled).
    func renderFloatArray(
        rec2020: [Float],
        width: Int,
        height: Int,
        profileID: G31ProfileID,
        ev: Double = 0.0,
        iso: Double = 100.0,
        tileRows: Int = 256,
        apply2DEffects: Bool = true,
        outputEncodedSRGB: Bool = true,
        isCancelled: (() -> Bool)? = nil
    ) throws -> [Float] {
        precondition(rec2020.count == width * height * 3)
        let profile = G31ProfileParameters.frozen(profileID)
        let longEdge = max(width, height)
        let halo = apply2DEffects ? G31CPUEngine.requiredHalo(for: profile, longEdge: longEdge) : 0
        let maxStrip = min(height, tileRows + 2 * halo)
        let maxOut = min(height, tileRows)
        let needMicro = !profileID.isV2Neutral && apply2DEffects && profile.microcontrast.amount > 0.0
        try tilePool.ensureAllocated(width: width, stripHeight: maxStrip, outHeight: maxOut, needMicro: needMicro, needFloatOut: true)

        guard let inTex = tilePool.inRec2020, let outTex = tilePool.outF32 else {
            throw G31MetalError.textureAllocationFailed
        }

        var result = [Float](repeating: 0, count: width * height * 3)
        var rgbaUpload = [Float](repeating: 1.0, count: width * maxStrip * 4)
        var rgbaDownload = [Float](repeating: 0.0, count: width * maxOut * 4)

        var start = 0
        while start < height {
            if isCancelled?() == true { throw G31MetalError.cancelled }
            let stop = min(height, start + tileRows)
            let outH = stop - start
            let lo = max(0, start - halo)
            let hi = min(height, stop + halo)
            let stripH = hi - lo

            // Pack RGB -> RGBA32F for upload
            for sy in 0..<stripH {
                let srcRow = (lo + sy) * width * 3
                let dstRow = sy * width * 4
                for x in 0..<width {
                    let s = srcRow + x * 3
                    let d = dstRow + x * 4
                    rgbaUpload[d] = rec2020[s]
                    rgbaUpload[d + 1] = rec2020[s + 1]
                    rgbaUpload[d + 2] = rec2020[s + 2]
                    rgbaUpload[d + 3] = 1.0
                }
            }
            inTex.replace(
                region: MTLRegionMake2D(0, 0, width, stripH),
                mipmapLevel: 0,
                withBytes: rgbaUpload,
                bytesPerRow: width * 4 * MemoryLayout<Float>.stride
            )

            guard let cmd = commandQueue.makeCommandBuffer() else {
                throw G31MetalError.commandBufferFailed("Unable to create command buffer.")
            }
            try encodeTile(
                commandBuffer: cmd,
                profile: profile,
                width: width,
                stripH: stripH,
                outH: outH,
                fullHeight: height,
                rowStart: start,
                haloTop: start - lo,
                ev: ev,
                iso: iso,
                apply2DEffects: apply2DEffects,
                outputFloat: true,
                outputEncodedSRGB: outputEncodedSRGB,
                clipCounterBuffer: nil
            )
            cmd.commit()
            cmd.waitUntilCompleted()
            if let err = cmd.error {
                throw G31MetalError.commandBufferFailed(err.localizedDescription)
            }

            outTex.getBytes(
                &rgbaDownload,
                bytesPerRow: width * 4 * MemoryLayout<Float>.stride,
                from: MTLRegionMake2D(0, 0, width, outH),
                mipmapLevel: 0
            )
            for oy in 0..<outH {
                let srcRow = oy * width * 4
                let dstRow = (start + oy) * width * 3
                for x in 0..<width {
                    let s = srcRow + x * 4
                    let d = dstRow + x * 3
                    result[d] = rgbaDownload[s]
                    result[d + 1] = rgbaDownload[s + 1]
                    result[d + 2] = rgbaDownload[s + 2]
                }
            }
            start = stop
        }
        return result
    }

    // MARK: - Embedded Metal Shading Language (MSL) Compute Source

    static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BoxUniforms {
        int width;
        int height;
        int radius;
        float eps;
    };

    struct MicroUniforms {
        int width;
        int height;
        float gain;
        float exposureScale;
    };

    struct DevelopUniforms {
        int outWidth;
        int outHeight;
        int fullWidth;
        int fullHeight;
        int rowStart;
        int haloTop;
        int useMicroY;
        int applyVignette;

        float exposureScale;
        float grey;
        float slope;
        float toe;

        float shoulder;
        float blackAnchor;
        float shadowFade;
        float highlightFade;

        float knee;
        float vignetteStops;
        float splitShadowA;
        float splitShadowB;

        float splitHighlightA;
        float splitHighlightB;
        int splitActive;
        int outputEncodedSRGB;
    };

    struct SplineUniforms {
        float4 q0[12];
        float4 q1[12];
        float4 q2[12];
        float4 q3[12];
    };

    constant float3 REC_XYZ_Y   = float3(0.2627002120112671f, 0.6779980715188708f, 0.05930171646986196f);
    constant float3 Y_WEIGHTS   = float3(0.21263900587151036f, 0.7151686787677559f, 0.07219231536073371f);

    constant float3 REC_TO_SRGB_0 = float3( 1.6604910021084345f, -0.5876411387885493f, -0.07284986331988477f);
    constant float3 REC_TO_SRGB_1 = float3(-0.12455047452159076f, 1.1328998971259598f, -0.00834942260436948f);
    constant float3 REC_TO_SRGB_2 = float3(-0.0181507633549053f, -0.10057889800800743f, 1.1187296613629127f);

    constant float3 REC_LMS_0 = float3(0.6167557871990853f, 0.3601983993927626f, 0.02304581340815191f);
    constant float3 REC_LMS_1 = float3(0.26513306398328124f, 0.6358393640777105f, 0.09902757183900802f);
    constant float3 REC_LMS_2 = float3(0.10010263423281564f, 0.20390651940192994f, 0.6959908463652544f);

    constant float3 LAB_0 = float3(0.2104542553f,  0.7936177850f, -0.0040720468f);
    constant float3 LAB_1 = float3(1.9779984951f, -2.4285922050f,  0.4505937099f);
    constant float3 LAB_2 = float3(0.0259040371f,  0.7827717662f, -0.8086757660f);

    constant float3 INV_LAB_0 = float3(0.9999999984505196f,  0.39633779217376774f,  0.2158037580607588f);
    constant float3 INV_LAB_1 = float3(1.0000000088817607f, -0.10556134232365633f, -0.0638541747717059f);
    constant float3 INV_LAB_2 = float3(1.0000000546724108f, -0.08948418209496574f, -1.2914855378640917f);

    constant float3 INV_LMS_0 = float3( 4.076741661347994f, -3.3077115904081933f,  0.23096992872942793f);
    constant float3 INV_LMS_1 = float3(-1.2684380040921763f, 2.6097574006633715f, -0.3413193963102196f);
    constant float3 INV_LMS_2 = float3(-0.00419608654183708f, -0.7034186144594495f, 1.7076147009309446f);

    inline int reflect101(int idx, int count) {
        if (count <= 1) return 0;
        int i = idx;
        while (i < 0 || i >= count) {
            if (i < 0) i = -i;
            if (i >= count) i = 2 * (count - 1) - i;
        }
        return i;
    }

    inline float ramp_g3(float x, float a, float b) {
        float t = clamp((x - a) / (b - a), 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }

    inline float expm1_safe(float x) {
        if (fabs(x) < 1e-4f) {
            return x * (1.0f + x * (0.5f + x * (1.0f / 6.0f)));
        }
        return exp(x) - 1.0f;
    }

    inline float log1p_safe(float x) {
        if (fabs(x) < 1e-4f) {
            return x * (1.0f - x * (0.5f - x * (1.0f / 3.0f)));
        }
        return log(1.0f + x);
    }

    inline float cbrt_signed(float x) {
        float ax = fabs(x);
        if (ax == 0.0f) return 0.0f;
        return copysign(pow(ax, 1.0f / 3.0f), x);
    }

    inline float tone_g3(float y, float g, float s, float p, float h, float blackAnchor) {
        float yArr = max(y, 0.0f);
        float yEff = (blackAnchor > 0.0f) ? (yArr * (yArr / (yArr + blackAnchor))) : yArr;
        float r = yEff / 0.18f;
        if (r <= 1.0f) {
            float u = pow(r, p);
            float a = s / p;
            return g * u / (a + (1.0f - a) * u);
        } else {
            float b = (g * s) / ((1.0f - g) * h);
            return g - (1.0f - g) * expm1_safe(-h * log1p_safe(b * (r - 1.0f)));
        }
    }

    inline float3 gamut_v2(float3 rgb, float y, float knee) {
        if (y <= 0.0f || y >= 1.0f) {
            return float3(clamp(y, 0.0f, 1.0f));
        }
        const float floorVal = 1e-12f;
        float3 d = rgb - float3(y);
        float pos = max(max(d.r, max(d.g, d.b)), 0.0f);
        float neg = max(-min(d.r, min(d.g, d.b)), 0.0f);
        float q = max(pos / max(1.0f - y, floorVal), neg / max(y, floorVal));
        float ratio = 1.0f;
        if (q > knee) {
            float excess = q - knee;
            float mapped = knee + (1.0f - knee) * excess / (excess + (1.0f - knee));
            ratio = mapped / max(q, floorVal);
        }
        return clamp(float3(y) + d * ratio, 0.0f, 1.0f);
    }

    inline float srgb_encode_ch(float x) {
        float c = clamp(x, 0.0f, 1.0f);
        if (c <= 0.0031308f) return 12.92f * c;
        return 1.055f * pow(c, 1.0f / 2.4f) - 0.055f;
    }

    inline float3 srgb_encode_v2(float3 rgb) {
        return float3(srgb_encode_ch(rgb.r), srgb_encode_ch(rgb.g), srgb_encode_ch(rgb.b));
    }

    // MARK: Guided-Filter Microcontrast Kernels

    kernel void g31_extract_log_luma(
        texture2d<float, access::read> inRec [[texture(0)]],
        texture2d<float, access::write> outY [[texture(1)]],
        texture2d<float, access::write> outZ [[texture(2)]],
        constant MicroUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float3 rgb = max(inRec.read(gid).rgb * u.exposureScale, float3(0.0f));
        float y = dot(rgb, REC_XYZ_Y);
        float z = log2(max(y, 0.0f) + 0.005f);
        outY.write(float4(y, 0.0f, 0.0f, 1.0f), gid);
        outZ.write(float4(z, z * z, 0.0f, 1.0f), gid);
    }

    kernel void g31_box_rg_h(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant BoxUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float2 acc = float2(0.0f);
        int r = u.radius;
        for (int dx = -r; dx <= r; ++dx) {
            int sx = reflect101(int(gid.x) + dx, u.width);
            acc += src.read(uint2(sx, gid.y)).rg;
        }
        float invK = 1.0f / float(2 * r + 1);
        dst.write(float4(acc * invK, 0.0f, 1.0f), gid);
    }

    kernel void g31_box_rg_v(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant BoxUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float2 acc = float2(0.0f);
        int r = u.radius;
        for (int dy = -r; dy <= r; ++dy) {
            int sy = reflect101(int(gid.y) + dy, u.height);
            acc += src.read(uint2(gid.x, sy)).rg;
        }
        float invK = 1.0f / float(2 * r + 1);
        dst.write(float4(acc * invK, 0.0f, 1.0f), gid);
    }

    kernel void g31_guided_ab(
        texture2d<float, access::read> meanIII [[texture(0)]],
        texture2d<float, access::write> outAB [[texture(1)]],
        constant BoxUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float2 m = meanIII.read(gid).rg;
        float varI = max(m.y - m.x * m.x, 0.0f);
        float a = varI / (varI + u.eps);
        float b = m.x - a * m.x;
        outAB.write(float4(a, b, 0.0f, 1.0f), gid);
    }

    kernel void g31_guided_apply(
        texture2d<float, access::read> zTex [[texture(0)]],
        texture2d<float, access::read> meanAB [[texture(1)]],
        texture2d<float, access::write> outGuided [[texture(2)]],
        constant BoxUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float z = zTex.read(gid).r;
        float2 ab = meanAB.read(gid).rg;
        outGuided.write(float4(ab.x * z + ab.y, 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void g31_minmax_h(
        texture2d<float, access::read> zTex [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant BoxUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int x0 = max(0, int(gid.x) - u.radius);
        int x1 = min(u.width - 1, int(gid.x) + u.radius);
        float mn = zTex.read(uint2(x0, gid.y)).r;
        float mx = mn;
        for (int xx = x0 + 1; xx <= x1; ++xx) {
            float v = zTex.read(uint2(xx, gid.y)).r;
            mn = min(mn, v);
            mx = max(mx, v);
        }
        dst.write(float4(mn, mx, 0.0f, 1.0f), gid);
    }

    kernel void g31_minmax_v(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant BoxUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int y0 = max(0, int(gid.y) - u.radius);
        int y1 = min(u.height - 1, int(gid.y) + u.radius);
        float2 first = src.read(uint2(gid.x, y0)).rg;
        float mn = first.x;
        float mx = first.y;
        for (int yy = y0 + 1; yy <= y1; ++yy) {
            float2 v = src.read(uint2(gid.x, yy)).rg;
            mn = min(mn, v.x);
            mx = max(mx, v.y);
        }
        dst.write(float4(mn, mx, 0.0f, 1.0f), gid);
    }

    kernel void g31_micro_finish(
        texture2d<float, access::read> yOrig [[texture(0)]],
        texture2d<float, access::read> zTex [[texture(1)]],
        texture2d<float, access::read> zFine [[texture(2)]],
        texture2d<float, access::read> zBase [[texture(3)]],
        texture2d<float, access::read> zMinMax [[texture(4)]],
        texture2d<float, access::write> outYMC [[texture(5)]],
        constant MicroUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float yi = yOrig.read(gid).r;
        float zi = zTex.read(gid).r;
        float band = zFine.read(gid).r - zBase.read(gid).r;
        float ab = fabs(band);
        float gate = ramp_g3(ab, 0.012f, 0.055f) * (1.0f - ramp_g3(ab, 0.45f, 0.95f));
        float lumGate = ramp_g3(yi, 0.008f, 0.045f) * (1.0f - ramp_g3(yi, 0.65f, 1.25f));
        float delta = clamp(u.gain * gate * band * lumGate, -0.35f, 0.35f);
        float2 mm = zMinMax.read(gid).rg;
        delta = clamp(delta, mm.x - zi, mm.y - zi);
        float outY = (delta == 0.0f) ? yi : max(exp2(zi + delta) - 0.005f, 0.0f);
        outYMC.write(float4(outY, 0.0f, 0.0f, 1.0f), gid);
    }

    // MARK: Fused G3.1 Creative Development Kernel

    inline float3 eval_g31_pixel(
        float3 rec2020In,
        float overrideY,
        bool hasOverrideY,
        int gx,
        int gy,
        constant DevelopUniforms& u,
        constant SplineUniforms& sp) {
        float3 x = max(rec2020In * u.exposureScale, float3(0.0f));
        float yRaw = dot(x, REC_XYZ_Y);
        float yWork = hasOverrideY ? overrideY : yRaw;

        if (u.applyVignette != 0) {
            float yn = ((float(gy) + 0.5f) / float(u.fullHeight) - 0.5f) * 2.0f;
            float xn = ((float(gx) + 0.5f) / float(u.fullWidth) - 0.5f) * 2.0f;
            float r2 = clamp((yn * yn + xn * xn) * 0.5f, 0.0f, 1.0f);
            float falloffStops = -u.vignetteStops * pow(r2, 1.35f);
            yWork *= exp2(falloffStops);
        }

        // Y=0.18 homogeneity-normalized Oklab
        float3 lmsIn = float3(dot(REC_LMS_0, x), dot(REC_LMS_1, x), dot(REC_LMS_2, x));
        float normScale = 0.18f / max(yRaw, 1e-12f);
        float3 lmsS = lmsIn * normScale;
        float3 lmsC = float3(cbrt_signed(lmsS.x), cbrt_signed(lmsS.y), cbrt_signed(lmsS.z));
        float3 lab = float3(dot(LAB_0, lmsC), dot(LAB_1, lmsC), dot(LAB_2, lmsC));
        float L = lab.x;
        float a = lab.y;
        float b = lab.z;
        float c = length(float2(a, b));
        float hueDeg = atan2(b, a) * (180.0f / M_PI_F);

        float base = tone_g3(yWork, u.grey, u.slope, u.toe, u.shoulder, u.blackAnchor);

        // Periodic 12-sector cubic B-spline (Euclidean modulo [0, 12))
        float sx = fmod(hueDeg / 30.0f, 12.0f);
        if (sx < 0.0f) sx += 12.0f;
        if (sx >= 12.0f) sx -= 12.0f;
        int j = clamp(int(floor(sx)), 0, 11);
        float f = sx - float(j);
        float3 bsp = sp.q0[j].xyz + f * (sp.q1[j].xyz + f * (sp.q2[j].xyz + f * sp.q3[j].xyz));

        float lit = ramp_g3(base, 0.003f, 0.045f) * (1.0f - ramp_g3(base, 0.62f, 0.94f));
        float cGate = ramp_g3(c, 0.006f, 0.028f);
        float mask = lit * cGate;
        float protect = 1.0f - 0.65f * ramp_g3(c, 0.14f, 0.28f);
        float theta = (bsp.x * mask * (0.55f + 0.45f * protect)) * (M_PI_F / 180.0f);

        float gain = 1.0f + mask * bsp.y * protect;
        gain *= 1.0f - u.shadowFade * (1.0f - ramp_g3(base, 0.003f, 0.060f));
        gain *= 1.0f - u.highlightFade * ramp_g3(base, 0.58f, 0.94f);
        gain *= 1.0f - 0.55f * ramp_g3(base, 0.65f, 0.88f) * (1.0f - ramp_g3(c, 0.015f, 0.048f));
        float odds = exp2(mask * bsp.z);

        float t = base / (base + (1.0f - base) * odds);
        float co = cos(theta);
        float si = sin(theta);
        float aNew = gain * (co * a - si * b);
        float bNew = gain * (si * a + co * b);

        if (u.splitActive != 0) {
            float wSh = ramp_g3(t, 0.004f, 0.035f) * (1.0f - ramp_g3(t, 0.08f, 0.28f));
            float wHi = ramp_g3(t, 0.24f, 0.52f) * (1.0f - ramp_g3(t, 0.78f, 0.97f));
            aNew += u.splitShadowA * wSh + u.splitHighlightA * wHi;
            bNew += u.splitShadowB * wSh + u.splitHighlightB * wHi;
        }

        float3 moved = float3(L, aNew, bNew);
        float3 lmsOut = float3(dot(INV_LAB_0, moved), dot(INV_LAB_1, moved), dot(INV_LAB_2, moved));
        float3 lmsCubed = lmsOut * lmsOut * lmsOut;
        float3 rgb = float3(dot(INV_LMS_0, lmsCubed), dot(INV_LMS_1, lmsCubed), dot(INV_LMS_2, lmsCubed));
        float rawY = dot(rgb, Y_WEIGHTS);
        float3 d = (rgb - float3(rawY)) * (t / max(rawY, 0.01f));
        float3 linearSRGB = gamut_v2(float3(t) + d, t, u.knee);
        return (u.outputEncodedSRGB != 0) ? srgb_encode_v2(linearSRGB) : linearSRGB;
    }

    kernel void g31_develop_fused_f32(
        texture2d<float, access::read> inRec [[texture(0)]],
        texture2d<float, access::read> yMCTex [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant DevelopUniforms& u [[buffer(0)]],
        constant SplineUniforms& sp [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.outWidth || int(gid.y) >= u.outHeight) return;
        uint2 srcCoord = uint2(gid.x, gid.y + uint(u.haloTop));
        float3 rec = inRec.read(srcCoord).rgb;
        float ovY = (u.useMicroY != 0) ? yMCTex.read(srcCoord).r : 0.0f;
        float3 outRGB = eval_g31_pixel(rec, ovY, u.useMicroY != 0, int(gid.x), u.rowStart + int(gid.y), u, sp);
        outTex.write(float4(outRGB, 1.0f), gid);
    }

    kernel void g31_develop_fused_u8(
        texture2d<float, access::read> inRec [[texture(0)]],
        texture2d<float, access::read> yMCTex [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant DevelopUniforms& u [[buffer(0)]],
        constant SplineUniforms& sp [[buffer(1)]],
        device atomic_uint* clipCounters [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.outWidth || int(gid.y) >= u.outHeight) return;
        uint2 srcCoord = uint2(gid.x, gid.y + uint(u.haloTop));
        float3 rec = inRec.read(srcCoord).rgb;
        float ovY = (u.useMicroY != 0) ? yMCTex.read(srcCoord).r : 0.0f;
        float3 srgb = eval_g31_pixel(rec, ovY, u.useMicroY != 0, int(gid.x), u.rowStart + int(gid.y), u, sp);
        outTex.write(float4(srgb, 1.0f), gid);
        if (srgb.r >= 0.99f && srgb.g >= 0.99f && srgb.b >= 0.99f) {
            atomic_fetch_add_explicit(&clipCounters[0], 1u, memory_order_relaxed);
        }
        if (max(srgb.r, max(srgb.g, srgb.b)) <= (4.0f / 255.0f)) {
            atomic_fetch_add_explicit(&clipCounters[1], 1u, memory_order_relaxed);
        }
    }

    // MARK: Fused V2 Neutral Kernel (Preserves Signed Rec.2020 Directly)

    inline float3 eval_v2_neutral_pixel(float3 rec2020In, constant DevelopUniforms& u) {
        float3 scene = float3(
            dot(REC_TO_SRGB_0, rec2020In),
            dot(REC_TO_SRGB_1, rec2020In),
            dot(REC_TO_SRGB_2, rec2020In)
        ) * u.exposureScale;
        float y = dot(scene, Y_WEIGHTS);
        float t = tone_g3(y, u.grey, u.slope, u.toe, u.shoulder, 0.0f);
        float3 d = (scene - float3(y)) * (t / max(y, 1e-12f));
        float gain = 1.0f;
        gain *= 1.0f - u.shadowFade * (1.0f - ramp_g3(t, 0.005f, 0.07f));
        gain *= 1.0f - u.highlightFade * ramp_g3(t, 0.48f, 0.95f);
        float3 linearSRGB = gamut_v2(float3(t) + gain * d, t, u.knee);
        return (u.outputEncodedSRGB != 0) ? srgb_encode_v2(linearSRGB) : linearSRGB;
    }

    kernel void v2_neutral_fused_f32(
        texture2d<float, access::read> inRec [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DevelopUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.outWidth || int(gid.y) >= u.outHeight) return;
        uint2 srcCoord = uint2(gid.x, gid.y + uint(u.haloTop));
        float3 outRGB = eval_v2_neutral_pixel(inRec.read(srcCoord).rgb, u);
        outTex.write(float4(outRGB, 1.0f), gid);
    }

    kernel void v2_neutral_fused_u8(
        texture2d<float, access::read> inRec [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DevelopUniforms& u [[buffer(0)]],
        device atomic_uint* clipCounters [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.outWidth || int(gid.y) >= u.outHeight) return;
        uint2 srcCoord = uint2(gid.x, gid.y + uint(u.haloTop));
        float3 srgb = eval_v2_neutral_pixel(inRec.read(srcCoord).rgb, u);
        outTex.write(float4(srgb, 1.0f), gid);
        if (srgb.r >= 0.99f && srgb.g >= 0.99f && srgb.b >= 0.99f) {
            atomic_fetch_add_explicit(&clipCounters[0], 1u, memory_order_relaxed);
        }
        if (max(srgb.r, max(srgb.g, srgb.b)) <= (4.0f / 255.0f)) {
            atomic_fetch_add_explicit(&clipCounters[1], 1u, memory_order_relaxed);
        }
    }
    """
}
#endif
