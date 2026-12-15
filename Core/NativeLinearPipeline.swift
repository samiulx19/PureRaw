import CoreImage
import Metal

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
    static func configure(_ rawFilter: CIRAWFilter, for target: NativeProfile, texturePlan: TextureNoisePlan? = nil) -> String {
        let supported = rawFilter.supportedDecoderVersions
        let selectedDecoder: String
        if let chosenRaw = RawDecoderPolicy.selectPreVersion9(from: supported.map(\.rawValue)),
           let match = supported.first(where: { $0.rawValue == chosenRaw }) {
            rawFilter.decoderVersion = match
            selectedDecoder = match.rawValue
        } else {
            selectedDecoder = rawFilter.decoderVersion.rawValue
        }

        // Qualified linear Rec.2020/D65 configuration (zero double-processing, zero artificial sharpening):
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
        case .g4:
            // Frozen G4 uses the plain v2-r2 decode, without OpcodeList3 radial gain.
            // Keep the DNG baseline once. Recipe EV is applied later by Metal.
            rawFilter.isLensCorrectionEnabled = false
            rawFilter.exposure = 0
        }
        return selectedDecoder
    }
}
