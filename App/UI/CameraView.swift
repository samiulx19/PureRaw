import SwiftUI
import UIKit
import CoreVideo

enum CameraStyle {
    static let accent = Color(red: 0.98, green: 0.74, blue: 0.34)
    static let panel = Color(red: 0.09, green: 0.095, blue: 0.10)

    static func iso(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(0...1))) ?? "—"
    }

    static func exposure(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—" }
        if seconds < 0.5 {
            return "1/" + (1 / seconds).rounded().formatted(.number.precision(.fractionLength(0)))
        }
        return seconds.formatted(.number.precision(.fractionLength(0...3)))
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
    @State private var showDetails = false
    @AppStorage("storageDestination") private var destination: StorageDestination = .files
    @AppStorage("captureFormat") private var captureFormat: CaptureFormat = .raw
    @AppStorage("colorProfile") private var colorProfile: ColorProfile = .authentic
    @AppStorage("customRecipeJSON") private var customRecipeJSON = ""
    @AppStorage("logCaptureJSON") private var logJSON = true
    @AppStorage("viewfinderGrid") private var grid = false

    private var state: CameraState { camera.state }
    private var canShoot: Bool {
        state.canCapture && (!destination.includesPhotos || state.photosAllowed)
    }
    private var activeRecipe: ProcessingRecipe {
        RecipePersistence.load(profile: colorProfile, rawJSON: customRecipeJSON)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("PureRAW").font(.headline.weight(.semibold))
                if state.isProcessing {
                    HStack(spacing: 5) {
                        ProgressView().scaleEffect(0.75)
                        Text("Developing").font(.caption2.weight(.semibold)).foregroundStyle(CameraStyle.accent)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
                Spacer()
                Button {
                    let all = CaptureFormat.allCases
                    if let idx = all.firstIndex(of: captureFormat) {
                        captureFormat = all[(idx + 1) % all.count]
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                } label: {
                    Text(captureFormat.rawValue)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(CameraStyle.accent)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .accessibilityLabel("Capture format, \(captureFormat.rawValue)")

                Button { grid.toggle() } label: { Image(systemName: "grid") }
                    .foregroundStyle(grid ? CameraStyle.accent : .white)
                    .accessibilityLabel(grid ? "Hide grid" : "Show grid")
                Button {
                    if let id = state.selected?.lens.id { camera.toggleHistogram(lensID: id) }
                } label: { Image(systemName: "chart.bar.xaxis") }
                .foregroundStyle(state.histogram != nil ? CameraStyle.accent : .white)
                .disabled(!histogramAvailable || !state.canSelectLens || state.phase != .running)
                .accessibilityLabel(state.histogram == nil ? "Show histogram" : "Hide histogram")
                Button { showDetails = true } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel("Camera settings and diagnostics")
            }
            .buttonStyle(.plain).padding(.horizontal, 16).frame(height: 44)

            ZStack(alignment: .topTrailing) {
                CameraPreview(session: camera.session, showsGrid: grid && state.phase == .running,
                              focusPoint: tapAction)
                    .accessibilityLabel("Live camera preview")
                if let feed = state.histogram, state.phase == .running {
                    HistogramView(feed: feed).padding(10)
                }
                if state.phase != .running {
                    ZStack {
                        Color.black
                        statusView.padding(24)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()

            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    ForEach(state.lenses) { lens in
                        let active = state.selected?.lens.id == lens.id
                        Button(lens.name) {
                            UISelectionFeedbackGenerator().selectionChanged()
                            camera.select(lens)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(active ? CameraStyle.accent : .white)
                        .padding(.horizontal, 12).frame(minHeight: 34)
                        .background(active ? Color.white.opacity(0.10) : .clear, in: Capsule())
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .buttonStyle(.plain).disabled(!state.canSelectLens)

                if let caps = state.selected, let limits = caps.controls, state.phase == .running {
                    ControlStrip(
                        readout: camera.readout,
                        mode: state.mode,
                        limits: limits,
                        onModeChange: { camera.setMode($0, lensID: caps.lens.id) },
                        apply: { camera.adjust($0, lensID: caps.lens.id) }
                    )
                    .id(caps.lens.id)
                    .disabled(state.capturing)
                }
                if let note = statusMessage {
                    Text(note).font(.caption).multilineTextAlignment(.center)
                }
                ZStack {
                    HStack {
                        Button { showDetails = true } label: {
                            if let image = state.thumbnail {
                                Image(uiImage: image).resizable().scaledToFill()
                                    .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 7))
                            } else {
                                Image(systemName: "photo").frame(width: 44, height: 44)
                            }
                        }
                        .accessibilityLabel("Latest capture and export")
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            if captureFormat.rendersJPEG {
                                Button(colorProfile.rawValue) { showDetails = true }
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(CameraStyle.accent)
                            }
                            Button(destination.rawValue) { showDetails = true }
                                .font(.caption.weight(.semibold))
                                .accessibilityLabel("Storage destination, \(destination.rawValue)")
                        }
                    }
                    Button {
                        guard let id = state.selected?.lens.id else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        camera.capture(
                            lensID: id,
                            options: SaveOptions(
                                destination: destination,
                                format: captureFormat,
                                recipe: activeRecipe,
                                logJSON: logJSON
                            )
                        )
                    } label: {
                        ZStack {
                            Circle().strokeBorder(Color.white.opacity(canShoot ? 1 : 0.4), lineWidth: 2)
                            if state.capturing { ProgressView() }
                            else { Circle().fill(canShoot ? Color.white : .gray).padding(6) }
                        }
                        .frame(width: 66, height: 66)
                    }
                    .disabled(!canShoot).accessibilityLabel("Capture \(captureFormat.rawValue)")
                }
                .buttonStyle(.plain).padding(.vertical, 4)
            }
            .padding(.horizontal, 16).padding(.bottom, 4)
        }
        .background(CameraStyle.panel.ignoresSafeArea()).tint(CameraStyle.accent)
        .onAppear { camera.setActive(scenePhase == .active) }
        .onChange(of: scenePhase) { camera.setActive($0 == .active) }
        .sheet(isPresented: $showDetails) { CameraDetails(camera: camera) }
    }

    private var histogramAvailable: Bool {
        state.selected?.videoProbe.pixelFormats.contains(where: {
            $0.code == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || $0.code == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }) == true
    }
    private var tapAction: ((CGPoint) -> Void)? {
        guard state.phase == .running, state.canSelectLens,
              let caps = state.selected, caps.controls?.tapFocus == true else { return nil }
        return { camera.adjust(.focusPoint(x: Double($0.x), y: Double($0.y)), lensID: caps.lens.id) }
    }
    private var statusMessage: String? {
        if destination.includesPhotos && !state.photosAllowed {
            return "Photos needs access. Tap \(destination.rawValue) to choose a destination."
        }
        if state.phase == .running && state.selected?.bayerDNGFormats.isEmpty == true {
            return "Bayer DNG unavailable on this lens."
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
