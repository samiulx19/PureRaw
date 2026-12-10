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

struct CameraState {
    var phase: CameraPhase = .checking
    var mode: CameraMode = .auto
    var lenses: [Lens] = []
    var completedDiscovery = false
    var selected: LensCapabilities?
    var capturing = false
    var timerState: TimerState = .idle
    var aeafLocked = false
    var shutterFlashID = UUID()
    var processingCount = 0
    var thermalConstrained = false
    var thermalNotice: String?
    var importingDNG = false
    var lastImport: ImportedRender?
    var exporting = false
    var lastCapture: SavedShot?
    var thumbnail: UIImage?
    var adjusting = false
    var photosAllowed = false
    var histogram: HistogramFeed?
    var lastReport: URL?
    var message: String?

    var isProcessing: Bool { processingCount > 0 || importingDNG }

    var canCapture: Bool {
        let limit = thermalConstrained ? 1 : 2
        return phase == .running && !capturing && processingCount < limit && selected?.bayerDNGFormats.isEmpty == false
    }

    var canSelectLens: Bool {
        guard !capturing && !timerState.isCounting else { return false }
        switch phase {
        case .running, .failed: return true
        default: return false
        }
    }
}

final class CameraController: ObservableObject {
    let session = AVCaptureSession()
    let readout = Readout()
    @Published private(set) var state = CameraState()

    private let queue = DispatchQueue(label: "org.pureraw.camera.session", qos: .userInitiated)
    private let fileQueue = DispatchQueue(label: "org.pureraw.camera.files", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "org.pureraw.camera.processing", qos: .userInitiated)
    private let photos = AVCapturePhotoOutput()
    private let engine = RawEngine()
    private let store: CaptureStore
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
    private var adjustmentID: UUID?
    private var queuedAdjustments = PendingAdjustments()
    private var manualTargets = ManualTargets()
    private var deferredCapture: (lensID: String, options: SaveOptions)?
    private var queueGate = CaptureQueueGate()
    private var wantsHistogram = false
    private var persistedLensType: String?

    private enum PrefKey {
        static let mode = "cameraMode"
        static let lensType = "lastLensDeviceType"
        static let histogram = "showHistogram"
        static let manualISO = "persistedManualISO"
        static let manualSeconds = "persistedManualSeconds"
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
        persistedLensType = defaults.string(forKey: PrefKey.lensType)
        wantsHistogram = defaults.bool(forKey: PrefKey.histogram)
        let savedISO = defaults.object(forKey: PrefKey.manualISO) as? Double
        let savedSec = defaults.object(forKey: PrefKey.manualSeconds) as? Double
        let savedK = defaults.object(forKey: PrefKey.manualKelvin) as? Double
        manualTargets = ManualTargets(iso: savedISO, seconds: savedSec, focus: nil, kelvin: savedK)
        updateThermalState()
        state = current

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                            object: nil, queue: nil) { [weak self] _ in
            self?.enqueue { camera in
                camera.updateThermalState()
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
            let cached = ThumbnailCache.load()
            self?.enqueue { camera in
                if camera.current.lastCapture == nil {
                    camera.current.thumbnail = cached
                    camera.publish()
                }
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

    private func updateThermalState() {
        let thermal = ProcessInfo.processInfo.thermalState
        current.thermalConstrained = (thermal == .serious || thermal == .critical)
        switch thermal {
        case .serious: current.thermalNotice = "Device warm — limiting concurrent RAW processing."
        case .critical: current.thermalNotice = "High device temperature — let iPhone cool between shots."
        default: current.thermalNotice = nil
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
                camera.resume()
            } else {
                if camera.session.isRunning { camera.session.stopRunning() }
                camera.setPhase(.paused)
            }
        }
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
            // A foreground return can precede the terminal callback from an interrupted shot.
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
            detachHistogram()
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
            current.message = nil
            current.aeafLocked = false
            persistedLensType = lens.deviceType
            UserDefaults.standard.set(lens.deviceType, forKey: PrefKey.lensType)
            if wantsHistogram { attachHistogram(device) }
            refresh(lens, device: device, probe: probe)
            setPhase(.running)
            if current.mode == .manual, let limits = current.selected?.controls {
                let readings = DeviceControls.read(device)
                let prefs = CameraPreferences(
                    persistedManualISO: manualTargets.iso,
                    persistedManualSeconds: manualTargets.seconds,
                    persistedManualKelvin: manualTargets.kelvin
                )
                manualTargets = prefs.clampedManualTargets(for: limits, fallback: readings)
                enqueueAdjustment(.setMode(.manual), lensID: lens.id)
            } else {
                sampleControls()
            }
        } catch {
            // configure restores the old input when a switch fails. Keep that lens usable.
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
        if let connection = photos.connection(with: .video), connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
    }

    private func refresh(_ lens: Lens, device: AVCaptureDevice, probe: VideoProbe) {
        var measurement = CapabilityReader.measure(device: device, lens: lens, output: photos, videoProbe: probe)
        measurement.controls = DeviceControls.limits(device)
        current.selected = measurement
        history[lens.id] = measurement
    }

    func startCapture(lensID: String, options: SaveOptions, timer: SelfTimerOption) {
        enqueue { camera in
            guard camera.foreground, camera.current.canCapture, camera.pending == nil,
                  camera.current.selected?.lens.id == lensID else { return }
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

    func capture(lensID: String, options: SaveOptions) {
        startCapture(lensID: lensID, options: options, timer: .off)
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
        guard photos.connection(with: .video)?.isActive == true else {
            current.capturing = false
            setPhase(.failed("The photo connection is inactive. Retry to reopen the camera."))
            return
        }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: type, rawFileType: .dng,
                                              processedFormat: nil, processedFileType: nil)
        settings.photoQualityPrioritization = .speed
        let delegate = RAWPhotoDelegate(requestID: settings.uniqueID, format: type, lens: selected.lens,
                                        readings: DeviceControls.read(device), workQueue: fileQueue) { [weak self] result in
            self?.enqueue { camera in
                camera.pending = nil
                camera.current.capturing = false
                if camera.foreground, camera.current.phase == .paused || camera.current.phase == .interrupted {
                    camera.resume()
                }
                switch result {
                case .success(let raw):
                    camera.queueGate.begin()
                    camera.current.processingCount = camera.queueGate.inFlight
                    camera.processingQueue.async {
                        let outcome = CaptureWriter.processAndSave(raw, options: options, engine: camera.engine, store: camera.store)
                        camera.enqueue { controller in
                            controller.queueGate.end()
                            controller.current.processingCount = controller.queueGate.inFlight
                            controller.current.lastCapture = outcome.shot
                            controller.current.thumbnail = outcome.thumbnail
                            controller.current.message = outcome.shot.message
                            controller.publish()
                        }
                    }
                case .failure(let error):
                    camera.current.message = "Capture failed. \(error.localizedDescription)"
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

    func setMode(_ mode: CameraMode, lensID: String) {
        enqueue { camera in
            guard camera.foreground, camera.current.phase == .running, camera.pending == nil,
                  camera.current.selected?.lens.id == lensID,
                  camera.current.mode != mode else { return }
            camera.current.mode = mode
            camera.current.aeafLocked = false
            UserDefaults.standard.set(mode.rawValue, forKey: PrefKey.mode)
            if mode == .manual, let device = camera.input?.device, let limits = camera.current.selected?.controls {
                camera.manualTargets = ManualTargets.seeded(from: DeviceControls.read(device), limits: limits)
                camera.persistManualTargets()
            }
            camera.publish()
            camera.enqueueAdjustment(.setMode(mode), lensID: lensID)
        }
    }

    private func persistManualTargets() {
        let defaults = UserDefaults.standard
        if let iso = manualTargets.iso { defaults.set(iso, forKey: PrefKey.manualISO) }
        if let sec = manualTargets.seconds { defaults.set(sec, forKey: PrefKey.manualSeconds) }
        if let k = manualTargets.kelvin { defaults.set(k, forKey: PrefKey.manualKelvin) }
    }

    func adjust(_ command: ControlCommand, lensID: String) {
        enqueue { camera in
            camera.enqueueAdjustment(command, lensID: lensID)
        }
    }

    private func enqueueAdjustment(_ command: ControlCommand, lensID: String) {
        guard foreground, current.phase == .running, pending == nil,
              current.selected?.lens.id == lensID,
              let limits = current.selected?.controls, let device = input?.device else { return }

        // Track user's intended targets separately from confirmed hardware readbacks.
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
        if adjustmentID == nil {
            drainAdjustments(lensID: lensID)
        }
    }

    private func drainAdjustments(lensID: String) {
        guard foreground, current.phase == .running, pending == nil,
              current.selected?.lens.id == lensID,
              let limits = current.selected?.controls, let device = input?.device else {
            queuedAdjustments = PendingAdjustments()
            if let deferred = deferredCapture {
                deferredCapture = nil
                current.capturing = false
                publish()
                _ = deferred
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
            try DeviceControls.apply(batch, targets: manualTargets, device: device, limits: limits, callbackQueue: queue) { [weak self] in
                guard let self, self.adjustmentID == token else { return }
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

    private func detachHistogram() {
        current.histogram?.detach(from: session)
        current.histogram = nil
    }

    private func attachHistogram(_ device: AVCaptureDevice) {
        do {
            let feed = HistogramFeed()
            try feed.attach(to: session, device: device, photos: photos)
            current.histogram = feed
        } catch {
            wantsHistogram = false
            current.message = error.localizedDescription
        }
    }

    func toggleHistogram(lensID: String) {
        setHistogramEnabled(state.histogram == nil, lensID: lensID)
    }

    func setHistogramEnabled(_ enabled: Bool, lensID: String?) {
        enqueue { camera in
            camera.wantsHistogram = enabled
            UserDefaults.standard.set(enabled, forKey: PrefKey.histogram)
            guard camera.current.phase == .running, camera.current.canSelectLens,
                  let selected = camera.current.selected,
                  (lensID == nil || selected.lens.id == lensID),
                  let device = camera.input?.device else {
                camera.publish()
                return
            }
            camera.current.message = nil
            if enabled {
                if camera.current.histogram == nil { camera.attachHistogram(device) }
            } else {
                camera.detachHistogram()
            }
            camera.refresh(selected.lens, device: device, probe: selected.videoProbe)
            camera.publish()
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

    func renderImportedDNG(url: URL, recipe: ProcessingRecipe, logJSON: Bool) {
        enqueue { camera in
            guard !camera.current.importingDNG else { return }
            camera.current.importingDNG = true
            camera.current.lastImport = nil
            camera.publish()

            camera.processingQueue.async {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let sourceName = url.lastPathComponent
                let stem = url.deletingPathExtension().lastPathComponent
                let outcome: ImportedRender
                do {
                    let data = try Data(contentsOf: url)
                    let rendered = try camera.engine.render(dngData: data, recipe: recipe)
                    let saved = try camera.store.saveRenderedImport(
                        jpeg: rendered.data,
                        stem: stem,
                        diagnostics: rendered.diagnostics,
                        logJSON: logJSON
                    )
                    let ms = Int((rendered.diagnostics.renderDurationSeconds * 1000).rounded())
                    outcome = ImportedRender(
                        sourceName: sourceName,
                        jpegURL: saved.jpeg,
                        diagnosticsURL: saved.diagnostics,
                        diagnostics: rendered.diagnostics,
                        preview: rendered.preview,
                        message: "Rendered \(rendered.diagnostics.outputWidth)×\(rendered.diagnostics.outputHeight) JPEG in \(ms) ms (decoder \(rendered.diagnostics.decoderVersion)). Saved to Files → Rendered."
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
