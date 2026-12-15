import AVFoundation
import Combine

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

    private static func normalized(_ raw: AVCaptureDevice.WhiteBalanceGains, maximum: Float) -> AVCaptureDevice.WhiteBalanceGains? {
        var g = raw
        guard g.redGain.isFinite, g.greenGain.isFinite, g.blueGain.isFinite else { return nil }
        let minimum = min(g.redGain, min(g.greenGain, g.blueGain))
        guard minimum > 0 else { return nil }
        g.redGain /= minimum
        g.greenGain /= minimum
        g.blueGain /= minimum
        return valid(g, maximum: maximum) ? g : nil
    }

    private static func gains(_ d: AVCaptureDevice, kelvin: Double) -> AVCaptureDevice.WhiteBalanceGains? {
        guard kelvin.isFinite else { return nil }
        let point = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(kelvin), tint: 0)
        return normalized(d.deviceWhiteBalanceGains(for: point), maximum: d.maxWhiteBalanceGain)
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
                              exposureTargetOffset: Double(d.exposureTargetOffset),
                              globalToneMappingEnabled: d.activeFormat.isGlobalToneMappingSupported ? d.isGlobalToneMappingEnabled : false,
                              videoHDREnabled: d.activeFormat.isVideoHDRSupported ? d.isVideoHDREnabled : false,
                              customExposure: d.exposureMode == .custom,
                              automaticExposure: d.exposureMode == .continuousAutoExposure || d.exposureMode == .autoExpose,
                              lockedExposure: d.exposureMode == .locked,
                              lockedFocus: d.focusMode == .locked,
                              lockedWB: d.whiteBalanceMode == .locked)
    }

    // Reduce Apple's live ISP Local Tone Mapping & Video HDR where public APIs allow,
    // making the live preview more honest about single-frame Bayer RAW exposure.
    static func configurePreviewToneMapping(_ d: AVCaptureDevice, reduceISPToneMapping: Bool) {
        do {
            try d.lockForConfiguration()
            defer { d.unlockForConfiguration() }
            if d.activeFormat.isVideoHDRSupported {
                d.automaticallyAdjustsVideoHDREnabled = false
                d.isVideoHDREnabled = !reduceISPToneMapping
            }
            if d.activeFormat.isGlobalToneMappingSupported {
                d.isGlobalToneMappingEnabled = reduceISPToneMapping
            }
        } catch {
            // Non-fatal: continue with default device tone mapping if configuration lock fails.
        }
    }

    // Called on the session queue after a committed graph. Callback fires once all hardware acknowledgements complete.
    static func apply(_ batch: PendingAdjustments, targets: ManualTargets, device d: AVCaptureDevice,
                      limits: LensControlLimits, callbackQueue: DispatchQueue,
                      applied: @escaping (String, CMTime) -> Void, done: @escaping () -> Void) throws {
        try d.lockForConfiguration()
        defer { d.unlockForConfiguration() }

        let group = DispatchGroup()
        let f = d.activeFormat

        func applyManualExposure(iso: Double, seconds: Double) {
            guard d.isExposureModeSupported(.custom), iso.isFinite, seconds.isFinite,
                  let isoRange = limits.iso, let durationRange = limits.seconds else { return }
            let duration = CMTime(seconds: durationRange.clamp(seconds), preferredTimescale: 1_000_000_000)
            let clamped = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(duration, f.maxExposureDuration))
            let clampedISO = min(f.maxISO, max(f.minISO, Float(isoRange.clamp(iso))))
            group.enter()
            d.setExposureModeCustom(duration: clamped, iso: clampedISO) { time in
                callbackQueue.async { applied("exposure", time) }
                group.leave()
            }
        }

        func applyManualWB(kelvin: Double?) {
            guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
                  d.isWhiteBalanceModeSupported(.locked) else { return }
            let targetGains: AVCaptureDevice.WhiteBalanceGains?
            if let kelvin, let range = limits.kelvin {
                targetGains = gains(d, kelvin: range.clamp(kelvin))
            } else {
                targetGains = normalized(d.deviceWhiteBalanceGains, maximum: d.maxWhiteBalanceGain)
            }
            guard let g = targetGains else { return }
            group.enter()
            d.setWhiteBalanceModeLocked(with: g) { time in
                callbackQueue.async { applied("wb", time) }
                group.leave()
            }
        }

        if let mode = batch.mode {
            switch mode {
            case .auto:
                if let exp = autoExposure(d) { d.exposureMode = exp }
                if let af = autofocus(d) { d.focusMode = af }
                if let wb = autoWB(d) { d.whiteBalanceMode = wb }
            case .manual:
                let iso = batch.iso ?? targets.iso ?? Double(d.iso)
                let seconds = batch.seconds ?? targets.seconds ?? d.exposureDuration.seconds
                applyManualExposure(iso: iso, seconds: seconds)
                applyManualWB(kelvin: batch.kelvin ?? targets.kelvin)
            }
        } else {
            if batch.iso != nil || batch.seconds != nil {
                let iso = batch.iso ?? targets.iso ?? Double(d.iso)
                let seconds = batch.seconds ?? targets.seconds ?? d.exposureDuration.seconds
                applyManualExposure(iso: iso, seconds: seconds)
            }
            if let kelvin = batch.kelvin {
                applyManualWB(kelvin: kelvin)
            }
        }

        if let lockPt = batch.lockAEAFPoint {
            let cgPoint = CGPoint(x: lockPt.x, y: lockPt.y)
            if d.exposureMode != .custom {
                if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = cgPoint }
                if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
            }
            if limits.tapFocus {
                d.focusPointOfInterest = cgPoint
            }
            if d.isFocusModeSupported(.locked) {
                d.focusMode = .locked
            }
        } else if batch.unlockAEAF {
            if d.exposureMode != .custom, let exp = autoExposure(d) {
                d.exposureMode = exp
            }
            if let af = autofocus(d) {
                d.focusMode = af
            }
        } else if batch.autofocus {
            if let mode = autofocus(d) { d.focusMode = mode }
        } else if let position = batch.focus, limits.manualFocus, position.isFinite {
            group.enter()
            d.setFocusModeLocked(lensPosition: Float(min(1, max(0, position)))) { time in
                callbackQueue.async { applied("focus", time) }
                group.leave()
            }
        } else if let point = batch.focusPoint, limits.tapFocus, let mode = autofocus(d) {
            let cgPoint = CGPoint(x: point.x, y: point.y)
            // In Auto mode (never Manual .custom), meter exposure at the tapped subject as well as focus
            // so tapping a shadowed indoor wall avoids bright-window underexposure.
            if d.exposureMode != .custom, let exp = autoExposure(d) {
                if d.isExposurePointOfInterestSupported {
                    d.exposurePointOfInterest = cgPoint
                }
                d.exposureMode = exp
            }
            d.focusPointOfInterest = cgPoint
            d.focusMode = mode
        }

        // Restore compensation after Auto, tap metering or AE unlock has taken effect.
        if let bias = batch.bias, bias.isFinite, let range = limits.bias,
           d.exposureMode == .continuousAutoExposure || d.exposureMode == .autoExpose {
            let clampedBias = min(d.maxExposureTargetBias, max(d.minExposureTargetBias, Float(range.clamp(bias))))
            group.enter()
            d.setExposureTargetBias(clampedBias) { time in
                callbackQueue.async { applied("bias", time) }
                group.leave()
            }
        }

        group.notify(queue: callbackQueue, execute: done)
    }
}
