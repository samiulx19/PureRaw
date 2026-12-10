import SwiftUI
import UIKit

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

struct CameraView: View {
    @ObservedObject var camera: CameraController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var showDetails = false
    private var state: CameraState { camera.state }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("PureRAW").font(.title2.weight(.semibold))
                Spacer()
                Button { showDetails = true } label: {
                    Label("Camera details", systemImage: "list.bullet.rectangle")
                        .font(.subheadline.weight(.medium))
                }
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 20)
            ZStack {
                CameraPreview(session: camera.session)
                    .accessibilityLabel("Live camera preview")
                if state.phase != .running {
                    Color.black
                    statusView.padding(24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            controls
        }
        .background(CameraStyle.panel.ignoresSafeArea())
        .tint(CameraStyle.accent)
        .onAppear { camera.setActive(scenePhase == .active) }
        .onChange(of: scenePhase) { camera.setActive($0 == .active) }
        .sheet(isPresented: $showDetails) { CameraDetails(camera: camera) }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if let caps = state.selected, state.phase == .running {
                HStack {
                    metric("ISO RANGE", "\(CameraStyle.iso(caps.minISO)) – \(CameraStyle.iso(caps.maxISO))")
                    Spacer()
                    metric("EXPOSURE RANGE", "\(CameraStyle.exposure(caps.minExposureSeconds)) – \(CameraStyle.exposure(caps.maxExposureSeconds)) s")
                }
            }
            if !state.lenses.isEmpty {
                HStack(spacing: 6) {
                    ForEach(state.lenses) { lens in
                        let selected = state.selected?.lens.id == lens.id
                        Button { camera.select(lens) } label: {
                            Text(lens.name)
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(selected ? Color.black : Color.white)
                                .background(selected ? CameraStyle.accent : Color.white.opacity(0.08), in: Capsule())
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .disabled(!state.canSelectLens)
            }
            if let text = state.message {
                Text(text).font(.footnote).multilineTextAlignment(.center)
                    .accessibilityLabel(text)
            }
            if state.phase == .running, state.selected?.bayerDNGFormats.isEmpty == true {
                Text("Bayer DNG unavailable on this lens.").font(.footnote).foregroundStyle(CameraStyle.accent)
            }
            Button {
                if let id = state.selected?.lens.id { camera.capture(lensID: id) }
            } label: {
                ZStack {
                    Circle().strokeBorder(Color.white.opacity(state.canCapture ? 0.95 : 0.35), lineWidth: 2)
                    if state.capturing {
                        ProgressView()
                    } else {
                        Circle().fill(state.canCapture ? Color.white : Color.gray.opacity(0.35)).padding(6)
                    }
                }
                .frame(width: 70, height: 70)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.capturing ? "Saving photo" : "Capture Bayer DNG")
            .disabled(!state.canCapture)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.system(.footnote, design: .monospaced)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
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
