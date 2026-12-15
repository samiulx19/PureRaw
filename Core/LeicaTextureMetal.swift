import Foundation
import simd

#if canImport(Metal)
import Metal
#endif

// MARK: - V0.8.5 Leica Organic Noise & Texture Pipeline
//
// Independent, modular pre-look texture/noise stage executed on linear Rec.2020/D65 Float32 tiles
// BEFORE frozen G4Metal / G31MetalRenderer without modifying any frozen G4 LUTs, color matrices,
// tone curves, or G4Metal.swift.
//
// Design goals (Xiaomi 14/15 Ultra Leica Authentic-inspired):
// 1. Eliminate red/green Bayer chroma blotches in shadows via ISO-adaptive CIRAWFilter color NR
//    plus an edge-aware Oklab (a, b) chroma-plane bilateral pass that preserves exact pixel luminance Y.
// 2. Keep luminance denoising restrained with detailAmount=0 and sharpnessAmount=0 so fine organic
//    monochrome grain and micro-texture remain intact (zero plastic smoothing or sharpening halos).
// 3. Deterministic coordinate-seeded fine monochrome micro-grain and ultra-subtle corner falloff
//    preserving neutral exposure (meanLuma delta < 0.01 EV) and 4-pass replay determinism.

enum TextureNoiseMode: String, CaseIterable, Identifiable, Codable {
    case leicaOrganic = "Leica Organic"
    case pureUnfiltered = "Pure Unfiltered"
    case lowLightClean = "Low-Light Clean"

    var id: Self { self }

    var shortDescription: String {
        switch self {
        case .leicaOrganic:
            return "Strong shadow chroma cleanup + restrained ISO-scaled luminance NR and subtle organic grain."
        case .pureUnfiltered:
            return "0.0 noise reduction and exact V0.8.0 unfiltered sensor texture for purist RAW inspection."
        case .lowLightClean:
            return "Stronger chroma and mid-high ISO (≥ 500) luminance cleanup without artificial sharpening."
        }
    }
}

struct TextureNoisePlan: Equatable, Codable {
    let mode: TextureNoiseMode
    let effectiveISO: Double
    let decoderColorNR: Float
    let decoderLumaNR: Float
    let chromaBilateralStrength: Float
    let chromaSigmaC: Float
    let chromaSigmaL: Float
    let microGrainAmount: Float
    let opticalFalloffStops: Float

    var needsMetalPass: Bool {
        chromaBilateralStrength > 0.0001 || microGrainAmount > 0.0001 || opticalFalloffStops > 0.0001
    }

    @inline(__always)
    private static func smoothstep(_ x: Double, _ lo: Double, _ hi: Double) -> Double {
        guard hi > lo else { return x >= hi ? 1.0 : 0.0 }
        let t = min(1.0, max(0.0, (x - lo) / (hi - lo)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Deterministic ISO-adaptive schedule separating strong chroma cleanup from restrained
    /// texture-preserving luminance denoising.
    static func resolve(mode: TextureNoiseMode, iso: Double, profile: ColorProfile) -> TextureNoisePlan {
        let clampedISO = min(25600.0, max(16.0, iso.isFinite ? iso : 100.0))
        let logISO = log2(clampedISO)

        // Neutral / Natural profiles keep zero synthetic micro-grain and zero optical corner falloff
        // so scientific/editing baselines remain strictly un-vignetted and flat-neutral.
        let allowFilmicPolish = (profile == .g4Authentic || profile == .g4Cinema)
        let allowSubtleGrain = allowFilmicPolish || profile == .documentary || profile == .classic || profile == .character

        switch mode {
        case .pureUnfiltered:
            return TextureNoisePlan(
                mode: .pureUnfiltered,
                effectiveISO: clampedISO,
                decoderColorNR: 0.0,
                decoderLumaNR: 0.0,
                chromaBilateralStrength: 0.0,
                chromaSigmaC: 0.0,
                chromaSigmaL: 0.045,
                microGrainAmount: 0.0,
                opticalFalloffStops: 0.0
            )

        case .leicaOrganic:
            // Strong chroma NR: 0.35 at base ISO (<=64), ramping smoothly to 0.85 at ISO 800+.
            let tChroma = smoothstep(logISO, log2(64.0), log2(800.0))
            let colorNR = Float(0.35 + 0.50 * tChroma)

            // Restrained luminance NR: 0.0 at ISO <= 160, ramping gently to 0.24 at ISO 607 and 0.28 at ISO 800+.
            let tLuma = smoothstep(logISO, log2(160.0), log2(800.0))
            let lumaNR = Float(0.28 * tLuma)

            // Oklab chroma-plane bilateral pass: gentle at base ISO, strong by ISO 400-640+.
            let tBilat = smoothstep(logISO, log2(100.0), log2(640.0))
            let bilatStrength = Float(0.25 + 0.70 * tBilat)
            let sigmaC = Float(0.032 + 0.028 * smoothstep(logISO, log2(100.0), log2(800.0)))

            // Subtle deterministic fine monochrome grain: tapers down at high ISO so natural sensor grain takes over.
            let grainAtten = 1.0 - 0.55 * smoothstep(logISO, log2(200.0), log2(800.0))
            let grain = allowSubtleGrain ? Float(0.007 * grainAtten) : 0.0
            // Ultra-subtle corner falloff (< 0.002 EV impact on meanLuma) only on G4 Authentic & Cinema.
            let falloff: Float = allowFilmicPolish ? 0.06 : 0.0

            return TextureNoisePlan(
                mode: .leicaOrganic,
                effectiveISO: clampedISO,
                decoderColorNR: colorNR,
                decoderLumaNR: lumaNR,
                chromaBilateralStrength: bilatStrength,
                chromaSigmaC: sigmaC,
                chromaSigmaL: 0.045,
                microGrainAmount: grain,
                opticalFalloffStops: falloff
            )

        case .lowLightClean:
            // Stronger chroma cleanup: 0.45 at base ISO -> 0.90 at ISO 640+.
            let tChroma = smoothstep(logISO, log2(64.0), log2(640.0))
            let colorNR = Float(0.45 + 0.45 * tChroma)

            // Cleaner indoor/telephoto shadows for ISO >= 500 while staying below plastic smoothing thresholds.
            let tLuma = smoothstep(logISO, log2(125.0), log2(800.0))
            let lumaNR = Float(0.40 * tLuma)

            let tBilat = smoothstep(logISO, log2(100.0), log2(500.0))
            let bilatStrength = Float(0.45 + 0.55 * tBilat)
            let sigmaC = Float(0.042 + 0.030 * smoothstep(logISO, log2(100.0), log2(800.0)))

            let grainAtten = 1.0 - 0.65 * smoothstep(logISO, log2(200.0), log2(800.0))
            let grain = allowSubtleGrain ? Float(0.004 * grainAtten) : 0.0
            let falloff: Float = allowFilmicPolish ? 0.06 : 0.0

            return TextureNoisePlan(
                mode: .lowLightClean,
                effectiveISO: clampedISO,
                decoderColorNR: colorNR,
                decoderLumaNR: lumaNR,
                chromaBilateralStrength: bilatStrength,
                chromaSigmaC: sigmaC,
                chromaSigmaL: 0.050,
                microGrainAmount: grain,
                opticalFalloffStops: falloff
            )
        }
    }
}

#if canImport(Metal)
/// Modular Metal compute stage performing Oklab (a, b) chroma-plane edge-aware bilateral denoising
/// and deterministic filmic polish on linear Rec.2020/D65 Float32 tiles.
/// Keeps its own single reusable scratch texture so `G31MetalTilePool` stays untouched.
final class LeicaTextureMetal {
    private let device: MTLDevice
    private let psoChromaAndPolish: MTLComputePipelineState
    private let psoCopyBack: MTLComputePipelineState
    private var scratchTex: MTLTexture?

    private struct Params {
        var width: Int32
        var height: Int32
        var fullWidth: Int32
        var fullHeight: Int32
        var stripTopRow: Int32
        var pad0: Int32
        var pad1: Int32
        var pad2: Int32

        var chromaStrength: Float
        var sigmaC: Float
        var sigmaL: Float
        var microGrain: Float

        var falloffStops: Float
        var pad3: Float
        var pad4: Float
        var pad5: Float
    }

    init(device: MTLDevice) throws {
        self.device = device
        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: Self.metalSource, options: nil)
        } catch {
            throw G31MetalError.libraryCompilationFailed("LeicaTextureMetal: \(error.localizedDescription)")
        }
        guard let fnMain = lib.makeFunction(name: "leica_chroma_bilateral_and_polish"),
              let fnCopy = lib.makeFunction(name: "leica_copy_rgba32f") else {
            throw G31MetalError.pipelineCreationFailed("leica_chroma_bilateral_and_polish")
        }
        self.psoChromaAndPolish = try device.makeComputePipelineState(function: fnMain)
        self.psoCopyBack = try device.makeComputePipelineState(function: fnCopy)
    }

    func purge() {
        scratchTex = nil
    }

    private func ensureScratch(width: Int, height: Int) throws -> MTLTexture {
        if let tex = scratchTex, tex.width == width, tex.height >= height {
            return tex
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite]
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw G31MetalError.textureAllocationFailed
        }
        scratchTex = tex
        return tex
    }

    /// Processes `inRec2020` (`rgba32Float`, linear Rec.2020/D65) in-place via a single private scratch tile.
    /// Exact no-op when `!plan.needsMetalPass` (e.g. `Pure Unfiltered`).
    func encodeInPlace(
        commandBuffer: MTLCommandBuffer,
        inRec2020: MTLTexture,
        stripHeight: Int,
        fullWidth: Int,
        fullHeight: Int,
        stripTopRow: Int,
        plan: TextureNoisePlan
    ) throws {
        guard plan.needsMetalPass else { return }
        let width = inRec2020.width
        let scratch = try ensureScratch(width: width, height: max(stripHeight, inRec2020.height))
        guard let enc = commandBuffer.makeComputeCommandEncoder() else {
            throw G31MetalError.commandBufferFailed("LeicaTextureMetal encoder creation failed.")
        }
        defer { enc.endEncoding() }

        var params = Params(
            width: Int32(width),
            height: Int32(stripHeight),
            fullWidth: Int32(fullWidth),
            fullHeight: Int32(fullHeight),
            stripTopRow: Int32(stripTopRow),
            pad0: 0, pad1: 0, pad2: 0,
            chromaStrength: plan.chromaBilateralStrength,
            sigmaC: max(0.005, plan.chromaSigmaC),
            sigmaL: max(0.005, plan.chromaSigmaL),
            microGrain: plan.microGrainAmount,
            falloffStops: plan.opticalFalloffStops,
            pad3: 0, pad4: 0, pad5: 0
        )

        func dispatch(_ pso: MTLComputePipelineState) {
            let tw = pso.threadExecutionWidth
            let th = min(8, max(1, pso.maxTotalThreadsPerThreadgroup / tw))
            let tg = MTLSize(width: tw, height: th, depth: 1)
            let groups = MTLSize(width: (width + tw - 1) / tw, height: (stripHeight + th - 1) / th, depth: 1)
            enc.setComputePipelineState(pso)
            enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        }

        // Pass 1: inRec2020 -> scratch (Oklab (a,b) bilateral + deterministic micro-grain + subtle corner falloff)
        enc.setTexture(inRec2020, index: 0)
        enc.setTexture(scratch, index: 1)
        enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(psoChromaAndPolish)

        // Pass 2: scratch -> inRec2020 (so downstream frozen G4Metal / G31MetalRenderer reads cleanly without changes)
        enc.setTexture(scratch, index: 0)
        enc.setTexture(inRec2020, index: 1)
        enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(psoCopyBack)
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LeicaParams {
        int width;
        int height;
        int fullWidth;
        int fullHeight;
        int stripTopRow;
        int pad0;
        int pad1;
        int pad2;

        float chromaStrength;
        float sigmaC;
        float sigmaL;
        float microGrain;

        float falloffStops;
        float pad3;
        float pad4;
        float pad5;
    };

    constant float3 L_REC_XYZ_Y = float3(0.2627002120112671f, 0.6779980715188708f, 0.05930171646986196f);

    constant float3 L_REC_LMS_0 = float3(0.6167557871990853f, 0.3601983993927626f, 0.02304581340815191f);
    constant float3 L_REC_LMS_1 = float3(0.26513306398328124f, 0.6358393640777105f, 0.09902757183900802f);
    constant float3 L_REC_LMS_2 = float3(0.10010263423281564f, 0.20390651940192994f, 0.6959908463652544f);

    constant float3 L_LAB_0 = float3(0.2104542553f,  0.7936177850f, -0.0040720468f);
    constant float3 L_LAB_1 = float3(1.9779984951f, -2.4285922050f,  0.4505937099f);
    constant float3 L_LAB_2 = float3(0.0259040371f,  0.7827717662f, -0.8086757660f);

    constant float3 L_INV_LAB_0 = float3(0.9999999984505196f,  0.39633779217376774f,  0.2158037580607588f);
    constant float3 L_INV_LAB_1 = float3(1.0000000088817607f, -0.10556134232365633f, -0.0638541747717059f);
    constant float3 L_INV_LAB_2 = float3(1.0000000546724108f, -0.08948418209496574f, -1.2914855378640917f);

    constant float3 L_INV_REC_LMS_0 = float3( 2.1399067356955626f, -1.2463895087846917f,  0.10648277296448994f);
    constant float3 L_INV_REC_LMS_1 = float3(-0.8847358624581564f,  2.1632309821083826f, -0.278495119433903f);
    constant float3 L_INV_REC_LMS_2 = float3(-0.04857375801465981f, -0.45450314291725175f, 1.503076900886461f);

    inline float l_smoothstep(float x, float a, float b) {
        float t = clamp((x - a) / (b - a), 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }

    inline float l_cbrt(float x) {
        float ax = fabs(x);
        if (ax == 0.0f) return 0.0f;
        return copysign(pow(ax, 1.0f / 3.0f), x);
    }

    inline float3 rec2020_to_oklab(float3 rgb) {
        float3 x = max(rgb, float3(0.0f));
        float3 lms = float3(dot(L_REC_LMS_0, x), dot(L_REC_LMS_1, x), dot(L_REC_LMS_2, x));
        float3 c = float3(l_cbrt(lms.x), l_cbrt(lms.y), l_cbrt(lms.z));
        return float3(dot(L_LAB_0, c), dot(L_LAB_1, c), dot(L_LAB_2, c));
    }

    inline float3 oklab_to_rec2020(float3 lab) {
        float3 c = float3(dot(L_INV_LAB_0, lab), dot(L_INV_LAB_1, lab), dot(L_INV_LAB_2, lab));
        float3 lms = c * c * c;
        return float3(dot(L_INV_REC_LMS_0, lms), dot(L_INV_REC_LMS_1, lms), dot(L_INV_REC_LMS_2, lms));
    }

    // Deterministic coordinate-seeded hash in [0, 1) (zero randomness across replays).
    inline float hash21(uint x, uint y, uint salt) {
        uint h = x * 374761393u + y * 668265263u + salt * 2246822519u;
        h = (h ^ (h >> 13)) * 1274126177u;
        h = h ^ (h >> 16);
        return float(h & 0x00FFFFFFu) / 16777216.0f;
    }

    kernel void leica_chroma_bilateral_and_polish(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant LeicaParams& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;

        float4 px = src.read(gid);
        float3 rgb0 = px.rgb;
        float3 rgbPos = max(rgb0, float3(0.0f));
        float y0 = dot(rgbPos, L_REC_XYZ_Y);

        float3 outRGB = rgb0;

        // 1. Edge-aware Oklab (a, b) chroma-plane bilateral cleanup (7x7 radius-3).
        // Leaves luminance L and exact linear Rec.2020 Y untouched (0.000 EV shift).
        if (u.chromaStrength > 0.0001f && y0 > 1e-7f) {
            float3 centerLab = rec2020_to_oklab(rgbPos);
            // In deep shadows (Y < 0.14), cube-root Oklab amplifies Bayer chroma mottling;
            // widen sigmaC gently in darks while keeping sigmaL tight so luminance edges stay razor-sharp.
            float shadowBoost = 1.0f + 0.75f * (1.0f - l_smoothstep(y0, 0.02f, 0.14f));
            float effSigmaC = u.sigmaC * shadowBoost;
            float inv2SigL2 = 0.5f / (u.sigmaL * u.sigmaL);
            float inv2SigC2 = 0.5f / (effSigmaC * effSigmaC);
            const float inv2SigS2 = 0.5f / (2.4f * 2.4f);

            float2 abAccum = float2(0.0f);
            float wSum = 0.0f;

            for (int dy = -3; dy <= 3; ++dy) {
                int sy = clamp(int(gid.y) + dy, 0, u.height - 1);
                for (int dx = -3; dx <= 3; ++dx) {
                    int sx = clamp(int(gid.x) + dx, 0, u.width - 1);
                    float3 nRGB = max(src.read(uint2(sx, sy)).rgb, float3(0.0f));
                    float3 nLab = rec2020_to_oklab(nRGB);

                    float dL = nLab.x - centerLab.x;
                    float2 dAB = nLab.yz - centerLab.yz;
                    float r2 = float(dx * dx + dy * dy);
                    float w = exp(-r2 * inv2SigS2 - (dL * dL) * inv2SigL2 - dot(dAB, dAB) * inv2SigC2);
                    abAccum += w * nLab.yz;
                    wSum += w;
                }
            }

            float2 filteredAB = (wSum > 1e-8f) ? (abAccum / wSum) : centerLab.yz;
            // Full strength in shadows (Y <= 0.08) where Bayer chroma blotches live;
            // smoothly tapers to 35% in bright midtones/highlights to keep vivid textures crisp.
            float shadowWeight = 1.0f - 0.65f * l_smoothstep(y0, 0.08f, 0.40f);
            float blend = clamp(u.chromaStrength * shadowWeight, 0.0f, 1.0f);
            float2 finalAB = mix(centerLab.yz, filteredAB, blend);

            float3 recon = max(oklab_to_rec2020(float3(centerLab.x, finalAB.x, finalAB.y)), float3(0.0f));
            float yRecon = dot(recon, L_REC_XYZ_Y);
            if (yRecon > 1e-9f) {
                recon *= (y0 / yRecon);
            }
            outRGB = recon;
        }

        // 2. Optional ultra-subtle optical corner falloff (G4 Authentic / Cinema only, extreme corners only).
        int gx = int(gid.x);
        int gy = u.stripTopRow + int(gid.y);
        if (u.falloffStops > 0.0001f && u.fullWidth > 0 && u.fullHeight > 0) {
            float yn = ((float(gy) + 0.5f) / float(u.fullHeight) - 0.5f) * 2.0f;
            float xn = ((float(gx) + 0.5f) / float(u.fullWidth) - 0.5f) * 2.0f;
            float r2 = clamp((xn * xn + yn * yn) * 0.5f, 0.0f, 1.0f);
            float corner = l_smoothstep(r2, 0.45f, 1.0f);
            outRGB *= exp2(-u.falloffStops * corner);
        }

        // 3. Subtle deterministic monochrome filmic micro-grain (exact zero-mean triangular distribution).
        if (u.microGrain > 0.0001f && y0 > 0.003f) {
            float u1 = hash21(uint(gx), uint(gy), 1u);
            float u2 = hash21(uint(gx), uint(gy), 2u);
            float n = (u1 + u2) - 1.0f; // [-1, 1], exact zero mean
            float lumGate = l_smoothstep(y0, 0.004f, 0.035f) * (1.0f - l_smoothstep(y0, 0.65f, 0.95f));
            float scale = max(0.0f, 1.0f + n * u.microGrain * lumGate);
            outRGB *= scale;
        }

        dst.write(float4(outRGB, px.a), gid);
    }

    kernel void leica_copy_rgba32f(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant LeicaParams& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        dst.write(src.read(gid), gid);
    }
    """
}
#endif
