import AVFoundation
import Combine

enum Adjustment {
    case automaticExposure, manualExposure(iso: Double, seconds: Double), bias(Double)
    case autofocus, focus(Double), focusPoint(CGPoint)
    case automaticWB, kelvin(Double)
}

// Only the small readout and adjustment panel observe this object.
final class Readout: ObservableObject {
    @Published private(set) var values: CameraReadings?
    func show(_ values: CameraReadings?) {
        if self.values != values { self.values = values }
    }
}

enum DeviceControls {
    private static func autoExposure(_ d: AVCaptureDevice) -> AVCaptureDevice.ExposureMode? {
        [.continuousAutoExposure, .autoExpose].first { d.isExposureModeSupported($0) }
    }
    private static func autofocus(_ d: AVCaptureDevice) -> AVCaptureDevice.FocusMode? {
        [.continuousAutoFocus, .autoFocus].first { d.isFocusModeSupported($0) }
    }
    private static func autoWB(_ d: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceMode? {
        [.continuousAutoWhiteBalance, .autoWhiteBalance].first { d.isWhiteBalanceModeSupported($0) }
    }

    private static func gains(_ d: AVCaptureDevice, kelvin: Double) -> AVCaptureDevice.WhiteBalanceGains? {
        guard kelvin.isFinite else { return nil }
        let point = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(kelvin), tint: 0)
        var g = d.deviceWhiteBalanceGains(for: point)
        let minimum = min(g.redGain, min(g.greenGain, g.blueGain))
        guard minimum > 0 else { return nil }
        g.redGain /= minimum
        g.greenGain /= minimum
        g.blueGain /= minimum
        return valid(g, maximum: d.maxWhiteBalanceGain) ? g : nil
    }
    private static func valid(_ g: AVCaptureDevice.WhiteBalanceGains, maximum: Float) -> Bool {
        guard maximum.isFinite, maximum >= 1 else { return false }
        return [g.redGain, g.greenGain, g.blueGain].allSatisfy { $0.isFinite && (1...maximum).contains($0) }
    }

    static func limits(_ d: AVCaptureDevice) -> LensControlLimits {
        let f = d.activeFormat
        let custom = d.isExposureModeSupported(.custom)
        var temperatures: AdjustmentRange?
        if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported && d.isWhiteBalanceModeSupported(.locked) {
            // AVFoundation exposes gain limits. Probe the contiguous neutral-tint interval in our UI domain.
            var start: Int?
            for k in stride(from: 2000, through: 12000, by: 100) {
                if gains(d, kelvin: Double(k)) != nil {
                    let first = start ?? k
                    start = first
                    if let range = AdjustmentRange(Double(first), Double(k)),
                       range.high - range.low > (temperatures.map { $0.high - $0.low } ?? 0) {
                        temperatures = range
                    }
                } else {
                    start = nil
                }
            }
        }
        return LensControlLimits(
            iso: custom ? AdjustmentRange(Double(f.minISO), Double(f.maxISO)) : nil,
            seconds: custom ? AdjustmentRange(f.minExposureDuration.seconds, f.maxExposureDuration.seconds) : nil,
            autoExposure: autoExposure(d) != nil,
            bias: AdjustmentRange(Double(d.minExposureTargetBias), Double(d.maxExposureTargetBias)),
            manualFocus: d.isFocusModeSupported(.locked) && d.isLockingFocusWithCustomLensPositionSupported,
            autoFocus: autofocus(d) != nil, tapFocus: autofocus(d) != nil && d.isFocusPointOfInterestSupported,
            autoWB: autoWB(d) != nil, kelvin: temperatures
        )
    }

    static func read(_ d: AVCaptureDevice) -> CameraReadings {
        var temperature: Double?
        let g = d.deviceWhiteBalanceGains
        if valid(g, maximum: d.maxWhiteBalanceGain) {
            let k = d.temperatureAndTintValues(for: g).temperature
            if k.isFinite && k > 0 { temperature = Double(k.rounded()) }
        }
        return CameraReadings(iso: Double(d.iso), seconds: d.exposureDuration.seconds, bias: Double(d.exposureTargetBias),
                              position: Double(d.lensPosition), kelvin: temperature, aperture: Double(d.lensAperture),
                              customExposure: d.exposureMode == .custom,
                              automaticExposure: d.exposureMode == .continuousAutoExposure || d.exposureMode == .autoExpose,
                              lockedFocus: d.focusMode == .locked,
                              lockedWB: d.whiteBalanceMode == .locked)
    }

    // Called on the session queue, after a committed graph. Callback means the device applied the change.
    static func apply(_ change: Adjustment, device d: AVCaptureDevice, limits: LensControlLimits,
                      done: @escaping () -> Void) throws {
        let unavailable = CameraFailure("This adjustment is unavailable in the current lens configuration.")
        try d.lockForConfiguration()
        defer { d.unlockForConfiguration() }
        switch change {
        case .automaticExposure:
            guard let mode = autoExposure(d) else { throw unavailable }
            d.exposureMode = mode
        case let .manualExposure(iso, seconds):
            guard d.isExposureModeSupported(.custom), iso.isFinite, seconds.isFinite,
                  let isoRange = limits.iso, let durationRange = limits.seconds else { throw unavailable }
            let f = d.activeFormat
            let duration = CMTime(seconds: durationRange.clamp(seconds), preferredTimescale: 1_000_000_000)
            let clamped = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(duration, f.maxExposureDuration))
            let clampedISO = min(f.maxISO, max(f.minISO, Float(isoRange.clamp(iso))))
            d.setExposureModeCustom(duration: clamped, iso: clampedISO) { _ in done() }
            return
        case .bias(let value):
            guard value.isFinite, let range = limits.bias,
                  d.exposureMode == .continuousAutoExposure || d.exposureMode == .autoExpose else { throw unavailable }
            let clampedBias = min(d.maxExposureTargetBias, max(d.minExposureTargetBias, Float(range.clamp(value))))
            d.setExposureTargetBias(clampedBias) { _ in done() }
            return
        case .autofocus:
            guard let mode = autofocus(d) else { throw unavailable }
            d.focusMode = mode
        case .focus(let position):
            guard limits.manualFocus, position.isFinite else { throw unavailable }
            d.setFocusModeLocked(lensPosition: Float(min(1, max(0, position)))) { _ in done() }
            return
        case .focusPoint(let point):
            guard limits.tapFocus, let mode = autofocus(d) else { throw unavailable }
            d.focusPointOfInterest = point
            d.focusMode = mode
        case .automaticWB:
            guard let mode = autoWB(d) else { throw unavailable }
            d.whiteBalanceMode = mode
        case .kelvin(let value):
            guard let range = limits.kelvin, let g = gains(d, kelvin: range.clamp(value)) else { throw unavailable }
            d.setWhiteBalanceModeLocked(with: g) { _ in done() }
            return
        }
        done()
    }
}
