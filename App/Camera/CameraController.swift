import AVFoundation
import Combine

enum CameraPhase: Equatable {
    case checking, needsPermission, denied, restricted, configuring, running, interrupted, paused
    case failed(String)
}

struct CameraState {
    var phase: CameraPhase = .checking
    var lenses: [Lens] = []
    var completedDiscovery = false
    var selected: LensCapabilities?
    var capturing = false
    var exporting = false
    var lastCapture: SavedCapture?
    var lastReport: URL?
    var message: String?

    var canCapture: Bool {
        phase == .running && !capturing && selected?.bayerDNGFormats.isEmpty == false
    }

    var canSelectLens: Bool {
        guard !capturing else { return false }
        switch phase {
        case .running, .failed: return true
        default: return false
        }
    }
}

final class CameraController: ObservableObject {
    let session = AVCaptureSession()
    @Published private(set) var state = CameraState()

    private let queue = DispatchQueue(label: "org.pureraw.camera.session", qos: .userInitiated)
    private let fileQueue = DispatchQueue(label: "org.pureraw.camera.files", qos: .userInitiated)
    private let photos = AVCapturePhotoOutput()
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

    init() {
        let fm = FileManager.default
        store = CaptureStore(documents: fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
                             stagingRoot: fm.temporaryDirectory)
        let center = NotificationCenter.default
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

    private func setPhase(_ phase: CameraPhase) {
        current.phase = phase
        publish()
    }

    func setActive(_ active: Bool) {
        enqueue { camera in
            camera.foreground = active
            if active {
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
            guard let lens = current.selected?.lens ?? current.lenses.first(where: {
                $0.deviceType == AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue
            }) ?? current.lenses.first else {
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
            refresh(lens, device: device, probe: probe)
            current.message = nil
            setPhase(.running)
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
        let measurement = CapabilityReader.measure(device: device, lens: lens, output: photos, videoProbe: probe)
        current.selected = measurement
        history[lens.id] = measurement
    }

    func capture(lensID: String) {
        enqueue { camera in camera.takePhoto(lensID: lensID) }
    }

    private func takePhoto(lensID: String) {
        guard foreground, current.phase == .running, pending == nil, session.isRunning, !session.isInterrupted,
              let selected = current.selected, selected.lens.id == lensID, let device = input?.device else { return }
        refresh(selected.lens, device: device, probe: selected.videoProbe)
        guard let type = current.selected?.bayerDNGFormats.first?.code else {
            current.message = "Bayer DNG is unavailable on this lens."
            publish()
            return
        }
        guard photos.connection(with: .video)?.isActive == true else {
            setPhase(.failed("The photo connection is inactive. Retry to reopen the camera."))
            return
        }
        let settings = AVCapturePhotoSettings(rawPixelFormatType: type, rawFileType: .dng,
                                              processedFormat: nil, processedFileType: nil)
        settings.photoQualityPrioritization = .speed
        let delegate = RAWPhotoDelegate(requestID: settings.uniqueID, format: type, lens: selected.lens,
                                        store: store, workQueue: fileQueue) { [weak self] result in
            self?.enqueue { camera in
                camera.pending = nil
                camera.current.capturing = false
                if camera.foreground, camera.current.phase == .paused || camera.current.phase == .interrupted {
                    camera.resume()
                }
                switch result {
                case .success(let files):
                    camera.current.lastCapture = files
                    camera.current.message = "Saved DNG and metadata to Files."
                case .failure(let error):
                    camera.current.message = "Capture failed. \(error.localizedDescription)"
                }
                camera.publish()
            }
        }
        pending = delegate
        current.capturing = true
        current.message = nil
        publish()
        photos.capturePhoto(with: settings, delegate: delegate)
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
