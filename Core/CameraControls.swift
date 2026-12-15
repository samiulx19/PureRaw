import Foundation

struct AdjustmentRange: Codable, Equatable {
    let low: Double
    let high: Double

    init?(_ low: Double, _ high: Double) {
        guard low.isFinite, high.isFinite, low < high else { return nil }
        self.low = low
        self.high = high
    }

    func clamp(_ value: Double) -> Double { min(high, max(low, value)) }

    func value(at fraction: Double, logarithmic: Bool) -> Double {
        let t = min(1, max(0, fraction))
        if logarithmic && low > 0 { return clamp(exp(log(low) + t * log(high / low))) }
        return low + t * (high - low)
    }

    func fraction(of value: Double, logarithmic: Bool) -> Double {
        let v = clamp(value)
        if logarithmic && low > 0 { return log(v / low) / log(high / low) }
        return (v - low) / (high - low)
    }
}

struct LensControlLimits: Codable {
    let iso: AdjustmentRange?
    let seconds: AdjustmentRange?
    let autoExposure: Bool
    let bias: AdjustmentRange?
    let manualFocus: Bool
    let autoFocus: Bool
    let tapFocus: Bool
    let autoWB: Bool
    let kelvin: AdjustmentRange?
}

// Readbacks describe the device at request time. Delivered EXIF remains separate.
struct CameraReadings: Codable, Equatable {
    let iso: Double
    let seconds: Double
    let bias: Double
    let position: Double
    let kelvin: Double?
    let aperture: Double
    let exposureTargetOffset: Double
    var videoZoomFactor: Double?
    let globalToneMappingEnabled: Bool
    let videoHDREnabled: Bool
    let customExposure: Bool
    let automaticExposure: Bool
    let lockedExposure: Bool
    let lockedFocus: Bool
    let lockedWB: Bool

    init(iso: Double, seconds: Double, bias: Double, position: Double, kelvin: Double?,
         aperture: Double, exposureTargetOffset: Double = 0, videoZoomFactor: Double? = nil,
         globalToneMappingEnabled: Bool = false, videoHDREnabled: Bool = false,
         customExposure: Bool, automaticExposure: Bool,
         lockedExposure: Bool = false, lockedFocus: Bool, lockedWB: Bool) {
        self.iso = iso
        self.seconds = seconds
        self.bias = bias
        self.position = position
        self.kelvin = kelvin
        self.aperture = aperture
        self.videoZoomFactor = videoZoomFactor
        self.exposureTargetOffset = exposureTargetOffset.isFinite ? exposureTargetOffset : 0
        self.globalToneMappingEnabled = globalToneMappingEnabled
        self.videoHDREnabled = videoHDREnabled
        self.customExposure = customExposure
        self.automaticExposure = automaticExposure
        self.lockedExposure = lockedExposure
        self.lockedFocus = lockedFocus
        self.lockedWB = lockedWB
    }
}

enum CameraMode: String, CaseIterable, Identifiable, Codable {
    case auto = "Auto", manual = "Manual"
    var id: Self { self }
}

// Pending user-requested manual targets, separated from confirmed hardware readbacks.
struct ManualTargets: Equatable, Codable {
    var iso: Double?
    var seconds: Double?
    var focus: Double?
    var kelvin: Double?

    static func seeded(from readings: CameraReadings, limits: LensControlLimits) -> ManualTargets {
        ManualTargets(
            iso: limits.iso?.clamp(readings.iso),
            seconds: limits.seconds?.clamp(readings.seconds),
            focus: limits.manualFocus ? min(1, max(0, readings.position)) : nil,
            kelvin: readings.kelvin.flatMap { limits.kelvin?.clamp($0) }
        )
    }
}

enum ControlCommand: Equatable {
    case setMode(CameraMode)
    case manualExposure(iso: Double?, seconds: Double?)
    case bias(Double)
    case autofocus
    case focus(Double)
    case focusPoint(x: Double, y: Double)
    case lockAEAF(x: Double, y: Double)
    case unlockAEAF
    case kelvin(Double)
}

// Coalesces rapid UI slider updates while preserving the latest intended state per control domain.
struct PendingAdjustments: Equatable {
    var mode: CameraMode?
    var iso: Double?
    var seconds: Double?
    var bias: Double?
    var autofocus: Bool = false
    var focus: Double?
    var focusPoint: (x: Double, y: Double)?
    var lockAEAFPoint: (x: Double, y: Double)?
    var unlockAEAF: Bool = false
    var kelvin: Double?

    static func == (lhs: PendingAdjustments, rhs: PendingAdjustments) -> Bool {
        lhs.mode == rhs.mode &&
        lhs.iso == rhs.iso &&
        lhs.seconds == rhs.seconds &&
        lhs.bias == rhs.bias &&
        lhs.autofocus == rhs.autofocus &&
        lhs.focus == rhs.focus &&
        lhs.focusPoint?.x == rhs.focusPoint?.x &&
        lhs.focusPoint?.y == rhs.focusPoint?.y &&
        lhs.lockAEAFPoint?.x == rhs.lockAEAFPoint?.x &&
        lhs.lockAEAFPoint?.y == rhs.lockAEAFPoint?.y &&
        lhs.unlockAEAF == rhs.unlockAEAF &&
        lhs.kelvin == rhs.kelvin
    }

    var isEmpty: Bool {
        mode == nil && iso == nil && seconds == nil && bias == nil &&
        !autofocus && focus == nil && focusPoint == nil &&
        lockAEAFPoint == nil && !unlockAEAF && kelvin == nil
    }

    mutating func merge(_ command: ControlCommand) {
        switch command {
        case .setMode(let next):
            mode = next
            lockAEAFPoint = nil
            unlockAEAF = false
            if next == .auto {
                iso = nil; seconds = nil; focus = nil; kelvin = nil; autofocus = false
            } else {
                bias = nil
            }
        case let .manualExposure(newISO, newSeconds):
            if let newISO { iso = newISO }
            if let newSeconds { seconds = newSeconds }
        case .bias(let value):
            bias = value
        case .autofocus:
            autofocus = true
            focus = nil
            focusPoint = nil
            lockAEAFPoint = nil
        case .focus(let position):
            focus = position
            autofocus = false
            focusPoint = nil
            lockAEAFPoint = nil
        case let .focusPoint(x, y):
            focusPoint = (x, y)
            autofocus = false
            focus = nil
            lockAEAFPoint = nil
            unlockAEAF = false
        case let .lockAEAF(x, y):
            lockAEAFPoint = (x, y)
            unlockAEAF = false
            focusPoint = nil
            autofocus = false
            focus = nil
        case .unlockAEAF:
            unlockAEAF = true
            lockAEAFPoint = nil
        case .kelvin(let value):
            kelvin = value
        }
    }
}

enum StorageDestination: String, CaseIterable, Identifiable, Codable {
    case files = "Files", photos = "Photos", both = "Both"
    var id: Self { self }
    var includesFiles: Bool { self != .photos }
    var includesPhotos: Bool { self != .files }
}

struct SaveOptions {
    let destination: StorageDestination
    let format: CaptureFormat
    let selection: RenderSelection
    var recipe: ProcessingRecipe { selection.recipe }
    let logJSON: Bool
}

enum PreviewLuma {
    static let binCount = 32

    static func bin(_ sample: UInt8, videoRange: Bool) -> Int {
        let value = Int(sample)
        let scaled = videoRange ? max(0, value - 16) * binCount / 220 : value * binCount / 256
        return min(binCount - 1, scaled)
    }
}
