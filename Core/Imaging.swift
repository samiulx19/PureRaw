import Foundation

enum CaptureFormat: String, CaseIterable, Identifiable, Codable {
    case raw = "RAW"
    case jpeg = "JPEG"
    case rawAndJPEG = "RAW+JPEG"

    var id: Self { self }
    var savesDNG: Bool { self == .raw || self == .rawAndJPEG }
    var rendersJPEG: Bool { self == .jpeg || self == .rawAndJPEG }
}

enum ColorProfile: String, CaseIterable, Identifiable, Codable {
    case g4Natural = "G4 Natural"
    case g4Authentic = "G4 Authentic"
    case g4Cinema = "G4 Cinema"
    case g5Street = "G5 Street"
    case g5Natural = "G5A Natural"
    case g5Authentic = "G5A Authentic"
    case g5Cinema = "G5A Cinema"
    case documentary = "Documentary"
    case classic = "Classic"
    case character = "Character"
    case neutral = "Neutral"
    case authentic = "Authentic"
    case monochrome = "Monochrome"

    var id: Self { self }
    var isMonochrome: Bool { self == .monochrome }

    var g4Look: G4Look? {
        switch self {
        case .g4Natural: return .natural
        case .g4Authentic: return .authentic
        case .g4Cinema: return .cinema
        default: return nil
        }
    }

    var g5Look: G5Look? {
        switch self {
        case .g5Street: return .street
        case .g5Natural: return .natural
        case .g5Authentic: return .authentic
        case .g5Cinema: return .cinema
        default: return nil
        }
    }

    /// Maps experimental G5 profiles to their corresponding G4 profile so `TextureNoisePlan.resolve`
    /// produces exact 1:1 identical texture/NR coefficients without modifying `LeicaTextureMetal.swift`.
    var textureMatchingProfile: ColorProfile {
        switch self {
        case .g5Natural: return .g4Natural
        case .g5Authentic, .g5Street: return .g4Authentic
        case .g5Cinema: return .g4Cinema
        default: return self
        }
    }

    static let g4Family: [ColorProfile] = [.g4Natural, .g4Authentic, .g4Cinema]
    static let g5Family: [ColorProfile] = [.g5Street, .g5Natural, .g5Authentic, .g5Cinema]
    var isNative: Bool { isG31Supported || g4Look != nil || g5Look != nil }

    var g31ProfileID: G31ProfileID? {
        switch self {
        case .documentary: return .documentary
        case .classic: return .classic
        case .character: return .character
        case .neutral: return .neutral
        case .authentic, .monochrome, .g4Natural, .g4Authentic, .g4Cinema, .g5Natural, .g5Authentic, .g5Cinema, .g5Street: return nil
        }
    }

    var isG31Supported: Bool { g31ProfileID != nil }

    static let g31Family: [ColorProfile] = [.documentary, .classic, .character, .neutral]
    static let legacyFamily: [ColorProfile] = [.authentic, .neutral, .monochrome]
}

// Versioned, device-independent artistic rendering recipe.
// Profiles are experimental starting points and are not hardware-calibrated colour profiles.
struct ProcessingRecipe: Codable, Equatable {
    var schemaVersion: Int = 1
    var profile: ColorProfile
    var exposure: Double          // EV delta applied on top of decoder exposure (-2.0 ... +2.0)
    var contrast: Double          // Photographic contrast adjustment (-0.5 ... +0.5)
    var saturation: Double        // Saturation multiplier delta (-1.0 ... +0.5; ignored in monochrome)
    var shadows: Double           // Shadow lift/depth (-0.5 ... +0.5)
    var highlights: Double        // Highlight compression/roll-off (0.0 ... 1.0)
    var sharpness: Double         // Controlled luminance sharpening (0.0 ... 1.0)
    var noiseReduction: Double    // Controlled noise reduction (0.0 ... 1.0)
    var grain: Double             // Subtle photographic grain amount (0.0 ... 1.0)
    var warmth: Double            // Subtle warmth shift (-0.5 ... +0.5)

    static func defaultRecipe(for profile: ColorProfile) -> ProcessingRecipe {
        switch profile {
        case .documentary, .classic, .character, .g4Natural, .g4Authentic, .g4Cinema, .g5Natural, .g5Authentic, .g5Cinema, .g5Street:
            // G3.1 frozen mathematical parameters live in G31ProfileParameters; recipe carries EV & profile selection.
            return ProcessingRecipe(
                schemaVersion: 2,
                profile: profile,
                exposure: 0.0,
                contrast: 0.0,
                saturation: 0.0,
                shadows: 0.0,
                highlights: 0.0,
                sharpness: 0.0,
                noiseReduction: 0.0,
                grain: 0.0,
                warmth: 0.0
            )
        case .authentic:
            return ProcessingRecipe(
                profile: .authentic,
                exposure: 0.0,
                contrast: 0.10,
                saturation: -0.08,
                shadows: -0.05,
                highlights: 0.35,
                sharpness: 0.12,
                noiseReduction: 0.08,
                grain: 0.12,
                warmth: 0.06
            )
        case .neutral:
            return ProcessingRecipe(
                profile: .neutral,
                exposure: 0.0,
                contrast: 0.02,
                saturation: 0.0,
                shadows: 0.0,
                highlights: 0.18,
                sharpness: 0.05,
                noiseReduction: 0.05,
                grain: 0.0,
                warmth: 0.0
            )
        case .monochrome:
            return ProcessingRecipe(
                profile: .monochrome,
                exposure: 0.0,
                contrast: 0.18,
                saturation: -1.0,
                shadows: -0.08,
                highlights: 0.30,
                sharpness: 0.14,
                noiseReduction: 0.08,
                grain: 0.18,
                warmth: 0.0
            )
        }
    }

    func clamped() -> ProcessingRecipe {
        func c(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
            guard v.isFinite else { return 0 }
            return min(hi, max(lo, v))
        }
        return ProcessingRecipe(
            schemaVersion: schemaVersion,
            profile: profile,
            exposure: c(exposure, -2.0, 2.0),
            contrast: c(contrast, -0.5, 0.5),
            saturation: profile.isMonochrome ? -1.0 : c(saturation, -1.0, 0.5),
            shadows: c(shadows, -0.5, 0.5),
            highlights: c(highlights, 0.0, 1.0),
            sharpness: c(sharpness, 0.0, 1.0),
            noiseReduction: c(noiseReduction, 0.0, 1.0),
            grain: c(grain, 0.0, 1.0),
            warmth: c(warmth, -0.5, 0.5)
        )
    }
}

struct CurvePoint: Equatable, Codable {
    let x: Double
    let y: Double
}

// Deterministic 5-point photographic tone curve for CIToneCurve with monotonic guarantee.
enum ToneCurve {
    static func points(for recipe: ProcessingRecipe) -> [CurvePoint] {
        let r = recipe.clamped()
        let shadowShift = r.shadows * 0.10 - r.contrast * 0.07
        let midShift = r.shadows * 0.03
        // Gentle highlight compression pulls upper tones smoothly without hard shoulder clipping.
        let highShift = r.contrast * 0.07 - r.highlights * 0.07
        let shoulderCap = 1.0 - r.highlights * 0.015

        let y0 = 0.0
        let y1 = min(0.42, max(0.08, 0.25 + shadowShift))
        let y2 = min(0.66, max(y1 + 0.08, 0.50 + midShift))
        let y3 = min(0.92, max(y2 + 0.08, 0.75 + highShift))
        let y4 = min(1.0, max(y3 + 0.04, shoulderCap))

        return [
            CurvePoint(x: 0.00, y: y0),
            CurvePoint(x: 0.25, y: y1),
            CurvePoint(x: 0.50, y: y2),
            CurvePoint(x: 0.75, y: y3),
            CurvePoint(x: 1.00, y: y4)
        ]
    }

    static func isValidMonotonic(_ points: [CurvePoint]) -> Bool {
        guard points.count == 5 else { return false }
        for i in 0..<points.count {
            let p = points[i]
            guard p.x.isFinite, p.y.isFinite, (0.0...1.0).contains(p.x), (0.0...1.0).contains(p.y) else {
                return false
            }
            if i > 0 {
                guard p.x > points[i - 1].x, p.y > points[i - 1].y else { return false }
            }
        }
        return true
    }
}

// Explicit iOS 27 policy: avoid Apple's RAW 9 CoreML decoder; select the highest supported pre-9 decoder.
enum RawDecoderPolicy {
    static func majorVersion(of rawValue: String) -> Int? {
        let digits = rawValue.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    static func selectPreVersion9(from supportedRawValues: [String]) -> String? {
        let pre9 = supportedRawValues.compactMap { raw -> (raw: String, major: Int, isDNG: Bool)? in
            guard let major = majorVersion(of: raw), major < 9 else { return nil }
            return (raw, major, raw.lowercased().contains("dng"))
        }
        // Prefer highest major version < 9; prefer standard version over ".dng" suffix if tied, or keep deterministic order.
        return pre9.sorted { lhs, rhs in
            if lhs.major != rhs.major { return lhs.major > rhs.major }
            if lhs.isDNG != rhs.isDNG { return !lhs.isDNG }
            return lhs.raw < rhs.raw
        }.first?.raw
    }
}

struct RenderDiagnostics: Codable, Equatable {
    let decoderVersion: String
    let workingColorSpace: String
    let renderDurationSeconds: Double
    let outputWidth: Int
    let outputHeight: Int
    let jpegByteCount: Int
    let extendedDynamicRangeAmount: Double?
    let baselineExposureEV: Double?
    let renderingEngine: String?
    let profileID: String?
    let profileParametersSHA256: String?
    let lensQualificationStatus: String?
    let fallbackReason: String?
    let lensShadingReconciliation: String?
    let decodeDurationSeconds: Double?
    let gpuRenderDurationSeconds: Double?
    let encodeDurationSeconds: Double?
    var streetTrimEV: Double?
    var streetMeterLinearY: Double?
    var sampledPeakFootprintMB: Double? = nil
    var decodedSampleMeanLinearY: Double? = nil
    var decodedPreTextureMeanLinearY: Double? = nil
    var postTextureMeanLinearY: Double? = nil
    var decodingPolicy: String? = nil
    var decoderGeometry: DecoderGeometryTelemetry? = nil
    var radialExposure: RadialExposureTelemetry? = nil
    var outputTelemetry: OutputImageTelemetry? = nil
    var lensDeviceType: String? = nil
    var textureNoiseMode: String? = nil
    var appliedColorNoiseReduction: Double? = nil
    var appliedLuminanceNoiseReduction: Double? = nil
    var chromaBilateralStrength: Double? = nil
    var filmicMicroGrainAmount: Double? = nil
    var opticalFalloffStops: Double? = nil
    let memoryFootprintMB: Double?
    let thermalStateAtRender: String?
    let highlightClippedPercent: Double?
    let shadowClippedPercent: Double?
    let recipe: ProcessingRecipe

    init(decoderVersion: String, workingColorSpace: String, renderDurationSeconds: Double,
         outputWidth: Int, outputHeight: Int, jpegByteCount: Int,
         extendedDynamicRangeAmount: Double? = nil, baselineExposureEV: Double? = nil,
         renderingEngine: String? = nil, profileID: String? = nil,
         profileParametersSHA256: String? = nil, lensQualificationStatus: String? = nil,
         fallbackReason: String? = nil, lensShadingReconciliation: String? = nil,
         decodeDurationSeconds: Double? = nil, gpuRenderDurationSeconds: Double? = nil,
         encodeDurationSeconds: Double? = nil, memoryFootprintMB: Double? = nil,
         thermalStateAtRender: String? = nil, highlightClippedPercent: Double? = nil,
         shadowClippedPercent: Double? = nil,
         recipe: ProcessingRecipe) {
        self.decoderVersion = decoderVersion
        self.workingColorSpace = workingColorSpace
        self.renderDurationSeconds = renderDurationSeconds
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.jpegByteCount = jpegByteCount
        self.extendedDynamicRangeAmount = extendedDynamicRangeAmount
        self.baselineExposureEV = baselineExposureEV
        self.renderingEngine = renderingEngine
        self.profileID = profileID
        self.profileParametersSHA256 = profileParametersSHA256
        self.lensQualificationStatus = lensQualificationStatus
        self.fallbackReason = fallbackReason
        self.lensShadingReconciliation = lensShadingReconciliation
        self.decodeDurationSeconds = decodeDurationSeconds
        self.gpuRenderDurationSeconds = gpuRenderDurationSeconds
        self.encodeDurationSeconds = encodeDurationSeconds
        self.memoryFootprintMB = memoryFootprintMB
        self.thermalStateAtRender = thermalStateAtRender
        self.highlightClippedPercent = highlightClippedPercent
        self.shadowClippedPercent = shadowClippedPercent
        self.recipe = recipe
    }
}
