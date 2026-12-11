import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DecoderQualificationView: View {
    @ObservedObject var camera: CameraController

    @State private var showDNGImporter = false
    @State private var isRunning = false
    @State private var statusText = "Select an imported or captured Bayer DNG to qualify CIRAWFilter behavior."
    @State private var result: QualificationBundleResult?
    @State private var errorMessage: String?

    private var dngContentTypes: [UTType] {
        var types: [UTType] = []
        if let dng = UTType(filenameExtension: "dng") { types.append(dng) }
        types.append(.rawImage)
        return types
    }

    private var latestCapturedDNG: (record: CaptureRecord, url: URL)? {
        for rec in camera.state.library {
            if let rel = rec.dngRelativePath {
                let url = camera.store.documents.appendingPathComponent(rel)
                if FileManager.default.fileExists(atPath: url.path) {
                    return (rec, url)
                }
            }
        }
        return nil
    }

    var body: some View {
        List {
            Section {
                Text("Diagnostic-only CIRAWFilter qualification spike. Tests 7 controlled decoder configurations (pre-RAW-9 policy, Linear sRGB vs Linear Rec.2020, Float32 vs Float16, BaselineExposure=0, GamutMapping=OFF, EDR=1.0, Apple defaults) and exports lossless Float32 linear tiles for desktop parity comparison against LibRaw v2-r2.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button {
                    showDNGImporter = true
                } label: {
                    Label("Import Bayer DNG & Run Qualification", systemImage: "doc.badge.gearshape")
                }
                .disabled(isRunning)

                if let latest = latestCapturedDNG {
                    Button {
                        runQualification(url: latest.url, securityScoped: false)
                    } label: {
                        Label("Qualify Latest Captured DNG (\(latest.record.lensName))", systemImage: "camera.aperture")
                    }
                    .disabled(isRunning)
                }

                if isRunning {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(statusText).font(.footnote)
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Run Qualification")
            } footer: {
                Text("Production Imaging Engine 1.0 and original DNG files are never modified. Exports are written locally under Files → PureRAW → Diagnostics → DecoderQualification.")
            }

            if let bundle = result {
                Section("Export & Share") {
                    if let preview = bundle.previewImage {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 160)
                            .cornerRadius(6)
                    }
                    LabeledContent("Source DNG", value: bundle.manifest.source.fileName)
                    LabeledContent("Source SHA-256", value: String(bundle.manifest.source.sha256.prefix(16)) + "…")
                    LabeledContent("Active Decoder", value: bundle.manifest.runtimeCapabilities.activeDecoderVersion)
                    LabeledContent("Default Decoder", value: bundle.manifest.runtimeCapabilities.defaultDecoderVersion)
                    LabeledContent("Total Duration", value: String(format: "%.1f s", bundle.manifest.totalDurationMs / 1000.0))

                    ShareLink(item: bundle.zipURL) {
                        Label("Share Qualification Bundle (.zip)", systemImage: "square.and.arrow.up")
                    }
                    .font(.headline)
                }

                Section("Runtime CIRAWFilter Capabilities") {
                    let cap = bundle.manifest.runtimeCapabilities
                    LabeledContent("Supported Decoders", value: cap.supportedDecoderVersions.joined(separator: ", "))
                    LabeledContent("Default BaselineExp", value: String(format: "%+.3f EV", cap.defaultBaselineExposure))
                    LabeledContent("Default Boost / LTM", value: String(format: "%.2f / %.2f", cap.defaultBoostAmount, cap.defaultLocalToneMapAmount))
                    LabeledContent("Default Gamut / EDR", value: "\(cap.defaultGamutMappingEnabled ? "ON" : "OFF") / \(String(format: "%.2f", cap.defaultExtendedDynamicRangeAmount))")
                    LabeledContent("Native Size / Orient", value: "\(cap.nativeWidth)×\(cap.nativeHeight) · O=\(cap.filterOrientationRawValue)")
                }

                Section("Variant Telemetry (\(bundle.manifest.variants.count) variants)") {
                    ForEach(bundle.manifest.variants, id: \.spec.id) { v in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(v.spec.id).font(.caption.bold().monospaced())
                            if let err = v.error {
                                Text("Error: \(err)").font(.caption2).foregroundStyle(.red)
                            } else {
                                let s = v.fullFrameStats
                                Text(String(format: "Decode %.0f ms · Mean RGB %.4f / %.4f / %.4f · Max %.2f / %.2f / %.2f",
                                            v.decodeDurationMs, s.red.mean, s.green.mean, s.blue.mean, s.red.max, s.green.max, s.blue.max))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(String(format: ">1.0: %.2f%% / %.2f%% / %.2f%% · <0: %.2f%% / %.2f%% / %.2f%%",
                                            s.red.aboveOneFraction * 100, s.green.aboveOneFraction * 100, s.blue.aboveOneFraction * 100,
                                            s.red.negativeFraction * 100, s.green.negativeFraction * 100, s.blue.negativeFraction * 100))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("RAW Decoder Qualification")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showDNGImporter, allowedContentTypes: dngContentTypes) { outcome in
            if case .success(let url) = outcome {
                runQualification(url: url, securityScoped: true)
            }
        }
    }

    private func runQualification(url: URL, securityScoped: Bool) {
        isRunning = true
        errorMessage = nil
        statusText = "Reading Bayer DNG bytes…"
        let docs = camera.store.documents

        DispatchQueue.global(qos: .userInitiated).async {
            var didAccess = false
            if securityScoped {
                didAccess = url.startAccessingSecurityScopedResource()
            }
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let dngData = try Data(contentsOf: url)
                let qualifier = DecoderQualifier(documentsRoot: docs)
                let bundle = try qualifier.qualify(dngData: dngData, fileName: url.lastPathComponent) { step in
                    DispatchQueue.main.async { statusText = step }
                }
                DispatchQueue.main.async {
                    result = bundle
                    isRunning = false
                    statusText = "Qualification complete."
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = error.localizedDescription
                    isRunning = false
                }
            }
        }
    }
}
