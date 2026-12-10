import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct CameraDetails: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("storageDestination") private var destination: StorageDestination = .files
    @AppStorage("captureFormat") private var captureFormat: CaptureFormat = .raw
    @AppStorage("colorProfile") private var colorProfile: ColorProfile = .authentic
    @AppStorage("customRecipeJSON") private var customRecipeJSON = ""
    @AppStorage("logCaptureJSON") private var logJSON = true
    @State private var recipe: ProcessingRecipe = ProcessingRecipe.defaultRecipe(for: .authentic)
    @State private var showRecipeTuning = false
    @State private var showDNGImporter = false

    private var dngContentTypes: [UTType] {
        var types: [UTType] = []
        if let dng = UTType(filenameExtension: "dng") { types.append(dng) }
        types.append(.rawImage)
        return types
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Capture format", selection: $captureFormat) {
                        ForEach(CaptureFormat.allCases) { fmt in Text(fmt.rawValue).tag(fmt) }
                    }
                    .pickerStyle(.segmented)

                    Picker("Colour profile", selection: $colorProfile) {
                        ForEach(ColorProfile.allCases) { profile in Text(profile.rawValue).tag(profile) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: colorProfile) { next in
                        let defaults = ProcessingRecipe.defaultRecipe(for: next)
                        recipe = defaults
                        customRecipeJSON = RecipePersistence.encode(defaults)
                    }

                    DisclosureGroup("Tune recipe parameters", isExpanded: $showRecipeTuning) {
                        recipeSlider("Exposure", value: $recipe.exposure, range: -2.0...2.0, format: "%+.2f EV")
                        recipeSlider("Contrast", value: $recipe.contrast, range: -0.5...0.5, format: "%+.2f")
                        if !recipe.profile.isMonochrome {
                            recipeSlider("Saturation", value: $recipe.saturation, range: -1.0...0.5, format: "%+.2f")
                            recipeSlider("Warmth", value: $recipe.warmth, range: -0.5...0.5, format: "%+.2f")
                        }
                        recipeSlider("Shadows", value: $recipe.shadows, range: -0.5...0.5, format: "%+.2f")
                        recipeSlider("Highlights", value: $recipe.highlights, range: 0.0...1.0, format: "%.2f")
                        recipeSlider("Sharpness", value: $recipe.sharpness, range: 0.0...1.0, format: "%.2f")
                        recipeSlider("Noise reduction", value: $recipe.noiseReduction, range: 0.0...1.0, format: "%.2f")
                        recipeSlider("Grain", value: $recipe.grain, range: 0.0...1.0, format: "%.2f")
                        Button("Reset to \(colorProfile.rawValue) defaults") {
                            recipe = ProcessingRecipe.defaultRecipe(for: colorProfile)
                            customRecipeJSON = RecipePersistence.encode(recipe)
                        }
                    }
                } header: {
                    Text("Capture format & Imaging Engine")
                } footer: {
                    Text("JPEG and RAW+JPEG always capture Bayer DNG and develop it through PureRAW’s Core Image pipeline using an explicit pre-RAW-9 decoder. Profiles are experimental and uncalibrated.")
                }

                Section {
                    Button {
                        showDNGImporter = true
                    } label: {
                        Label("Import DNG & Render JPEG", systemImage: "doc.badge.plus")
                    }
                    .disabled(camera.state.importingDNG)

                    if camera.state.importingDNG {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Developing DNG with \(recipe.profile.rawValue)…")
                        }
                    }

                    if let imported = camera.state.lastImport {
                        if let preview = imported.preview {
                            Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 150)
                        }
                        Text(imported.message).font(.footnote)
                        if let jpg = imported.jpegURL {
                            ShareLink(item: jpg) { Label("Share rendered JPEG", systemImage: "square.and.arrow.up") }
                        }
                        if let json = imported.diagnosticsURL {
                            ShareLink(item: json) { Label("Share render diagnostics", systemImage: "square.and.arrow.up") }
                        }
                    }
                } header: {
                    Text("DNG import & test render")
                } footer: {
                    Text("Develops an existing DNG using the currently selected profile and recipe without taking a new photo. Output is saved under Files → PureRAW → Rendered.")
                }

                Section("Storage") {
                    Picker("Save to", selection: $destination) {
                        ForEach(StorageDestination.allCases) { place in Text(place.rawValue).tag(place) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: destination) { place in
                        if place.includesPhotos { camera.requestPhotosAccess() }
                    }
                    Toggle("Log capture JSON", isOn: $logJSON)
                    if destination.includesPhotos && !camera.state.photosAllowed {
                        Text("Allow PureRAW to add photos, or select Files.")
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
                        if let diag = capture.record.renderDiagnostics {
                            LabeledContent("Decoder", value: diag.decoderVersion)
                            LabeledContent("Render time", value: "\(Int((diag.renderDurationSeconds * 1000).rounded())) ms")
                            LabeledContent("JPEG size", value: "\(diag.outputWidth) × \(diag.outputHeight)")
                        }
                        if let dng = capture.shareableDNG {
                            ShareLink(item: dng) { Label("Export original DNG", systemImage: "square.and.arrow.up") }
                        }
                        if let jpg = capture.shareableJPEG {
                            ShareLink(item: jpg) { Label("Export rendered JPEG", systemImage: "square.and.arrow.up") }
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
        .onAppear {
            recipe = RecipePersistence.load(profile: colorProfile, rawJSON: customRecipeJSON)
        }
        .onChange(of: recipe) { updated in
            customRecipeJSON = RecipePersistence.encode(updated)
        }
        .fileImporter(isPresented: $showDNGImporter, allowedContentTypes: dngContentTypes) { result in
            if case .success(let url) = result {
                camera.renderImportedDNG(url: url, recipe: recipe, logJSON: logJSON)
            }
        }
    }

    private func recipeSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: format, value.wrappedValue)).font(.caption.monospacedDigit())
            }
            Slider(value: value, in: range)
        }
    }
}
