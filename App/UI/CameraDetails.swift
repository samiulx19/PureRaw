import SwiftUI

struct CameraDetails: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let caps = camera.state.selected {
                    Section("Still photo · \(caps.lens.name)") {
                        LabeledContent("Active format", value: "\(caps.activeFormat.width) × \(caps.activeFormat.height)")
                        if caps.bayerDNGFormats.isEmpty {
                            Text("This configuration advertises no Bayer DNG format.")
                        } else {
                            ForEach(caps.bayerDNGFormats, id: \.code) { type in
                                LabeledContent("Bayer DNG", value: type.displayName)
                            }
                        }
                    }
                    Section {
                        if let reason = caps.videoProbe.unavailableReason { Text(reason) }
                        ForEach(caps.videoProbe.pixelFormats, id: \.code) { type in
                            Text(type.displayName).font(.system(.body, design: .monospaced))
                        }
                    } header: {
                        Text("Video output pixel formats")
                    } footer: {
                        Text("AVFoundation advertises these formats for the probed configuration. Continuous RAW recording requires separate device tests.")
                    }
                }
                Section {
                    Button("Save capabilities JSON") { camera.exportCapabilities() }
                        .disabled(!camera.state.completedDiscovery || camera.state.exporting)
                    if let url = camera.state.lastReport {
                        ShareLink(item: url) { Label("Share capabilities JSON", systemImage: "square.and.arrow.up") }
                    }
                } header: {
                    Text("Capabilities")
                } footer: {
                    Text("Select each lens to include its measurements. Reports are saved in Files → On My iPhone → PureRAW → Reports.")
                }
                if let capture = camera.state.lastCapture {
                    Section("Latest capture") {
                        ShareLink(item: capture.dng) { Label("Share original DNG", systemImage: "square.and.arrow.up") }
                        ShareLink(item: capture.metadata) { Label("Share metadata JSON", systemImage: "square.and.arrow.up") }
                    }
                }
                if let message = camera.state.message { Text(message).font(.footnote) }
            }
            .navigationTitle("Camera details")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(CameraStyle.accent)
    }
}
