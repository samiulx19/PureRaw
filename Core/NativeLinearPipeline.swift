import CoreImage
import Metal

/// Street v1. Work in stops before the user trim. Preserve low-key frames,
/// and never remove more than the DNG's positive baseline above 0.20 EV.
enum StreetExposure {
    static func trimEV(baseline: Double, meanLinearY: Double?) -> Double {
        guard baseline.isFinite, baseline > 0.20, let y = meanLinearY,
              y.isFinite, y > 0.24 else { return 0 }
        return -min(1.10, baseline - 0.20, 0.76 * log2(y / 0.24))
    }
}

/// Shared by qualified DNG export and the host transfer-function regression.
enum NativeLinearPipeline {
    static let rec2020LinearSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!

    static func context(_ dev: MTLDevice) -> CIContext {
        return CIContext(mtlDevice: dev, options: [
            .workingColorSpace: rec2020LinearSpace,
            .workingFormat: CIFormat.RGBAf,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false
        ])
    }

    static func destination(_ inTex: MTLTexture, _ decCmd: MTLCommandBuffer) -> CIRenderDestination {
        precondition(inTex.pixelFormat == .rgba32Float)
        let dest = CIRenderDestination(mtlTexture: inTex, commandBuffer: decCmd)
        dest.isFlipped = true
        dest.colorSpace = rec2020LinearSpace
        dest.alphaMode = .none
        return dest
    }

    @discardableResult
    static func configure(_ rawFilter: CIRAWFilter, for target: NativeProfile,
                          decodingPolicy: RawDecodingPolicy = .g4Legacy,
                          texturePlan: TextureNoisePlan? = nil) -> String {
        let supported = rawFilter.supportedDecoderVersions
        let selectedDecoder: String
        if let chosenRaw = RawDecoderPolicy.selectPreVersion9(from: supported.map(\.rawValue)),
           let match = supported.first(where: { $0.rawValue == chosenRaw }) {
            rawFilter.decoderVersion = match
            selectedDecoder = match.rawValue
        } else {
            selectedDecoder = rawFilter.decoderVersion.rawValue
        }

        // Qualified linear Rec.2020/D65 configuration (zero double-processing, zero artificial sharpening,
        // zero ISO-dependent exposure boosts):
        // - boost=0, shadowBoost=0, localToneMap=0, sharpness=0, detail=0, contrast=0, gamutMapping=false
        // - extendedDynamicRangeAmount=1.0 preserves full linear highlight headroom above 1.0
        // - V0.8.5 ISO-adaptive chroma vs luminance NR applied cleanly when texturePlan != nil (0.0 in Pure Unfiltered / default).
        rawFilter.isDraftModeEnabled = false
        rawFilter.scaleFactor = 1.0
        rawFilter.boostAmount = 0.0
        rawFilter.boostShadowAmount = 0.0
        rawFilter.localToneMapAmount = 0.0
        rawFilter.sharpnessAmount = 0.0
        rawFilter.moireReductionAmount = 0.0
        if rawFilter.isDetailSupported { rawFilter.detailAmount = 0.0 }
        if rawFilter.isContrastSupported { rawFilter.contrastAmount = 0.0 }
        rawFilter.luminanceNoiseReductionAmount = rawFilter.isLuminanceNoiseReductionSupported ? (texturePlan?.decoderLumaNR ?? 0.0) : 0.0
        rawFilter.colorNoiseReductionAmount = rawFilter.isColorNoiseReductionSupported ? (texturePlan?.decoderColorNR ?? 0.0) : 0.0
        rawFilter.shadowBias = 0.0 // Match DecoderQualifier across lens-specific DNG defaults.
        rawFilter.extendedDynamicRangeAmount = 1.0
        rawFilter.isGamutMappingEnabled = false
        switch target {
        case .g31:
            // G3.1 qualification uses the lens-shading-matched Lab comparison.
            rawFilter.isLensCorrectionEnabled = true
        case .g4, .g5:
            // Preserve original G4 legacy decoding (isLensCorrectionEnabled = false) as the default
            // reproducible reference; allow opt-in corrected decoding (CIRAWFilter lens correction
            // applied exactly once, including Ultra Wide WarpRectilinear2 + FixVignetteRadial).
            // Keep the DNG baseline once; recipe EV is applied later by Metal. No ISO exposure boost.
            rawFilter.isLensCorrectionEnabled = decodingPolicy.enablesCIRAWLensCorrection
            rawFilter.exposure = 0
        }
        return selectedDecoder
    }
}
