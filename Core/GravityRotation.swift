// Clockwise rotation from the rear sensor's native landscape orientation.
struct GravityRotation {
    private var angle: Int?
    private var lastSample: Double?

    mutating func update(x: Double, y: Double, timestamp: Double?) {
        guard let timestamp, timestamp.isFinite, x.isFinite, y.isFinite else {
            self = GravityRotation()
            return
        }
        if let lastSample, timestamp < lastSample { return }
        angle = degrees(at: timestamp)
        lastSample = timestamp
        // Hold the previous cardinal direction near flat or diagonal poses.
        guard x*x + y*y >= 0.25 else { return }
        if abs(x) > 1.25 * abs(y) {
            angle = x < 0 ? 0 : 180
        } else if abs(y) > 1.25 * abs(x) {
            angle = y < 0 ? 90 : 270
        }
    }

    func degrees(at uptime: Double) -> Int? {
        guard let lastSample, (0...1).contains(uptime - lastSample) else { return nil }
        return angle
    }
}
