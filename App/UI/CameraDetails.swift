import SwiftUI
import UIKit

struct CameraDetails: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("storageDestination") private var destination: StorageDestination = .files
    @AppStorage("logCaptureJSON") private var logJSON = true

    var body: some View {
        NavigationStack {
            List {
                Section("Storage") {
                    Picker("Save original DNG to", selection: $destination) {
                        ForEach(StorageDestination.allCases) { place in Text(place.rawValue).tag(place) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: destination) { place in
                        if place.includesPhotos { camera.requestPhotosAccess() }
                    }
                    Toggle("Log capture JSON", isOn: $logJSON)
                    if destination.includesPhotos && !camera.state.photosAllowed {
                        Text("Allow PureRAW to add DNGs to Photos, or select Files.")
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                }
                if let capture = camera.state.lastCapture {
                    Section("Latest capture") {
                        if let image = camera.state.thumbnail {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 130)
                        }
                        Text(capture.message)
                        if let dng = capture.shareableDNG {
                            ShareLink(item: dng) { Label("Export original DNG", systemImage: "square.and.arrow.up") }
                        }
                        if let url = capture.sidecar {
                            ShareLink(item: url) { Label("Share capture JSON", systemImage: "square.and.arrow.up") }
                        } else {
                            Button("Export capture JSON to Files") { camera.exportLastMetadata() }
                        }
                    }
                }
                if let caps = camera.state.selected {
                    Section("Still photo · \(caps.lens.name)") {
                        LabeledContent("Active format", value: "\(caps.activeFormat.width) × \(caps.activeFormat.height)")
                        LabeledContent("ISO range", value: "\(CameraStyle.iso(caps.minISO)) – \(CameraStyle.iso(caps.maxISO))")
                        LabeledContent("Exposure range", value: "\(CameraStyle.exposure(caps.minExposureSeconds)) – \(CameraStyle.exposure(caps.maxExposureSeconds)) s")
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
