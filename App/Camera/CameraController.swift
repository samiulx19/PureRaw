import AVFoundation
import Combine
import Photos
import UIKit

enum CameraPhase: Equatable {
    case checking, needsPermission, denied, restricted, configuring, running, interrupted, paused
    case failed(String)
}

struct ImportedRender {
    let sourceName: String
    let jpegURL: URL?
    let diagnosticsURL: URL?
    let diagnostics: RenderDiagnostics?
    let preview: UIImage?
    let message: String
}

struct BatchG31Export {
    let sourceName: String
    let shareURLs: [URL]
    let diagnosticsURL: URL?
    let summary: String
    let totalDurationMs: Int
}

struct CameraState {
    var phase: CameraPhase = .checking
    var mode: CameraMode = .auto
    var observationEnabled = false
    var evidenceBusy = false
    var evidenceArchive: URL?
    var evidenceStatus: String?
    var exposureStrategy: ExposureStrategy = .standard
    var previewMode: PreviewPipelineMode = .exposureAwareMetal
    var textureNoiseMode: TextureNoiseMode = .leicaOrganic
    var decodingPolicy: RawDecodingPolicy = .g4Legacy
    var restrictG4ToWideOnly: Bool = false
    var allowUnqualifiedG31: Bool = false
    var userBiasEV: Double = 0
    var adaptiveEV: Double = 0
    var metering: AutoMetering {
        AutoMetering(strategy: exposureStrategy, mode: mode, adaptiveEV: adaptiveEV)
    }
    var highlightOffsetEV: Double { metering.assistanceEV }
    var lenses: [Lens] = []
    var completedDiscovery = false
    var selected: LensCapabilities?
    var capturing = false
    var timerState: TimerState = .idle
    var intervalState: IntervalometerState = IntervalometerState()
    var lastIntervalReport: URL?
    var aeafLocked = false
    var shutterFlashID = UUID()
    var processingCount = 0
    var thermalConstrained = false
    var thermalNotice: String?
    var importingDNG = false
    var lastImport: ImportedRender?
    var batchExporting = false
    var lastBatchExport: BatchG31Export?
    var exporting = false
    var lastCapture: SavedShot?
    var library: [CaptureRecord] = []
    var thumbnail: UIImage?
    var adjusting = false
    var photosAllowed = false
    var analysisActive = false
    var lastReport: URL?
    var message: String?
    var metrics = PerformanceSnapshot()

    var isProcessing: Bool { processingCount > 0 || importingDNG || batchExporting }

    var canCapture: Bool {
        let limit = thermalConstrained ? 1 : 2
        return phase == .running && !capturing && processingCount < limit && selected?.bayerDNGFormats.isEmpty == false
    }

    var canSelectLens: Bool {
        guard !capturing && !timerState.isCounting && !intervalState.isRunning else { return false }
        switch phase {
        case .running, .failed: return true
        default: return false
        }
    }
}

final class CameraController: ObservableObject {
    let session = AVCaptureSession()
    let readout = Readout()
    let analyzer = PreviewAnalyzer()
    let levelMonitor = LevelMonitor()
    @Published private(set) var state = CameraState()
    // Main-thread UI state. Camera queues consume only immutable snapshots.
    @Published private(set) var rendering = RenderSelection.restore(.standard)

    private let queue = DispatchQueue(label: "org.pureraw.camera.session", qos: .userInitiated)
    private let fileQueue = DispatchQueue(label: "org.pureraw.camera.files", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "org.pureraw.camera.processing", qos: .userInitiated)
    private let photos = AVCapturePhotoOutput()
    private let engine = RawEngine()
    let store: CaptureStore

    // Only the session queue may mutate the fields below after initialization.
    private var current = CameraState()
    private var devices: [String: AVCaptureDevice] = [:]
    private var input: AVCaptureDeviceInput?
    private var history: [String: LensCapabilities] = [:]
    private var pending: RAWPhotoDelegate?
    private var foreground = false
    private var requestingPermission = false
    private var observers: [NSObjectProtocol] = []
    private var meter: DispatchSourceTimer?
    private var countdownTimer: DispatchSourceTimer?
    private var intervalTimer: DispatchSourceTimer?
    private var intervalOptions: SaveOptions?
    private var intervalLensID: String?
    private var intervalConfig: IntervalometerConfig?
    private var intervalStartedAt: Date?
    private var intervalLastShotStart: Double = 0
    private var adjustmentID: UUID?
    private var queuedAdjustments = PendingAdjustments()
    private var manualTargets = ManualTargets()
    private var deferredCapture: (lensID: String, options: SaveOptions)?
    private var queueGate = CaptureQueueGate()
    private var analysisSettings = AnalysisSettings()
    private var highlightController = HighlightPriorityController()
    private var reconcileAfterCapture = false
    private var controlHistory: [ControlObservation] = []
    private var lastHighlightApply: Double = 0
    private var lastMetricsPublish: Double = 0
    private var persistedLensType: String?
    private var stillRotation = GravityRotation()
    private var currentRotationAngle: CGFloat = 90
    private var currentFallbackOrientation: AVCaptureVideoOrientation = .portrait

    private enum PrefKey {
        static let mode = "cameraMode"
        static let lensType = "lastLensDeviceType"
        static let exposureStrategy = "exposureStrategy"
        static let previewMode = "previewPipelineMode"
        static let textureNoiseMode = "textureNoiseMode"
        static let decodingPolicy = "rawDecodingPolicy"
        static let restrictG4ToWideOnly = "restrictG4ToWideOnly"
        static let allowUnqualifiedG31 = "allowUnqualifiedG31"
        static let manualKelvin = "persistedManualKelvin"
    }

    init() {
        let fm = FileManager.default
        store = CaptureStore(documents: fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
                             stagingRoot: fm.temporaryDirectory)
        let defaults = UserDefaults.standard
        if let rawMode = defaults.string(forKey: PrefKey.mode), let restored = CameraMode(rawValue: rawMode) {
            current.mode = restored
        }
        if let rawStrat = defaults.string(forKey: PrefKey.exposureStrategy),
           let restoredStrat = ExposureStrategy(rawValue: rawStrat) {
            current.exposureStrategy = restoredStrat
        }
        if let rawPreview = defaults.string(forKey: PrefKey.previewMode),
           let restoredPreview = PreviewPipelineMode(rawValue: rawPreview) {
            current.previewMode = restoredPreview
        }
        rendering.persist(defaults)
        if let rawTex = defaults.string(forKey: PrefKey.textureNoiseMode),
           let restoredTex = TextureNoiseMode(rawValue: rawTex) {
            current.textureNoiseMode = restoredTex
        }
        if let rawPolicy = defaults.string(forKey: PrefKey.decodingPolicy),
           let restoredPolicy = RawDecodingPolicy(rawValue: rawPolicy) {
            current.decodingPolicy = restoredPolicy
        }
        if defaults.object(forKey: PrefKey.restrictG4ToWideOnly) != nil {
            current.restrictG4ToWideOnly = defaults.bool(forKey: PrefKey.restrictG4ToWideOnly)
        }
        if defaults.object(forKey: PrefKey.allowUnqualifiedG31) != nil {
            current.allowUnqualifiedG31 = defaults.bool(forKey: PrefKey.allowUnqualifiedG31)
        }
        persistedLensType = defaults.string(forKey: PrefKey.lensType)
        // V0.5.3: Never silently restore stale cross-session Manual ISO or shutter speed across launches.
        // Only preserve manual WB preference; exposure always seeds fresh from live metering on launch.
        let savedK = defaults.object(forKey: PrefKey.manualKelvin) as? Double
        manualTargets = ManualTargets(iso: nil, seconds: nil, focus: nil, kelvin: savedK)
        updateThermalState()
        current.metrics.availableStorageBytes = store.availableStorageBytes()
        state = current

        levelMonitor.onGravity = { [weak self] x, y, timestamp in
            self?.enqueue { camera in
                camera.stillRotation.update(x: x, y: y, timestamp: timestamp)
            }
        }

        analyzer.onExposureMetrics = { [weak self] brightFraction, medianLuma in
            self?.enqueue { camera in
                camera.handleAutoExposureAssist(brightFraction: brightFraction, medianLuma: medianLuma)
            }
        }
        analyzer.onMetrics = { [weak self] fps, analysisMs, drops in
            let now = ProcessInfo.processInfo.systemUptime
            self?.enqueue { camera in
                camera.current.metrics.previewFPS = fps
                camera.current.metrics.overlayAnalysisMs = analysisMs
                camera.current.metrics.droppedAnalysisFrames = drops
                if now - camera.lastMetricsPublish >= 1.0 {
                    camera.lastMetricsPublish = now
                    camera.publish()
                }
            }
        }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                            object: nil, queue: nil) { [weak self] _ in
            self?.enqueue { camera in
                camera.updateThermalState()
                camera.analyzer.updateSettings(camera.effectiveAnalysisSettings(),
                                               thermalConstrained: camera.current.thermalConstrained)
                if ProcessInfo.processInfo.thermalState == .critical && camera.current.intervalState.isRunning {
                    camera.stopIntervalometerLocked(reason: .thermalCritical)
                }
                camera.publish()
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                            object: session, queue: nil) { [weak self] _ in
            self?.enqueue { camera in
                guard camera.foreground, camera.session.isInterrupted else { return }
                camera.setPhase(.interrupted)
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                            object: session, queue: nil) { [weak self] _ in
            self?.enqueue { camera in
                if camera.foreground { camera.resume() }
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                            object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.enqueue { camera in
                guard camera.foreground else { return }
                camera.setPhase(.failed(error?.localizedDescription ?? "The camera session stopped unexpectedly."))
            }
        })

        fileQueue.async { [weak self] in
            guard let self else { return }
            let records = self.store.reconcileIndex()
            var cached = ThumbnailCache.load()
            if cached == nil, let latest = records.first {
                let thumbURL = self.store.resolveURL(relativePath: latest.jpegRelativePath)
                    ?? self.store.resolveURL(relativePath: latest.dngRelativePath)
                if let thumbURL, let data = try? Data(contentsOf: thumbURL) {
                    cached = autoreleasepool { ThumbnailCache.update(from: data) }
                }
            }
            self.enqueue { camera in
                camera.current.library = records
                if camera.current.lastCapture == nil {
                    camera.current.thumbnail = cached
                }
                camera.publish()
            }
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func enqueue(_ action: @escaping (CameraController) -> Void) {
        queue.async { action(self) }
    }

    private func publish() {
        let snapshot = current
        DispatchQueue.main.async { self.state = snapshot }
    }

    private func effectiveAnalysisSettings() -> AnalysisSettings {
        var s = analysisSettings
        s.highlightPriorityActive = (current.mode == .auto && current.exposureStrategy == .highlightPriority && !current.aeafLocked)
        s.balancedRAWActive = (current.mode == .auto && current.exposureStrategy == .balancedRAW && !current.aeafLocked)
        s.metalPreviewActive = (current.previewMode == .exposureAwareMetal)
        s.observationActive = current.observationEnabled
        return s
    }

    private func updateThermalState() {
        let thermal = ProcessInfo.processInfo.thermalState
        current.thermalConstrained = (thermal == .serious || thermal == .critical)
        switch thermal {
        case .nominal:
            current.metrics.thermalStateLabel = "Nominal"
            current.thermalNotice = nil
        case .fair:
            current.metrics.thermalStateLabel = "Fair"
            current.thermalNotice = nil
        case .serious:
            current.metrics.thermalStateLabel = "Serious"
            current.thermalNotice = "Device warm — throttling overlays & concurrent RAW processing."
        case .critical:
            current.metrics.thermalStateLabel = "Critical"
            current.thermalNotice = "High temperature — let iPhone cool between shots."
        @unknown default:
            current.metrics.thermalStateLabel = "Unknown"
            current.thermalNotice = nil
        }
    }

    private func cancelCountdownLocked() {
        countdownTimer?.cancel()
        countdownTimer = nil
        if current.timerState.isCounting {
            current.timerState.cancel()
        }
    }

    private func setPhase(_ phase: CameraPhase) {
        current.phase = phase
        if phase == .running {
            if meter == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(350), leeway: .milliseconds(60))
                timer.setEventHandler { [weak self] in self?.sampleControls() }
                meter = timer
                timer.resume()
            }
        } else {
            meter?.cancel()
            meter = nil
            cancelCountdownLocked()
            if current.intervalState.isRunning {
                stopIntervalometerLocked(reason: phase == .paused ? .backgrounded : .interrupted)
            }
            current.aeafLocked = false
            current.adjusting = false
            adjustmentID = nil
            queuedAdjustments = PendingAdjustments()
            deferredCapture = nil
            DispatchQueue.main.async { self.readout.show(nil) }
        }
        publish()
    }

    private func sampleControls() {
        guard let device = input?.device, current.phase == .running else { return }
        let values = DeviceControls.read(device)
        DispatchQueue.main.async { self.readout.show(values) }
    }

    func setActive(_ active: Bool) {
        enqueue { camera in
            camera.foreground = active
            if active {
                camera.current.photosAllowed = CaptureWriter.photosAllowed
                camera.current.metrics.availableStorageBytes = camera.store.availableStorageBytes()
                camera.resume()
            } else {
                if camera.session.isRunning { camera.session.stopRunning() }
                camera.processingQueue.async { [weak camera] in camera?.engine.purgeGPUPool() }
                camera.setPhase(.paused)
            }
        }
    }

    func updateInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        let angle: CGFloat
        let fallback: AVCaptureVideoOrientation
        switch orientation {
        case .landscapeLeft:
            angle = 180
            fallback = .landscapeLeft
        case .landscapeRight:
            angle = 0
            fallback = .landscapeRight
        case .portraitUpsideDown:
            angle = 270
            fallback = .portraitUpsideDown
        default:
            angle = 90
            fallback = .portrait
        }
        enqueue { camera in
            if angle != camera.currentRotationAngle { camera.resetEvidence() }
            camera.currentRotationAngle = angle
            camera.currentFallbackOrientation = fallback
            camera.applyPreviewRotationLocked()
        }
    }

    private func applyPreviewRotationLocked() {
        analyzer.updateRotation(angle: currentRotationAngle, fallbackOrientation: currentFallbackOrientation)
    }

    func requestAccess() {
        enqueue { camera in
            guard !camera.requestingPermission else { return }
            guard AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined else {
                camera.resume()
                return
            }
            camera.requestingPermission = true
            camera.setPhase(.checking)
            AVCaptureDevice.requestAccess(for: .video) { _ in
                camera.enqueue { controller in
                    controller.requestingPermission = false
                    controller.resume()
                }
            }
        }
    }

    func retry() {
        enqueue { camera in camera.resume() }
    }

    private func resume() {
        guard foreground else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: setPhase(requestingPermission ? .checking : .needsPermission)
        case .denied: setPhase(.denied)
        case .restricted: setPhase(.restricted)
        case .authorized:
            if session.isInterrupted {
                setPhase(.interrupted)
                return
            }
            guard pending == nil else { return }
            if current.lenses.isEmpty { discover() }
            let preferred = CameraPreferences(lastLensDeviceType: persistedLensType)
                .preferredLens(from: current.lenses,
                               wideDeviceType: AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue)
            guard let lens = current.selected?.lens ?? preferred else {
                setPhase(.failed("No physical rear camera was found. Run PureRAW on an iPhone with a rear camera."))
                return
            }
            activate(lens)
        @unknown default: setPhase(.failed("This camera authorization status is unknown. Check Settings."))
        }
    }

    private func discover() {
        let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
        for device in found.devices where !device.isVirtualDevice && device.position == .back {
            let id = "lens-\(current.lenses.count + 1)"
            let name: String
            switch device.deviceType {
            case .builtInUltraWideCamera: name = "Ultra Wide"
            case .builtInWideAngleCamera: name = "Wide"
            case .builtInTelephotoCamera: name = "Telephoto"
            default: name = device.localizedName
            }
            current.lenses.append(Lens(id: id, name: name, deviceType: device.deviceType.rawValue))
            devices[id] = device
        }
        current.completedDiscovery = true
    }

    func select(_ lens: Lens) {
        enqueue { camera in
            guard camera.foreground, camera.current.canSelectLens, camera.pending == nil,
                  AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  lens.id != camera.current.selected?.lens.id else { return }
            camera.activate(lens)
        }
    }

    private func activate(_ lens: Lens) {
        guard let device = devices[lens.id] else { return }
        setPhase(.configuring)
        do {
            detachAnalyzer()
            try configure(device)
            if !session.isRunning { session.startRunning() }
            if session.isInterrupted {
                setPhase(.interrupted)
                return
            }
            guard session.isRunning, photos.connection(with: .video)?.isActive == true else {
                throw CameraFailure("The camera could not establish a live photo connection. Retry after closing other camera apps.")
            }
            let probe = CapabilityReader.probeVideo(session: session, device: device)
            try DeviceControls.configurePreviewToneMapping(device)
            publishPreviewDeviceMetadataLocked(device)
            current.message = nil
            current.aeafLocked = false
            highlightController.reset()
            current.adaptiveEV = 0
            persistedLensType = lens.deviceType
            UserDefaults.standard.set(lens.deviceType, forKey: PrefKey.lensType)
            syncAnalyzerAttachment(device: device)
            applyPreviewRotationLocked()
            refresh(lens, device: device, probe: probe)
            controlHistory.removeAll()
            resetEvidence()
            setPhase(.running)
            if current.mode == .manual, let limits = current.selected?.controls {
                // V0.5.3: Always seed fresh from live device metering when activating a lens or launching,
                // preventing stale outdoor ISO/shutter from silently underexposing indoor rooms.
                let readings = DeviceControls.read(device)
                var seeded = ManualTargets.seeded(from: readings, limits: limits)
                if let savedK = manualTargets.kelvin, let kRange = limits.kelvin {
                    seeded.kelvin = kRange.clamp(savedK)
                }
                manualTargets = seeded
                enqueueAdjustment(.setMode(.manual), lensID: lens.id)
            } else {
                sampleControls()
                reconcileAutoBias()
            }
        } catch {
            if let old = current.selected, let oldDevice = input?.device,
               oldDevice.uniqueID == devices[old.lens.id]?.uniqueID,
               session.isRunning, photos.connection(with: .video)?.isActive == true {
                refresh(old.lens, device: oldDevice, probe: old.videoProbe)
                current.message = "Could not activate \(lens.name). \(error.localizedDescription)"
                setPhase(.running)
            } else {
                current.selected = nil
                setPhase(.failed(error.localizedDescription))
            }
        }
    }

    private func configure(_ device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        if input?.device.uniqueID != device.uniqueID {
            let replacement = try AVCaptureDeviceInput(device: device)
            let previous = input
            if let previous { session.removeInput(previous) }
            input = nil
            guard session.canAddInput(replacement) else {
                if let previous, session.canAddInput(previous) {
                    session.addInput(previous)
                    input = previous
                }
                throw CameraFailure("The session rejected the \(device.localizedName) input.")
            }
            session.addInput(replacement)
            input = replacement
        }
        if !session.outputs.contains(where: { $0 === photos }) {
            guard session.canAddOutput(photos) else {
                throw CameraFailure("The physical camera cannot attach a still-photo output.")
            }
            session.addOutput(photos)
        }
        if photos.isAppleProRAWEnabled { photos.isAppleProRAWEnabled = false }
        applyPreviewRotationLocked()
    }

    private func publishPreviewDeviceMetadataLocked(_ device: AVCaptureDevice) {
        let csName: String
        switch device.activeColorSpace {
        case .P3_D65: csName = "P3_D65"
        case .HLG_BT2020: csName = "HLG_BT2020"
        default: csName = "sRGB"
        }
        analyzer.updateDevicePreviewMetadata(
            gtmSupported: device.activeFormat.isGlobalToneMappingSupported,
            gtmEnabled: device.activeFormat.isGlobalToneMappingSupported ? device.isGlobalToneMappingEnabled : false,
            hdrSupported: device.activeFormat.isVideoHDRSupported,
            hdrEnabled: device.activeFormat.isVideoHDRSupported ? device.isVideoHDREnabled : false,
            colorSpaceName: csName,
            previewMode: current.previewMode
        )
    }

    func setPreviewMode(_ mode: PreviewPipelineMode) {
        enqueue { camera in
            guard camera.current.previewMode != mode else { return }
            camera.current.previewMode = mode
            UserDefaults.standard.set(mode.rawValue, forKey: PrefKey.previewMode)
            camera.analyzer.updateSettings(camera.effectiveAnalysisSettings(),
                                           thermalConstrained: camera.current.thermalConstrained)
            if camera.current.phase == .running, let device = camera.input?.device {
                camera.publishPreviewDeviceMetadataLocked(device)
                camera.syncAnalyzerAttachment(device: device)
            }
            camera.publish()
        }
    }

    func selectRendering(_ selection: RenderSelection) {
        guard rendering != selection else { return }
        rendering = selection
        selection.persist(.standard)
    }

    func setAllowUnqualifiedG31(_ enabled: Bool) {
        enqueue { camera in
            guard camera.current.allowUnqualifiedG31 != enabled else { return }
            camera.current.allowUnqualifiedG31 = enabled
            UserDefaults.standard.set(enabled, forKey: PrefKey.allowUnqualifiedG31)
            camera.publish()
        }
    }

    func setTextureNoiseMode(_ mode: TextureNoiseMode) {
        enqueue { camera in
            guard camera.current.textureNoiseMode != mode else { return }
            camera.current.textureNoiseMode = mode
            UserDefaults.standard.set(mode.rawValue, forKey: PrefKey.textureNoiseMode)
            camera.publish()
        }
    }

    func setRestrictG4ToWideOnly(_ enabled: Bool) {
        enqueue { camera in
            guard camera.current.restrictG4ToWideOnly != enabled else { return }
            camera.current.restrictG4ToWideOnly = enabled
            UserDefaults.standard.set(enabled, forKey: PrefKey.restrictG4ToWideOnly)
            camera.publish()
        }
    }

    func setDecodingPolicy(_ policy: RawDecodingPolicy) {
        enqueue { camera in
            guard camera.current.decodingPolicy != policy else { return }
            camera.current.decodingPolicy = policy
            UserDefaults.standard.set(policy.rawValue, forKey: PrefKey.decodingPolicy)
            camera.publish()
        }
    }

    // Explicit user-initiated Manual action: shifts shutter/ISO to zero out current exposureTargetOffset (never automatic).
    func matchManualToMeter(lensID: String) {
        enqueue { camera in
            guard camera.foreground, camera.current.phase == .running, camera.current.mode == .manual,
                  camera.pending == nil, camera.current.selected?.lens.id == lensID,
                  let limits = camera.current.selected?.controls,
                  let isoRange = limits.iso, let secRange = limits.seconds,
                  let device = camera.input?.device else { return }
            let offset = Double(device.exposureTargetOffset)
            guard offset.isFinite, abs(offset) >= 0.08 else { return }
            // Negative exposureTargetOffset means current exposure is darker than metered target -> need MORE light (scale > 1).
            let neededScale = pow(2.0, -offset)
            let curSec = device.exposureDuration.seconds
            let curISO = Double(device.iso)
            guard curSec > 0, curISO > 0 else { return }
            // Prefer keeping shutter handholdable (<= 1/30s) when lifting, using ISO for remaining gain; when darkening, speed up shutter first.
            let maxHandholdSec = min(secRange.high, max(curSec, 1.0 / 30.0))
            var targetSec = secRange.clamp(curSec * neededScale)
            if neededScale > 1.0 {
                targetSec = min(targetSec, maxHandholdSec)
            }
            let remainingScale = neededScale / max(1e-9, targetSec / curSec)
            let targetISO = isoRange.clamp(curISO * remainingScale)
            camera.enqueueAdjustment(.manualExposure(iso: targetISO, seconds: targetSec), lensID: lensID)
        }
    }

    private func refresh(_ lens: Lens, device: AVCaptureDevice, probe: VideoProbe) {
        var measurement = CapabilityReader.measure(device: device, lens: lens, output: photos, videoProbe: probe)
        measurement.controls = DeviceControls.limits(device)
        current.selected = measurement
        history[lens.id] = measurement
    }

    // MARK: - Preview Analysis & Exposure Strategy

    func updateAnalysis(_ settings: AnalysisSettings) {
        enqueue { camera in
            camera.analysisSettings = settings
            camera.analyzer.updateSettings(camera.effectiveAnalysisSettings(),
                                           thermalConstrained: camera.current.thermalConstrained)
            if camera.current.phase == .running, let device = camera.input?.device {
                camera.syncAnalyzerAttachment(device: device)
                camera.publish()
            }
        }
    }

    // All observations are bound to the session queue, including clock conversion.
    private var sessionNow: Double? {
        guard let clock = session.synchronizationClock else { return nil }
        let time = CMClockGetTime(clock).seconds
        return time.isFinite ? time : nil
    }

    private func resetEvidence() {
        analyzer.beginEpoch(lens: current.selected?.lens.id ?? "", enabled: current.observationEnabled,
                            sessionSeconds: sessionNow)
    }

    func processLatestEvidence(replay: Bool) {
        enqueue { camera in
            guard !camera.current.evidenceBusy, !camera.current.isProcessing, !camera.current.capturing,
                  let shot = camera.current.lastCapture, let folder = shot.packet else { return }
            camera.current.evidenceBusy = true
            camera.current.evidenceArchive = nil
            camera.current.evidenceStatus = replay ? "Checking four renders…" : "Preparing local ZIP…"
            camera.publish()
            camera.processingQueue.async {
                var archive: URL?
                let status: String
                do {
                    if replay {
                        guard let check = shot.replay else { throw CameraFailure("No JPEG for replay.") }
                        status = try check.run(engine: camera.engine).1
                    } else {
                        archive = try CaptureObservation.zip(folder)
                        status = "Packet ready for local sharing."
                    }
                } catch { status = error.localizedDescription }
                camera.enqueue { controller in
                    controller.current.evidenceBusy = false
                    if controller.current.lastCapture?.packet == folder {
                        controller.current.evidenceArchive = archive
                        controller.current.evidenceStatus = status
                    }
                    controller.publish()
                }
            }
        }
    }

    func setObservation(_ enabled: Bool) {
        enqueue { camera in
            camera.current.observationEnabled = enabled
            camera.controlHistory.removeAll()
            if camera.current.phase == .running, let device = camera.input?.device {
                camera.syncAnalyzerAttachment(device: device)
            }
            camera.resetEvidence()
            camera.publish()
        }
    }

    private func observeControl(_ event: String, batch: PendingAdjustments? = nil, time: CMTime? = nil) {
        guard current.observationEnabled else { return }
        var converted: Double?
        if let time, time.seconds.isFinite,
           let source = input?.ports.first(where: { $0.mediaType == .video })?.clock,
           let destination = session.synchronizationClock {
            let value = source.convertTime(time, to: destination).seconds
            if value.isFinite { converted = value }
        }
        controlHistory.append(ControlObservation(event: event,
            uptimeSeconds: ProcessInfo.processInfo.systemUptime, sessionSeconds: sessionNow,
            deviceSeconds: time.flatMap { $0.seconds.isFinite ? $0.seconds : nil },
            appliedSessionSeconds: converted, userEV: current.userBiasEV, assistanceEV: current.highlightOffsetEV,
            targetBiasEV: batch?.bias, iso: batch?.iso, seconds: batch?.seconds))
        if controlHistory.count > 32 { controlHistory.removeFirst() }
    }

    func setExposureStrategy(_ strategy: ExposureStrategy, lensID: String?) {
        enqueue { camera in
            guard camera.current.exposureStrategy != strategy else { return }
            camera.current.exposureStrategy = strategy
            camera.observeControl("strategy." + strategy.rawValue)
            UserDefaults.standard.set(strategy.rawValue, forKey: PrefKey.exposureStrategy)
            camera.highlightController.reset()
            camera.current.adaptiveEV = 0
            camera.analyzer.updateSettings(camera.effectiveAnalysisSettings(),
                                           thermalConstrained: camera.current.thermalConstrained)
            if camera.current.phase == .running, let device = camera.input?.device {
                camera.syncAnalyzerAttachment(device: device)
                camera.reconcileAutoBias()
            }
            camera.publish()
        }
    }

    private func handleAutoExposureAssist(brightFraction: Double, medianLuma: Double) {
        guard foreground, current.phase == .running, current.mode == .auto,
              current.exposureStrategy != .standard, !current.aeafLocked,
              pending == nil, current.selected?.controls?.bias != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHighlightApply >= 0.45 else { return }
        guard let newOffset = highlightController.update(brightFraction: brightFraction,
                                                         medianLuma: medianLuma,
                                                         strategy: current.exposureStrategy) else { return }
        lastHighlightApply = now
        current.adaptiveEV = newOffset
        reconcileAutoBias()
        publish()
    }

    private func detachAnalyzer() {
        analyzer.detach(from: session)
        current.analysisActive = false
    }

    private func syncAnalyzerAttachment(device: AVCaptureDevice) {
        let effective = effectiveAnalysisSettings()
        analyzer.updateSettings(effective, thermalConstrained: current.thermalConstrained)
        if effective.needsVideoFeed {
            do {
                try analyzer.attach(to: session, device: device, photos: photos)
                analyzer.updateRotation(angle: currentRotationAngle, fallbackOrientation: currentFallbackOrientation)
                current.analysisActive = true
                resetEvidence()
            } catch {
                current.analysisActive = false
                current.message = error.localizedDescription
                if current.previewMode == .exposureAwareMetal {
                    current.previewMode = .standardISP
                    publishPreviewDeviceMetadataLocked(device)
                }
            }
        } else {
            detachAnalyzer()
        }
    }

    // MARK: - Capture, Self-Timer & Intervalometer

    func startCapture(lensID: String, options: SaveOptions, timer: SelfTimerOption) {
        enqueue { camera in
            guard camera.foreground, camera.current.canCapture, camera.pending == nil,
                  camera.current.selected?.lens.id == lensID else { return }
            if camera.current.intervalState.isRunning {
                camera.stopIntervalometerLocked(reason: .userCancelled)
                return
            }
            if camera.current.timerState.isCounting {
                camera.cancelCountdownLocked()
                camera.publish()
                return
            }
            if timer == .off {
                camera.triggerCaptureLocked(lensID: lensID, options: options)
                return
            }
            _ = camera.current.timerState.start(timer)
            camera.publish()
            let source = DispatchSource.makeTimerSource(queue: camera.queue)
            source.schedule(deadline: .now() + 1, repeating: 1)
            source.setEventHandler { [weak camera] in
                guard let camera, camera.foreground, camera.current.phase == .running else {
                    camera?.cancelCountdownLocked()
                    camera?.publish()
                    return
                }
                if camera.current.timerState.tick() {
                    camera.cancelCountdownLocked()
                    camera.triggerCaptureLocked(lensID: lensID, options: options)
                } else {
                    camera.publish()
                }
            }
            camera.countdownTimer = source
            source.resume()
        }
    }

    func cancelTimer() {
        enqueue { camera in
            guard camera.current.timerState.isCounting else { return }
            camera.cancelCountdownLocked()
            camera.publish()
        }
    }

    func startIntervalometer(lensID: String, options: SaveOptions, config: IntervalometerConfig) {
        enqueue { camera in
            guard camera.foreground, camera.current.phase == .running, camera.pending == nil,
                  camera.current.selected?.lens.id == lensID, !camera.current.intervalState.isRunning else { return }
            if let free = camera.store.availableStorageBytes(), free < 200 * 1024 * 1024 {
                camera.current.message = "Insufficient storage (< 200 MB) to start intervalometer."
                camera.publish()
                return
            }
            camera.cancelCountdownLocked()
            _ = camera.current.intervalState.start(config: config)
            camera.intervalOptions = options
            camera.intervalLensID = lensID
            camera.intervalConfig = config
            camera.intervalStartedAt = Date()
            camera.intervalLastShotStart = 0
            camera.current.lastIntervalReport = nil

            if config.lockAEAF && camera.current.mode == .auto && !camera.current.aeafLocked {
                camera.enqueueAdjustment(.lockAEAF(x: 0.5, y: 0.5), lensID: lensID)
            }
            camera.publish()

            let initialDelay = max(0, config.initialDelaySeconds)
            if initialDelay > 0 {
                let delayTimer = DispatchSource.makeTimerSource(queue: camera.queue)
                delayTimer.schedule(deadline: .now() + 1, repeating: 1)
                delayTimer.setEventHandler { [weak camera] in
                    guard let camera, camera.current.intervalState.isRunning else { return }
                    if camera.current.intervalState.initialDelayRemaining > 1 {
                        camera.current.intervalState.initialDelayRemaining -= 1
                        camera.publish()
                    } else {
                        camera.current.intervalState.initialDelayRemaining = 0
                        camera.intervalTimer?.cancel()
                        camera.intervalTimer = nil
                        camera.publish()
                        camera.fireIntervalFrameLocked()
                    }
                }
                camera.intervalTimer = delayTimer
                delayTimer.resume()
            } else {
                camera.fireIntervalFrameLocked()
            }
        }
    }

    func stopIntervalometer() {
        enqueue { camera in
            guard camera.current.intervalState.isRunning else { return }
            camera.stopIntervalometerLocked(reason: .userCancelled)
        }
    }

    private func fireIntervalFrameLocked() {
        guard current.intervalState.isRunning, foreground, current.phase == .running,
              let lensID = intervalLensID, let options = intervalOptions else { return }

        if ProcessInfo.processInfo.thermalState == .critical {
            stopIntervalometerLocked(reason: .thermalCritical)
            return
        }
        if let free = store.availableStorageBytes(), free < 200 * 1024 * 1024 {
            stopIntervalometerLocked(reason: .lowStorage)
            return
        }
        guard pending == nil && queueGate.canAccept(thermalConstrained: current.thermalConstrained) else {
            // Defer cleanly until current exposure / bounded queue frees up.
            queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.fireIntervalFrameLocked()
            }
            return
        }
        intervalLastShotStart = ProcessInfo.processInfo.systemUptime
        triggerCaptureLocked(lensID: lensID, options: options)
    }

    private func scheduleNextIntervalFrameLocked() {
        guard current.intervalState.isRunning, let config = intervalConfig else { return }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - intervalLastShotStart)
        let done = current.intervalState.recordFrame(actualCycleSeconds: elapsed)
        if done {
            stopIntervalometerLocked(reason: .completed)
            return
        }
        let wait = max(0.25, config.intervalSeconds - elapsed)
        intervalTimer?.cancel()
        let nextTimer = DispatchSource.makeTimerSource(queue: queue)
        nextTimer.schedule(deadline: .now() + wait)
        nextTimer.setEventHandler { [weak self] in
            self?.intervalTimer?.cancel()
            self?.intervalTimer = nil
            self?.fireIntervalFrameLocked()
        }
        intervalTimer = nextTimer
        nextTimer.resume()
        publish()
    }

    private func stopIntervalometerLocked(reason: IntervalStopReason) {
        intervalTimer?.cancel()
        intervalTimer = nil
        let sessionID = current.intervalState.sessionID ?? UUID()
        let started = intervalStartedAt ?? Date()
        let format = intervalOptions?.format ?? .raw
        current.intervalState.stop(reason: reason)
        let report = IntervalometerSessionReport(
            sessionID: sessionID,
            startedAt: started,
            endedAt: Date(),
            requestedIntervalSeconds: current.intervalState.requestedInterval,
            effectiveIntervalSeconds: current.intervalState.effectiveInterval,
            capturedFrames: current.intervalState.capturedFrames,
            stopReason: reason,
            format: format
        )
        intervalOptions = nil
        intervalLensID = nil
        intervalConfig = nil
        current.message = "Intervalometer \(reason.rawValue.lowercased()) (\(report.capturedFrames) frames)."
        publish()

        fileQueue.async { [weak self] in
            guard let self else { return }
            let url = try? self.store.save(intervalReport: report)
            self.enqueue { controller in
                controller.current.lastIntervalReport = url
                controller.publish()
            }
        }
    }

    private func triggerCaptureLocked(lensID: String, options: SaveOptions) {
        if adjustmentID != nil || !queuedAdjustments.isEmpty {
            deferredCapture = (lensID, options)
            current.capturing = true
            publish()
            return
        }
        takePhoto(lensID: lensID, options: options)
    }

    private func takePhoto(lensID: String, options: SaveOptions) {
        guard foreground, phaseReadyForCapture, pending == nil, session.isRunning, !session.isInterrupted,
              let selected = current.selected, selected.lens.id == lensID, let device = input?.device else {
            if current.capturing && pending == nil {
                current.capturing = false
                publish()
            }
            return
        }
        if options.destination.includesPhotos && !CaptureWriter.photosAllowed {
            current.capturing = false
            current.photosAllowed = false
            current.message = "Allow adding photos in Settings, or select Files."
            publish()
            return
        }
        guard let type = CapabilityReader.candidates(photos).first else {
            current.capturing = false
            refresh(selected.lens, device: device, probe: selected.videoProbe)
            current.message = "Bayer DNG is unavailable on this lens."
            publish()
            return
        }
        guard let connection = photos.connection(with: .video), connection.isActive else {
            current.capturing = false
            setPhase(.failed("The photo connection is inactive. Retry to reopen the camera."))
            return
        }

        // Only the still connection follows gravity. Preview and metering follow the UI.
        let degrees = stillRotation.degrees(at: ProcessInfo.processInfo.systemUptime) ?? Int(currentRotationAngle)
        let photoAngle: Double
        if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(CGFloat(degrees)) {
            connection.videoRotationAngle = CGFloat(degrees)
            photoAngle = Double(connection.videoRotationAngle)
        } else {
            if connection.isVideoOrientationSupported {
                switch degrees {
                case 0: connection.videoOrientation = .landscapeRight
                case 180: connection.videoOrientation = .landscapeLeft
                case 270: connection.videoOrientation = .portraitUpsideDown
                default: connection.videoOrientation = .portrait
                }
            }
            switch connection.videoOrientation {
            case .landscapeRight: photoAngle = 0
            case .landscapeLeft: photoAngle = 180
            case .portraitUpsideDown: photoAngle = 270
            default: photoAngle = 90
            }
        }
        let captureStart = ProcessInfo.processInfo.systemUptime
        let settings = AVCapturePhotoSettings(rawPixelFormatType: type, rawFileType: .dng,
                                              processedFormat: nil, processedFileType: nil)
        settings.photoQualityPrioritization = .speed
        let readings = DeviceControls.read(device)
        let now = sessionNow
        let uptime = ProcessInfo.processInfo.systemUptime
        let preview = analyzer.select(lens: selected.lens.id, sessionSeconds: now, uptime: uptime)
        let monitor = current.previewMode == .exposureAwareMetal ? analyzer.monitorReading(
            lens: selected.lens.id, sessionSeconds: now, uptime: uptime, options: options) : nil
        let point = device.isExposurePointOfInterestSupported ? device.exposurePointOfInterest : .zero
        let request = ObservationRequest(requestID: settings.uniqueID, sessionSeconds: now, uptimeSeconds: uptime,
            lens: selected.lens, mode: current.mode, strategy: current.exposureStrategy,
            userEV: current.userBiasEV, assistanceEV: current.highlightOffsetEV,
            requestedManual: current.mode == .manual ? manualTargets : nil, hardware: readings,
            adjustingExposure: device.isAdjustingExposure,
            meteringXY: device.isExposurePointOfInterestSupported ? [Double(point.x), Double(point.y)] : nil,
            locked: current.aeafLocked, rotationDegrees: photoAngle,
            previewMode: current.previewMode, reduceISP: true,
            requestedEngine: options.selection.engine, overrideEnabled: current.allowUnqualifiedG31,
            recipe: options.recipe, destination: options.destination, format: options.format, logJSON: options.logJSON,
            thermal: current.metrics.thermalStateLabel, queueDepth: current.processingCount, controls: controlHistory)
        let observation = current.observationEnabled ? CaptureObservation(request: request, preview: preview) : nil
        // V0.9.1 diagnostic fix: freeze all rendering/decoding/texture options atomically at shutter press
        // so UI changes during RAW delivery cannot alter an in-flight capture.
        let frozenAllowUnqual = current.allowUnqualifiedG31
        let frozenTextureMode = current.textureNoiseMode
        let frozenRestrictWide = current.restrictG4ToWideOnly
        let frozenDecodingPolicy = current.decodingPolicy
        let delegate = RAWPhotoDelegate(requestID: settings.uniqueID, format: type, lens: selected.lens,
                                        readings: readings,
                                        previewTelemetry: preview.frame?.telemetry,
                                        workQueue: fileQueue) { [weak self] result in
            self?.enqueue { camera in
                camera.pending = nil
                if camera.reconcileAfterCapture {
                    camera.reconcileAfterCapture = false
                    camera.reconcileAutoBias()
                }
                camera.current.capturing = false
                camera.current.metrics.lastCaptureLatencyMs = (ProcessInfo.processInfo.systemUptime - captureStart) * 1000.0
                if camera.foreground, camera.current.phase == .paused || camera.current.phase == .interrupted {
                    camera.resume()
                }
                switch result {
                case .success(let raw):
                    camera.queueGate.begin()
                    camera.current.processingCount = camera.queueGate.inFlight
                    camera.current.metrics.processingQueueDepth = camera.queueGate.inFlight
                    let delivered = ProcessInfo.processInfo.systemUptime
                    camera.processingQueue.async {
                        let outcome = CaptureWriter.processAndSave(
                            raw, options: options, engine: camera.engine, store: camera.store,
                            allowUnqualifiedG31: frozenAllowUnqual,
                            restrictG4ToWideOnly: frozenRestrictWide,
                            textureMode: frozenTextureMode,
                            decodingPolicy: frozenDecodingPolicy,
                            observation: observation, delivered: delivered, monitor: monitor
                        )
                        camera.enqueue { controller in
                            controller.queueGate.end()
                            controller.current.processingCount = controller.queueGate.inFlight
                            controller.current.metrics.processingQueueDepth = controller.queueGate.inFlight
                            controller.current.metrics.availableStorageBytes = controller.store.availableStorageBytes()
                            if let renderSec = outcome.shot.record.renderDiagnostics?.renderDurationSeconds {
                                controller.current.metrics.lastRenderDurationMs = renderSec * 1000.0
                            }
                            if outcome.failed {
                                controller.current.metrics.failureCount += 1
                            }
                            controller.current.lastCapture = outcome.shot
                            controller.current.evidenceArchive = nil
                            controller.current.evidenceStatus = nil
                            controller.current.thumbnail = outcome.thumbnail
                            controller.current.message = outcome.shot.message
                            var updated = controller.current.library.filter { $0.id != outcome.record.id }
                            updated.insert(outcome.record, at: 0)
                            controller.current.library = updated
                            controller.publish()
                        }
                    }
                    if camera.current.intervalState.isRunning {
                        camera.scheduleNextIntervalFrameLocked()
                    }
                case .failure(let error):
                    camera.current.metrics.failureCount += 1
                    camera.current.message = "Capture failed. \(error.localizedDescription)"
                    if camera.current.intervalState.isRunning {
                        camera.stopIntervalometerLocked(reason: .captureError)
                    }
                }
                camera.publish()
            }
        }
        pending = delegate
        current.capturing = true
        current.shutterFlashID = UUID()
        current.message = nil
        publish()
        photos.capturePhoto(with: settings, delegate: delegate)
    }

    private var phaseReadyForCapture: Bool {
        current.phase == .running && queueGate.canAccept(thermalConstrained: current.thermalConstrained) &&
        current.selected?.bayerDNGFormats.isEmpty == false
    }

    // MARK: - Mode & Controls

    func setMode(_ mode: CameraMode, lensID: String) {
        enqueue { camera in
            guard camera.foreground, camera.current.phase == .running, camera.pending == nil,
                  camera.current.selected?.lens.id == lensID,
                  camera.current.mode != mode else { return }
            camera.current.mode = mode
            camera.observeControl("mode." + mode.rawValue)
            camera.current.aeafLocked = false
            camera.highlightController.reset()
            camera.current.adaptiveEV = 0
            UserDefaults.standard.set(mode.rawValue, forKey: PrefKey.mode)
            if mode == .manual, let device = camera.input?.device, let limits = camera.current.selected?.controls {
                camera.manualTargets = ManualTargets.seeded(from: DeviceControls.read(device), limits: limits)
                camera.persistManualTargets()
            }
            if let device = camera.input?.device {
                camera.syncAnalyzerAttachment(device: device)
            }
            camera.publish()
            camera.enqueueAdjustment(.setMode(mode), lensID: lensID)
        }
    }

    private func persistManualTargets() {
        // V0.5.3: Only persist manual WB kelvin; never persist stale manual ISO/shutter across sessions.
        let defaults = UserDefaults.standard
        if let k = manualTargets.kelvin { defaults.set(k, forKey: PrefKey.manualKelvin) }
    }

    private func reconcileAutoBias() {
        guard !current.aeafLocked, let selected = current.selected, let range = selected.controls?.bias,
              let target = current.metering.target(userEV: current.userBiasEV, range: range) else { return }
        guard pending == nil else {
            reconcileAfterCapture = true
            return
        }
        enqueueAdjustment(.bias(target), lensID: selected.lens.id)
    }

    func adjustUserBias(_ bias: Double, lensID: String) {
        adjust(.bias(bias), lensID: lensID)
    }

    func adjust(_ command: ControlCommand, lensID: String) {
        enqueue { camera in
            if case .bias(let val) = command {
                guard camera.current.mode == .auto, !camera.current.aeafLocked,
                      camera.current.selected?.lens.id == lensID,
                      let range = camera.current.selected?.controls?.bias else { return }
                camera.current.userBiasEV = range.clamp(val)
                camera.reconcileAutoBias()
                camera.publish()
                return
            }
            camera.enqueueAdjustment(command, lensID: lensID)
        }
    }

    private func enqueueAdjustment(_ command: ControlCommand, lensID: String) {
        guard foreground, current.phase == .running, pending == nil,
              current.selected?.lens.id == lensID,
              let limits = current.selected?.controls, let device = input?.device else { return }

        switch command {
        case .setMode(.manual):
            if manualTargets.iso == nil || manualTargets.seconds == nil {
                manualTargets = ManualTargets.seeded(from: DeviceControls.read(device), limits: limits)
            }
        case .setMode(.auto):
            manualTargets = ManualTargets()
        case let .manualExposure(iso, seconds):
            if let iso, let range = limits.iso { manualTargets.iso = range.clamp(iso) }
            if let seconds, let range = limits.seconds { manualTargets.seconds = range.clamp(seconds) }
            persistManualTargets()
        case .focus(let position):
            manualTargets.focus = min(1, max(0, position))
            current.aeafLocked = false
        case .autofocus, .focusPoint:
            manualTargets.focus = nil
            current.aeafLocked = false
        case .lockAEAF:
            current.aeafLocked = true
        case .unlockAEAF:
            current.aeafLocked = false
        case .kelvin(let value):
            if let range = limits.kelvin { manualTargets.kelvin = range.clamp(value) }
            persistManualTargets()
        case .bias:
            break
        }

        queuedAdjustments.merge(command)
        if queuedAdjustments.mode == .auto || queuedAdjustments.unlockAEAF || queuedAdjustments.focusPoint != nil,
           let range = limits.bias, let target = current.metering.target(userEV: current.userBiasEV, range: range) {
            queuedAdjustments.merge(.bias(target))
        }
        if adjustmentID == nil {
            drainAdjustments(lensID: lensID)
        }
    }

    private func drainAdjustments(lensID: String) {
        guard foreground, current.phase == .running, pending == nil,
              current.selected?.lens.id == lensID,
              let limits = current.selected?.controls, let device = input?.device else {
            queuedAdjustments = PendingAdjustments()
            if deferredCapture != nil {
                deferredCapture = nil
                current.capturing = false
                publish()
            }
            return
        }
        guard !queuedAdjustments.isEmpty else {
            current.adjusting = false
            sampleControls()
            publish()
            if let deferred = deferredCapture {
                deferredCapture = nil
                takePhoto(lensID: deferred.lensID, options: deferred.options)
            }
            return
        }

        let batch = queuedAdjustments
        queuedAdjustments = PendingAdjustments()
        let token = UUID()
        adjustmentID = token
        current.adjusting = true
        publish()

        do {
            observeControl("submit", batch: batch)
            try DeviceControls.apply(batch, targets: manualTargets, device: device, limits: limits,
                callbackQueue: queue, applied: { [weak self] kind, time in
                    guard let self, self.adjustmentID == token else { return }
                    self.observeControl(kind, batch: batch, time: time)
                }) { [weak self] in
                guard let self, self.adjustmentID == token else { return }
                self.observeControl("complete", batch: batch)
                self.resetEvidence()
                self.adjustmentID = nil
                self.sampleControls()
                self.drainAdjustments(lensID: lensID)
            }
            let seconds = device.exposureDuration.seconds
            let timeout = seconds.isFinite ? max(5, seconds + 3) : 5
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.adjustmentID == token else { return }
                self.setPhase(.failed("The lens did not confirm its settings. Retry camera before capturing."))
            }
        } catch {
            adjustmentID = nil
            current.adjusting = false
            queuedAdjustments = PendingAdjustments()
            deferredCapture = nil
            current.capturing = false
            current.message = error.localizedDescription
            publish()
        }
    }

    // MARK: - Library, Photos, Imports & Exports

    func refreshLibrary() {
        fileQueue.async { [weak self] in
            guard let self else { return }
            let records = self.store.reconcileIndex()
            self.enqueue { camera in
                camera.current.library = records
                camera.publish()
            }
        }
    }

    func deleteRecords(_ records: [CaptureRecord]) {
        fileQueue.async { [weak self] in
            guard let self else { return }
            for rec in records {
                GalleryThumbnailCache.shared.remove(key: rec.id.uuidString)
                _ = try? self.store.deleteLocalCapture(rec)
            }
            let remaining = self.store.reconcileIndex()
            var newThumb: UIImage?
            if let newest = remaining.first {
                let url = self.store.resolveURL(relativePath: newest.jpegRelativePath)
                    ?? self.store.resolveURL(relativePath: newest.dngRelativePath)
                if let url, let data = try? Data(contentsOf: url) {
                    newThumb = autoreleasepool { ThumbnailCache.update(from: data) }
                }
            }
            self.enqueue { camera in
                camera.current.library = remaining
                if let last = camera.current.lastCapture, records.contains(where: { $0.id == last.record.captureID }) {
                    camera.current.lastCapture = nil
                }
                camera.current.thumbnail = newThumb
                camera.publish()
            }
        }
    }

    func requestPhotosAccess() {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] _ in
            self?.enqueue { camera in
                camera.current.photosAllowed = CaptureWriter.photosAllowed
                if !camera.current.photosAllowed {
                    camera.current.message = "Photos access is unavailable. Choose Files or allow adding photos in Settings."
                }
                camera.publish()
            }
        }
    }

    func exportLastMetadata() {
        enqueue { camera in
            guard let shot = camera.current.lastCapture else { return }
            camera.fileQueue.async {
                let result = Result { try camera.store.export(shot.record) }
                camera.enqueue { controller in
                    guard controller.current.lastCapture?.record.captureID == shot.record.captureID else { return }
                    switch result {
                    case .success(let url): controller.current.lastCapture?.sidecar = url
                    case .failure(let error): controller.current.message = error.localizedDescription
                    }
                    controller.publish()
                }
            }
        }
    }

    func renderImportedDNG(url: URL, selection: RenderSelection, logJSON: Bool) {
        enqueue { camera in
            guard !camera.current.importingDNG else { return }
            camera.current.importingDNG = true
            camera.current.lastImport = nil
            let engineMode = selection.engine
            let recipe = selection.recipe
            let allowUnqual = camera.current.allowUnqualifiedG31
            let texMode = camera.current.textureNoiseMode
            let decPolicy = camera.current.decodingPolicy
            camera.publish()

            camera.processingQueue.async {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let sourceName = url.lastPathComponent
                let stem = url.deletingPathExtension().lastPathComponent
                let outcome: ImportedRender
                do {
                    let data = try Data(contentsOf: url)
                    // Imported DNGs have unknown lens metadata; explicit native imports retain the existing import policy.
                    let renderCtx = RenderContext(
                        engineMode: engineMode,
                        lensDeviceType: G31QualificationPolicy.wideDeviceType,
                        captureISO: nil,
                        allowUnqualifiedG31: allowUnqual || engineMode.isNative,
                        restrictG4ToWideOnly: false,
                        textureMode: texMode,
                        decodingPolicy: decPolicy
                    )
                    let rendered = try camera.engine.render(dngData: data, recipe: recipe, context: renderCtx)
                    let saved = try camera.store.saveRenderedImport(
                        jpeg: rendered.data,
                        stem: stem,
                        diagnostics: rendered.diagnostics,
                        logJSON: logJSON
                    )
                    let ms = Int((rendered.diagnostics.renderDurationSeconds * 1000).rounded())
                    let engLabel = rendered.diagnostics.renderingEngine ?? "PureRAW"
                    outcome = ImportedRender(
                        sourceName: sourceName,
                        jpegURL: saved.jpeg,
                        diagnosticsURL: saved.diagnostics,
                        diagnostics: rendered.diagnostics,
                        preview: rendered.preview,
                        message: "Rendered \(rendered.diagnostics.outputWidth)×\(rendered.diagnostics.outputHeight) JPEG in \(ms) ms (\(engLabel), decoder \(rendered.diagnostics.decoderVersion)). Saved to Files → Rendered."
                    )
                } catch {
                    outcome = ImportedRender(
                        sourceName: sourceName,
                        jpegURL: nil,
                        diagnosticsURL: nil,
                        diagnostics: nil,
                        preview: nil,
                        message: "Import render failed. \(error.localizedDescription)"
                    )
                }
                camera.enqueue { controller in
                    controller.current.importingDNG = false
                    controller.current.lastImport = outcome
                    controller.publish()
                }
            }
        }
    }

    /// Offline Gallery DNG re-rendering through any G4 or experimental G5A profile(s),
    /// any `TextureNoiseMode`, and explicit `RawDecodingPolicy` with exact live-capture parity.
    func renderOfflineG4(
        dngURL: URL,
        profiles: [ColorProfile],
        textureMode: TextureNoiseMode,
        decodingPolicy: RawDecodingPolicy = .g4Legacy,
        ev: Double = 0.0,
        lensDeviceType: String? = nil,
        captureISO: Double? = nil,
        completion: @escaping (BatchG31Export, UIImage?) -> Void
    ) {
        enqueue { camera in
            guard !camera.current.batchExporting else { return }
            camera.current.batchExporting = true
            camera.current.lastBatchExport = nil
            camera.publish()

            camera.processingQueue.async {
                let accessed = dngURL.startAccessingSecurityScopedResource()
                defer { if accessed { dngURL.stopAccessingSecurityScopedResource() } }
                let start = ProcessInfo.processInfo.systemUptime
                let sourceName = dngURL.lastPathComponent
                let stem = dngURL.deletingPathExtension().lastPathComponent
                let result: BatchG31Export
                var previewImage: UIImage?
                do {
                    let data = try Data(contentsOf: dngURL)
                    let renders = try camera.engine.renderOfflineG4Profiles(
                        dngData: data,
                        profiles: profiles,
                        textureMode: textureMode,
                        decodingPolicy: decodingPolicy,
                        ev: ev,
                        lensDeviceType: lensDeviceType,
                        captureISO: captureISO
                    )
                    let payload = renders.map { ($0.profile, $0.rendered.data, $0.rendered.diagnostics) }
                    let saved = try camera.store.saveOfflineG4Exports(
                        stem: stem,
                        textureMode: textureMode,
                        renders: payload
                    )
                    previewImage = renders.first?.rendered.preview
                    let totalMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
                    let perProfile = renders.map {
                        let d = $0.rendered.diagnostics
                        let ms = Int((d.renderDurationSeconds * 1000).rounded())
                        let cEV = d.radialExposure?.cornerMinusCenterEV.map { String(format: "c-ctr %+.2fEV", $0) } ?? ""
                        let clip = d.outputTelemetry.map { String(format: "any99 %.2f%%", $0.anyChannelClippedPercent) } ?? ""
                        return "\($0.profile.rawValue): \(ms)ms \(cEV) \(clip)".trimmingCharacters(in: .whitespaces)
                    }.joined(separator: " · ")
                    result = BatchG31Export(
                        sourceName: sourceName,
                        shareURLs: saved.jpegURLs + [saved.diagnosticsURL],
                        diagnosticsURL: saved.diagnosticsURL,
                        summary: "Offline (\(decodingPolicy.label), \(textureMode.rawValue)) in \(totalMs) ms — \(perProfile). Saved to Files → Exports.",
                        totalDurationMs: totalMs
                    )
                } catch {
                    result = BatchG31Export(
                        sourceName: sourceName,
                        shareURLs: [],
                        diagnosticsURL: nil,
                        summary: "Offline render failed: \(error.localizedDescription)",
                        totalDurationMs: 0
                    )
                }
                camera.enqueue { controller in
                    controller.current.batchExporting = false
                    controller.current.lastBatchExport = result
                    controller.publish()
                    DispatchQueue.main.async { completion(result, previewImage) }
                }
            }
        }
    }

    /// V0.9.1 controlled 3-way validation on a single DNG:
    /// renders `G4 Legacy`, `G4 Corrected`, and `G5A Corrected` with identical texture mode & EV.
    func renderThreeWayValidation(
        dngURL: URL,
        family: G4Look,
        textureMode: TextureNoiseMode,
        ev: Double = 0.0,
        lensDeviceType: String? = nil,
        captureISO: Double? = nil,
        completion: @escaping (BatchG31Export, UIImage?) -> Void
    ) {
        enqueue { camera in
            guard !camera.current.batchExporting else { return }
            camera.current.batchExporting = true
            camera.current.lastBatchExport = nil
            camera.publish()

            camera.processingQueue.async {
                let accessed = dngURL.startAccessingSecurityScopedResource()
                defer { if accessed { dngURL.stopAccessingSecurityScopedResource() } }
                let start = ProcessInfo.processInfo.systemUptime
                let sourceName = dngURL.lastPathComponent
                let stem = dngURL.deletingPathExtension().lastPathComponent
                let result: BatchG31Export
                var previewImage: UIImage?
                do {
                    let data = try Data(contentsOf: dngURL)
                    let renders = try camera.engine.renderThreeWayValidation(
                        dngData: data,
                        family: family,
                        textureMode: textureMode,
                        ev: ev,
                        lensDeviceType: lensDeviceType,
                        captureISO: captureISO
                    )
                    let payload = renders.map { ($0.label, $0.rendered.data, $0.rendered.diagnostics) }
                    let saved = try camera.store.saveLabeledValidationExports(
                        stem: stem,
                        batchTag: "V091-3Way-\(family.rawValue)",
                        renders: payload
                    )
                    previewImage = renders.last?.rendered.preview
                    let totalMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
                    let lines = renders.map { item -> String in
                        let d = item.rendered.diagnostics
                        let yS1 = d.decodedPreTextureMeanLinearY.map { String(format: "S1=%.3f", $0) } ?? ""
                        let cEV = d.radialExposure?.cornerMinusCenterEV.map { String(format: "c-ctr=%+.2fEV", $0) } ?? ""
                        let noise = d.outputTelemetry.map { String(format: "cNoise=%.4f/%.4f", $0.cornerLumaNoiseSD, $0.cornerChromaNoiseSD) } ?? ""
                        let clip = d.outputTelemetry.map { String(format: "any99=%.2f%%", $0.anyChannelClippedPercent) } ?? ""
                        return "\(item.label): \(yS1) \(cEV) \(noise) \(clip)"
                    }.joined(separator: "\n")
                    result = BatchG31Export(
                        sourceName: sourceName,
                        shareURLs: saved.jpegURLs + [saved.diagnosticsURL],
                        diagnosticsURL: saved.diagnosticsURL,
                        summary: "3-Way V0.9.1 (\(family.rawValue), \(textureMode.rawValue)) in \(totalMs) ms:\n\(lines)",
                        totalDurationMs: totalMs
                    )
                } catch {
                    result = BatchG31Export(
                        sourceName: sourceName,
                        shareURLs: [],
                        diagnosticsURL: nil,
                        summary: "3-Way comparison failed: \(error.localizedDescription)",
                        totalDurationMs: 0
                    )
                }
                camera.enqueue { controller in
                    controller.current.batchExporting = false
                    controller.current.lastBatchExport = result
                    controller.publish()
                    DispatchQueue.main.async { completion(result, previewImage) }
                }
            }
        }
    }

    /// Renders a single original DNG through all four frozen G3.1 profiles (V2 Neutral, Documentary, Classic, Character)
    /// without modifying the source DNG, saving all 4 JPEGs + combined diagnostics JSON for easy side-by-side sharing.
    func renderAllFourG31Profiles(
        dngURL: URL,
        ev: Double = 0.0,
        lensDeviceType: String? = nil,
        captureISO: Double? = nil,
        completion: ((BatchG31Export) -> Void)? = nil
    ) {
        enqueue { camera in
            guard !camera.current.batchExporting else { return }
            camera.current.batchExporting = true
            camera.current.lastBatchExport = nil
            camera.publish()

            camera.processingQueue.async {
                let accessed = dngURL.startAccessingSecurityScopedResource()
                defer { if accessed { dngURL.stopAccessingSecurityScopedResource() } }
                let start = ProcessInfo.processInfo.systemUptime
                let sourceName = dngURL.lastPathComponent
                let stem = dngURL.deletingPathExtension().lastPathComponent
                let result: BatchG31Export
                do {
                    let data = try Data(contentsOf: dngURL)
                    let renders = try camera.engine.renderAllFourG31Profiles(
                        dngData: data,
                        ev: ev,
                        lensDeviceType: lensDeviceType,
                        captureISO: captureISO
                    )
                    let payload = renders.map { ($0.profile, $0.rendered.data, $0.rendered.diagnostics) }
                    let saved = try camera.store.saveBatchG31Exports(stem: stem, renders: payload)
                    let totalMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
                    let perProfile = renders.map {
                        "\($0.profile.shortName): \(Int(($0.rendered.diagnostics.renderDurationSeconds * 1000).rounded()))ms"
                    }.joined(separator: " · ")
                    result = BatchG31Export(
                        sourceName: sourceName,
                        shareURLs: saved.jpegURLs + [saved.diagnosticsURL],
                        diagnosticsURL: saved.diagnosticsURL,
                        summary: "Rendered all 4 G3.1 profiles in \(totalMs) ms (\(perProfile)). Saved to Files → Exports.",
                        totalDurationMs: totalMs
                    )
                } catch {
                    result = BatchG31Export(
                        sourceName: sourceName,
                        shareURLs: [],
                        diagnosticsURL: nil,
                        summary: "4-profile G3.1 render failed: \(error.localizedDescription)",
                        totalDurationMs: 0
                    )
                }
                camera.enqueue { controller in
                    controller.current.batchExporting = false
                    controller.current.lastBatchExport = result
                    controller.publish()
                    if let completion {
                        DispatchQueue.main.async { completion(result) }
                    }
                }
            }
        }
    }

    func exportCapabilities() {
        enqueue { camera in
            guard !camera.current.exporting else { return }
            camera.current.exporting = true
            camera.current.lastReport = nil
            camera.publish()
            let report = CapabilityReport(
                exportedAt: Date(),
                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
                selectedLensID: camera.current.selected?.lens.id,
                discoveredLenses: camera.current.lenses,
                measurements: camera.current.lenses.compactMap { camera.history[$0.id] }
            )
            camera.fileQueue.async {
                let result = Result { try camera.store.save(report: report) }
                camera.enqueue { controller in
                    controller.current.exporting = false
                    switch result {
                    case .success(let url):
                        controller.current.lastReport = url
                        controller.current.message = "Saved capabilities to Files."
                    case .failure(let error):
                        controller.current.message = "Could not export capabilities. \(error.localizedDescription)"
                    }
                    controller.publish()
                }
            }
        }
    }
}
