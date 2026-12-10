import SwiftUI
import UIKit
import CoreVideo

enum CameraStyle {
    // Restrained warm champagne-amber accent on pure black/charcoal instrument surfaces.
    static let accent = Color(red: 0.88, green: 0.72, blue: 0.44)
    static let panel = Color(red: 0.05, green: 0.055, blue: 0.06)

    static func iso(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(0...1))) ?? "—"
    }

    static func exposure(_ seconds: Double?) -> String {
        ShutterSpeedScale.format(seconds)
    }
}

enum RecipePersistence {
    static func load(profile: ColorProfile, rawJSON: String) -> ProcessingRecipe {
        if !rawJSON.isEmpty,
           let data = rawJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ProcessingRecipe.self, from: data),
           decoded.profile == profile {
            return decoded.clamped()
        }
        return ProcessingRecipe.defaultRecipe(for: profile)
    }

    static func encode(_ recipe: ProcessingRecipe) -> String {
        guard let data = try? JSONEncoder().encode(recipe.clamped()),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }
}

struct CameraView: View {
    @ObservedObject var camera: CameraController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showSettings = false
    @State private var showReview = false
    @State private var shutterFlash = false

    @AppStorage("storageDestination") private var destination: StorageDestination = .files
    @AppStorage("captureFormat") private var captureFormat: CaptureFormat = .raw
    @AppStorage("colorProfile") private var colorProfile: ColorProfile = .authentic
    @AppStorage("customRecipeJSON") private var customRecipeJSON = ""
    @AppStorage("logCaptureJSON") private var logJSON = true
    @AppStorage("viewfinderGrid") private var grid = false
    @AppStorage("selfTimer") private var selfTimer: SelfTimerOption = .off
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true

    private var state: CameraState { camera.state }
    private var canShoot: Bool {
        state.canCapture && (!destination.includesPhotos || state.photosAllowed)
    }
    private var activeRecipe: ProcessingRecipe {
        RecipePersistence.load(profile: colorProfile, rawJSON: customRecipeJSON)
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar

            ZStack {
                CameraPreview(
                    session: camera.session,
                    showsGrid: grid && state.phase == .running,
                    hapticsEnabled: hapticsEnabled,
                    focusPoint: tapAction,
                    lockPoint: lockAction
                )
                .accessibilityLabel("Live camera preview")

                if shutterFlash {
                    Color.black.opacity(0.65).allowsHitTesting(false)
                }

                // Top overlays: AE/AF Lock pill & optional live histogram
                VStack {
                    HStack(alignment: .top) {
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
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(CameraStyle.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Unlock focus and exposure")
                        }
                        Spacer()
                        if let feed = state.histogram, state.phase == .running {
                            HistogramView(feed: feed)
                        }
                    }
                    .padding(10)
                    Spacer()
                }

                // Self-timer countdown overlay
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

            bottomDeck
        }
        .background(CameraStyle.panel.ignoresSafeArea())
        .tint(CameraStyle.accent)
        .onAppear { camera.setActive(scenePhase == .active) }
        .onChange(of: scenePhase) { camera.setActive($0 == .active) }
        .onChange(of: state.shutterFlashID) { _ in triggerShutterBlink() }
        .sheet(isPresented: $showSettings) { SettingsView(camera: camera) }
        .fullScreenCover(isPresented: $showReview) {
            if let shot = state.lastCapture {
                CaptureReviewView(camera: camera, shot: shot)
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 10) {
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
                    .padding(.horizontal, 9).frame(height: 28)
                    .background(Color.white.opacity(0.09), in: Capsule())
            }
            .accessibilityLabel("Capture format, \(captureFormat.rawValue)")

            Button {
                selfTimer = selfTimer.next
                if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "timer")
                    if selfTimer != .off {
                        Text(selfTimer.label).font(.caption2.weight(.bold))
                    }
                }
                .foregroundStyle(selfTimer != .off ? CameraStyle.accent : .white.opacity(0.85))
                .frame(minWidth: 32, minHeight: 32)
            }
            .accessibilityLabel("Self timer, \(selfTimer.label)")

            if state.isProcessing {
                HStack(spacing: 5) {
                    ProgressView().scaleEffect(0.7)
                    Text("Developing").font(.caption2.weight(.semibold)).foregroundStyle(CameraStyle.accent)
                }
                .padding(.horizontal, 8).frame(height: 24)
                .background(Color.white.opacity(0.07), in: Capsule())
            }

            Spacer()

            Button {
                grid.toggle()
                if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
            } label: {
                Image(systemName: "grid")
                    .foregroundStyle(grid ? CameraStyle.accent : .white.opacity(0.85))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel(grid ? "Hide composition grid" : "Show composition grid")

            Button {
                if let id = state.selected?.lens.id {
                    camera.toggleHistogram(lensID: id)
                    if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                }
            } label: {
                Image(systemName: "chart.bar.xaxis")
                    .foregroundStyle(state.histogram != nil ? CameraStyle.accent : .white.opacity(0.85))
                    .frame(width: 32, height: 32)
            }
            .disabled(!histogramAvailable || !state.canSelectLens || state.phase != .running)
            .opacity(histogramAvailable ? 1 : 0.35)
            .accessibilityLabel(state.histogram == nil ? "Show live histogram" : "Hide live histogram")

            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("Camera settings and diagnostics")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var bottomDeck: some View {
        VStack(spacing: 6) {
            // Compact circular physical lens selector
            HStack(spacing: 10) {
                ForEach(state.lenses) { lens in
                    let active = state.selected?.lens.id == lens.id
                    Button {
                        if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                        camera.select(lens)
                    } label: {
                        Text(lens.focalLengthLabel)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(active ? CameraStyle.accent : .white.opacity(0.85))
                            .frame(width: 40, height: 40)
                            .background(active ? Color.white.opacity(0.14) : Color.white.opacity(0.05), in: Circle())
                            .overlay(Circle().strokeBorder(active ? CameraStyle.accent : .clear, lineWidth: 1.2))
                    }
                    .accessibilityLabel("\(lens.name) lens, \(lens.focalLengthLabel)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .buttonStyle(.plain)
            .disabled(!state.canSelectLens)
            .padding(.top, 4)

            if let caps = state.selected, let limits = caps.controls, state.phase == .running {
                ControlStrip(
                    readout: camera.readout,
                    mode: state.mode,
                    limits: limits,
                    hapticsEnabled: hapticsEnabled,
                    onModeChange: { camera.setMode($0, lensID: caps.lens.id) },
                    apply: { camera.adjust($0, lensID: caps.lens.id) }
                )
                .id(caps.lens.id)
                .disabled(state.capturing || state.timerState.isCounting)
            }

            if let note = statusMessage {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            // Bottom capture row: Thumbnail | Shutter | Quick Colour Profile
            ZStack {
                HStack {
                    Button {
                        if state.lastCapture != nil { showReview = true } else { showSettings = true }
                    } label: {
                        if let image = state.thumbnail {
                            Image(uiImage: image).resizable().scaledToFill()
                                .frame(width: 46, height: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
                        } else {
                            Image(systemName: "photo")
                                .foregroundStyle(.white.opacity(0.6))
                                .frame(width: 46, height: 46)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .accessibilityLabel("Review latest capture")

                    Spacer()

                    Menu {
                        ForEach(ColorProfile.allCases) { profile in
                            Button {
                                colorProfile = profile
                                let defaults = ProcessingRecipe.defaultRecipe(for: profile)
                                customRecipeJSON = RecipePersistence.encode(defaults)
                                if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                            } label: {
                                if colorProfile == profile {
                                    Label(profile.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(profile.rawValue)
                                }
                            }
                        }
                    } label: {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("PROFILE")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(captureFormat.rendersJPEG ? CameraStyle.accent : .white.opacity(0.35))
                                    .frame(width: 6, height: 6)
                                Text(colorProfile.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(captureFormat.rendersJPEG ? .white : .white.opacity(0.55))
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .accessibilityLabel("Colour profile for rendered JPEG, \(colorProfile.rawValue)")
                }

                // Shutter button
                Button {
                    guard let id = state.selected?.lens.id else { return }
                    if hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                    camera.startCapture(
                        lensID: id,
                        options: SaveOptions(
                            destination: destination,
                            format: captureFormat,
                            recipe: activeRecipe,
                            logJSON: logJSON
                        ),
                        timer: selfTimer
                    )
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(Color.white.opacity(canShoot ? 0.95 : 0.35), lineWidth: 2.5)
                        if state.timerState.isCounting {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(CameraStyle.accent)
                                .frame(width: 24, height: 24)
                        } else if state.capturing {
                            ProgressView().tint(.white)
                        } else {
                            Circle()
                                .fill(canShoot ? Color.white : .gray.opacity(0.6))
                                .padding(6)
                        }
                    }
                    .frame(width: 70, height: 70)
                }
                .disabled(!canShoot && !state.timerState.isCounting)
                .accessibilityLabel(state.timerState.isCounting ? "Cancel self-timer" : "Capture \(captureFormat.rawValue)")
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private func triggerShutterBlink() {
        guard !reduceMotion else { return }
        shutterFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            shutterFlash = false
        }
    }

    private var histogramAvailable: Bool {
        state.selected?.videoProbe.pixelFormats.contains(where: {
            $0.code == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            $0.code == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }) == true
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
