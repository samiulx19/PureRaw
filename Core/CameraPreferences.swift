import Foundation

enum SelfTimerOption: Int, CaseIterable, Identifiable, Codable {
    case off = 0
    case three = 3
    case five = 5
    case ten = 10

    var id: Int { rawValue }
    var label: String { rawValue == 0 ? "Off" : "\(rawValue)s" }
    var next: SelfTimerOption {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .off }
        return all[(index + 1) % all.count]
    }
}

enum TimerState: Equatable {
    case idle
    case counting(remaining: Int)

    var isCounting: Bool {
        if case .counting = self { return true }
        return false
    }

    mutating func start(_ option: SelfTimerOption) -> Bool {
        guard option.rawValue > 0 else {
            self = .idle
            return false
        }
        self = .counting(remaining: option.rawValue)
        return true
    }

    // Returns true when the countdown reaches zero and should trigger capture.
    mutating func tick() -> Bool {
        guard case .counting(let remaining) = self else { return false }
        if remaining <= 1 {
            self = .idle
            return true
        }
        self = .counting(remaining: remaining - 1)
        return false
    }

    mutating func cancel() {
        self = .idle
    }
}

// Familiar photographic shutter speeds, filtered and snapped cleanly within active hardware bounds.
enum ShutterSpeedScale {
    static let standardStops: [Double] = [
        1.0 / 8000, 1.0 / 6400, 1.0 / 5000, 1.0 / 4000, 1.0 / 3200, 1.0 / 2500,
        1.0 / 2000, 1.0 / 1600, 1.0 / 1250, 1.0 / 1000, 1.0 / 800, 1.0 / 640,
        1.0 / 500, 1.0 / 400, 1.0 / 320, 1.0 / 250, 1.0 / 200, 1.0 / 160,
        1.0 / 125, 1.0 / 100, 1.0 / 80, 1.0 / 60, 1.0 / 50, 1.0 / 40,
        1.0 / 30, 1.0 / 25, 1.0 / 20, 1.0 / 15, 1.0 / 13, 1.0 / 10,
        1.0 / 8, 1.0 / 6, 1.0 / 5, 1.0 / 4, 1.0 / 3, 0.4, 0.5, 0.6, 0.8, 1.0,
        1.3, 1.6, 2.0, 2.5, 3.2, 4.0, 5.0, 6.0, 8.0, 10.0, 13.0, 15.0, 20.0, 25.0, 30.0
    ]

    static func snapIfClose(_ seconds: Double, in range: AdjustmentRange, toleranceRatio: Double = 0.06) -> Double {
        let clamped = range.clamp(seconds)
        let validStops = standardStops.filter { $0 >= range.low && $0 <= range.high }
        guard let nearest = validStops.min(by: { abs(log($0 / clamped)) < abs(log($1 / clamped)) }) else {
            return clamped
        }
        return abs(log(nearest / clamped)) <= toleranceRatio ? nearest : clamped
    }

    static func format(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—" }
        if seconds < 0.35 {
            let denom = Int((1.0 / seconds).rounded())
            return "1/\(max(1, denom))"
        }
        if seconds >= 0.95 {
            return String(format: "%.1f\"", seconds)
        }
        return String(format: "%.2f\"", seconds)
    }
}

// Bounds concurrent RAW development jobs safely for A14 Bionic memory & thermal budgets.
struct CaptureQueueGate: Equatable {
    private(set) var inFlight: Int = 0
    var maxNormal: Int = 2
    var maxThermalConstrained: Int = 1

    func limit(thermalConstrained: Bool) -> Int {
        thermalConstrained ? maxThermalConstrained : maxNormal
    }

    func canAccept(thermalConstrained: Bool) -> Bool {
        inFlight < limit(thermalConstrained: thermalConstrained)
    }

    mutating func begin() { inFlight += 1 }
    mutating func end() { inFlight = max(0, inFlight - 1) }
}

// Persistent user preferences with safe clamping and restoration across launches.
struct CameraPreferences: Codable, Equatable {
    var lastLensDeviceType: String?
    var mode: CameraMode = .auto
    var captureFormat: CaptureFormat = .raw
    var colorProfile: ColorProfile = .authentic
    var storageDestination: StorageDestination = .files
    var timer: SelfTimerOption = .off
    var showGrid: Bool = false
    var showHistogram: Bool = false
    var hapticsEnabled: Bool = true
    var logCaptureJSON: Bool = true
    var persistedManualISO: Double?
    var persistedManualSeconds: Double?
    var persistedManualKelvin: Double?

    func clampedManualTargets(for limits: LensControlLimits, fallback: CameraReadings) -> ManualTargets {
        let iso = (persistedManualISO ?? fallback.iso)
        let seconds = (persistedManualSeconds ?? fallback.seconds)
        let kelvin = persistedManualKelvin ?? fallback.kelvin
        return ManualTargets(
            iso: limits.iso?.clamp(iso),
            seconds: limits.seconds?.clamp(seconds),
            focus: limits.manualFocus ? min(1, max(0, fallback.position)) : nil,
            kelvin: kelvin.flatMap { limits.kelvin?.clamp($0) }
        )
    }

    func preferredLens(from lenses: [Lens], wideDeviceType: String) -> Lens? {
        if let savedType = lastLensDeviceType,
           let saved = lenses.first(where: { $0.deviceType == savedType }) {
            return saved
        }
        return lenses.first(where: { $0.deviceType == wideDeviceType }) ?? lenses.first
    }
}

extension Lens {
    // Concise focal-length label for physical rear iPhone lenses.
    var focalLengthLabel: String {
        if deviceType.contains("UltraWide") || name == "Ultra Wide" { return "13mm" }
        if deviceType.contains("Telephoto") || name == "Telephoto" { return "52mm" }
        if deviceType.contains("WideAngle") || name == "Wide" { return "26mm" }
        return name
    }
}
