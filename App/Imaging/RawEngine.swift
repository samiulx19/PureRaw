import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import ImageIO
import Metal
import UniformTypeIdentifiers
import UIKit

/// Pure highlight-only C¹ shoulder roll-off in linear RGB (identity on [0.0, 0.85], smoothly compresses > 0.85 into [0.85, 1.0)).
/// Used ONLY by Engine 1.0 (Legacy); G3.1 Native Metal performs its own authoritative tone & gamut pipeline directly from linear Rec.2020.
private final class LinearHighlightShoulderProcessor: CIImageProcessorKernel {
    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void highlight_shoulder(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 px = inTex.read(gid);
        float3 rgb = max(px.rgb, float3(0.0f));
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        const float knee = 0.85f;
        if (peak > knee) {
            float span = 1.0f - knee;
            float u = (peak - knee) / span;
            float mappedPeak = knee + span * (u / (1.0f + u));
            rgb *= (mappedPeak / peak);
        }
        outTex.write(float4(rgb, px.a), gid);
    }
    """

    private static let pipelineCache: (device: MTLDevice, pipeline: MTLComputePipelineState)? = {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "highlight_shoulder"),
              let pso = try? dev.makeComputePipelineState(function: fn) else { return nil }
        return (dev, pso)
    }()

    override class var outputFormat: CIFormat { .RGBAh }
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let input = inputs?.first,
              let inTex = input.metalTexture,
              let outTex = output.metalTexture,
              let cmdBuf = output.metalCommandBuffer,
              let pso = pipelineCache?.pipeline,
              let enc = cmdBuf.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        let w = pso.threadExecutionWidth
        let h = max(1, pso.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadgroups = MTLSize(width: (outTex.width + w - 1) / w,
                                   height: (outTex.height + h - 1) / h,
                                   depth: 1)
        enc.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
        enc.endEncoding()
    }
}

struct RenderedJPEG {
    let data: Data
    let diagnostics: RenderDiagnostics
    let preview: UIImage?
}

struct RenderContext {
    var engineMode: RenderingEngineMode = .g31NativeMetal
    var lensDeviceType: String? = G31QualificationPolicy.wideDeviceType
    var captureISO: Double? = nil
    var allowUnqualifiedG31: Bool = false
    var restrictG4ToWideOnly: Bool = false
    var textureMode: TextureNoiseMode = .leicaOrganic
    var decodingPolicy: RawDecodingPolicy = .g4Legacy
    var isCancelled: (() -> Bool)? = nil
    var observation: RenderObservation? = nil
}

/// PureRAW Native Imaging Engine:
/// - **Native G3.1 Metal Engine (`PureRAW-Signature-G3.1`)**: Uses qualified pre-RAW-9 `CIRAWFilter`
///   (`boost=0`, `EDR=1.0`, `isGamutMappingEnabled=false`, `profile-specific lens correction`, linear Rec.2020/D65 Float32)
///   streaming 256-row tiles directly into `G31MetalRenderer` with zero double-processing.
/// - **Legacy Engine 1.0 (`PureRAW-Engine-1.0`)**: Preserved intact as an explicitly selectable mode and
///   automatic fallback for unqualified lenses/high-ISO configurations.
final class RawEngine {
    static let legacyWorkingSpaceDescription = "kCGColorSpaceExtendedLinearSRGB (RGBAh)"
    static let g31WorkingSpaceDescription = "kCGColorSpaceExtendedLinearITUR_2020 (RGBAf -> Metal Float32)"
    static let lensShadingReconciliationNote = "CIRAWFilter isLensCorrectionEnabled=true (reconciles Apple lens shading with desktop LibRaw v2-r2 + DNG OpcodeList3 FixVignetteRadial; verified within -0.0008..-0.0034 EV on Wide iPhone 12 Pro)"

    private let legacyWorkingSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private lazy var legacyContext: CIContext = {
        CIContext(options: [
            .workingColorSpace: legacyWorkingSpace,
            .workingFormat: CIFormat.RGBAh,
            .outputColorSpace: outputColorSpace,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false
        ])
    }()

    private lazy var metalRenderer: G31MetalRenderer? = {
        try? G31MetalRenderer()
    }()

    private var g4Renderer: G4Metal?
    private var g5Renderer: G5Metal?
    private var leicaTexture: LeicaTextureMetal?
    private lazy var nativeDecodeContext: CIContext? = {
        guard let dev = metalRenderer?.device else { return nil }
        return NativeLinearPipeline.context(dev)
    }()

    func purgeGPUPool() {
        metalRenderer?.tilePool.purge()
        leicaTexture?.purge()
    }

    // MARK: - Primary Entrypoint with Explicit Qualification Routing

    func render(dngData: Data, recipe: ProcessingRecipe, context renderCtx: RenderContext = RenderContext()) throws -> RenderedJPEG {
        let embeddedISO = extractISO(from: dngData)
        let effectiveISO = embeddedISO ?? renderCtx.captureISO ?? 100.0
        let trace = renderCtx.observation
        trace?.effectiveISO = effectiveISO
        trace?.isoSource = embeddedISO != nil ? "dng" : (renderCtx.captureISO == nil ? "default100" : "capture")
        trace?.selectedMode = renderCtx.engineMode
        trace?.overrideAtRender = renderCtx.allowUnqualifiedG31
        let routing = G31QualificationPolicy.route(
            requestedMode: renderCtx.engineMode,
            profile: recipe.profile,
            lensDeviceType: renderCtx.lensDeviceType,
            iso: effectiveISO,
            allowUnqualifiedG31: renderCtx.allowUnqualifiedG31,
            restrictG4ToWideOnly: renderCtx.restrictG4ToWideOnly
        )

        if let target = routing.native {
            if let renderer = metalRenderer, let decodeCtx = nativeDecodeContext {
                let texturePlan = TextureNoisePlan.resolve(
                    mode: renderCtx.textureMode,
                    iso: effectiveISO,
                    profile: recipe.profile.textureMatchingProfile
                )
                return try renderNative(
                    target: target,
                    dngData: dngData,
                    recipe: recipe,
                    iso: effectiveISO,
                    lensDeviceType: renderCtx.lensDeviceType,
                    decodingPolicy: renderCtx.decodingPolicy,
                    texturePlan: texturePlan,
                    qualification: routing.qualification,
                    renderer: renderer,
                    decodeContext: decodeCtx,
                    isCancelled: renderCtx.isCancelled, trace: trace
                )
            } else {
                // Metal device unavailable -> explicit legacy fallback
                return try renderLegacyV1(
                    dngData: dngData,
                    recipe: recipe,
                    qualification: routing.qualification,
                    fallbackReason: "Metal GPU device unavailable; fell back to Engine 1.0 (Legacy).", trace: trace
                )
            }
        }

        return try renderLegacyV1(
            dngData: dngData,
            recipe: recipe,
            qualification: routing.qualification,
            fallbackReason: routing.fallbackReason, trace: trace
        )
    }

    /// Offline Gallery DNG re-render across any subset of frozen G4 or experimental G5A profiles,
    /// any `TextureNoiseMode`, and explicit `RawDecodingPolicy` (legacy vs corrected lens shading).
    /// Routes directly through `self.render(dngData:recipe:context:)` for exact parameter parity with live capture.
    func renderOfflineG4Profiles(
        dngData: Data,
        profiles: [ColorProfile],
        textureMode: TextureNoiseMode,
        decodingPolicy: RawDecodingPolicy = .g4Legacy,
        ev: Double = 0.0,
        lensDeviceType: String? = G31QualificationPolicy.wideDeviceType,
        captureISO: Double? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> [(profile: ColorProfile, rendered: RenderedJPEG)] {
        let supportedProfiles = profiles.filter { $0.g4Look != nil || $0.g5Look != nil }
        guard !supportedProfiles.isEmpty else {
            throw CameraFailure("Select at least one G4 or G5 profile for offline rendering.")
        }
        defer { purgeGPUPool() }
        var results: [(profile: ColorProfile, rendered: RenderedJPEG)] = []
        results.reserveCapacity(supportedProfiles.count)
        for profile in supportedProfiles {
            if isCancelled?() == true { throw G31MetalError.cancelled }
            var rec = ProcessingRecipe.defaultRecipe(for: profile)
            rec.exposure = ev
            let mode: RenderingEngineMode = profile.g5Look != nil ? .g5ExperimentalMetal : .g4NativeMetal
            let ctx = RenderContext(
                engineMode: mode,
                lensDeviceType: lensDeviceType ?? G31QualificationPolicy.wideDeviceType,
                captureISO: captureISO,
                allowUnqualifiedG31: true,
                restrictG4ToWideOnly: false,
                textureMode: textureMode,
                decodingPolicy: decodingPolicy,
                isCancelled: isCancelled
            )
            let rendered = try render(dngData: dngData, recipe: rec.clamped(), context: ctx)
            results.append((profile, rendered))
        }
        return results
    }

    /// V0.9.1 controlled 3-way validation from one identical Bayer DNG:
    /// 1) Frozen G4 Legacy (isLensCorrectionEnabled = false),
    /// 2) Frozen G4 Corrected (CIRAWFilter isLensCorrectionEnabled = true once),
    /// 3) Experimental G5A Corrected (Candidate A LUT + CIRAWFilter isLensCorrectionEnabled = true once).
    /// Isolates decoding (1 vs 2) cleanly from colour science (2 vs 3) under identical texture mode & EV.
    func renderThreeWayValidation(
        dngData: Data,
        family: G4Look,
        textureMode: TextureNoiseMode,
        ev: Double = 0.0,
        lensDeviceType: String? = G31QualificationPolicy.wideDeviceType,
        captureISO: Double? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> [(label: String, rendered: RenderedJPEG)] {
        let g4Profile: ColorProfile
        let g5Profile: ColorProfile
        switch family {
        case .authentic: g4Profile = .g4Authentic; g5Profile = .g5Authentic
        case .natural: g4Profile = .g4Natural; g5Profile = .g5Natural
        case .cinema: g4Profile = .g4Cinema; g5Profile = .g5Cinema
        }
        let specs: [(label: String, engine: RenderingEngineMode, profile: ColorProfile, policy: RawDecodingPolicy)] = [
            ("1_G4_Legacy_\(family.rawValue)", .g4NativeMetal, g4Profile, .g4Legacy),
            ("2_G4_Corrected_\(family.rawValue)", .g4NativeMetal, g4Profile, .correctedLensShading),
            ("3_G5A_Corrected_\(family.rawValue)", .g5ExperimentalMetal, g5Profile, .correctedLensShading)
        ]
        defer { purgeGPUPool() }
        var out: [(label: String, rendered: RenderedJPEG)] = []
        out.reserveCapacity(3)
        for spec in specs {
            if isCancelled?() == true { throw G31MetalError.cancelled }
            var rec = ProcessingRecipe.defaultRecipe(for: spec.profile)
            rec.exposure = ev
            let ctx = RenderContext(
                engineMode: spec.engine,
                lensDeviceType: lensDeviceType ?? G31QualificationPolicy.wideDeviceType,
                captureISO: captureISO,
                allowUnqualifiedG31: true,
                restrictG4ToWideOnly: false,
                textureMode: textureMode,
                decodingPolicy: spec.policy,
                isCancelled: isCancelled
            )
            let rendered = try render(dngData: dngData, recipe: rec.clamped(), context: ctx)
            out.append((spec.label, rendered))
        }
        return out
    }

    // MARK: - Batch Render All 4 Frozen G3.1 Profiles from a Single DNG

    /// Decodes the DNG once via qualified `CIRAWFilter` and renders all four frozen G3.1 profiles
    /// (`V2 Neutral`, `G3.1 Documentary`, `G3.1 Classic`, `G3.1 Character`) sequentially while reusing
    /// the Metal tile texture pool.
    func renderAllFourG31Profiles(
        dngData: Data,
        ev: Double = 0.0,
        lensDeviceType: String? = nil,
        captureISO: Double? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> [(profile: G31ProfileID, rendered: RenderedJPEG)] {
        guard let renderer = metalRenderer, let decodeCtx = nativeDecodeContext else {
            throw G31MetalError.metalUnavailable
        }
        let effectiveISO = extractISO(from: dngData) ?? captureISO ?? 100.0
        let qual = G31QualificationPolicy.evaluate(lensDeviceType: lensDeviceType, iso: effectiveISO)
        defer { renderer.tilePool.purge() }

        let decoded = try prepareQualifiedRAWFilter(dngData: dngData, target: .g31(.neutral), texturePlan: nil)
        let ordered: [G31ProfileID] = [.neutral, .documentary, .classic, .character]
        var results: [(profile: G31ProfileID, rendered: RenderedJPEG)] = []
        results.reserveCapacity(4)

        for pid in ordered {
            if isCancelled?() == true { throw G31MetalError.cancelled }
            var rec = ProcessingRecipe.defaultRecipe(for: pid.colorProfile)
            rec.exposure = ev
            let rendered = try executeNativeTiledMetal(
                target: .g31(pid),
                decoded: decoded,
                dngData: dngData,
                recipe: rec.clamped(),
                iso: effectiveISO,
                lensDeviceType: lensDeviceType,
                texturePlan: TextureNoisePlan.resolve(mode: .pureUnfiltered, iso: effectiveISO, profile: pid.colorProfile),
                qualification: qual,
                renderer: renderer,
                decodeContext: decodeCtx,
                isCancelled: isCancelled
            )
            results.append((pid, rendered))
        }
        return results
    }

    // MARK: - Qualified CIRAWFilter Decoder Setup (G3.1 Native Path)

    private struct QualifiedDecodedRAW {
        let image: CIImage
        let extent: CGRect
        let nativeSize: CGSize
        let decodingPolicy: RawDecodingPolicy
        let selectedDecoder: String
        let appliedEDR: Double
        let appliedBaselineExp: Double
        let lensCorrectionEnabled: Bool
        let decoderEV: Float
        let appliedColorNR: Double
        let appliedLumaNR: Double
        let setupDurationSeconds: Double
    }

    private func prepareQualifiedRAWFilter(
        dngData: Data,
        target: NativeProfile,
        decodingPolicy: RawDecodingPolicy = .g4Legacy,
        texturePlan: TextureNoisePlan?,
        trace: RenderObservation? = nil
    ) throws -> QualifiedDecodedRAW {
        let t0 = ProcessInfo.processInfo.systemUptime
        guard let rawFilter = CIRAWFilter(imageData: dngData, identifierHint: AVFileType.dng.rawValue) else {
            throw CameraFailure("CIRAWFilter could not decode the Bayer DNG data.")
        }

        // Explicitly avoid Apple's RAW 9 CoreML decoder on iOS 27; select highest supported pre-9 decoder.
        trace?.defaults = (rawFilter.exposure, rawFilter.baselineExposure, rawFilter.decoderVersion.rawValue)
        let effectivePolicy: RawDecodingPolicy = {
            if case .g31 = target { return .correctedLensShading }
            return decodingPolicy
        }()
        let selectedDecoder = NativeLinearPipeline.configure(
            rawFilter,
            for: target,
            decodingPolicy: effectivePolicy,
            texturePlan: texturePlan
        )

        guard let image = rawFilter.outputImage else {
            throw CameraFailure("RAW decoder produced no image.")
        }
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0 else {
            throw CameraFailure("RAW decoder produced an empty extent.")
        }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - t0)
        trace?.configure(rawFilter, extent: extent, native: true)
        return QualifiedDecodedRAW(
            image: image,
            extent: extent,
            nativeSize: rawFilter.nativeSize,
            decodingPolicy: effectivePolicy,
            selectedDecoder: selectedDecoder,
            appliedEDR: Double(rawFilter.extendedDynamicRangeAmount),
            appliedBaselineExp: Double(rawFilter.baselineExposure),
            lensCorrectionEnabled: rawFilter.isLensCorrectionEnabled,
            decoderEV: rawFilter.exposure,
            appliedColorNR: Double(rawFilter.colorNoiseReductionAmount),
            appliedLumaNR: Double(rawFilter.luminanceNoiseReductionAmount),
            setupDurationSeconds: elapsed
        )
    }

    private func renderNative(
        target: NativeProfile,
        dngData: Data,
        recipe: ProcessingRecipe,
        iso: Double,
        lensDeviceType: String?,
        decodingPolicy: RawDecodingPolicy,
        texturePlan: TextureNoisePlan,
        qualification: LensQualificationStatus,
        renderer: G31MetalRenderer,
        decodeContext: CIContext,
        isCancelled: (() -> Bool)?,
        trace: RenderObservation? = nil
    ) throws -> RenderedJPEG {
        return try autoreleasepool {
            let decoded = try prepareQualifiedRAWFilter(
                dngData: dngData,
                target: target,
                decodingPolicy: decodingPolicy,
                texturePlan: texturePlan,
                trace: trace
            )
            defer {
                if ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical {
                    renderer.tilePool.purge()
                    leicaTexture?.purge()
                }
            }
            return try executeNativeTiledMetal(
                target: target,
                decoded: decoded,
                dngData: dngData,
                recipe: recipe.clamped(),
                iso: iso,
                lensDeviceType: lensDeviceType,
                texturePlan: texturePlan,
                qualification: qualification,
                renderer: renderer,
                decodeContext: decodeContext,
                isCancelled: isCancelled, trace: trace
            )
        }
    }

    private func executeNativeTiledMetal(
        target: NativeProfile,
        decoded: QualifiedDecodedRAW,
        dngData: Data,
        recipe: ProcessingRecipe,
        iso: Double,
        lensDeviceType: String?,
        texturePlan: TextureNoisePlan,
        qualification: LensQualificationStatus,
        renderer: G31MetalRenderer,
        decodeContext: CIContext,
        isCancelled: (() -> Bool)?,
        trace: RenderObservation? = nil
    ) throws -> RenderedJPEG {
        let totalStart = ProcessInfo.processInfo.systemUptime
        // Only a bright, positively boosted Street DNG needs the extra reduction.
        // Never derive a still's exposure from ISP video, ISO or a previous shot.
        let street = target == .g5(.street)
        let meter = street && decoded.appliedBaselineExp > 0.20
            ? MonitorLuma.mean(decoded.image, context: decodeContext) : nil
        let trim = StreetExposure.trimEV(baseline: decoded.appliedBaselineExp, meanLinearY: meter)
        let effectiveEV = recipe.exposure + trim
        trace?.recipeGain = Double(Float(exp2(effectiveEV)))
        let profileID: G31ProfileID?
        let g4Look: G4Look?
        let g5Look: G5Look?
        let name: String
        let identifier: String
        let digest: String
        let engineLabel: String
        switch target {
        case .g4(let selected):
            g4Look = selected
            g5Look = nil
            profileID = nil
            if g4Renderer == nil { g4Renderer = try G4Metal(device: renderer.device) }
            name = recipe.profile.rawValue
            identifier = selected.id
            digest = selected.hash
            engineLabel = "PureRAW-Signature-G4 (Native Metal)"
        case .g5(let selected):
            g4Look = nil
            g5Look = selected
            profileID = nil
            if g5Renderer == nil { g5Renderer = try G5Metal(device: renderer.device) }
            name = recipe.profile.rawValue
            identifier = selected.id
            digest = selected.hash
            engineLabel = selected == .street ? "PureRAW-Signature-G5-Street (Native Metal)" : "PureRAW-Signature-G5A-Exp (Native Metal)"
        case .g31(let selected):
            profileID = selected
            g4Look = nil
            g5Look = nil
            name = selected.displayName
            identifier = selected.rawValue
            digest = selected.frozenParametersSHA256
            engineLabel = "\(G31ColorMatrices.engineVersion) (Native Metal)"
        }
        let isG4OrG5 = (g4Look != nil || g5Look != nil)
        var peak = Self.currentMemoryFootprintMB()
        func sampleFootprint() {
            if let value = Self.currentMemoryFootprintMB() { peak = max(peak ?? 0, value) }
        }
        trace?.floorNegative = profileID?.isV2Neutral != true
        let width = Int(decoded.extent.width)
        let height = Int(decoded.extent.height)
        let profile = profileID.map { G31ProfileParameters.frozen($0) }
        let clampedISO = min(25600.0, max(16.0, iso))
        let tileRows = 256
        let longEdge = max(width, height)
        let baseHalo = profile.map { G31CPUEngine.requiredHalo(for: $0, longEdge: longEdge) } ?? (2 * G4Metal.radius(longEdge))
        // Exact composed dependency halo: two box stages need baseHalo rows of post-texture input,
        // and the 7x7 (radius 3) Oklab chroma bilateral adds 3 pre-texture rows (28 + 3 = 31 at 4032px).
        let halo = baseHalo + (texturePlan.needsMetalPass ? 3 : 0)
        if texturePlan.needsMetalPass && leicaTexture == nil {
            leicaTexture = try LeicaTextureMetal(device: renderer.device)
        }
        let maxStripH = min(height, tileRows + 2 * halo)
        let maxOutH = min(height, tileRows)
        let needMicro = isG4OrG5 || (profileID?.isV2Neutral == false && (profile?.microcontrast.amount ?? 0) > 0)

        try renderer.tilePool.ensureAllocated(
            width: width,
            stripHeight: maxStripH,
            outHeight: maxOutH,
            needMicro: needMicro,
            needFloatOut: false
        )
        guard let inTex = renderer.tilePool.inRec2020,
              let outTex = renderer.tilePool.outU8 else {
            throw G31MetalError.textureAllocationFailed
        }

        // Atomic clipping counters: [0] = highlight (all >= 0.99), [1] = shadow (max <= 4/255)
        guard let clipBuf = renderer.device.makeBuffer(length: 2 * MemoryLayout<UInt32>.stride, options: .storageModeShared) else {
            throw G31MetalError.textureAllocationFailed
        }
        let clipPtr = clipBuf.contents().bindMemory(to: UInt32.self, capacity: 2)
        clipPtr[0] = 0
        clipPtr[1] = 0

        // Separate S1 (true signed pre-texture CIRAWFilter output) from S2 (post-texture inTex).
        var preTextureMeter: LinearTileSampler? = trace == nil ? LinearTileSampler(width: width, height: height) : nil
        var postTextureMeter: LinearTileSampler? = texturePlan.needsMetalPass ? LinearTileSampler(width: width, height: height) : nil
        let bytesPerRow = width * 4
        var finalRGBA = Data(count: bytesPerRow * height)
        var decodeAccum = decoded.setupDurationSeconds
        var gpuAccum = 0.0

        try finalRGBA.withUnsafeMutableBytes { rawOut in
            guard let basePtr = rawOut.baseAddress else { throw G31MetalError.textureAllocationFailed }
            var start = 0
            while start < height {
                if isCancelled?() == true { throw G31MetalError.cancelled }
                let stop = min(height, start + tileRows)
                let outH = stop - start
                let lo = max(0, start - halo)
                let hi = min(height, stop + halo)
                let stripH = hi - lo

                // Core Image uses bottom-left origin; top-down rows [lo..<hi] correspond to y in [maxY - hi, maxY - lo].
                let srcRect = CGRect(
                    x: decoded.extent.minX,
                    y: decoded.extent.maxY - CGFloat(hi),
                    width: CGFloat(width),
                    height: CGFloat(stripH)
                )

                // 1. Decode strip directly from CIRAWFilter into pooled GPU rgba32Float Rec.2020 texture (isFlipped=true -> row 0 = top row `lo`).
                let tDec0 = ProcessInfo.processInfo.systemUptime
                guard let decCmd = renderer.commandQueue.makeCommandBuffer() else {
                    throw G31MetalError.commandBufferFailed("Failed to allocate decode command buffer.")
                }
                let dest = NativeLinearPipeline.destination(inTex, decCmd)
                let destOrigin = CGPoint(x: 0, y: CGFloat(inTex.height - stripH))
                let task = try decodeContext.startTask(toRender: decoded.image, from: srcRect, to: dest, at: destOrigin)
                decCmd.commit()
                try task.waitUntilCompleted()
                decCmd.waitUntilCompleted()
                if let err = decCmd.error {
                    throw G31MetalError.commandBufferFailed("Decode pass error: \(err.localizedDescription)")
                }
                decodeAccum += max(0, ProcessInfo.processInfo.systemUptime - tDec0)

                // S1 Tap: sample true signed linear Rec.2020 CIRAWFilter output BEFORE in-place texture mutation.
                preTextureMeter?.append(inTex, start: start, count: outH, haloTop: start - lo)
                trace?.preTextureTile(inTex, start: start, rows: outH, halo: start - lo)

                // 2. Run optional V0.8.5 Leica Organic chroma-bilateral & polish pass, then frozen G4 / experimental G5A / G3.1 kernel on GPU.
                let tGpu0 = ProcessInfo.processInfo.systemUptime
                guard let gpuCmd = renderer.commandQueue.makeCommandBuffer() else {
                    throw G31MetalError.commandBufferFailed("Failed to allocate GPU compute command buffer.")
                }
                if texturePlan.needsMetalPass, let leica = self.leicaTexture {
                    try leica.encodeInPlace(
                        commandBuffer: gpuCmd,
                        inRec2020: inTex,
                        stripHeight: stripH,
                        fullWidth: width,
                        fullHeight: height,
                        stripTopRow: lo,
                        plan: texturePlan
                    )
                }
                if let g4Look, let g4Renderer = self.g4Renderer {
                    try g4Renderer.encode(gpuCmd, pool: renderer.tilePool, look: g4Look,
                        strip: stripH, rows: outH, top: start-lo, fullHeight: height,
                        ev: recipe.exposure, iso: clampedISO, counters: clipBuf)
                } else if let g5Look, let g5Renderer = self.g5Renderer {
                    try g5Renderer.encode(gpuCmd, pool: renderer.tilePool, look: g5Look,
                        strip: stripH, rows: outH, top: start-lo, fullHeight: height,
                        ev: effectiveEV, iso: clampedISO, counters: clipBuf)
                } else if let profile {
                    try renderer.encodeTile(
                        commandBuffer: gpuCmd,
                        profile: profile,
                        width: width,
                        stripH: stripH,
                        outH: outH,
                        fullHeight: height,
                        rowStart: start,
                        haloTop: start - lo,
                        ev: recipe.exposure,
                        iso: clampedISO,
                        apply2DEffects: true,
                        outputFloat: false,
                        outputEncodedSRGB: true,
                        clipCounterBuffer: clipBuf
                    )
                } else {
                    throw CameraFailure("No matching native profile.")
                }
                gpuCmd.commit()
                gpuCmd.waitUntilCompleted()
                if let err = gpuCmd.error {
                    throw G31MetalError.commandBufferFailed("Compute pass error: \(err.localizedDescription)")
                }

                // 3. Read back only the compact 8-bit sRGB tile directly into final RGBA8 output buffer.
                outTex.getBytes(
                    basePtr.advanced(by: start * bytesPerRow),
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, width, outH),
                    mipmapLevel: 0
                )
                gpuAccum += max(0, ProcessInfo.processInfo.systemUptime - tGpu0)
                if isG4OrG5 { sampleFootprint() }
                // S2 Tap: sample post-texture inTex separately so S1 and S2 are never conflated.
                postTextureMeter?.append(inTex, start: start, count: outH, haloTop: start - lo)
                trace?.recordTimings(decode: decCmd, develop: gpuCmd)
                start = stop
            }
        }

        // 4. Encode colour-managed sRGB JPEG q95 preserving EXIF metadata & orientation=1
        let tEnc0 = ProcessInfo.processInfo.systemUptime
        guard let provider = CGDataProvider(data: finalRGBA as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: outputColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw CameraFailure("Could not construct final sRGB CGImage from native Metal output.")
        }

        let metadata = buildExportMetadata(from: dngData, software: "PureRAW 0.9.2 (\(name))")
        let jpegData = try encodeJPEG(cgImage: cgImage, metadata: metadata, quality: 0.95)
        let encodeSeconds = max(0, ProcessInfo.processInfo.systemUptime - tEnc0)
        let totalElapsed = max(0, ProcessInfo.processInfo.systemUptime - totalStart) + decoded.setupDurationSeconds

        trace?.output(finalRGBA)
        let totalPixels = max(1, width * height)
        let hlPct = (Double(clipPtr[0]) / Double(totalPixels)) * 100.0
        let shPct = (Double(clipPtr[1]) / Double(totalPixels)) * 100.0

        let nativeAspect = decoded.nativeSize.height > 0 ? Double(decoded.nativeSize.width / decoded.nativeSize.height) : 0.0
        let decodedAspect = height > 0 ? Double(width) / Double(height) : 0.0
        // Compare aspect ratios invariant to 90-degree orientation swap (portrait vs landscape)
        let alignedNativeAspect = (nativeAspect > 1) == (decodedAspect > 1) ? nativeAspect : (nativeAspect > 0 ? 1.0 / nativeAspect : 0.0)
        let geomTelemetry = DecoderGeometryTelemetry(
            decodingPolicy: decoded.decodingPolicy.rawValue,
            lensCorrectionEnabled: decoded.lensCorrectionEnabled,
            lensShadingApplicationCount: decoded.lensCorrectionEnabled ? 1 : 0,
            nativeSensorWidth: Double(decoded.nativeSize.width),
            nativeSensorHeight: Double(decoded.nativeSize.height),
            decodedExtentOriginX: Double(decoded.extent.origin.x),
            decodedExtentOriginY: Double(decoded.extent.origin.y),
            decodedWidth: width,
            decodedHeight: height,
            aspectRatioDelta: abs(decodedAspect - alignedNativeAspect)
        )

        let preRGB = preTextureMeter?.rgb ?? trace?.linear?.rgb
        let preGrid = preTextureMeter?.grid ?? trace?.linear?.grid
        let radialTelemetry = (preRGB != nil && preGrid != nil)
            ? ValidationDiagnostics.measureRadialLinear(preTextureRGB: preRGB!, postTextureRGB: postTextureMeter?.rgb, grid: preGrid!)
            : nil
        let outputTelemetry = ValidationDiagnostics.measureOutputRGBA8(finalRGBA, width: width, height: height)

        sampleFootprint()
        var diagnostics = RenderDiagnostics(
            decoderVersion: decoded.selectedDecoder,
            workingColorSpace: Self.g31WorkingSpaceDescription,
            renderDurationSeconds: totalElapsed,
            outputWidth: width,
            outputHeight: height,
            jpegByteCount: jpegData.count,
            extendedDynamicRangeAmount: decoded.appliedEDR,
            baselineExposureEV: decoded.appliedBaselineExp,
            renderingEngine: engineLabel,
            profileID: identifier,
            profileParametersSHA256: digest,
            lensQualificationStatus: qualification.rawValue,
            fallbackReason: nil,
            lensShadingReconciliation: isG4OrG5
                ? "\(decoded.decodingPolicy.label) · CIRAWFilter isLensCorrectionEnabled=\(decoded.lensCorrectionEnabled) (applied \(decoded.lensCorrectionEnabled ? 1 : 0)x), exposure=\(decoded.decoderEV) EV"
                : Self.lensShadingReconciliationNote,
            decodeDurationSeconds: decodeAccum,
            gpuRenderDurationSeconds: gpuAccum,
            encodeDurationSeconds: encodeSeconds,
            memoryFootprintMB: Self.currentMemoryFootprintMB(),
            thermalStateAtRender: Self.thermalStateLabel(),
            highlightClippedPercent: hlPct,
            shadowClippedPercent: shPct,
            recipe: recipe
        )
        if let radialTelemetry {
            // Point decodedSampleMeanLinearY to true signed pre-texture S1 mean (not post-texture S2).
            diagnostics.decodedSampleMeanLinearY = radialTelemetry.preTextureMeanLinearY
            diagnostics.decodedPreTextureMeanLinearY = radialTelemetry.preTextureMeanLinearY
            diagnostics.postTextureMeanLinearY = radialTelemetry.postTextureMeanLinearY
            diagnostics.radialExposure = radialTelemetry
        }
        diagnostics.decodingPolicy = decoded.decodingPolicy.rawValue
        if street {
            diagnostics.streetTrimEV = trim
            diagnostics.streetMeterLinearY = meter
        }
        diagnostics.decoderGeometry = geomTelemetry
        diagnostics.outputTelemetry = outputTelemetry
        if isG4OrG5 { diagnostics.sampledPeakFootprintMB = peak }
        diagnostics.lensDeviceType = lensDeviceType
        diagnostics.textureNoiseMode = texturePlan.mode.rawValue
        diagnostics.appliedColorNoiseReduction = decoded.appliedColorNR
        diagnostics.appliedLuminanceNoiseReduction = decoded.appliedLumaNR
        diagnostics.chromaBilateralStrength = Double(texturePlan.chromaBilateralStrength)
        diagnostics.filmicMicroGrainAmount = Double(texturePlan.microGrainAmount)
        diagnostics.opticalFalloffStops = Double(texturePlan.opticalFalloffStops)
        let preview = ThumbnailCache.thumbnail(from: jpegData)
        return RenderedJPEG(data: jpegData, diagnostics: diagnostics, preview: preview)
    }

    // MARK: - Legacy Imaging Engine 1.0 (Preserved Intact as Selectable Mode & Explicit Fallback)

    private func renderLegacyV1(
        dngData: Data,
        recipe: ProcessingRecipe,
        qualification: LensQualificationStatus,
        fallbackReason: String?,
        trace: RenderObservation?
    ) throws -> RenderedJPEG {
        let start = ProcessInfo.processInfo.systemUptime
        let clamped = recipe.clamped()

        return try autoreleasepool {
            guard let rawFilter = CIRAWFilter(imageData: dngData, identifierHint: AVFileType.dng.rawValue) else {
                throw CameraFailure("CIRAWFilter could not decode the Bayer DNG data.")
            }

            trace?.defaults = (rawFilter.exposure, rawFilter.baselineExposure, rawFilter.decoderVersion.rawValue)
            let supported = rawFilter.supportedDecoderVersions
            let selectedDecoder: String
            if let chosenRaw = RawDecoderPolicy.selectPreVersion9(from: supported.map(\.rawValue)),
               let match = supported.first(where: { $0.rawValue == chosenRaw }) {
                rawFilter.decoderVersion = match
                selectedDecoder = match.rawValue
            } else {
                selectedDecoder = rawFilter.decoderVersion.rawValue
            }

            rawFilter.isDraftModeEnabled = false
            rawFilter.scaleFactor = 1.0
            rawFilter.boostAmount = 0.0
            rawFilter.boostShadowAmount = 0.0
            rawFilter.localToneMapAmount = 0.0
            rawFilter.sharpnessAmount = 0.0
            rawFilter.moireReductionAmount = 0.0
            rawFilter.extendedDynamicRangeAmount = 1.0
            rawFilter.luminanceNoiseReductionAmount = Float(clamped.noiseReduction * 0.25)
            rawFilter.colorNoiseReductionAmount = Float(0.08 + clamped.noiseReduction * 0.22)
            let appliedEDR = Double(rawFilter.extendedDynamicRangeAmount)
            let appliedBaselineExp = Double(rawFilter.baselineExposure)

            guard var image = rawFilter.outputImage else {
                throw CameraFailure("RAW decoder produced no image.")
            }
            let extent = image.extent.integral
            guard extent.width > 0, extent.height > 0 else {
                throw CameraFailure("RAW decoder produced an empty extent.")
            }
            let decodeSeconds = max(0, ProcessInfo.processInfo.systemUptime - start)
            let legacyInput = trace == nil ? nil : image
            trace?.configure(rawFilter, extent: extent, native: false)
            trace?.recipeGain = abs(clamped.exposure) > 0.001 ? pow(2.0, Double(Float(clamped.exposure))) : 1

            let renderStart = ProcessInfo.processInfo.systemUptime
            if abs(clamped.exposure) > 0.001 {
                let exp = CIFilter.exposureAdjust()
                exp.inputImage = image
                exp.ev = Float(clamped.exposure)
                if let out = exp.outputImage { image = out }
            }

            if abs(clamped.warmth) > 0.001 && !clamped.profile.isMonochrome {
                let w = CGFloat(clamped.warmth)
                let matrix = CIFilter.colorMatrix()
                matrix.inputImage = image
                matrix.rVector = CIVector(x: 1.0 + w * 0.09, y: 0, z: 0, w: 0)
                matrix.gVector = CIVector(x: 0, y: 1.0 + w * 0.01, z: 0, w: 0)
                matrix.bVector = CIVector(x: 0, y: 0, z: 1.0 - w * 0.10, w: 0)
                matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
                matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                if let out = matrix.outputImage { image = out }
            }

            image = applyProfileColorTransform(to: image, recipe: clamped)

            if let rolled = try? LinearHighlightShoulderProcessor.apply(withExtent: extent, inputs: [image], arguments: [:]) {
                image = rolled
            }

            image = applyPhotographicToneCurve(to: image, recipe: clamped)

            if !clamped.profile.isMonochrome && abs(clamped.saturation) > 0.001 {
                let controls = CIFilter.colorControls()
                controls.inputImage = image
                controls.saturation = Float(max(0.0, 1.0 + clamped.saturation))
                controls.contrast = 1.0
                controls.brightness = 0.0
                if let out = controls.outputImage { image = out }
            }

            if clamped.sharpness > 0.001 {
                let sharpen = CIFilter.sharpenLuminance()
                sharpen.inputImage = image
                sharpen.sharpness = Float(clamped.sharpness * 0.45)
                sharpen.radius = 1.2
                if let out = sharpen.outputImage { image = out }
            }

            if clamped.grain > 0.001 {
                image = applySubtleGrain(to: image, extent: extent, amount: clamped.grain)
            }

            image = image.cropped(to: extent)

            guard let cgImage = legacyContext.createCGImage(image, from: extent, format: .RGBA8, colorSpace: outputColorSpace) else {
                throw CameraFailure("Could not render final sRGB image.")
            }
            let gpuRenderSeconds = max(0, ProcessInfo.processInfo.systemUptime - renderStart)

            let encodeStart = ProcessInfo.processInfo.systemUptime
            let metadata = buildExportMetadata(from: dngData, software: "PureRAW 0.9.0 (Engine 1.0 Legacy)")
            let jpegData = try encodeJPEG(cgImage: cgImage, metadata: metadata, quality: 0.94)
            let encodeSeconds = max(0, ProcessInfo.processInfo.systemUptime - encodeStart)
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - start)
            if let legacyInput {
                trace?.legacy(legacyInput, context: legacyContext, space: legacyWorkingSpace, output: cgImage)
            }

            let diagnostics = RenderDiagnostics(
                decoderVersion: selectedDecoder,
                workingColorSpace: Self.legacyWorkingSpaceDescription,
                renderDurationSeconds: elapsed,
                outputWidth: cgImage.width,
                outputHeight: cgImage.height,
                jpegByteCount: jpegData.count,
                extendedDynamicRangeAmount: appliedEDR,
                baselineExposureEV: appliedBaselineExp,
                renderingEngine: "PureRAW-Engine-1.0 (Legacy CIRAWFilter)",
                profileID: "pureraw.v1.\(clamped.profile.rawValue.lowercased())",
                profileParametersSHA256: nil,
                lensQualificationStatus: qualification.rawValue,
                fallbackReason: fallbackReason,
                lensShadingReconciliation: nil,
                decodeDurationSeconds: decodeSeconds,
                gpuRenderDurationSeconds: gpuRenderSeconds,
                encodeDurationSeconds: encodeSeconds,
                memoryFootprintMB: Self.currentMemoryFootprintMB(),
                thermalStateAtRender: Self.thermalStateLabel(),
                highlightClippedPercent: nil,
                shadowClippedPercent: nil,
                recipe: clamped
            )
            let preview = ThumbnailCache.thumbnail(from: jpegData)
            return RenderedJPEG(data: jpegData, diagnostics: diagnostics, preview: preview)
        }
    }

    // MARK: - Helpers

    private func extractISO(from dngData: Data) -> Double? {
        guard let src = CGImageSourceCreateWithData(dngData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let ratings = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber],
              let first = ratings.first?.doubleValue, first.isFinite, first > 0 else {
            return nil
        }
        return first
    }

    private static func currentMemoryFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func thermalStateLabel() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    private func applyProfileColorTransform(to image: CIImage, recipe: ProcessingRecipe) -> CIImage {
        switch recipe.profile {
        case .neutral:
            return image
        case .authentic, .documentary, .classic, .character, .g4Natural, .g4Authentic, .g4Cinema, .g5Natural, .g5Authentic, .g5Cinema, .g5Street:
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = image
            matrix.rVector = CIVector(x: 0.96, y: 0.03, z: 0.01, w: 0)
            matrix.gVector = CIVector(x: 0.02, y: 0.96, z: 0.02, w: 0)
            matrix.bVector = CIVector(x: 0.01, y: 0.04, z: 0.95, w: 0)
            matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            return matrix.outputImage ?? image
        case .monochrome:
            let luma = CIVector(x: 0.30, y: 0.59, z: 0.11, w: 0)
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = image
            matrix.rVector = luma
            matrix.gVector = luma
            matrix.bVector = luma
            matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            return matrix.outputImage ?? image
        }
    }

    private func applyPhotographicToneCurve(to image: CIImage, recipe: ProcessingRecipe) -> CIImage {
        let toSRGB = CIFilter.linearToSRGBToneCurve()
        toSRGB.inputImage = image
        guard let encoded = toSRGB.outputImage else { return image }

        let pts = ToneCurve.points(for: recipe)
        let curve = CIFilter.toneCurve()
        curve.inputImage = encoded
        curve.point0 = CGPoint(x: pts[0].x, y: pts[0].y)
        curve.point1 = CGPoint(x: pts[1].x, y: pts[1].y)
        curve.point2 = CGPoint(x: pts[2].x, y: pts[2].y)
        curve.point3 = CGPoint(x: pts[3].x, y: pts[3].y)
        curve.point4 = CGPoint(x: pts[4].x, y: pts[4].y)
        guard let curved = curve.outputImage else { return image }

        let toLinear = CIFilter.sRGBToneCurveToLinear()
        toLinear.inputImage = curved
        return toLinear.outputImage ?? image
    }

    private func applySubtleGrain(to image: CIImage, extent: CGRect, amount: Double) -> CIImage {
        guard let random = CIFilter.randomGenerator().outputImage else { return image }
        let strength = CGFloat(amount * 0.035)
        let monoNoise = CIFilter.colorMatrix()
        monoNoise.inputImage = random
        let coeff = CIVector(x: 0.33 * 2 * strength, y: 0.34 * 2 * strength, z: 0.33 * 2 * strength, w: 0)
        monoNoise.rVector = coeff
        monoNoise.gVector = coeff
        monoNoise.bVector = coeff
        monoNoise.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        monoNoise.biasVector = CIVector(x: -strength, y: -strength, z: -strength, w: 0)
        guard let grain = monoNoise.outputImage?.cropped(to: extent) else { return image }

        let add = CIFilter.additionCompositing()
        add.inputImage = grain
        add.backgroundImage = image
        return add.outputImage?.cropped(to: extent) ?? image
    }

    private func buildExportMetadata(from dngData: Data, software: String) -> [CFString: Any] {
        var result: [CFString: Any] = [
            kCGImagePropertyOrientation: 1
        ]
        if let source = CGImageSourceCreateWithData(dngData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                result[kCGImagePropertyExifDictionary] = exif
            }
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                tiff[kCGImagePropertyTIFFSoftware] = software
                result[kCGImagePropertyTIFFDictionary] = tiff
            } else {
                result[kCGImagePropertyTIFFDictionary] = [
                    kCGImagePropertyTIFFOrientation: 1,
                    kCGImagePropertyTIFFSoftware: software
                ]
            }
        }
        return result
    }

    private func encodeJPEG(cgImage: CGImage, metadata: [CFString: Any], quality: Double) throws -> Data {
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable as CFMutableData,
                                                          UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CameraFailure("Could not create JPEG encoder destination.")
        }
        var options = metadata
        options[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CameraFailure("Could not finalize JPEG image data.")
        }
        return mutable as Data
    }
}
