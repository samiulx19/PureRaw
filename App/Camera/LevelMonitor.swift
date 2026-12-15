import Combine
import CoreMotion
import UIKit

// Share foreground gravity samples between still capture and the optional electronic level.
final class LevelMonitor: ObservableObject {
    @Published private(set) var rollRadians: Double = 0
    @Published private(set) var isLevel: Bool = false

    private let manager = CMMotionManager()
    private var armedForHaptic = true
    var hapticsEnabled = true

    var onGravity: ((Double, Double, TimeInterval?) -> Void)?
    private var levelEnabled = false

    func setActive(_ active: Bool, levelEnabled: Bool) {
        self.levelEnabled = levelEnabled
        guard active else {
            manager.stopDeviceMotionUpdates()
            manager.stopAccelerometerUpdates()
            onGravity?(0, 0, nil)
            return
        }
        guard !manager.isDeviceMotionActive, !manager.isAccelerometerActive else { return }
        guard manager.isDeviceMotionAvailable else { return startAccelerometer() }
        manager.deviceMotionUpdateInterval = 1.0 / 20.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self, self.manager.isDeviceMotionActive else { return }
            if error != nil {
                self.manager.stopDeviceMotionUpdates()
                self.startAccelerometer()
            } else if let motion {
                self.consume(motion.gravity, timestamp: motion.timestamp)
            }
        }
    }

    private func startAccelerometer() {
        guard manager.isAccelerometerAvailable else { return }
        manager.accelerometerUpdateInterval = 1.0 / 20.0
        manager.startAccelerometerUpdates(to: .main) { [weak self] sample, _ in
            guard let self, self.manager.isAccelerometerActive, let sample else { return }
            let g = sample.acceleration
            guard (0.8...1.2).contains(sqrt(g.x*g.x + g.y*g.y + g.z*g.z)) else { return }
            self.consume(g, timestamp: sample.timestamp)
        }
    }

    private func consume(_ g: CMAcceleration, timestamp: TimeInterval) {
        onGravity?(g.x, g.y, timestamp)
        guard levelEnabled else { return }
        // Measure deviation from nearest 90Â° cardinal axis (handles portrait & landscape).
        let rawAngle = atan2(g.x, -g.y)
        let nearestCardinal = (rawAngle / (.pi / 2)).rounded() * (.pi / 2)
        let deviation = rawAngle - nearestCardinal
        let degrees = abs(deviation * 180.0 / .pi)
        let nowLevel = degrees <= 1.2

        if nowLevel && !self.isLevel && self.armedForHaptic && self.hapticsEnabled {
            UISelectionFeedbackGenerator().selectionChanged()
            self.armedForHaptic = false
        } else if degrees >= 3.5 {
            self.armedForHaptic = true
        }

        if abs(self.rollRadians - deviation) > 0.004 || self.isLevel != nowLevel {
            self.rollRadians = deviation
            self.isLevel = nowLevel
        }
    }

    deinit {
        manager.stopDeviceMotionUpdates()
        manager.stopAccelerometerUpdates()
    }
}
