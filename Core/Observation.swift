import Foundation

// Immutable value snapshot. No device, controller, texture or mutable recipe reference crosses queues.
struct ObservationRequest: Encodable {
    let requestID: Int64
    let sessionSeconds: Double?
    let uptimeSeconds: Double
    let lens: Lens
    let mode: CameraMode
    let strategy: ExposureStrategy
    let userEV: Double
    let assistanceEV: Double
    let requestedManual: ManualTargets?
    let hardware: CameraReadings
    let adjustingExposure: Bool
    let meteringXY: [Double]?
    let locked: Bool
    let rotationDegrees: Double
    let previewMode: PreviewPipelineMode
    let reduceISP: Bool
    let requestedEngine: RenderingEngineMode
    let overrideEnabled: Bool
    let recipe: ProcessingRecipe
    let destination: StorageDestination
    let format: CaptureFormat
    let logJSON: Bool
    let thermal: String
    let queueDepth: Int
    let controls: [ControlObservation]
}

struct ControlObservation: Encodable {
    let event: String
    let uptimeSeconds: Double
    let sessionSeconds: Double?
    let deviceSeconds: Double?
    let appliedSessionSeconds: Double?
    let userEV: Double
    let assistanceEV: Double
    let targetBiasEV: Double?
    let iso: Double?
    let seconds: Double?
}

struct PreviewStamp: Encodable {
    let lensID: String
    let generation: UInt64
    let presentationSeconds: Double
    let arrivalUptime: Double

    func rejection(lens: String, generation expected: UInt64, sessionNow: Double?,
                   uptime: Double, validFrom: Double?) -> String? {
        guard lensID == lens else { return "lensMismatch" }
        guard generation == expected else { return "configurationChanged" }
        guard let now = sessionNow, let start = validFrom, now.isFinite, start.isFinite,
              presentationSeconds.isFinite, arrivalUptime.isFinite, uptime.isFinite else { return "clockUnavailable" }
        guard presentationSeconds >= start else { return "beforeConfigurationOrControl" }
        guard presentationSeconds <= now, arrivalUptime <= uptime else { return "future" }
        guard now - presentationSeconds <= 0.100, uptime - arrivalUptime <= 0.100 else { return "stale" }
        return nil
    }
}

struct ObservationGrid: Codable, Equatable {
    let width: Int
    let height: Int
    let columns: Int
    let rows: Int

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        columns = min(width, width >= height ? 96 : 72)
        rows = min(height, width >= height ? 72 : 96)
    }

    func x(_ column: Int) -> Int { (2 * column + 1) * width / (2 * columns) }
    func y(_ row: Int) -> Int { (2 * row + 1) * height / (2 * rows) }
}

struct SignalDistribution: Encodable {
    let count: Int
    let minimum, p01, p10, p50, p90, p99, p999, maximum, mean: Double
    let belowZero, atOrBelowZero, atOrAboveOne, aboveOne: Double

    init?(_ values: [Double]) {
        let sorted = values.filter { $0.isFinite }.sorted()
        guard let first = sorted.first, let last = sorted.last else { return nil }
        let n = Double(sorted.count)
        func q(_ fraction: Double) -> Double {
            sorted[Int(((n - 1) * fraction).rounded())]
        }
        count = sorted.count
        minimum = first
        maximum = last
        p01 = q(0.01)
        p10 = q(0.10)
        p50 = q(0.50)
        p90 = q(0.90)
        p99 = q(0.99)
        p999 = q(0.999)
        mean = sorted.reduce(0, +) / n
        belowZero = Double(sorted.prefix { $0 < 0 }.count) / n
        atOrBelowZero = Double(sorted.prefix { $0 <= 0 }.count) / n
        atOrAboveOne = Double(sorted.reversed().prefix { $0 >= 1 }.count) / n
        aboveOne = Double(sorted.reversed().prefix { $0 > 1 }.count) / n
    }
}

struct RGBObservation: Encodable {
    let grid: ObservationGrid
    let domain: String
    let channels: [String: SignalDistribution]
    let invalidPixels: Int
    let allAtWhite, anyAtWhite, allAtBlack, nearBlack: Double

    static func inverseSRGB(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    init?(rgb: [Float], grid: ObservationGrid, domain: String, rec2020: Bool = false,
          linearize: Bool = false, gain: Double = 1, floorNegative: Bool = false) {
        guard rgb.count == 3 * grid.columns * grid.rows, !rgb.isEmpty else { return nil }
        var r = [Double](), g = [Double](), b = [Double](), y = [Double]()
        var white = 0, single = 0, black = 0, near = 0
        func transform(_ value: Float) -> Double {
            let v = Double(value)
            let x = (linearize ? Self.inverseSRGB(v) : v) * gain
            return floorNegative ? max(x, 0) : x
        }
        for i in stride(from: 0, to: rgb.count, by: 3) {
            let a = transform(rgb[i]), c = transform(rgb[i+1]), d = transform(rgb[i+2])
            guard a.isFinite, c.isFinite, d.isFinite else { continue }
            r.append(a)
            g.append(c)
            b.append(d)
            y.append(rec2020 ? 0.2627*a + 0.6780*c + 0.0593*d : 0.2126*a + 0.7152*c + 0.0722*d)
            let peak = max(a, c, d)
            if min(a, c, d) >= 1 { white += 1 }
            if peak >= 1 { single += 1 }
            if peak <= 0 { black += 1 }
            if peak <= (domain == "encoded-sRGB" ? 4.0/255.0 : Self.inverseSRGB(4.0/255.0)) { near += 1 }
        }
        guard let red = SignalDistribution(r), let green = SignalDistribution(g),
              let blue = SignalDistribution(b), let luma = SignalDistribution(y) else { return nil }
        self.grid = grid
        self.domain = domain
        channels = ["R": red, "G": green, "B": blue, domain == "encoded-sRGB" ? "Yprime" : "Y": luma]
        invalidPixels = rgb.count / 3 - y.count
        let n = Double(y.count)
        allAtWhite = Double(white) / n
        anyAtWhite = Double(single) / n
        allAtBlack = Double(black) / n
        nearBlack = Double(near) / n
    }
}

// These helpers preserve the beta's current control decisions for characterization tests.
enum BetaExposureDecision {
    static func drag(start: Double, delta: Double, range: AdjustmentRange) -> Double {
        range.clamp(start + delta)
    }

    static func restoreBias(on strategy: ExposureStrategy, mode: CameraMode) -> Bool {
        strategy == .standard && mode == .auto
    }
}
