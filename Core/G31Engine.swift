import Foundation
import simd

// MARK: - Authoritative Frozen PureRAW Signature G3.1 Specification & Reference Engine
//
// Faithful native Swift port of the frozen desktop mathematical reference:
//   - research/signature-gen3/signature_g3.py (PureRAW-Signature-G3.0 / G3.1)
//   - research/signature-gen3/signature_g3_1_candidates.json
//   - research/engine-v2/reference_engine.py & lab/pureraw_lab/engine_v2.py (V2 Neutral)
//   - research/signature-gen3/FROZEN_MANIFEST_G3_1.json
//
// All profile parameters are frozen immutable constants matching the desktop SHA-256 locks.
// Do NOT alter creative coefficients or relax numerical acceptance thresholds.

enum RenderingEngineMode: String, CaseIterable, Identifiable, Codable {
    case g4NativeMetal = "G4 Native Metal"
    case g5ExperimentalMetal = "G5A Experimental (Metal)"
    case g31NativeMetal = "G3.1 Native Metal (Beta)"
    case v1Legacy = "Engine 1.0 (Legacy)"

    var id: Self { self }
    var isNative: Bool { self != .v1Legacy }
    var shortLabel: String {
        switch self {
        case .g4NativeMetal: return "G4"
        case .g5ExperimentalMetal: return "G5A"
        case .g31NativeMetal: return "G3.1"
        case .v1Legacy: return "V1"
        }
    }
}

enum G31ProfileID: String, CaseIterable, Identifiable, Codable {
    case documentary = "pureraw.g3_1.documentary"
    case classic = "pureraw.g3_1.classic"
    case character = "pureraw.g3_1.character"
    case neutral = "pureraw.v2.neutral"

    var id: String { rawValue }

    static let provisionalDefault: G31ProfileID = .documentary

    var displayName: String {
        switch self {
        case .documentary: return "G3.1 Documentary"
        case .classic: return "G3.1 Classic"
        case .character: return "G3.1 Character"
        case .neutral: return "V2 Neutral"
        }
    }

    var shortName: String {
        switch self {
        case .documentary: return "Documentary"
        case .classic: return "Classic"
        case .character: return "Character"
        case .neutral: return "Neutral"
        }
    }

    var colorProfile: ColorProfile {
        switch self {
        case .documentary: return .documentary
        case .classic: return .classic
        case .character: return .character
        case .neutral: return .neutral
        }
    }

    var isV2Neutral: Bool { self == .neutral }

    /// Canonical parameter SHA-256 recorded in fixtures/g3_1_parity/manifest.json.
    var frozenParametersSHA256: String {
        switch self {
        case .documentary: return "813027cab81399d1b1fe7a2b7f941aa2a16e86338f4f96e751586c1be8a2d1e1"
        case .classic: return "0e5303e70f4ecf7a555db2406fe8a773fef89d69fcb2e246e8b61e8dade96a40"
        case .character: return "c5600cdc7ef74aa4cb82335b67a56cc2c364c8837010cab4c20a5ba3a4aaccf2"
        case .neutral: return "765dd15c963ef1de7624ef301d404d5d1a36fa74f3423ef2eba0b7ab2bfb9d36"
        }
    }
}

struct G31ToneParams: Equatable, Codable {
    let grey: Double
    let slope: Double
    let toe: Double
    let shoulder: Double
    let blackAnchor: Double
}

struct G31MicrocontrastParams: Equatable, Codable {
    let amount: Double
    let sigmaLo: Double
    let sigmaHi: Double
}

struct G31SplitToneParams: Equatable, Codable {
    let shadowA: Double
    let shadowB: Double
    let highlightA: Double
    let highlightB: Double

    var isActive: Bool {
        shadowA != 0.0 || shadowB != 0.0 || highlightA != 0.0 || highlightB != 0.0
    }
}

struct G31ProfileParameters: Equatable {
    let profileID: G31ProfileID
    let tone: G31ToneParams
    let hueDegrees: [Double]    // 12 sectors (30 deg spacing)
    let chromaDelta: [Double]   // 12 sectors
    let densityStops: [Double]  // 12 sectors
    let shadowFade: Double
    let highlightFade: Double
    let knee: Double
    let vignetteStops: Double
    let microcontrast: G31MicrocontrastParams
    let splitTone: G31SplitToneParams

    // Precomputed C^2 periodic cubic B-spline polynomial coefficients (12 sectors x 4 terms) in Float.
    // q0 + f * (q1 + f * (q2 + f * q3)), matching research/signature-gen3/signature_g3.py:bspline_field.
    struct SplineSectorCoefs: Equatable {
        let q0: SIMD3<Float>
        let q1: SIMD3<Float>
        let q2: SIMD3<Float>
        let q3: SIMD3<Float>
    }

    var splineCoefs: [SplineSectorCoefs] {
        var result: [SplineSectorCoefs] = []
        result.reserveCapacity(12)
        for j in 0..<12 {
            // np.roll(table, k, axis=0) for k in (1, 0, -1, -2):
            // a[j] = table[(j - 1) mod 12], b[j] = table[j], c[j] = table[(j + 1) mod 12], d[j] = table[(j + 2) mod 12]
            let idxA = (j + 11) % 12
            let idxB = j
            let idxC = (j + 1) % 12
            let idxD = (j + 2) % 12

            func row(_ idx: Int) -> SIMD3<Double> {
                SIMD3<Double>(hueDegrees[idx], chromaDelta[idx], densityStops[idx])
            }
            let a = row(idxA), b = row(idxB), c = row(idxC), d = row(idxD)
            let c0 = (a + 4.0 * b + c) / 6.0
            let c1 = (c - a) / 2.0
            let c2 = (a - 2.0 * b + c) / 2.0
            let c3 = (d - a + 3.0 * (b - c)) / 6.0
            result.append(SplineSectorCoefs(
                q0: SIMD3<Float>(Float(c0.x), Float(c0.y), Float(c0.z)),
                q1: SIMD3<Float>(Float(c1.x), Float(c1.y), Float(c1.z)),
                q2: SIMD3<Float>(Float(c2.x), Float(c2.y), Float(c2.z)),
                q3: SIMD3<Float>(Float(c3.x), Float(c3.y), Float(c3.z))
            ))
        }
        return result
    }

    static func frozen(_ id: G31ProfileID) -> G31ProfileParameters {
        switch id {
        case .documentary:
            return G31ProfileParameters(
                profileID: .documentary,
                tone: G31ToneParams(grey: 0.194, slope: 1.30, toe: 1.24, shoulder: 1.62, blackAnchor: 0.0005),
                hueDegrees: [0.0, -1.0, 0.5, -1.5, 2.5, 4.0, 2.0, 0.0, -1.5, -1.0, 0.5, 0.0],
                chromaDelta: [0.10, 0.14, 0.06, 0.04, 0.05, 0.10, 0.08, 0.04, 0.08, 0.08, 0.08, 0.08],
                densityStops: [0.14, 0.12, -0.02, 0.05, 0.14, 0.20, 0.15, 0.10, 0.16, 0.15, 0.12, 0.12],
                shadowFade: 0.08,
                highlightFade: 0.16,
                knee: 0.89,
                vignetteStops: 0.0,
                microcontrast: G31MicrocontrastParams(amount: 0.14, sigmaLo: 2.0, sigmaHi: 18.0),
                splitTone: G31SplitToneParams(shadowA: 0.0, shadowB: 0.0, highlightA: 0.0, highlightB: 0.0)
            )
        case .classic:
            return G31ProfileParameters(
                profileID: .classic,
                tone: G31ToneParams(grey: 0.191, slope: 1.44, toe: 1.35, shoulder: 1.54, blackAnchor: 0.0009),
                hueDegrees: [-2.0, -2.0, 1.0, -2.5, 3.5, 5.5, 2.5, 0.5, 2.5, 2.5, -1.5, -2.0],
                chromaDelta: [0.24, 0.24, 0.10, 0.10, 0.14, 0.22, 0.18, 0.14, 0.22, 0.20, 0.22, 0.22],
                densityStops: [0.32, 0.24, -0.04, 0.12, 0.28, 0.38, 0.32, 0.26, 0.38, 0.34, 0.30, 0.28],
                shadowFade: 0.14,
                highlightFade: 0.20,
                knee: 0.86,
                vignetteStops: 0.16,
                microcontrast: G31MicrocontrastParams(amount: 0.22, sigmaLo: 2.0, sigmaHi: 18.0),
                splitTone: G31SplitToneParams(shadowA: 0.0, shadowB: 0.0, highlightA: 0.0, highlightB: 0.0)
            )
        case .character:
            return G31ProfileParameters(
                profileID: .character,
                tone: G31ToneParams(grey: 0.194, slope: 1.22, toe: 1.18, shoulder: 0.96, blackAnchor: 0.0004),
                hueDegrees: [4.0, 5.0, 2.0, -5.0, -9.5, -10.5, -6.0, -2.5, -5.5, -4.5, 2.5, 4.0],
                chromaDelta: [0.14, 0.22, 0.18, 0.12, -0.10, -0.15, -0.14, -0.18, -0.18, -0.12, 0.04, 0.06],
                densityStops: [0.18, 0.06, -0.09, -0.05, 0.20, 0.28, 0.22, 0.18, 0.22, 0.18, 0.12, 0.14],
                shadowFade: 0.18,
                highlightFade: 0.14,
                knee: 0.90,
                vignetteStops: 0.28,
                microcontrast: G31MicrocontrastParams(amount: 0.18, sigmaLo: 2.0, sigmaHi: 18.0),
                splitTone: G31SplitToneParams(shadowA: -0.0007, shadowB: -0.0024, highlightA: 0.0005, highlightB: 0.0018)
            )
        case .neutral:
            // PureRAW Neutral from research/engine-v2/experimental_profiles.json
            return G31ProfileParameters(
                profileID: .neutral,
                tone: G31ToneParams(grey: 0.18, slope: 1.05, toe: 1.15, shoulder: 1.55, blackAnchor: 0.0),
                hueDegrees: Array(repeating: 0.0, count: 12),
                chromaDelta: Array(repeating: 0.0, count: 12),
                densityStops: Array(repeating: 0.0, count: 12),
                shadowFade: 0.10,
                highlightFade: 0.20,
                knee: 0.90,
                vignetteStops: 0.0,
                microcontrast: G31MicrocontrastParams(amount: 0.0, sigmaLo: 2.0, sigmaHi: 18.0),
                splitTone: G31SplitToneParams(shadowA: 0.0, shadowB: 0.0, highlightA: 0.0, highlightB: 0.0)
            )
        }
    }
}

// MARK: - Lens Qualification & Explicit Legacy Fallback Policy

enum LensQualificationStatus: String, Codable, Equatable {
    case provisionallyQualifiedWide = "provisionally_qualified_wide"
    case provisionallyQualifiedUltraWide = "provisionally_qualified_ultrawide"
    case provisionallyQualifiedTelephoto = "provisionally_qualified_telephoto"
    case unqualifiedUltraWide = "unqualified_ultrawide"
    case unqualifiedTelephoto = "unqualified_telephoto"
    case unqualifiedHighISO = "unqualified_high_iso"
    case unqualifiedUnknownLens = "unqualified_unknown_lens"

    var isProvisionallyQualified: Bool {
        switch self {
        case .provisionallyQualifiedWide, .provisionallyQualifiedUltraWide, .provisionallyQualifiedTelephoto:
            return true
        default:
            return false
        }
    }

    var humanDescription: String {
        switch self {
        case .provisionallyQualifiedWide:
            return "Provisionally qualified (Wide 26mm, ISO ≤ 800)"
        case .provisionallyQualifiedUltraWide:
            return "Provisionally qualified for G4 Multi-Lens (Ultra Wide 13mm, ISO ≤ 800)"
        case .provisionallyQualifiedTelephoto:
            return "Provisionally qualified for G4 Multi-Lens (Telephoto 52mm, ISO ≤ 800)"
        case .unqualifiedUltraWide:
            return "Unqualified lens (Ultra Wide 13mm restricted or G3.1 Wide-only)"
        case .unqualifiedTelephoto:
            return "Unqualified lens (Telephoto 52mm restricted or G3.1 Wide-only)"
        case .unqualifiedHighISO:
            return "Unqualified high-ISO capture (ISO > 800 not yet decoder-qualified)"
        case .unqualifiedUnknownLens:
            return "Unqualified / unknown lens device type"
        }
    }
}

struct EngineRoutingDecision: Equatable {
    let native: NativeProfile?
    var useNativeG31: Bool { native?.engine == .g31NativeMetal }
    let qualification: LensQualificationStatus
    let fallbackReason: String?
}

enum G31QualificationPolicy {
    static let maxQualifiedISO: Double = 800.0
    static let wideDeviceType = "AVCaptureDeviceTypeBuiltInWideAngleCamera"
    static let ultraWideDeviceType = "AVCaptureDeviceTypeBuiltInUltraWideCamera"
    static let telephotoDeviceType = "AVCaptureDeviceTypeBuiltInTelephotoCamera"

    /// Legacy Wide-only evaluation preserved for G3.1 and existing tests.
    static func evaluate(lensDeviceType: String?, iso: Double?) -> LensQualificationStatus {
        evaluate(lensDeviceType: lensDeviceType, iso: iso, multiLensEnabled: false)
    }

    /// Multi-lens evaluation: when `multiLensEnabled` is true (G4 Metal default), 13mm Ultra Wide,
    /// 26mm Wide, and 52mm Telephoto all qualify natively when ISO <= 800.
    static func evaluate(lensDeviceType: String?, iso: Double?, multiLensEnabled: Bool) -> LensQualificationStatus {
        guard let dev = lensDeviceType else { return .unqualifiedUnknownLens }
        let highISO = (iso != nil && iso!.isFinite && iso! > maxQualifiedISO)

        if dev == wideDeviceType {
            return highISO ? .unqualifiedHighISO : .provisionallyQualifiedWide
        }
        if dev == ultraWideDeviceType {
            guard multiLensEnabled else { return .unqualifiedUltraWide }
            return highISO ? .unqualifiedHighISO : .provisionallyQualifiedUltraWide
        }
        if dev == telephotoDeviceType {
            guard multiLensEnabled else { return .unqualifiedTelephoto }
            return highISO ? .unqualifiedHighISO : .provisionallyQualifiedTelephoto
        }
        return .unqualifiedUnknownLens
    }

    static func route(
        requestedMode: RenderingEngineMode,
        profile: ColorProfile,
        lensDeviceType: String?,
        iso: Double?,
        allowUnqualifiedG31: Bool,
        restrictG4ToWideOnly: Bool = false
    ) -> EngineRoutingDecision {
        let multiLens = ((requestedMode == .g4NativeMetal || requestedMode == .g5ExperimentalMetal) && !restrictG4ToWideOnly)
        let qual = evaluate(lensDeviceType: lensDeviceType, iso: iso, multiLensEnabled: multiLens)
        guard requestedMode.isNative else {
            return EngineRoutingDecision(native: nil, qualification: qual, fallbackReason: nil)
        }
        let target: NativeProfile
        if let look = profile.g4Look {
            target = .g4(look)
        } else if let look = profile.g5Look {
            target = .g5(look)
        } else if let id = profile.g31ProfileID {
            target = .g31(id)
        } else {
            return EngineRoutingDecision(
                native: nil,
                qualification: qual,
                fallbackReason: "Profile '\(profile.rawValue)' belongs to Engine 1.0 (Legacy)."
            )
        }
        if !qual.isProvisionallyQualified && !allowUnqualifiedG31 {
            return EngineRoutingDecision(
                native: nil,
                qualification: qual,
                fallbackReason: "Explicit fallback to Engine 1.0: \(qual.humanDescription)."
            )
        }
        return EngineRoutingDecision(native: target, qualification: qual, fallbackReason: nil)
    }
}

// MARK: - Published W3C CSS Color 4 & Ottosson Oklab Constants

enum G31ColorMatrices {
    static let engineVersion = "PureRAW-Signature-G3.1"
    static let frozenManifestSHA256 = "4312624cd7ac5fa5c2008dbd3de924d1296ec16de81bfb8670536032835538d6"

    static let recXYZ_Y = SIMD3<Float>(0.2627002120112671, 0.6779980715188708, 0.05930171646986196)
    static let srgbYWeights = SIMD3<Float>(0.21263900587151036, 0.7151686787677559, 0.07219231536073371)

    // Row-major 3x3 matrices (multiply row dot pixel: out.x = dot(row0, v))
    static let recToSRGB_r0 = SIMD3<Float>(1.6604910021084345, -0.5876411387885493, -0.07284986331988477)
    static let recToSRGB_r1 = SIMD3<Float>(-0.12455047452159076, 1.1328998971259598, -0.00834942260436948)
    static let recToSRGB_r2 = SIMD3<Float>(-0.0181507633549053, -0.10057889800800743, 1.1187296613629127)

    static let lms_r0 = SIMD3<Float>(0.4122214708, 0.5363325363, 0.0514459929)
    static let lms_r1 = SIMD3<Float>(0.2119034982, 0.6806995451, 0.1073969566)
    static let lms_r2 = SIMD3<Float>(0.0883024619, 0.2817188376, 0.6299787005)

    static let lab_r0 = SIMD3<Float>(0.2104542553, 0.7936177850, -0.0040720468)
    static let lab_r1 = SIMD3<Float>(1.9779984951, -2.4285922050, 0.4505937099)
    static let lab_r2 = SIMD3<Float>(0.0259040371, 0.7827717662, -0.8086757660)

    static let recToLMS_r0 = SIMD3<Float>(0.6167557871990853, 0.3601983993927626, 0.02304581340815191)
    static let recToLMS_r1 = SIMD3<Float>(0.26513306398328124, 0.6358393640777105, 0.09902757183900802)
    static let recToLMS_r2 = SIMD3<Float>(0.10010263423281564, 0.20390651940192994, 0.6959908463652544)

    static let invLab_r0 = SIMD3<Float>(0.9999999984505196, 0.39633779217376774, 0.2158037580607588)
    static let invLab_r1 = SIMD3<Float>(1.0000000088817607, -0.10556134232365633, -0.0638541747717059)
    static let invLab_r2 = SIMD3<Float>(1.0000000546724108, -0.08948418209496574, -1.2914855378640917)

    static let invLMS_r0 = SIMD3<Float>(4.076741661347994, -3.3077115904081933, 0.23096992872942793)
    static let invLMS_r1 = SIMD3<Float>(-1.2684380040921763, 2.6097574006633715, -0.3413193963102196)
    static let invLMS_r2 = SIMD3<Float>(-0.00419608654183708, -0.7034186144594495, 1.7076147009309446)

    @inline(__always) static func mul3(_ r0: SIMD3<Float>, _ r1: SIMD3<Float>, _ r2: SIMD3<Float>, _ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(simd_dot(r0, v), simd_dot(r1, v), simd_dot(r2, v))
    }
}

// MARK: - Pointwise Stage Breakdown (for 79-Fixture Parity Inspection)

struct G31StageOutputs {
    let stage1YRec2020: Float
    let stage2OklabNorm: SIMD3<Float>
    let stage3ToneBase: Float
    let stage3bBSpline: SIMD3<Float>
    let stage4PreGamutLinearSRGB: SIMD3<Float>
    let stage5PostGamutLinearSRGB: SIMD3<Float>
    let stage6SRGBEncoded: SIMD3<Float>
}

// MARK: - Authoritative Native Swift Float32 CPU Reference Engine

enum G31CPUEngine {
    @inline(__always)
    static func ramp(_ x: Float, _ a: Float, _ b: Float) -> Float {
        let t = min(Float(1.0), max(Float(0.0), (x - a) / (b - a)))
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    static func toneG3(_ y: Float, tone: G31ToneParams) -> Float {
        let yArr = max(y, Float(0.0))
        let yEff: Float
        if tone.blackAnchor > 0.0 {
            let ba = Float(tone.blackAnchor)
            yEff = yArr * (yArr / (yArr + ba))
        } else {
            yEff = yArr
        }
        let g = Float(tone.grey)
        let s = Float(tone.slope)
        let p = Float(tone.toe)
        let h = Float(tone.shoulder)
        let r = yEff / Float(0.18)
        if r <= 1.0 {
            let u = powf(r, p)
            let a = s / p
            return g * u / (a + (1.0 - a) * u)
        } else {
            let b = (g * s) / ((1.0 - g) * h)
            return g - (1.0 - g) * expm1f(-h * log1pf(b * (r - 1.0)))
        }
    }

    @inline(__always)
    static func bsplineField(_ hueDeg: Float, coefs: [G31ProfileParameters.SplineSectorCoefs]) -> SIMD3<Float> {
        var x = fmodf(hueDeg / 30.0, 12.0)
        if x < 0.0 { x += 12.0 }
        if x >= 12.0 { x -= 12.0 }
        let j = min(11, max(0, Int(floorf(x))))
        let f = x - Float(j)
        let c = coefs[j]
        return c.q0 + f * (c.q1 + f * (c.q2 + f * c.q3))
    }

    @inline(__always)
    static func gamutV2(_ rgb: SIMD3<Float>, y: Float, knee: Float) -> SIMD3<Float> {
        if y <= 0.0 || y >= 1.0 {
            let yc = min(Float(1.0), max(Float(0.0), y))
            return SIMD3<Float>(repeating: yc)
        }
        let floorVal: Float = 1e-12
        let d = rgb - SIMD3<Float>(repeating: y)
        let pos = max(max(d.x, max(d.y, d.z)), Float(0.0))
        let neg = max(-min(d.x, min(d.y, d.z)), Float(0.0))
        let q = max(pos / max(1.0 - y, floorVal), neg / max(y, floorVal))
        let ratio: Float
        if q > knee {
            let excess = q - knee
            let mapped = knee + (1.0 - knee) * excess / (excess + (1.0 - knee))
            ratio = mapped / max(q, floorVal)
        } else {
            ratio = 1.0
        }
        let out = SIMD3<Float>(repeating: y) + d * ratio
        return simd_clamp(out, SIMD3<Float>(repeating: 0.0), SIMD3<Float>(repeating: 1.0))
    }

    @inline(__always)
    static func srgbEncodeChannel(_ x: Float) -> Float {
        let c = min(Float(1.0), max(Float(0.0), x))
        let thresh: Float = 0.0031308
        if c <= thresh {
            return 12.92 * c
        }
        return 1.055 * powf(c, 1.0 / 2.4) - 0.055
    }

    @inline(__always)
    static func srgbEncodeV2(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(srgbEncodeChannel(rgb.x), srgbEncodeChannel(rgb.y), srgbEncodeChannel(rgb.z))
    }

    /// Evaluates a single linear Rec.2020/D65 pixel through the frozen G3.1 creative pipeline
    /// (with optional external microcontrast luminance `overrideY` and 2D optical falloff).
    static func developPixelG31(
        rec2020: SIMD3<Float>,
        profile: G31ProfileParameters,
        coefs: [G31ProfileParameters.SplineSectorCoefs],
        overrideY: Float? = nil,
        opticalFalloffGain: Float = 1.0
    ) -> G31StageOutputs {
        // Documented nonnegative G3.1 decoder input boundary
        let x = simd_max(rec2020, SIMD3<Float>(repeating: 0.0))
        let yRaw = simd_dot(x, G31ColorMatrices.recXYZ_Y)
        let yWork = (overrideY ?? yRaw) * opticalFalloffGain

        // Stage 2: Y=0.18 homogeneity-normalized Oklab
        let lmsIn = G31ColorMatrices.mul3(G31ColorMatrices.recToLMS_r0, G31ColorMatrices.recToLMS_r1, G31ColorMatrices.recToLMS_r2, x)
        let normScale = Float(0.18) / max(yRaw, Float(1e-12))
        let lmsScaled = lmsIn * normScale
        let lmsCbrt = SIMD3<Float>(cbrtf(lmsScaled.x), cbrtf(lmsScaled.y), cbrtf(lmsScaled.z))
        let lab = G31ColorMatrices.mul3(G31ColorMatrices.lab_r0, G31ColorMatrices.lab_r1, G31ColorMatrices.lab_r2, lmsCbrt)
        let L = lab.x
        let a = lab.y
        let b = lab.z
        let c = hypotf(a, b)
        let hueDeg = atan2f(b, a) * (180.0 / Float.pi)

        // Stage 3: Tone curve & 12-sector periodic B-spline
        let base = toneG3(yWork, tone: profile.tone)
        let spline = bsplineField(hueDeg, coefs: coefs)
        let angle = spline.x
        let chroma = spline.y
        let density = spline.z

        // G3 un-choked gating
        let lit = ramp(base, 0.003, 0.045) * (1.0 - ramp(base, 0.62, 0.94))
        let cGate = ramp(c, 0.006, 0.028)
        let mask = lit * cGate
        let protect = 1.0 - 0.65 * ramp(c, 0.14, 0.28)
        let theta = (angle * mask * (0.55 + 0.45 * protect)) * (Float.pi / 180.0)

        var gain: Float = 1.0 + mask * chroma * protect
        gain *= 1.0 - Float(profile.shadowFade) * (1.0 - ramp(base, 0.003, 0.060))
        gain *= 1.0 - Float(profile.highlightFade) * ramp(base, 0.58, 0.94)
        gain *= 1.0 - 0.55 * ramp(base, 0.65, 0.88) * (1.0 - ramp(c, 0.015, 0.048))
        let odds = exp2f(mask * density)

        let t = base / (base + (1.0 - base) * odds)
        let co = cosf(theta)
        let si = sinf(theta)
        var aNew = gain * (co * a - si * b)
        var bNew = gain * (si * a + co * b)

        if profile.splitTone.isActive {
            let wSh = ramp(t, 0.004, 0.035) * (1.0 - ramp(t, 0.08, 0.28))
            let wHi = ramp(t, 0.24, 0.52) * (1.0 - ramp(t, 0.78, 0.97))
            aNew += Float(profile.splitTone.shadowA) * wSh + Float(profile.splitTone.highlightA) * wHi
            bNew += Float(profile.splitTone.shadowB) * wSh + Float(profile.splitTone.highlightB) * wHi
        }

        let moved = SIMD3<Float>(L, aNew, bNew)
        let lmsOut = G31ColorMatrices.mul3(G31ColorMatrices.invLab_r0, G31ColorMatrices.invLab_r1, G31ColorMatrices.invLab_r2, moved)
        let lmsCubed = lmsOut * lmsOut * lmsOut
        let rgb = G31ColorMatrices.mul3(G31ColorMatrices.invLMS_r0, G31ColorMatrices.invLMS_r1, G31ColorMatrices.invLMS_r2, lmsCubed)
        let rawY = simd_dot(rgb, G31ColorMatrices.srgbYWeights)
        let d = (rgb - SIMD3<Float>(repeating: rawY)) * (t / max(rawY, Float(0.01)))
        let preGamut = SIMD3<Float>(repeating: t) + d
        let postGamut = gamutV2(preGamut, y: t, knee: Float(profile.knee))
        let srgb = srgbEncodeV2(postGamut)

        return G31StageOutputs(
            stage1YRec2020: yRaw,
            stage2OklabNorm: lab,
            stage3ToneBase: base,
            stage3bBSpline: spline,
            stage4PreGamutLinearSRGB: preGamut,
            stage5PostGamutLinearSRGB: postGamut,
            stage6SRGBEncoded: srgb
        )
    }

    /// Evaluates a single linear Rec.2020/D65 pixel through the frozen V2 Neutral pipeline
    /// (preserves signed Rec.2020 inputs directly, matching lab/pureraw_lab/engine_v2.py).
    static func developPixelV2Neutral(rec2020: SIMD3<Float>, scale: Float = 1.0) -> (linearSRGB: SIMD3<Float>, srgb: SIMD3<Float>, yRec2020: Float) {
        let p = G31ProfileParameters.frozen(.neutral)
        let yRec = simd_dot(rec2020, G31ColorMatrices.recXYZ_Y)
        let scene = G31ColorMatrices.mul3(G31ColorMatrices.recToSRGB_r0, G31ColorMatrices.recToSRGB_r1, G31ColorMatrices.recToSRGB_r2, rec2020) * scale
        let y = simd_dot(scene, G31ColorMatrices.srgbYWeights)
        let t = toneG3(y, tone: p.tone)
        let d = (scene - SIMD3<Float>(repeating: y)) * (t / max(y, Float(1e-12)))
        // V2 Neutral has sat=1.0 and lobes=[0,0,0,0,0], so chroma offset is identically 0.
        var gain: Float = 1.0
        gain *= 1.0 - Float(p.shadowFade) * (1.0 - ramp(t, 0.005, 0.07))
        gain *= 1.0 - Float(p.highlightFade) * ramp(t, 0.48, 0.95)
        let linearSRGB = gamutV2(SIMD3<Float>(repeating: t) + gain * d, y: t, knee: Float(p.knee))
        return (linearSRGB, srgbEncodeV2(linearSRGB), yRec)
    }

    // MARK: - Separable Guided Filter & Microcontrast (Exact BORDER_REFLECT_101 & Clamped Erode/Dilate)

    @inline(__always)
    static func reflect101(_ idx: Int, _ count: Int) -> Int {
        if count <= 1 { return 0 }
        var i = idx
        while i < 0 || i >= count {
            if i < 0 { i = -i }
            if i >= count { i = 2 * (count - 1) - i }
        }
        return i
    }

    static func boxFilter2D(_ src: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        let r = max(1, radius)
        let invK = Float(1.0) / Float(2 * r + 1)
        var tmp = [Float](repeating: 0, count: width * height)
        var dst = [Float](repeating: 0, count: width * height)

        // Horizontal pass (BORDER_REFLECT_101)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                var acc: Float = 0
                for dx in -r...r {
                    acc += src[row + reflect101(x + dx, width)]
                }
                tmp[row + x] = acc * invK
            }
        }
        // Vertical pass (BORDER_REFLECT_101)
        for y in 0..<height {
            let outRow = y * width
            for x in 0..<width {
                var acc: Float = 0
                for dy in -r...r {
                    acc += tmp[reflect101(y + dy, height) * width + x]
                }
                dst[outRow + x] = acc * invK
            }
        }
        return dst
    }

    static func guidedFilterGray(_ src: [Float], width: Int, height: Int, radius: Int, eps: Float) -> [Float] {
        let n = width * height
        var srcSq = [Float](repeating: 0, count: n)
        for i in 0..<n { srcSq[i] = src[i] * src[i] }

        let meanI = boxFilter2D(src, width: width, height: height, radius: radius)
        let meanII = boxFilter2D(srcSq, width: width, height: height, radius: radius)

        var a = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let varI = max(meanII[i] - meanI[i] * meanI[i], Float(0.0))
            let ai = varI / (varI + eps)
            a[i] = ai
            b[i] = meanI[i] - ai * meanI[i]
        }

        let meanA = boxFilter2D(a, width: width, height: height, radius: radius)
        let meanB = boxFilter2D(b, width: width, height: height, radius: radius)

        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            out[i] = meanA[i] * src[i] + meanB[i]
        }
        return out
    }

    static func boxErodeDilate2D(_ src: [Float], width: Int, height: Int, radius: Int) -> (minVals: [Float], maxVals: [Float]) {
        let r = max(1, radius)
        let n = width * height
        var tmpMin = [Float](repeating: 0, count: n)
        var tmpMax = [Float](repeating: 0, count: n)
        var outMin = [Float](repeating: 0, count: n)
        var outMax = [Float](repeating: 0, count: n)

        // Horizontal pass: OpenCV erode/dilate default border equals min/max over clamped valid interior window
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let x0 = max(0, x - r)
                let x1 = min(width - 1, x + r)
                var mn = src[row + x0]
                var mx = mn
                if x0 < x1 {
                    for xx in (x0 + 1)...x1 {
                        let v = src[row + xx]
                        if v < mn { mn = v }
                        if v > mx { mx = v }
                    }
                }
                tmpMin[row + x] = mn
                tmpMax[row + x] = mx
            }
        }
        // Vertical pass
        for y in 0..<height {
            let outRow = y * width
            let y0 = max(0, y - r)
            let y1 = min(height - 1, y + r)
            for x in 0..<width {
                var mn = tmpMin[y0 * width + x]
                var mx = tmpMax[y0 * width + x]
                if y0 < y1 {
                    for yy in (y0 + 1)...y1 {
                        let lo = tmpMin[yy * width + x]
                        let hi = tmpMax[yy * width + x]
                        if lo < mn { mn = lo }
                        if hi > mx { mx = hi }
                    }
                }
                outMin[outRow + x] = mn
                outMax[outRow + x] = mx
            }
        }
        return (outMin, outMax)
    }

    /// Exact port of research/signature-gen3/signature_g3.py:micro_luminance.
    static func microLuminance(
        y: [Float],
        width: Int,
        height: Int,
        amount: Double,
        longEdge: Int,
        iso: Double,
        sigmaLo: Double = 2.0,
        sigmaHi: Double = 18.0
    ) -> [Float] {
        guard amount > 0.0 else { return y }
        let n = width * height
        var z = [Float](repeating: 0, count: n)
        for i in 0..<n {
            z[i] = log2f(max(y[i], Float(0.0)) + Float(0.005))
        }
        let scale = Double(longEdge) / 4032.0
        // Python round() uses round-half-to-even (Darwin rint)
        let rLo = max(1, Int(rint(scale * sigmaLo)))
        let rHi = max(3, Int(rint(scale * sigmaHi)))

        let zFine = guidedFilterGray(z, width: width, height: height, radius: rLo, eps: 0.012)
        let zBase = guidedFilterGray(z, width: width, height: height, radius: rHi, eps: 0.18)
        let (eroded, dilated) = boxErodeDilate2D(z, width: width, height: height, radius: rHi)

        let isoAtten = min(1.0, sqrt(160.0 / iso))
        let gain = Float(amount * isoAtten)

        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let yi = y[i]
            let zi = z[i]
            let band = zFine[i] - zBase[i]
            let ab = abs(band)
            let gate = ramp(ab, 0.012, 0.055) * (1.0 - ramp(ab, 0.45, 0.95))
            let lumGate = ramp(yi, 0.008, 0.045) * (1.0 - ramp(yi, 0.65, 1.25))
            var delta = min(Float(0.35), max(Float(-0.35), gain * gate * band * lumGate))
            let loBound = eroded[i] - zi
            let hiBound = dilated[i] - zi
            delta = min(hiBound, max(loBound, delta))
            if delta == 0.0 {
                out[i] = yi
            } else {
                out[i] = max(exp2f(zi + delta) - Float(0.005), Float(0.0))
            }
        }
        return out
    }

    static func requiredHalo(for profile: G31ProfileParameters, longEdge: Int) -> Int {
        guard !profile.profileID.isV2Neutral, profile.microcontrast.amount > 0.0 else { return 0 }
        return Int(ceil(max(6.0, 2.5 * profile.microcontrast.sigmaHi * Double(longEdge) / 4032.0)))
    }

    @inline(__always)
    static func opticalFalloffGain(x: Int, y: Int, fullWidth: Int, fullHeight: Int, vignetteStops: Double) -> Float {
        guard vignetteStops > 0.0 else { return 1.0 }
        let yn = ((Float(y) + 0.5) / Float(fullHeight) - 0.5) * 2.0
        let xn = ((Float(x) + 0.5) / Float(fullWidth) - 0.5) * 2.0
        let r2 = min(Float(1.0), max(Float(0.0), (yn * yn + xn * xn) * 0.5))
        let falloffStops = Float(-vignetteStops) * powf(r2, 1.35)
        return exp2f(falloffStops)
    }

    /// Tiled 2D full-image CPU reference render (row-major H x W x 3 Float32 Rec.2020 -> linear sRGB + encoded sRGB).
    static func renderTiled2D(
        rec2020: [Float],
        width: Int,
        height: Int,
        profileID: G31ProfileID,
        ev: Double = 0.0,
        iso: Double = 100.0,
        tileRows: Int = 256
    ) -> (linearSRGB: [Float], srgb: [Float]) {
        precondition(rec2020.count == width * height * 3)
        let profile = G31ProfileParameters.frozen(profileID)
        let scale = Float(pow(2.0, ev))
        var linearOut = [Float](repeating: 0, count: width * height * 3)
        var srgbOut = [Float](repeating: 0, count: width * height * 3)

        if profileID.isV2Neutral {
            for y in 0..<height {
                for x in 0..<width {
                    let idx = (y * width + x) * 3
                    let px = SIMD3<Float>(rec2020[idx], rec2020[idx + 1], rec2020[idx + 2])
                    let res = developPixelV2Neutral(rec2020: px, scale: scale)
                    linearOut[idx] = res.linearSRGB.x
                    linearOut[idx + 1] = res.linearSRGB.y
                    linearOut[idx + 2] = res.linearSRGB.z
                    srgbOut[idx] = res.srgb.x
                    srgbOut[idx + 1] = res.srgb.y
                    srgbOut[idx + 2] = res.srgb.z
                }
            }
            return (linearOut, srgbOut)
        }

        let coefs = profile.splineCoefs
        let longEdge = max(width, height)
        let halo = requiredHalo(for: profile, longEdge: longEdge)

        var start = 0
        while start < height {
            let stop = min(height, start + tileRows)
            let lo = max(0, start - halo)
            let hi = min(height, stop + halo)
            let stripH = hi - lo

            // Extract nonnegative EV-scaled Rec.2020 luminance for the strip
            var yStrip = [Float](repeating: 0, count: stripH * width)
            for sy in 0..<stripH {
                let gy = lo + sy
                for x in 0..<width {
                    let idx = (gy * width + x) * 3
                    let px = simd_max(SIMD3<Float>(rec2020[idx], rec2020[idx + 1], rec2020[idx + 2]) * scale, SIMD3<Float>(repeating: 0.0))
                    yStrip[sy * width + x] = simd_dot(px, G31ColorMatrices.recXYZ_Y)
                }
            }

            let yMC = microLuminance(
                y: yStrip,
                width: width,
                height: stripH,
                amount: profile.microcontrast.amount,
                longEdge: longEdge,
                iso: iso,
                sigmaLo: profile.microcontrast.sigmaLo,
                sigmaHi: profile.microcontrast.sigmaHi
            )

            for gy in start..<stop {
                let sy = gy - lo
                for x in 0..<width {
                    let idx = (gy * width + x) * 3
                    let px = SIMD3<Float>(rec2020[idx], rec2020[idx + 1], rec2020[idx + 2]) * scale
                    let vigGain = opticalFalloffGain(x: x, y: gy, fullWidth: width, fullHeight: height, vignetteStops: profile.vignetteStops)
                    let res = developPixelG31(
                        rec2020: px,
                        profile: profile,
                        coefs: coefs,
                        overrideY: yMC[sy * width + x],
                        opticalFalloffGain: vigGain
                    )
                    linearOut[idx] = res.stage5PostGamutLinearSRGB.x
                    linearOut[idx + 1] = res.stage5PostGamutLinearSRGB.y
                    linearOut[idx + 2] = res.stage5PostGamutLinearSRGB.z
                    srgbOut[idx] = res.stage6SRGBEncoded.x
                    srgbOut[idx + 1] = res.stage6SRGBEncoded.y
                    srgbOut[idx + 2] = res.stage6SRGBEncoded.z
                }
            }
            start = stop
        }
        return (linearOut, srgbOut)
    }
}
