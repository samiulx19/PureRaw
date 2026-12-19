import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @AppStorage("storageDestination") private var destination: StorageDestination = .files
    @AppStorage("captureFormat") private var captureFormat: CaptureFormat = .rawAndJPEG
    @AppStorage("logCaptureJSON") private var logJSON = true
    @AppStorage("compositionGuide") private var guide: CompositionGuide = .none
    @AppStorage("histogramMode") private var histogramMode: HistogramMode = .off
    @AppStorage("peakingColor") private var peakingColor: PeakingColor = .off
    @AppStorage("zebraThreshold") private var zebraThreshold: ZebraThreshold = .off
    @AppStorage("electronicLevel") private var levelEnabled = false
    @AppStorage("selfTimer") private var selfTimer: SelfTimerOption = .off
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("hardwareShutterEnabled") private var hardwareShutterEnabled = true
    @AppStorage("hideStatusBar") private var hideStatusBar = false

    private var selection: RenderSelection { camera.rendering }
    private var recipe: ProcessingRecipe { selection.recipe }
    private var recipeBinding: Binding<ProcessingRecipe> {
        Binding(get: { recipe }, set: { updated in
            guard updated.profile == selection.profile else { return }
            camera.selectRendering(RenderSelection(recipe: updated, legacyNeutral: selection.engine == .v1Legacy))
        })
    }

    @State private var showRecipeTuning = false
    @State private var showDNGImporter = false
    @State private var showBatchDNGImporter = false

    private var dngContentTypes: [UTType] {
        var types: [UTType] = []
        if let dng = UTType(filenameExtension: "dng") { types.append(dng) }
        types.append(.rawImage)
        return types
    }

    private var observationSection: some View {
        Section {
            G4BenchmarkView()
                .disabled(camera.state.isProcessing || camera.state.capturing || camera.state.evidenceBusy)
            Toggle("Collect Phase 2A evidence", isOn: Binding(
                get: { camera.state.observationEnabled },
                set: { camera.setObservation($0) }
            ))
            if let shot = camera.state.lastCapture, let summary = shot.diagnosticSummary {
                Text(summary).font(.caption)
                if let folder = shot.packet {
                    Text("Latest · " + String(folder.lastPathComponent.prefix(8))).font(.caption.monospaced())
                    if shot.replay != nil {
                        Button("Check deterministic replay (4 renders)") { camera.processLatestEvidence(replay: true) }
                            .disabled(camera.state.evidenceBusy || camera.state.isProcessing || camera.state.capturing)
                    }
                    Button("Prepare latest evidence ZIP") { camera.processLatestEvidence(replay: false) }
                        .disabled(camera.state.evidenceBusy || camera.state.isProcessing || camera.state.capturing)
                    if let status = camera.state.evidenceStatus { Text(status).font(.caption) }
                    if let url = camera.state.evidenceArchive {
                        ShareLink(item: url) { Label("Share evidence ZIP", systemImage: "square.and.arrow.up") }
                    }
                }
            }
        } header: {
            Text("Observation · 0.9.2")
        } footer: {
            Text("Off at launch. While on, every capture also saves the original DNG, JSON, available JPEG and sampled preview in Files → PureRAW → Diagnostics → Phase2A, even for JPEG or Photos only. These private copies remain until you delete them in Files. Use RAW+JPEG for complete evidence. Replay is optional and can warm the phone.")
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.0"
    }

    private var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "5"
    }

    var body: some View {
        NavigationStack {
            List {
                // 1. CAPTURE
                Section {
                    Picker("Capture format", selection: $captureFormat) {
                        ForEach(CaptureFormat.allCases) { fmt in Text(fmt.rawValue).tag(fmt) }
                    }
                    .pickerStyle(.segmented)

                    Picker("Storage", selection: $destination) {
                        ForEach(StorageDestination.allCases) { place in Text(place.rawValue).tag(place) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: destination) { place in
                        if place.includesPhotos { camera.requestPhotosAccess() }
                    }

                    Picker("Auto exposure strategy", selection: Binding(
                        get: { camera.state.exposureStrategy },
                        set: { camera.setExposureStrategy($0, lensID: camera.state.selected?.lens.id) }
                    )) {
                        ForEach(ExposureStrategy.allCases) { s in Text(s.rawValue).tag(s) }
                    }

                    Picker("Self-timer", selection: $selfTimer) {
                        ForEach(SelfTimerOption.allCases) { opt in Text(opt.label).tag(opt) }
                    }

                    Toggle("Volume / hardware shutter", isOn: $hardwareShutterEnabled)
                        .disabled(!HardwareShutterSupport.isAvailable)
                    LabeledContent("Hardware shutter API", value: HardwareShutterSupport.statusDescription)
                        .font(.footnote)

                    if destination.includesPhotos && !camera.state.photosAllowed {
                        Text("Allow PureRAW to add photos in Settings, or select Files.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                } header: {
                    Text("Capture")
                } footer: {
                    Text("JPEG and RAW+JPEG always capture genuine Bayer DNG and render through PureRAW’s pipeline. Files preserves the original and adds a Flat DNG copy for compatible Bayer files. Files + Photos sends that copy to Photos. Photos alone keeps the camera original. RAW editors choose their own display curve.")
                }

                // 2. DISPLAY
                Section {
                    Picker("Preview pipeline", selection: Binding(
                        get: { camera.state.previewMode },
                        set: { camera.setPreviewMode($0) }
                    )) {
                        ForEach(PreviewPipelineMode.allCases) { p in Text(p.rawValue).tag(p) }
                    }
                    Picker("Composition guide", selection: $guide) {
                        ForEach(CompositionGuide.allCases) { g in Text(g.rawValue).tag(g) }
                    }
                    Picker("Histogram", selection: $histogramMode) {
                        ForEach(HistogramMode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    Picker("Focus peaking", selection: $peakingColor) {
                        ForEach(PeakingColor.allCases) { c in Text(c.rawValue).tag(c) }
                    }
                    Picker("Exposure zebras", selection: $zebraThreshold) {
                        ForEach(ZebraThreshold.allCases) { z in Text(z.label).tag(z) }
                    }
                    Toggle("Electronic level", isOn: $levelEnabled)
                    Toggle("Haptic feedback", isOn: $hapticsEnabled)
                    Toggle("Hide status bar in camera", isOn: $hideStatusBar)
                } header: {
                    Text("Display & Preview")
                } footer: {
                    Text("Metal estimates the selected look from processed video. RAW alone shows neutral sRGB. After a shot, hold JPEG in the viewfinder to see the finished rendering. Video cannot show exact sensor headroom.")
                }

                // 3. PROCESSING
                Section {
                    Picker("Rendering engine", selection: Binding(
                        get: { selection.engine },
                        set: { camera.selectRendering(selection.switching(to: $0)) }
                    )) {
                        ForEach(RenderingEngineMode.allCases) { eng in Text(eng == .g5ExperimentalMetal ? "G5 Experimental (Metal)" : eng.rawValue).tag(eng) }
                    }

                    if selection.engine.isNative {
                        if selection.profile == .g5Street {
                            Text("Street protects bright tones and deepens colour. Bright DNGs with positive baseline exposure can receive up to 1.1 EV of automatic reduction before your trim.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Picker("Texture & Noise", selection: Binding(
                            get: { camera.state.textureNoiseMode },
                            set: { camera.setTextureNoiseMode($0) }
                        )) {
                            ForEach(TextureNoiseMode.allCases) { m in Text(m.rawValue).tag(m) }
                        }

                        if selection.engine == .g4NativeMetal || selection.engine == .g5ExperimentalMetal {
                            Picker("G4 / G5 decoding path", selection: Binding(
                                get: { camera.state.decodingPolicy },
                                set: { camera.setDecodingPolicy($0) }
                            )) {
                                ForEach(RawDecodingPolicy.allCases) { p in Text(p.label).tag(p) }
                            }

                            Toggle("Restrict G4 / G5 to Wide (26mm) only", isOn: Binding(
                                get: { camera.state.restrictG4ToWideOnly },
                                set: { camera.setRestrictG4ToWideOnly($0) }
                            ))
                        }

                        Toggle("Allow native Metal above ISO 800 / restricted lenses", isOn: Binding(
                            get: { camera.state.allowUnqualifiedG31 },
                            set: { camera.setAllowUnqualifiedG31($0) }
                        ))
                    }

                    Picker("Colour profile", selection: Binding(
                        get: { selection.key },
                        set: { key in
                            if let choice = RenderSelection.choices.first(where: { $0.key == key }) {
                                camera.selectRendering(choice)
                            }
                        }
                    )) {
                        ForEach(RenderSelection.choices, id: \.key) { choice in
                            Text(choice.label).tag(choice.key)
                        }
                    }

                    DisclosureGroup(selection.engine.isNative
                                    ? "Native exposure trim (frozen profile locked)"
                                    : "Recipe customization (Engine 1.0)",
                                    isExpanded: $showRecipeTuning) {
                        recipeSlider("Exposure", value: recipeBinding.exposure, range: -2.0...2.0, format: "%+.2f EV")
                        if !selection.engine.isNative {
                            recipeSlider("Contrast", value: recipeBinding.contrast, range: -0.5...0.5, format: "%+.2f")
                            if !recipe.profile.isMonochrome {
                                recipeSlider("Saturation", value: recipeBinding.saturation, range: -1.0...0.5, format: "%+.2f")
                                recipeSlider("Warmth", value: recipeBinding.warmth, range: -0.5...0.5, format: "%+.2f")
                            }
                            recipeSlider("Shadows", value: recipeBinding.shadows, range: -0.5...0.5, format: "%+.2f")
                            recipeSlider("Highlights", value: recipeBinding.highlights, range: 0.0...1.0, format: "%.2f")
                            recipeSlider("Sharpness", value: recipeBinding.sharpness, range: 0.0...1.0, format: "%.2f")
                            recipeSlider("Noise reduction", value: recipeBinding.noiseReduction, range: 0.0...1.0, format: "%.2f")
                            recipeSlider("Grain", value: recipeBinding.grain, range: 0.0...1.0, format: "%.2f")
                        } else {
                            Text("The selected native profile is frozen. Only exposure trim is adjustable.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Button("Reset to \(selection.label) defaults") {
                            camera.selectRendering(.profile(selection.profile, legacyNeutral: !selection.engine.isNative))
                        }
                    }

                    Button {
                        showDNGImporter = true
                    } label: {
                        Label("Import DNG & Render \(selection.label)", systemImage: "doc.badge.plus")
                    }
                    .disabled(camera.state.importingDNG || camera.state.batchExporting)

                    Button {
                        showBatchDNGImporter = true
                    } label: {
                        Label("Import DNG & Render All 4 G3.1 Profiles", systemImage: "square.grid.2x2")
                    }
                    .disabled(camera.state.importingDNG || camera.state.batchExporting)

                    if camera.state.importingDNG {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Developing DNG with \(recipe.profile.rawValue)…")
                        }
                    }

                    if camera.state.batchExporting {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Rendering V2 Neutral + Documentary + Classic + Character…")
                        }
                    }

                    if let batch = camera.state.lastBatchExport {
                        Text(batch.summary).font(.footnote)
                        if !batch.shareURLs.isEmpty {
                            ShareLink(items: batch.shareURLs) {
                                Label("Share All 4 G3.1 JPEGs + Diagnostics", systemImage: "square.and.arrow.up")
                            }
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
                    Text("Processing")
                } footer: {
                    Text("G4 Native Metal qualifies 13mm Ultra Wide, 26mm Wide, and 52mm Telephoto up to ISO 800 (unless restricted to Wide-only above). \(camera.state.textureNoiseMode.rawValue): \(camera.state.textureNoiseMode.shortDescription) Frozen G4 LUTs and color science remain untouched.")
                }

                observationSection

                // 4. DIAGNOSTICS & PERFORMANCE
                Section {
                    Toggle("Log capture JSON diagnostics", isOn: $logJSON)
                    LabeledContent("RAW decoder policy", value: "CIRAWFilter (pre-RAW-9, EDR 1.0)")
                    LabeledContent("Working space", value: selection.engine.isNative ? "Linear Rec.2020 (Float32 Metal)" : "Extended Linear sRGB (RGBAh)")

                    DisclosureGroup("Performance diagnostics (measured)") {
                        let m = camera.state.metrics
                        LabeledContent("Preview pipeline", value: camera.state.previewMode.rawValue)
                        if let last = camera.state.lastCapture?.record, let reading = last.metalPreview {
                            LabeledContent("Metal frame", value: "\(reading.width) × \(reading.height)")
                            if let difference = last.jpegMinusPreviewEV {
                                LabeledContent("JPEG minus monitor", value: String(format: "%+.3f EV", difference))
                            }
                        }
                        if let last = camera.state.lastCapture?.record {
                            if let reason = last.metalFrameRejection {
                                LabeledContent("Monitor comparison unavailable", value: reason)
                            }
                            if let age = last.metalFrameAgeMS {
                                LabeledContent("Monitor frame age", value: String(format: "%.0f ms", age))
                            }
                            if let trim = last.renderDiagnostics?.streetTrimEV {
                                LabeledContent("Street exposure trim", value: String(format: "%+.2f EV", trim))
                            }
                        }
                        if let r = camera.readout.values {
                            LabeledContent("Global tone mapping", value: r.globalToneMappingEnabled ? "On" : "Off")
                            LabeledContent("Video HDR", value: r.videoHDREnabled ? "On" : "Off")
                            LabeledContent("Exposure target offset", value: ExposureMeterReading.from(exposureTargetOffset: r.exposureTargetOffset).label)
                        }
                        if let t = camera.analyzer.telemetry {
                            LabeledContent("Preview p50 / mean", value: String(format: "%.0f%% / %.0f%%", t.p50Luma * 100, t.meanLuma * 100))
                            LabeledContent("Preview shadow / HL", value: String(format: "%.1f%% / %.1f%%", t.shadowFraction * 100, t.highlightFraction * 100))
                            LabeledContent("Preview format", value: "\(t.pixelFormatFourCC ?? "—") · \(t.activeColorSpace ?? "—")")
                        }
                        LabeledContent("Preview FPS", value: m.previewFPS > 0 ? String(format: "%.1f fps", m.previewFPS) : "— (analysis off)")
                        LabeledContent("Overlay analysis", value: m.overlayAnalysisMs > 0 ? String(format: "%.2f ms", m.overlayAnalysisMs) : "—")
                        LabeledContent("Capture latency", value: m.lastCaptureLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—")
                        LabeledContent("Last JPEG render", value: m.lastRenderDurationMs.map { String(format: "%.0f ms", $0) } ?? "—")
                        LabeledContent("Processing queue", value: "\(m.processingQueueDepth)")
                        LabeledContent("Dropped analysis frames", value: "\(m.droppedAnalysisFrames)")
                        LabeledContent("Thermal state", value: m.thermalStateLabel)
                        LabeledContent("Available storage", value: formatBytes(m.availableStorageBytes))
                        LabeledContent("Capture / render failures", value: "\(m.failureCount)")
                    }

                    if let caps = camera.state.selected {
                        DisclosureGroup("Lens capabilities · \(caps.lens.name)") {
                            LabeledContent("Active format", value: "\(caps.activeFormat.width) × \(caps.activeFormat.height)")
                            LabeledContent("ISO range", value: "\(CameraStyle.iso(caps.minISO)) – \(CameraStyle.iso(caps.maxISO))")
                            LabeledContent("Exposure range", value: "\(CameraStyle.exposure(caps.minExposureSeconds)) – \(CameraStyle.exposure(caps.maxExposureSeconds))")
                            if caps.bayerDNGFormats.isEmpty {
                                Text("No Bayer DNG format advertised.")
                            } else {
                                ForEach(caps.bayerDNGFormats, id: \.code) { type in
                                    LabeledContent("Bayer DNG", value: type.displayName)
                                }
                            }
                            if let reason = caps.videoProbe.unavailableReason {
                                Text(reason).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button("Export capabilities report") { camera.exportCapabilities() }
                        .disabled(!camera.state.completedDiscovery || camera.state.exporting)
                    if let url = camera.state.lastReport {
                        ShareLink(item: url) { Label("Share capabilities JSON", systemImage: "square.and.arrow.up") }
                    }

                    NavigationLink {
                        DecoderQualificationView(camera: camera)
                    } label: {
                        Label("RAW Decoder Qualification (Spike)", systemImage: "waveform.path.ecg")
                    }
                } header: {
                    Text("Diagnostics")
                } footer: {
                    Text("Visit each physical lens to record its measurements before exporting. Reports are saved under Files → PureRAW → Reports.")
                }

                // 5. ABOUT
                Section("About") {
                    LabeledContent("PureRAW", value: "v\(appVersion) (\(buildNumber))")
                    LabeledContent("Active Engine", value: selection.engine.rawValue)
                    LabeledContent("Active profile", value: selection.label)
                    if let last = camera.state.lastCapture?.record.renderDiagnostics {
                        LabeledContent("Last capture engine", value: last.renderingEngine ?? "Unknown")
                        LabeledContent("Last JPEG profile", value: last.profileID ?? "Unknown")
                        if let tex = last.textureNoiseMode {
                            LabeledContent("Last texture mode", value: tex)
                        }
                        if let cnr = last.appliedColorNoiseReduction, let lnr = last.appliedLuminanceNoiseReduction {
                            LabeledContent("Last NR (Chroma / Luma)", value: String(format: "%.2f / %.2f", cnr, lnr))
                        }
                        if let reason = last.fallbackReason { Text(reason).foregroundStyle(.orange) }
                    }
                    LabeledContent("Indexed captures", value: "\(camera.state.library.count)")
                    LabeledContent("Physical rear lenses", value: "\(camera.state.lenses.count)")
                    if let repoURL = URL(string: "https://github.com/samiulx19/PureRaw") {
                        Link(destination: repoURL) {
                            Label("Project repository", systemImage: "arrow.up.right.square")
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(CameraStyle.accent)
        .fileImporter(isPresented: $showDNGImporter, allowedContentTypes: dngContentTypes) { result in
            if case .success(let url) = result {
                camera.renderImportedDNG(url: url, selection: selection, logJSON: logJSON)
            }
        }
        .fileImporter(isPresented: $showBatchDNGImporter, allowedContentTypes: dngContentTypes) { result in
            if case .success(let url) = result {
                camera.renderAllFourG31Profiles(dngURL: url, ev: recipe.exposure)
            }
        }
    }

    private func formatBytes(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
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
