import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct SelectedDiagnosticSource: Equatable {
    let url: URL
    let fileName: String
    let timestamp: Date?
    let byteCount: Int
    let sha256: String
    let metadataSummary: String
    let thumbnail: UIImage?
    let isSecurityScoped: Bool

    static func == (lhs: SelectedDiagnosticSource, rhs: SelectedDiagnosticSource) -> Bool {
        lhs.url == rhs.url && lhs.sha256 == rhs.sha256
    }
}

struct DecoderQualificationView: View {
    @ObservedObject var camera: CameraController

    @State private var showDNGImporter = false
    @State private var selectedLibraryID: UUID?
    @State private var selectedSource: SelectedDiagnosticSource?
    @State private var isLoadingSource = false
    @State private var isRunning = false
    @State private var statusText = "Choose a captured Bayer DNG or import one from Files."
    @State private var result: QualificationBundleResult?
    @State private var errorMessage: String?

    private var dngContentTypes: [UTType] {
        var types: [UTType] = []
        if let dng = UTType(filenameExtension: "dng") { types.append(dng) }
        types.append(.rawImage)
        return types
    }

    private var localDNGCaptures: [(record: CaptureRecord, url: URL)] {
        camera.state.library.compactMap { rec in
            guard let rel = rec.dngRelativePath else { return nil }
            let url = camera.store.documents.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (rec, url)
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .medium
        return fmt
    }()

    var body: some View {
        List {
            Section {
                Text("Diagnostic-only CIRAWFilter qualification (V0.5.2 top-down strip fix). Evaluates 7 controlled decoder configurations and exports lossless Float32 linear tiles + original DNG for desktop parity comparison against LibRaw v2-r2.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                if !localDNGCaptures.isEmpty {
                    Picker("Library Bayer DNG", selection: $selectedLibraryID) {
                        Text("Select a captured DNG…").tag(UUID?.none)
                        ForEach(localDNGCaptures, id: \.record.id) { item in
                            let dateStr = Self.timestampFormatter.string(from: item.record.capturedAt)
                            let isoStr = item.record.iso.map { "ISO \(Int($0.rounded()))" } ?? ""
                            Text("\(item.record.lensName) · \(dateStr) · \(isoStr)")
                                .tag(Optional(item.record.id))
                        }
                    }
                    .onChange(of: selectedLibraryID) { chosenID in
                        guard let chosenID,
                              let match = localDNGCaptures.first(where: { $0.record.id == chosenID }) else { return }
                        loadSourceMetadata(url: match.url, record: match.record, securityScoped: false)
                    }
                } else {
                    Text("No local Bayer DNGs found in PureRAW library. Capture a RAW/RAW+JPEG shot or import a DNG below.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Button {
                    showDNGImporter = true
                } label: {
                    Label("Import Bayer DNG from Files…", systemImage: "doc.badge.plus")
                }
                .disabled(isRunning || isLoadingSource)
            } header: {
                Text("1. Select Source Bayer DNG")
            }

            if isLoadingSource {
                Section("Selected Source") {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Computing SHA-256 and preview thumbnail…").font(.footnote)
                    }
                }
            } else if let src = selectedSource {
                Section("2. Selected Source Verification") {
                    HStack(alignment: .top, spacing: 12) {
                        if let thumb = src.thumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 72, height: 96)
                                .clipped()
                                .cornerRadius(6)
                        } else {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.secondary.opacity(0.2))
                                .frame(width: 72, height: 96)
                                .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(src.fileName)
                                .font(.caption.bold().monospaced())
                                .lineLimit(2)
                            if let ts = src.timestamp {
                                Text(Self.timestampFormatter.string(from: ts))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(src.metadataSummary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(src.byteCount), countStyle: .file))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Source SHA-256")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(src.sha256)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }

                    Button {
                        runQualification(source: src)
                    } label: {
                        Label("Run 7-Variant CIRAWFilter Qualification", systemImage: "waveform.path.ecg")
                            .font(.headline)
                    }
                    .disabled(isRunning)

                    if !src.isSecurityScoped {
                        ShareLink(item: src.url) {
                            Label("Export / Share Original DNG Verbatim", systemImage: "square.and.arrow.up")
                        }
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
                }
            }

            if let bundle = result {
                Section("3. Qualification Bundle & Matched Export") {
                    if let preview = bundle.previewImage {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 160)
                            .cornerRadius(6)
                    }
                    LabeledContent("Source DNG", value: bundle.manifest.source.fileName)
                    LabeledContent("Source SHA-256", value: String(bundle.manifest.source.sha256.prefix(16)) + "…")
                    LabeledContent("Active / Default Decoder", value: "\(bundle.manifest.runtimeCapabilities.activeDecoderVersion) / \(bundle.manifest.runtimeCapabilities.defaultDecoderVersion)")
                    LabeledContent("Total Duration", value: String(format: "%.1f s", bundle.manifest.totalDurationMs / 1000.0))

                    ShareLink(item: bundle.zipURL) {
                        Label("Share Qualification Bundle (.zip)", systemImage: "doc.zipper")
                    }
                    .font(.headline)

                    if let src = selectedSource, !src.isSecurityScoped {
                        ShareLink(item: src.url) {
                            Label("Share Matching Original DNG", systemImage: "square.and.arrow.up")
                        }
                    }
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
        .onAppear {
            if selectedSource == nil, let first = localDNGCaptures.first {
                selectedLibraryID = first.record.id
                loadSourceMetadata(url: first.url, record: first.record, securityScoped: false)
            }
        }
        .fileImporter(isPresented: $showDNGImporter, allowedContentTypes: dngContentTypes) { outcome in
            if case .success(let url) = outcome {
                selectedLibraryID = nil
                loadSourceMetadata(url: url, record: nil, securityScoped: true)
            }
        }
    }

    private func loadSourceMetadata(url: URL, record: CaptureRecord?, securityScoped: Bool) {
        isLoadingSource = true
        errorMessage = nil
        result = nil

        DispatchQueue.global(qos: .userInitiated).async {
            var didAccess = false
            if securityScoped { didAccess = url.startAccessingSecurityScopedResource() }
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

            do {
                let data = try Data(contentsOf: url)
                let sha = DecoderQualificationCodec.sha256Hex(data)
                let thumb = Self.makeThumbnail(from: data, maxPixelSize: 240)
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let ts = record?.capturedAt ?? (attrs?[.creationDate] as? Date) ?? (attrs?[.modificationDate] as? Date)
                let summary: String
                if let r = record {
                    let iso = r.iso.map { "ISO \(Int($0.rounded()))" } ?? "ISO —"
                    let exp = ShutterSpeedScale.format(r.exposureSeconds)
                    summary = "\(r.lensName) (\(r.lensFocalLength)) · \(iso) · \(exp)"
                } else {
                    summary = "Imported Bayer DNG"
                }
                let loaded = SelectedDiagnosticSource(
                    url: url,
                    fileName: url.lastPathComponent,
                    timestamp: ts,
                    byteCount: data.count,
                    sha256: sha,
                    metadataSummary: summary,
                    thumbnail: thumb,
                    isSecurityScoped: securityScoped
                )
                DispatchQueue.main.async {
                    selectedSource = loaded
                    isLoadingSource = false
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = "Could not inspect DNG: \(error.localizedDescription)"
                    isLoadingSource = false
                }
            }
        }
    }

    private func runQualification(source: SelectedDiagnosticSource) {
        isRunning = true
        errorMessage = nil
        statusText = "Reading Bayer DNG bytes…"
        let docs = camera.store.documents

        DispatchQueue.global(qos: .userInitiated).async {
            var didAccess = false
            if source.isSecurityScoped {
                didAccess = source.url.startAccessingSecurityScopedResource()
            }
            defer {
                if didAccess { source.url.stopAccessingSecurityScopedResource() }
            }

            do {
                let dngData = try Data(contentsOf: source.url)
                let qualifier = DecoderQualifier(documentsRoot: docs)
                let bundle = try qualifier.qualify(dngData: dngData, fileName: source.fileName) { step in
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

    private static func makeThumbnail(from dngData: Data, maxPixelSize: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(dngData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
