import SwiftUI
import UIKit
import CoreVideo

enum CameraStyle {
    static let accent = Color(red: 0.88, green: 0.72, blue: 0.44)
    static let panel = Color(red: 0.05, green: 0.055, blue: 0.06)

    static func iso(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(0...1))) ?? "—"
    }

    static func exposure(_ seconds: Double?) -> String {
        ShutterSpeedScale.format(seconds)
    }
}

private struct MonitorBadge: View {
    @ObservedObject var readout: Readout
    let policy: MonitorPolicy
    let format: CaptureFormat
    let selection: RenderSelection

    var body: some View {
        switch policy.mode(format: format, selection: selection, iso: readout.values?.iso) {
        case .flat: Text("METAL · FLAT")
        case .native: Text("METAL · EST.")
        case .legacy: Text(selection.engine.isNative ? "V1 FALLBACK · EST." : "V1 · EST.")
        }
    }
}

struct CameraView: View {
    @ObservedObject var camera: CameraController
    @ObservedObject private var analyzer: PreviewAnalyzer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showSettings = false
    @State private var showGallery = false
    @State private var showQuickTools = false
    @State private var shutterFlash = false
    @GestureState private var holdingJPEG = false
    @State private var interfaceOrientation: UIInterfaceOrientation = .portrait
    @State private var evDragStartBias: Double?
    @State private var evDragHUD: Double?
    @State private var lastEVSend: TimeInterval = 0

    @AppStorage("storageDestination") private var destination: StorageDestination = .files
    @AppStorage("captureFormat") private var captureFormat: CaptureFormat = .rawAndJPEG
    private var colorProfile: ColorProfile { camera.rendering.profile }
    @AppStorage("logCaptureJSON") private var logJSON = true
    @AppStorage("compositionGuide") private var guide: CompositionGuide = .none
    @AppStorage("histogramMode") private var histogramMode: HistogramMode = .off
    @AppStorage("peakingColor") private var peakingColor: PeakingColor = .off
    @AppStorage("peakingSensitivity") private var peakingSensitivity: Double = 0.5
    @AppStorage("zebraThreshold") private var zebraThreshold: ZebraThreshold = .off
    @AppStorage("shadowWarning") private var shadowWarning = false
    @AppStorage("electronicLevel") private var levelEnabled = false
    @AppStorage("selfTimer") private var selfTimer: SelfTimerOption = .off
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("hardwareShutterEnabled") private var hardwareShutterEnabled = true
    @AppStorage("hideStatusBar") private var hideStatusBar = false

    init(camera: CameraController) {
        self.camera = camera
        self.analyzer = camera.analyzer
    }

    private var state: CameraState { camera.state }
    private var canShoot: Bool {
        state.canCapture && (!destination.includesPhotos || state.photosAllowed)
    }
    private var currentSaveOptions: SaveOptions {
        SaveOptions(destination: destination, format: captureFormat, selection: camera.rendering, logJSON: logJSON)
    }
    private var currentAnalysisSettings: AnalysisSettings {
        AnalysisSettings(
            histogramMode: histogramMode,
            peakingColor: peakingColor,
            peakingSensitivity: peakingSensitivity,
            zebraThreshold: zebraThreshold,
            shadowWarning: shadowWarning,
            highlightPriorityActive: state.mode == .auto && state.exposureStrategy == .highlightPriority,
            balancedRAWActive: state.mode == .auto && state.exposureStrategy == .balancedRAW,
            metalPreviewActive: state.previewMode == .exposureAwareMetal
        )
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                CameraStyle.panel.ignoresSafeArea()

                HardwareShutterHost(enabled: hardwareShutterEnabled && state.phase == .running) {
                    fireShutter()
                }
                .frame(width: 0, height: 0)

                if isLandscape {
                    HStack(spacing: 0) {
                        landscapeLeftRail
                        VStack(spacing: 0) {
                            viewfinderStack
                            if let caps = state.selected, let limits = caps.controls, state.phase == .running {
                                ControlStrip(
                                    readout: camera.readout,
                                    mode: state.mode, userBiasEV: state.userBiasEV,
                                    limits: limits,
                                    hapticsEnabled: hapticsEnabled,
                                    onModeChange: { camera.setMode($0, lensID: caps.lens.id) },
                                    onMatchMeter: { camera.matchManualToMeter(lensID: caps.lens.id) },
                                    apply: { camera.adjust($0, lensID: caps.lens.id) }
                                )
                                .id(caps.lens.id)
                                .disabled(state.capturing || state.timerState.isCounting || state.intervalState.isRunning)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                            }
                        }
                        landscapeRightRail
                    }
                } else {
                    VStack(spacing: 0) {
                        portraitTopToolbar
                        viewfinderStack
                        portraitBottomDeck
                    }
                }
            }
            .onChange(of: geo.size) { _ in syncOrientation() }
        }
        .statusBarHidden(hideStatusBar)
        .tint(CameraStyle.accent)
        .onAppear {
            syncOrientation()
            camera.setActive(scenePhase == .active)
            camera.updateAnalysis(currentAnalysisSettings)
            camera.levelMonitor.hapticsEnabled = hapticsEnabled
            camera.levelMonitor.setActive(scenePhase == .active, levelEnabled: levelEnabled)
        }
        .onDisappear { camera.levelMonitor.setActive(false, levelEnabled: false) }
        .onChange(of: scenePhase) { phase in
            if phase == .active { syncOrientation() }
            camera.setActive(phase == .active)
            camera.levelMonitor.setActive(phase == .active, levelEnabled: levelEnabled)
        }
        .onChange(of: currentAnalysisSettings) { updated in
            camera.updateAnalysis(updated)
        }
        .onChange(of: levelEnabled) { enabled in
            camera.levelMonitor.setActive(scenePhase == .active, levelEnabled: enabled)
        }
        .onChange(of: hapticsEnabled) { enabled in
            camera.levelMonitor.hapticsEnabled = enabled
        }
        .onChange(of: state.shutterFlashID) { _ in triggerShutterBlink() }
        .sheet(isPresented: $showSettings) { SettingsView(camera: camera) }
        .sheet(isPresented: $showQuickTools) {
            QuickToolsSheet(
                camera: camera,
                peakingColor: $peakingColor,
                peakingSensitivity: $peakingSensitivity,
                zebraThreshold: $zebraThreshold,
                shadowWarning: $shadowWarning,
                histogramMode: $histogramMode,
                levelEnabled: $levelEnabled,
                guide: $guide,
                selfTimer: $selfTimer,
                captureOptions: currentSaveOptions,
                activeLensID: state.selected?.lens.id
            )
        }
        .fullScreenCover(isPresented: $showGallery) {
            GalleryView(camera: camera)
        }
    }

    // MARK: - Viewfinder

    private var monitorPolicy: MonitorPolicy {
        MonitorPolicy(lensDeviceType: state.selected?.lens.deviceType,
                      allowUnqualified: state.allowUnqualifiedG31, wideOnly: state.restrictG4ToWideOnly)
    }

    private var viewfinderStack: some View {
        ZStack {
            if state.previewMode == .exposureAwareMetal && state.phase == .running {
                MetalCameraPreview(
                    analyzer: analyzer,
                    selection: camera.rendering,
                    format: captureFormat,
                    policy: monitorPolicy,
                    failure: { [weak camera] in camera?.setPreviewMode(.standardISP) },
                    guide: guide,
                    overlayImage: analyzer.overlayImage,
                    interfaceOrientation: interfaceOrientation,
                    hapticsEnabled: hapticsEnabled,
                    focusPoint: tapAction,
                    lockPoint: lockAction,
                    verticalEVDrag: verticalEVAction
                )
                .accessibilityLabel("PureRAW Metal live camera preview")
            } else {
                CameraPreview(
                    session: camera.session,
                    guide: state.phase == .running ? guide : .none,
                    overlayImage: state.phase == .running ? analyzer.overlayImage : nil,
                    interfaceOrientation: interfaceOrientation,
                    hapticsEnabled: hapticsEnabled,
                    focusPoint: tapAction,
                    lockPoint: lockAction,
                    verticalEVDrag: verticalEVAction
                )
                .accessibilityLabel("Live camera preview")
            }

            if shutterFlash {
                Color.black.opacity(0.65).allowsHitTesting(false)
            }

            if levelEnabled && state.phase == .running {
                ElectronicLevelView(monitor: camera.levelMonitor)
            }

            // Top HUD badges: AE/AF lock, Highlight Priority, Intervalometer, Histogram
            VStack {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 5) {
                        if state.aeafLocked && state.phase == .running {
                            Button {
                                if let id = state.selected?.lens.id {
                                    camera.adjust(.unlockAEAF, lensID: id)
                                    if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                                }
                            } label: {
                                Label(state.mode == .manual ? "AF LOCK" : "AE/AF LOCK", systemImage: "lock.fill")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 9).padding(.vertical, 4)
                                    .background(CameraStyle.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if state.previewMode == .exposureAwareMetal && state.phase == .running {
                            MonitorBadge(readout: camera.readout, policy: monitorPolicy,
                                         format: captureFormat, selection: camera.rendering)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(CameraStyle.accent)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(.black.opacity(0.68), in: Capsule())
                        }

                        if state.mode == .auto && state.phase == .running &&
                           (state.exposureStrategy == .highlightPriority ||
                            abs(state.highlightOffsetEV) >= 0.05) {
                            Text(String(format: "%@ %+.2f EV", state.exposureStrategy.shortLabel, state.highlightOffsetEV))
                                .font(.caption2.monospacedDigit().weight(.bold))
                                .foregroundStyle(CameraStyle.accent)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(.black.opacity(0.62), in: Capsule())
                        }

                        if state.intervalState.isRunning {
                            HStack(spacing: 6) {
                                Circle().fill(.red).frame(width: 7, height: 7)
                                let targetStr = state.intervalState.targetFrames.map { "/\($0)" } ?? ""
                                if state.intervalState.initialDelayRemaining > 0 {
                                    Text("INT start \(state.intervalState.initialDelayRemaining)s")
                                } else {
                                    Text(String(format: "INT %d%@ · %.1fs", state.intervalState.capturedFrames, targetStr, state.intervalState.effectiveInterval))
                                }
                            }
                            .font(.caption2.monospacedDigit().weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(.black.opacity(0.70), in: Capsule())
                        }
                    }

                    Spacer()

                    if histogramMode.isEnabled && state.analysisActive && state.phase == .running {
                        VStack(alignment: .trailing, spacing: 3) {
                            HistogramView(analyzer: analyzer, mode: histogramMode)
                            if let t = analyzer.telemetry {
                                Text(String(format: "p50 %d%% · HL %d%%",
                                            Int((t.p50Luma * 100).rounded()),
                                            Int((t.highlightFraction * 100).rounded())))
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }
                }
                .padding(10)

                Spacer()

                if let ev = evDragHUD {
                    Text(String(format: "EV %+.1f", ev))
                        .font(.subheadline.monospacedDigit().weight(.bold))
                        .foregroundStyle(CameraStyle.accent)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(.bottom, 12)
                }
            }

            if state.phase == .running, !state.intervalState.isRunning,
               case .idle = state.timerState, let shot = state.lastCapture, let proof = shot.reviewJPEG {
                if holdingJPEG {
                    Color.black
                    Image(uiImage: proof).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("Last developed JPEG")
                }
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(holdingJPEG ? "LAST JPEG" : "HOLD · JPEG")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(holdingJPEG ? .white : CameraStyle.accent)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.black.opacity(0.68), in: Capsule())
                            .frame(minWidth: 96, minHeight: 44)
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).updating($holdingJPEG) { _, held, _ in
                                held = true
                            })
                            .accessibilityLabel("Hold to compare the last developed JPEG to the live preview")
                    }
                }
                .padding(.trailing, 6)
            }

            if case .counting(let remaining) = state.timerState {
                VStack(spacing: 14) {
                    Text("\(remaining)")
                        .font(.system(size: 76, weight: .light, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.7), radius: 8)
                    Button("Cancel") {
                        camera.cancelTimer()
                        if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(.black.opacity(0.65), in: Capsule())
                    .buttonStyle(.plain)
                }
            }

            if state.phase != .running {
                ZStack {
                    Color.black
                    statusView.padding(24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    // MARK: - Portrait Chrome

    private var portraitTopToolbar: some View {
        HStack(spacing: 10) {
            formatButton
            timerButton
            if state.isProcessing { developingPill }
            Spacer()
            quickToolsButton
            settingsButton
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var portraitBottomDeck: some View {
        VStack(spacing: 6) {
            lensSelectorRow
                .padding(.top, 4)

            if let caps = state.selected, let limits = caps.controls, state.phase == .running {
                ControlStrip(
                    readout: camera.readout,
                    mode: state.mode, userBiasEV: state.userBiasEV,
                    limits: limits,
                    hapticsEnabled: hapticsEnabled,
                    onModeChange: { camera.setMode($0, lensID: caps.lens.id) },
                    onMatchMeter: { camera.matchManualToMeter(lensID: caps.lens.id) },
                    apply: { camera.adjust($0, lensID: caps.lens.id) }
                )
                .id(caps.lens.id)
                .disabled(state.capturing || state.timerState.isCounting || state.intervalState.isRunning)
            }

            if let note = statusMessage {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            ZStack {
                HStack {
                    thumbnailButton
                    Spacer()
                    profileMenu
                }
                shutterButton
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    // MARK: - Landscape Chrome

    private var landscapeLeftRail: some View {
        VStack(spacing: 14) {
            formatButton
            timerButton
            quickToolsButton
            if state.isProcessing {
                ProgressView().scaleEffect(0.75).tint(CameraStyle.accent)
            }
            Spacer()
            settingsButton
        }
        .buttonStyle(.plain)
        .padding(.vertical, 14)
        .frame(width: 62)
    }

    private var landscapeRightRail: some View {
        VStack(spacing: 12) {
            profileMenu
            Spacer()
            VStack(spacing: 8) {
                ForEach(state.lenses) { lens in
                    lensCircleButton(lens)
                }
            }
            .disabled(!state.canSelectLens)
            Spacer()
            shutterButton
            Spacer()
            thumbnailButton
        }
        .buttonStyle(.plain)
        .padding(.vertical, 12)
        .frame(width: 92)
    }

    // MARK: - Shared Controls

    private var formatButton: some View {
        Button {
            let all = CaptureFormat.allCases
            if let idx = all.firstIndex(of: captureFormat) {
                captureFormat = all[(idx + 1) % all.count]
                if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
            }
        } label: {
            Text(captureFormat.rawValue)
                .font(.caption2.weight(.bold))
                .foregroundStyle(CameraStyle.accent)
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color.white.opacity(0.09), in: Capsule())
        }
        .accessibilityLabel("Capture format, \(captureFormat.rawValue)")
    }

    private var timerButton: some View {
        Button {
            selfTimer = selfTimer.next
            if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "timer")
                if selfTimer != .off {
                    Text(selfTimer.label).font(.caption2.weight(.bold))
                }
            }
            .foregroundStyle(selfTimer != .off ? CameraStyle.accent : .white.opacity(0.85))
            .frame(minWidth: 32, minHeight: 32)
        }
        .accessibilityLabel("Self timer, \(selfTimer.label)")
    }

    private var developingPill: some View {
        HStack(spacing: 5) {
            ProgressView().scaleEffect(0.7)
            Text("Developing").font(.caption2.weight(.semibold)).foregroundStyle(CameraStyle.accent)
        }
        .padding(.horizontal, 8).frame(height: 24)
        .background(Color.white.opacity(0.07), in: Capsule())
    }

    private var hasActiveProTools: Bool {
        peakingColor.isEnabled || zebraThreshold.isEnabled || shadowWarning ||
        histogramMode.isEnabled || levelEnabled || guide != .none ||
        state.exposureStrategy != .standard || state.previewMode == .exposureAwareMetal ||
        state.intervalState.isRunning
    }

    private var quickToolsButton: some View {
        Button { showQuickTools = true } label: {
            Image(systemName: "slider.horizontal.3")
                .foregroundStyle(hasActiveProTools ? CameraStyle.accent : .white.opacity(0.88))
                .frame(width: 34, height: 34)
                .background(hasActiveProTools ? Color.white.opacity(0.09) : .clear, in: Circle())
        }
        .accessibilityLabel("Pro viewfinder tools and intervalometer")
    }

    private var settingsButton: some View {
        Button { showSettings = true } label: {
            Image(systemName: "gearshape")
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel("Camera settings and diagnostics")
    }

    private var lensSelectorRow: some View {
        HStack(spacing: 10) {
            ForEach(state.lenses) { lens in lensCircleButton(lens) }
        }
        .buttonStyle(.plain)
        .disabled(!state.canSelectLens)
    }

    private func lensCircleButton(_ lens: Lens) -> some View {
        let active = state.selected?.lens.id == lens.id
        return Button {
            if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
            camera.select(lens)
        } label: {
            Text(lens.focalLengthLabel)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(active ? CameraStyle.accent : .white.opacity(0.85))
                .frame(width: 38, height: 38)
                .background(active ? Color.white.opacity(0.14) : Color.white.opacity(0.05), in: Circle())
                .overlay(Circle().strokeBorder(active ? CameraStyle.accent : .clear, lineWidth: 1.2))
        }
        .accessibilityLabel("\(lens.name) lens, \(lens.focalLengthLabel)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var thumbnailButton: some View {
        Button { showGallery = true } label: {
            if let image = state.thumbnail {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
            } else {
                Image(systemName: "photo.stack")
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: 46, height: 46)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .accessibilityLabel("Open PureRAW capture library")
    }

    private var profileMenu: some View {
        let activeBadge = camera.rendering.engine.shortLabel
        return Menu {
            Section("Signature G5 (Metal)") {
                ForEach(ColorProfile.g5Family) { profile in profileMenuItem(.profile(profile)) }
            }
            Section("Signature G4 (Native Metal)") {
                ForEach(ColorProfile.g4Family) { profile in profileMenuItem(.profile(profile)) }
            }
            Section("PureRAW G3.1 (Native Metal)") {
                ForEach(ColorProfile.g31Family) { profile in profileMenuItem(.profile(profile)) }
            }
            Section("Engine 1.0 (Legacy)") {
                ForEach(ColorProfile.legacyFamily) { profile in profileMenuItem(.profile(profile, legacyNeutral: true)) }
            }
        } label: {
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(activeBadge) · PROFILE")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.45))
                HStack(spacing: 4) {
                    Circle()
                        .fill(captureFormat.rendersJPEG ? CameraStyle.accent : .white.opacity(0.35))
                        .frame(width: 6, height: 6)
                    Text(camera.rendering.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(captureFormat.rendersJPEG ? .white : .white.opacity(0.55))
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel("Colour profile for rendered JPEG, \(camera.rendering.label)")
    }

    private func profileMenuItem(_ choice: RenderSelection) -> some View {
        Button {
            camera.selectRendering(choice)
            if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
        } label: {
            let title = choice.label
            if camera.rendering.engine == choice.engine && colorProfile == choice.profile {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var shutterButton: some View {
        Button { fireShutter() } label: {
            ZStack {
                Circle()
                    .strokeBorder(Color.white.opacity(canShoot ? 0.95 : 0.35), lineWidth: 2.5)
                if state.timerState.isCounting || state.intervalState.isRunning {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(state.intervalState.isRunning ? .red : CameraStyle.accent)
                        .frame(width: 24, height: 24)
                } else if state.capturing {
                    ProgressView().tint(.white)
                } else {
                    Circle()
                        .fill(canShoot ? Color.white : .gray.opacity(0.6))
                        .padding(6)
                }
            }
            .frame(width: 68, height: 68)
        }
        .disabled(!canShoot && !state.timerState.isCounting && !state.intervalState.isRunning)
        .accessibilityLabel(state.intervalState.isRunning ? "Stop intervalometer" : (state.timerState.isCounting ? "Cancel self-timer" : "Capture \(captureFormat.rawValue)"))
    }

    // MARK: - Actions & Helpers

    private func fireShutter() {
        guard let id = state.selected?.lens.id else { return }
        if hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        camera.startCapture(lensID: id, options: currentSaveOptions, timer: selfTimer)
    }

    private func syncOrientation() {
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            let current = scene.interfaceOrientation
            if current != .unknown {
                interfaceOrientation = current
                camera.updateInterfaceOrientation(current)
            }
        }
    }

    private func triggerShutterBlink() {
        guard !reduceMotion else { return }
        shutterFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            shutterFlash = false
        }
    }

    private var tapAction: ((CGPoint) -> Void)? {
        guard state.phase == .running, state.canSelectLens,
              let caps = state.selected, caps.controls?.tapFocus == true else { return nil }
        return { camera.adjust(.focusPoint(x: Double($0.x), y: Double($0.y)), lensID: caps.lens.id) }
    }

    private var lockAction: ((CGPoint) -> Void)? {
        guard state.phase == .running, state.canSelectLens,
              let caps = state.selected else { return nil }
        return { camera.adjust(.lockAEAF(x: Double($0.x), y: Double($0.y)), lensID: caps.lens.id) }
    }

    private var verticalEVAction: ((Double, Bool) -> Void)? {
        guard state.phase == .running, state.mode == .auto, !state.aeafLocked,
              let caps = state.selected, let range = caps.controls?.bias else { return nil }
        return { deltaEV, ended in
            let start = evDragStartBias ?? state.userBiasEV
            if evDragStartBias == nil { evDragStartBias = start }
            let target = BetaExposureDecision.drag(start: start, delta: deltaEV, range: range)
            evDragHUD = target
            let now = ProcessInfo.processInfo.systemUptime
            if ended || now - lastEVSend >= 0.09 {
                lastEVSend = now
                camera.adjustUserBias(target, lensID: caps.lens.id)
            }
            if ended {
                evDragStartBias = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if evDragStartBias == nil { evDragHUD = nil }
                }
            }
        }
    }

    private var statusMessage: String? {
        if destination.includesPhotos && !state.photosAllowed {
            return "Photos needs access. Open Settings to allow or switch to Files."
        }
        if state.phase == .running && state.selected?.bayerDNGFormats.isEmpty == true {
            return "Bayer DNG unavailable on this lens."
        }
        if let thermal = state.thermalNotice {
            return thermal
        }
        return state.message
    }

    @ViewBuilder private var statusView: some View {
        VStack(spacing: 14) {
            switch state.phase {
            case .checking, .configuring:
                ProgressView("Opening camera…")
            case .needsPermission:
                Text("Allow camera access to frame and capture a RAW photo.")
                Button("Allow Camera") { camera.requestAccess() }.buttonStyle(.borderedProminent)
            case .denied:
                Text("Camera access is off. Enable Camera for PureRAW in Settings.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.buttonStyle(.bordered)
            case .restricted:
                Text("Camera access is restricted. Check Screen Time or device management settings.")
            case .interrupted:
                Text("Camera interrupted. Close other camera apps and return to PureRAW.")
            case .failed(let reason):
                Text(reason)
                Button("Retry camera") { camera.retry() }.buttonStyle(.bordered)
            case .paused:
                Text("Camera paused")
            case .running: EmptyView()
            }
        }
        .multilineTextAlignment(.center)
    }
}
