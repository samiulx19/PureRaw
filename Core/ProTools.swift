import Foundation

enum CompositionGuide: String, CaseIterable, Identifiable, Codable {
    case none = "Off"
    case ruleOfThirds = "Thirds"
    case crosshair = "Crosshair"
    case goldenRatio = "Golden"

    var id: Self { self }
}

enum PeakingColor: String, CaseIterable, Identifiable, Codable {
    case off = "Off"
    case red = "Red"
    case yellow = "Yellow"
    case white = "White"

    var id: Self { self }
    var isEnabled: Bool { self != .off }
}

enum ZebraThreshold: Int, CaseIterable, Identifiable, Codable {
    case off = 0
    case p70 = 70
    case p90 = 90
    case p95 = 95
    case p100 = 100

    var id: Int { rawValue }
    var label: String { rawValue == 0 ? "Off" : "\(rawValue)%" }
    var normalizedLuma: Double { Double(rawValue) / 100.0 }
    var isEnabled: Bool { self != .off }
}

enum HistogramMode: String, CaseIterable, Identifiable, Codable {
    case off = "Off"
    case luma = "Luma"
    case rgb = "RGB"

    var id: Self { self }
    var isEnabled: Bool { self != .off }
}

enum ExposureStrategy: String, CaseIterable, Identifiable, Codable {
    case standard = "Standard Auto"
    case balancedRAW = "Balanced RAW"
    case highlightPriority = "Highlight Priority"

    var id: Self { self }
    var shortLabel: String {
        switch self {
        case .standard: return "Std"
        case .balancedRAW: return "RAW"
        case .highlightPriority: return "HL"
        }
    }
}

// Metering is independent of the selected JPEG renderer.
struct AutoMetering {
    let strategy: ExposureStrategy
    let mode: CameraMode
    let adaptiveEV: Double

    var assistanceEV: Double {
        guard mode == .auto else { return 0 }
        return strategy == .standard ? 0 : adaptiveEV
    }

    func target(userEV: Double, range: AdjustmentRange) -> Double? {
        guard mode == .auto else { return nil }
        return range.clamp(userEV + assistanceEV)
    }
}

enum PreviewPipelineMode: String, CaseIterable, Identifiable, Codable {
    case standardISP = "Standard Apple Preview"
    case exposureAwareMetal = "PureRAW Metal 1080p (Default)"

    var id: Self { self }
    var shortLabel: String { self == .exposureAwareMetal ? "Metal" : "ISP" }
}

struct PreviewFrameTelemetry: Codable, Equatable {
    let meanLuma: Double
    let p10Luma: Double
    let p50Luma: Double
    let p90Luma: Double
    let shadowFraction: Double
    let highlightFraction: Double
    let videoRange: Bool
    let pixelFormatFourCC: String?
    let activeColorSpace: String?
    let globalToneMappingSupported: Bool
    let globalToneMappingEnabled: Bool
    let videoHDRSupported: Bool
    let videoHDREnabled: Bool
    let previewMode: PreviewPipelineMode
}

enum ExposureMeterSeverity: String, Equatable {
    case balanced, underexposed, underexposedSevere, overexposed, overexposedSevere
}

struct ExposureMeterReading: Equatable {
    let offsetEV: Double
    let clampedFraction: Double // -1.0 (-3 EV) ... 0.0 ... +1.0 (+3 EV)
    let severity: ExposureMeterSeverity
    let label: String

    static func from(exposureTargetOffset: Double) -> ExposureMeterReading {
        let ev = exposureTargetOffset.isFinite ? exposureTargetOffset : 0.0
        let clamped = min(1.0, max(-1.0, ev / 3.0))
        let severity: ExposureMeterSeverity
        if ev <= -1.5 { severity = .underexposedSevere }
        else if ev <= -0.6 { severity = .underexposed }
        else if ev >= 1.5 { severity = .overexposedSevere }
        else if ev >= 0.6 { severity = .overexposed }
        else { severity = .balanced }
        let formatted = abs(ev) < 0.05 ? "0.0 EV" : String(format: "%+.1f EV", ev)
        return ExposureMeterReading(offsetEV: ev, clampedFraction: clamped, severity: severity, label: formatted)
    }
}

struct AnalysisSettings: Equatable, Codable {
    var histogramMode: HistogramMode = .off
    var peakingColor: PeakingColor = .off
    var peakingSensitivity: Double = 0.5 // 0.0 (low) ... 1.0 (high)
    var zebraThreshold: ZebraThreshold = .off
    var shadowWarning: Bool = false
    var highlightPriorityActive: Bool = false
    var balancedRAWActive: Bool = false
    var metalPreviewActive: Bool = false
    var observationActive: Bool = false

    var needsVideoFeed: Bool {
        histogramMode.isEnabled || peakingColor.isEnabled || zebraThreshold.isEnabled ||
        shadowWarning || highlightPriorityActive || balancedRAWActive || metalPreviewActive || observationActive
    }

    var needsOverlayImage: Bool {
        peakingColor.isEnabled || zebraThreshold.isEnabled || shadowWarning
    }
}

struct HistogramData: Equatable {
    var luma: [Int] = []
    var red: [Int] = []
    var green: [Int] = []
    var blue: [Int] = []
}

// Deterministic preview-guided exposure compensation controller with smoothing, specular rejection,
// midtone floor protection, and hysteresis.
// Note: Preview-guided exposure control estimates bright/midtone regions from preview luminance, not direct RAW metering.
struct HighlightPriorityController: Equatable {
    private(set) var autoOffsetEV: Double = 0.0
    var minOffsetEV: Double = -1.5
    var maxOffsetEV: Double = 0.0
    // Ignore tiny specular highlights (< 1.5% of pixels) so small point lights don't underexpose the scene.
    var specularFloorFraction: Double = 0.015
    var targetUpperFraction: Double = 0.035
    var recoverFraction: Double = 0.008
    // Midtone guard: do not keep pulling exposure down if the main scene midtones are already dark.
    var midtoneFloorP50: Double = 0.22
    var smoothingFactor: Double = 0.35
    var deadbandEV: Double = 0.12

    mutating func reset() {
        autoOffsetEV = 0.0
    }

    // Legacy 1-arg overload preserved for compatibility (assumes adequate midtones).
    mutating func update(brightFraction: Double) -> Double? {
        update(brightFraction: brightFraction, medianLuma: 0.45, strategy: .highlightPriority)
    }

    // Balanced RAW & midtone-guarded Highlight Priority update.
    // Apply hysteresis to the requested change before smoothing to device steps.
    mutating func update(brightFraction: Double, medianLuma: Double, strategy: ExposureStrategy) -> Double? {
        guard brightFraction.isFinite, medianLuma.isFinite else { return nil }
        let clampedBright = min(1.0, max(0.0, brightFraction))
        let p50 = min(1.0, max(0.0, medianLuma))

        let effectiveMin: Double
        let effectiveMax: Double
        let midFloor: Double
        switch strategy {
        case .standard:
            if autoOffsetEV != 0 { autoOffsetEV = 0; return 0 }
            return nil
        case .balancedRAW:
            effectiveMin = -1.0
            effectiveMax = 0.7
            midFloor = 0.28
        case .highlightPriority:
            effectiveMin = minOffsetEV
            effectiveMax = maxOffsetEV
            midFloor = midtoneFloorP50
        }

        var desired = autoOffsetEV

        if strategy == .balancedRAW && p50 < 0.16 && clampedBright < 0.08 {
            // Severe backlit / dark indoor underexposure trap where highlights are not globally blown:
            // gently recover midtones without applying a universal fixed boost.
            let deficit = min(0.7, (0.18 - p50) * 4.5)
            desired = min(effectiveMax, max(autoOffsetEV, deficit))
        } else if clampedBright > targetUpperFraction && p50 > midFloor {
            // Excess bright area above specular floor AND midtones have safe headroom -> pull down smoothly.
            let headroomScale = min(1.0, (p50 - midFloor) / 0.22)
            let excess = clampedBright - specularFloorFraction
            let step = min(0.55, max(0.18, excess * 3.0)) * headroomScale
            // A small persistent patch (lamp, window) must not keep integrating
            // toward the lens limit. Hold until the existing recovery condition.
            let limit = max(effectiveMin, -max(0.20, excess * 6.0) * headroomScale)
            desired = min(autoOffsetEV, max(limit, autoOffsetEV - step))
        } else if p50 < midFloor * 0.85 && autoOffsetEV < 0 {
            // Midtones dropped below floor while pulling down -> relax pull-down back toward 0.
            desired = min(0.0, autoOffsetEV + 0.40)
        } else if clampedBright < recoverFraction && autoOffsetEV < 0 {
            // Highlights safely below recovery threshold -> gently relax back toward 0.
            desired = min(0.0, autoOffsetEV + 0.40)
        } else if p50 > 0.30 && autoOffsetEV > 0 {
            // Midtones recovered in Balanced RAW -> relax positive nudge back toward 0.
            desired = max(0.0, autoOffsetEV - 0.35)
        } else {
            return nil
        }

        let delta = desired - autoOffsetEV
        // Testing the smoothed delta against 0.12 EV blocked all requests
        // smaller than 0.34 EV, including the last steps back to zero.
        guard abs(delta) >= deadbandEV || (desired == 0 && autoOffsetEV != 0) else { return nil }
        let step = min(abs(delta), max(0.10, abs(delta) * smoothingFactor))
        let next = autoOffsetEV + (delta < 0 ? -step : step)
        let bounded = min(effectiveMax, max(effectiveMin, (next * 10).rounded() / 10.0))
        guard bounded != autoOffsetEV else { return nil }
        autoOffsetEV = bounded
        return autoOffsetEV
    }

    func effectiveBias(userBias: Double, range: AdjustmentRange) -> Double {
        range.clamp(userBias + autoOffsetEV)
    }
}

// Deterministic math for preview luminance/RGB binning, zebra classification, and focus-peaking gradient.
enum PreviewAnalysisMath {
    static func normalizedLuma(_ sample: UInt8, videoRange: Bool) -> Double {
        let v = Double(sample)
        if videoRange {
            return min(1.0, max(0.0, (v - 16.0) / 219.0))
        }
        return v / 255.0
    }

    static func rgbFromYCbCr(y: UInt8, cb: UInt8, cr: UInt8, videoRange: Bool) -> (r: UInt8, g: UInt8, b: UInt8) {
        let yf = normalizedLuma(y, videoRange: videoRange)
        let cbf = (Double(cb) - 128.0) / (videoRange ? 224.0 : 255.0)
        let crf = (Double(cr) - 128.0) / (videoRange ? 224.0 : 255.0)
        // Rec.709 matrix
        let r = min(1.0, max(0.0, yf + 1.5748 * crf))
        let g = min(1.0, max(0.0, yf - 0.1873 * cbf - 0.4681 * crf))
        let b = min(1.0, max(0.0, yf + 1.8556 * cbf))
        return (UInt8((r * 255.0).rounded()), UInt8((g * 255.0).rounded()), UInt8((b * 255.0).rounded()))
    }

    static func isHighlightZebra(luma: Double, threshold: ZebraThreshold) -> Bool {
        guard threshold.isEnabled else { return false }
        let cutoff = threshold == .p100 ? 0.992 : threshold.normalizedLuma
        return luma >= cutoff
    }

    static func isShadowWarning(luma: Double, enabled: Bool) -> Bool {
        enabled && luma <= 0.03
    }

    // Simple gradient magnitude with low-light noise floor to avoid false peaking on dark sensor noise.
    static func isPeakingEdge(centerLuma: Double, left: Double, right: Double, up: Double, down: Double,
                              sensitivity: Double) -> Bool {
        guard centerLuma >= 0.08 else { return false }
        let gx = abs(right - left)
        let gy = abs(down - up)
        let mag = gx + gy
        let clampedSens = min(1.0, max(0.0, sensitivity))
        let threshold = 0.48 - clampedSens * 0.30 // 0.48 (low) down to 0.18 (high)
        return mag >= threshold
    }
}

struct IntervalometerConfig: Codable, Equatable {
    var intervalSeconds: Double = 5.0
    var frameLimit: Int? = 10      // nil = continuous until stopped
    var initialDelaySeconds: Int = 0
    var lockAEAF: Bool = true
}

enum IntervalStopReason: String, Codable, Equatable {
    case completed = "Completed"
    case userCancelled = "Cancelled"
    case interrupted = "Camera interrupted"
    case backgrounded = "App backgrounded"
    case thermalCritical = "Critical thermal pressure"
    case lowStorage = "Insufficient storage"
    case captureError = "Capture error"
}

struct IntervalometerSessionReport: Codable, Equatable {
    let sessionID: UUID
    let startedAt: Date
    let endedAt: Date
    let requestedIntervalSeconds: Double
    let effectiveIntervalSeconds: Double
    let capturedFrames: Int
    let stopReason: IntervalStopReason
    let format: CaptureFormat
}

struct IntervalometerState: Equatable {
    var sessionID: UUID?
    var isRunning: Bool = false
    var initialDelayRemaining: Int = 0
    var capturedFrames: Int = 0
    var targetFrames: Int?
    var requestedInterval: Double = 5.0
    var effectiveInterval: Double = 5.0
    var stopReason: IntervalStopReason?

    mutating func start(config: IntervalometerConfig) -> UUID {
        let id = UUID()
        sessionID = id
        isRunning = true
        initialDelayRemaining = max(0, config.initialDelaySeconds)
        capturedFrames = 0
        targetFrames = config.frameLimit
        requestedInterval = max(1.0, config.intervalSeconds)
        effectiveInterval = requestedInterval
        stopReason = nil
        return id
    }

    mutating func recordFrame(actualCycleSeconds: Double) -> Bool {
        capturedFrames += 1
        if actualCycleSeconds.isFinite && actualCycleSeconds > 0 {
            effectiveInterval = max(requestedInterval, actualCycleSeconds)
        }
        if let target = targetFrames, capturedFrames >= target {
            stop(reason: .completed)
            return true
        }
        return false
    }

    mutating func stop(reason: IntervalStopReason) {
        isRunning = false
        initialDelayRemaining = 0
        stopReason = reason
    }
}

struct PerformanceSnapshot: Equatable {
    var previewFPS: Double = 0
    var overlayAnalysisMs: Double = 0
    var lastCaptureLatencyMs: Double?
    var lastRenderDurationMs: Double?
    var processingQueueDepth: Int = 0
    var droppedAnalysisFrames: Int = 0
    var thermalStateLabel: String = "Nominal"
    var availableStorageBytes: Int64?
    var failureCount: Int = 0
}
