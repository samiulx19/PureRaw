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
    let customExposure: Bool
    let automaticExposure: Bool
    let lockedFocus: Bool
    let lockedWB: Bool
}

enum StorageDestination: String, CaseIterable, Identifiable {
    case files = "Files", photos = "Photos", both = "Both"
    var id: Self { self }
    var includesFiles: Bool { self != .photos }
    var includesPhotos: Bool { self != .files }
}

struct SaveOptions {
    let destination: StorageDestination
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
