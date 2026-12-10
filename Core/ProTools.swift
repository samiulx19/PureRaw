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
    case highlightPriority = "Highlight Priority"

    var id: Self { self }
    var shortLabel: String { self == .standard ? "Std" : "HL" }
}

struct AnalysisSettings: Equatable, Codable {
    var histogramMode: HistogramMode = .off
    var peakingColor: PeakingColor = .off
    var peakingSensitivity: Double = 0.5 // 0.0 (low) ... 1.0 (high)
    var zebraThreshold: ZebraThreshold = .off
    var shadowWarning: Bool = false
    var highlightPriorityActive: Bool = false

    var needsVideoFeed: Bool {
        histogramMode.isEnabled || peakingColor.isEnabled || zebraThreshold.isEnabled ||
        shadowWarning || highlightPriorityActive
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

// Deterministic preview-guided exposure compensation controller with smoothing, specular rejection, and hysteresis.
// Note: Preview-guided exposure control estimates bright regions from preview luminance, not direct RAW metering.
struct HighlightPriorityController: Equatable {
    private(set) var autoOffsetEV: Double = 0.0
    var minOffsetEV: Double = -2.0
    var maxOffsetEV: Double = 0.0
    // Ignore tiny specular highlights (< 1.5% of pixels) so small point lights don't underexpose the scene.
    var specularFloorFraction: Double = 0.015
    var targetUpperFraction: Double = 0.035
    var recoverFraction: Double = 0.008
    var smoothingFactor: Double = 0.35
    var deadbandEV: Double = 0.12

    mutating func reset() {
        autoOffsetEV = 0.0
    }

    // Returns a new target EV offset only when the smoothed change exceeds hysteresis deadband.
    mutating func update(brightFraction: Double) -> Double? {
        guard brightFraction.isFinite else { return nil }
        let clampedFraction = min(1.0, max(0.0, brightFraction))
        var desired = autoOffsetEV

        if clampedFraction > targetUpperFraction {
            // Excess bright area above specular floor -> pull exposure down proportionally.
            let excess = clampedFraction - specularFloorFraction
            let step = min(0.65, max(0.15, excess * 3.5))
            desired = max(minOffsetEV, autoOffsetEV - step)
        } else if clampedFraction < recoverFraction && autoOffsetEV < 0 {
            // Highlights safely below recovery threshold -> gently relax back toward 0.
            desired = min(maxOffsetEV, autoOffsetEV + 0.45)
        } else {
            return nil
        }

        let smoothed = autoOffsetEV + (desired - autoOffsetEV) * smoothingFactor
        let bounded = min(maxOffsetEV, max(minOffsetEV, smoothed))
        guard abs(bounded - autoOffsetEV) >= deadbandEV || (bounded == 0 && autoOffsetEV != 0) else {
            return nil
        }
        autoOffsetEV = (bounded * 10).rounded() / 10.0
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
