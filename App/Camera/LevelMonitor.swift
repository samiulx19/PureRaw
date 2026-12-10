import Combine
import CoreMotion
import UIKit

// Core Motion gravity-based electronic level. Only runs when explicitly enabled and foregrounded.
final class LevelMonitor: ObservableObject {
    @Published private(set) var rollRadians: Double = 0
    @Published private(set) var isLevel: Bool = false

    private let manager = CMMotionManager()
    private var armedForHaptic = true
    var hapticsEnabled = true

    func setActive(_ active: Bool) {
        if active {
            guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
            manager.deviceMotionUpdateInterval = 1.0 / 20.0
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let g = motion?.gravity else { return }
                // Measure deviation from nearest 90° cardinal axis (handles portrait & landscape).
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
        } else {
            if manager.isDeviceMotionActive {
                manager.stopDeviceMotionUpdates()
            }
        }
    }

    deinit {
        if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
    }
}
