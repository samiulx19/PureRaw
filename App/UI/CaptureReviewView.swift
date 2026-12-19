import SwiftUI
import UIKit

private enum ReviewVariant: String, CaseIterable {
    case jpeg = "JPEG"
    case raw = "RAW"
}

struct CaptureReviewView: View {
    @ObservedObject var camera: CameraController
    let record: CaptureRecord
    @Environment(\.dismiss) private var dismiss

    @State private var variant: ReviewVariant = .jpeg
    @State private var previewImage: UIImage?
    @State private var previewKindLabel = "Loading preview…"
    @State private var showMetadata = true
    @State private var showJSON = false
    @State private var jsonText: String = ""
    @State private var confirmDelete = false
    @State private var batchExport: BatchG31Export?
    @State private var renderingAllFour = false
    @State private var showOfflineDevelop = false
    @State private var developProfileChoice: String = ColorProfile.g4Authentic.rawValue
    @State private var developTextureMode: TextureNoiseMode = .leicaOrganic
    @State private var developDecodingPolicy: RawDecodingPolicy = .g4Legacy
    @State private var developThreeWayFamily: G4Look = .authentic
    @State private var developEV: Double = 0.0
    @State private var developPreview: UIImage?
    @State private var developBusy = false
    @State private var developResult: BatchG31Export?

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var dngURL: URL? { camera.store.resolveURL(relativePath: record.dngRelativePath) }
    private var jpegURL: URL? { camera.store.resolveURL(relativePath: record.jpegRelativePath) }
    private var jsonURL: URL? { camera.store.resolveURL(relativePath: record.jsonRelativePath) }
    private var hasBoth: Bool { dngURL != nil && jpegURL != nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geo in
                Group {
                    if let img = previewImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(scale)
                            .offset(offset)
                            .gesture(
                                MagnificationGesture()
                                    .onChanged { value in
                                        scale = min(5.0, max(1.0, lastScale * value))
                                        if scale <= 1.01 { offset = .zero; lastOffset = .zero }
                                    }
                                    .onEnded { _ in
                                        lastScale = scale
                                        if scale <= 1.01 {
                                            withAnimation(.easeOut(duration: 0.18)) {
                                                scale = 1.0; lastScale = 1.0
                                                offset = .zero; lastOffset = .zero
                                            }
                                        }
                                    }
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 4)
                                    .onChanged { value in
                                        guard scale > 1.01 else { return }
                                        offset = CGSize(
                                            width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height
                                        )
                                    }
                                    .onEnded { _ in
                                        guard scale > 1.01 else { return }
                                        lastOffset = offset
                                    }
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    if scale > 1.05 {
                                        scale = 1.0; lastScale = 1.0
                                        offset = .zero; lastOffset = .zero
                                    } else {
                                        scale = 2.5; lastScale = 2.5
                                    }
                                }
                            }
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: record.savedToPhotos && !record.hasLocalFiles ? "photo.on.rectangle" : "photo")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.4))
                            Text(record.savedToPhotos && !record.hasLocalFiles
                                 ? "Saved to Apple Photos only (no local copy stored)"
                                 : "Preview unavailable")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.65))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            VStack {
                HStack(spacing: 10) {
                    Button { dismiss() } label: {
                        Label("Back", systemImage: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.black.opacity(0.68), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if hasBoth {
                        HStack(spacing: 2) {
                            ForEach(ReviewVariant.allCases, id: \.self) { v in
                                Button(v.rawValue) {
                                    guard variant != v else { return }
                                    variant = v
                                    loadPreview()
                                }
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(variant == v ? .black : .white.opacity(0.8))
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(variant == v ? CameraStyle.accent : .clear, in: Capsule())
                            }
                        }
                        .padding(2)
                        .background(.black.opacity(0.68), in: Capsule())
                        .buttonStyle(.plain)
                    } else {
                        Text(previewKindLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(CameraStyle.accent)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.black.opacity(0.68), in: Capsule())
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showMetadata.toggle() }
                    } label: {
                        Image(systemName: showMetadata ? "info.circle.fill" : "info.circle")
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.black.opacity(0.68), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showMetadata ? "Hide metadata" : "Show metadata")
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                if hasBoth {
                    Text(previewKindLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(CameraStyle.accent)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                }

                Spacer()

                if showMetadata {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 14) {
                            metaCell("LENS", "\(record.lensName) (\(record.lensFocalLength))")
                            metaCell("ISO", record.iso.map { String(format: "%.0f", $0) } ?? "—")
                            metaCell("SHUTTER", ShutterSpeedScale.format(record.exposureSeconds))
                            metaCell("WB", record.kelvin.map { String(format: "%.0fK", $0) } ?? "—")
                        }

                        HStack(spacing: 14) {
                            metaCell("FORMAT", record.format.rawValue)
                            metaCell("SIZE", record.rawWidth > 0 ? "\(record.rawWidth)×\(record.rawHeight)" : "—")
                            if let profile = record.profile { metaCell("PROFILE", profile.rawValue) }
                            if let eng = record.renderingEngine {
                                let label = eng.contains("G5") ? "G5 Metal" : (eng.contains("G4") ? "G4 Metal" : (eng.contains("G3.1") ? "G3.1 Metal" : "Engine 1.0"))
                                metaCell("ENGINE", label)
                            }
                            if let dec = record.decoderVersion { metaCell("DECODER", "RAW \(dec)") }
                            if let sec = record.renderDurationSeconds {
                                metaCell("RENDER", "\(Int((sec * 1000).rounded())) ms")
                            }
                        }

                        if let batch = batchExport {
                            HStack(spacing: 8) {
                                Text(batch.summary)
                                    .font(.caption2)
                                    .foregroundStyle(CameraStyle.accent)
                                    .lineLimit(2)
                                Spacer()
                                if !batch.shareURLs.isEmpty {
                                    ShareLink(items: batch.shareURLs) {
                                        Label("Share 4", systemImage: "square.and.arrow.up")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 9).padding(.vertical, 5)
                                            .background(CameraStyle.accent, in: Capsule())
                                            .foregroundStyle(.black)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            if let dngURL {
                                let flat = FlatRAW.companion(for: dngURL)
                                if FileManager.default.fileExists(atPath: flat.path) {
                                    ShareLink(item: flat) {
                                        Label("Flat DNG", systemImage: "square.and.arrow.up")
                                            .font(.caption.weight(.semibold))
                                    }
                                }
                                ShareLink(item: dngURL) {
                                    Label("DNG", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 11).padding(.vertical, 7)
                                        .background(Color.white.opacity(0.12), in: Capsule())
                                }
                                Button {
                                    developTextureMode = camera.state.textureNoiseMode
                                    developDecodingPolicy = camera.state.decodingPolicy
                                    if let p = record.profile, p.g4Look != nil || p.g5Look != nil {
                                        developProfileChoice = p.rawValue
                                        developThreeWayFamily = p.g4Look ?? p.g5Look?.matchingG4Look ?? .authentic
                                    } else {
                                        developProfileChoice = ColorProfile.g4Authentic.rawValue
                                        developThreeWayFamily = .authentic
                                    }
                                    developEV = 0.0
                                    developResult = nil
                                    developPreview = nil
                                    showOfflineDevelop = true
                                } label: {
                                    Label("G4 Lab", systemImage: "wand.and.rays")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(Color.white.opacity(0.16), in: Capsule())
                                }
                                .disabled(developBusy || renderingAllFour || camera.state.batchExporting)
                                Button {
                                    renderingAllFour = true
                                    batchExport = nil
                                    camera.renderAllFourG31Profiles(
                                        dngURL: dngURL,
                                        ev: 0.0,
                                        lensDeviceType: nil,
                                        captureISO: record.iso
                                    ) { result in
                                        renderingAllFour = false
                                        batchExport = result
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if renderingAllFour { ProgressView().scaleEffect(0.65) }
                                        else { Image(systemName: "square.grid.2x2") }
                                        Text("4×G3.1")
                                    }
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                    .background(Color.white.opacity(0.14), in: Capsule())
                                }
                                .disabled(renderingAllFour || camera.state.batchExporting)
                            }
                            if let jpegURL {
                                ShareLink(item: jpegURL) {
                                    Label("JPEG", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 11).padding(.vertical, 7)
                                        .background(CameraStyle.accent, in: Capsule())
                                        .foregroundStyle(.black)
                                }
                            }
                            if let jsonURL {
                                Button {
                                    jsonText = (try? String(contentsOf: jsonURL)) ?? "Unable to read JSON sidecar."
                                    showJSON = true
                                } label: {
                                    Label("JSON", systemImage: "doc.text")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(Color.white.opacity(0.10), in: Capsule())
                                }
                            }
                            Spacer()
                            Button {
                                confirmDelete = true
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red.opacity(0.9))
                                    .padding(8)
                                    .background(Color.white.opacity(0.08), in: Circle())
                            }
                            .accessibilityLabel("Delete local capture")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                    }
                    .padding(14)
                    .background(Color(red: 0.06, green: 0.065, blue: 0.07).opacity(0.92))
                    .overlay(Rectangle().frame(height: 0.5).foregroundStyle(.white.opacity(0.12)), alignment: .top)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            variant = jpegURL != nil ? .jpeg : .raw
            loadPreview()
        }
        .sheet(isPresented: $showOfflineDevelop) {
            offlineDevelopSheet
        }
        .sheet(isPresented: $showJSON) {
            NavigationStack {
                ScrollView {
                    Text(jsonText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Diagnostics JSON")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showJSON = false } }
                    if let jsonURL {
                        ToolbarItem(placement: .primaryAction) {
                            ShareLink(item: jsonURL) { Image(systemName: "square.and.arrow.up") }
                        }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .confirmationDialog("Delete this local PureRAW capture?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete from PureRAW Files", role: .destructive) {
                camera.deleteRecords([record])
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes local files in PureRAW’s Files folder. Copies already saved to Apple Photos are untouched.")
        }
    }

    private var inferredLensDeviceType: String {
        let lower = record.lensName.lowercased()
        if lower.contains("ultra") || record.lensFocalLength == "13mm" {
            return G31QualificationPolicy.ultraWideDeviceType
        }
        if lower.contains("tele") || record.lensFocalLength == "52mm" {
            return G31QualificationPolicy.telephotoDeviceType
        }
        return G31QualificationPolicy.wideDeviceType
    }

    private var offlineDevelopSheet: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Look Family", selection: $developThreeWayFamily) {
                        Text("Authentic").tag(G4Look.authentic)
                        Text("Natural").tag(G4Look.natural)
                        Text("Cinema").tag(G4Look.cinema)
                    }
                    .pickerStyle(.segmented)

                    Button {
                        guard let dngURL else { return }
                        developBusy = true
                        developResult = nil
                        developPreview = nil
                        camera.renderThreeWayValidation(
                            dngURL: dngURL,
                            family: developThreeWayFamily,
                            textureMode: developTextureMode,
                            ev: developEV,
                            lensDeviceType: inferredLensDeviceType,
                            captureISO: record.iso
                        ) { res, preview in
                            developBusy = false
                            developResult = res
                            developPreview = preview
                        }
                    } label: {
                        HStack {
                            if developBusy {
                                ProgressView().padding(.trailing, 6)
                                Text("Running 3-Way Validation…")
                            } else {
                                Label("3-Way Compare: G4 Legacy · G4 Corrected · G5A Corrected", systemImage: "square.split.2x2")
                            }
                        }
                    }
                    .disabled(developBusy || dngURL == nil)
                } header: {
                    Text("V0.9.1 Controlled 3-Way Compare (Same DNG)")
                } footer: {
                    Text("Isolates decoding (G4 Legacy vs G4 Corrected) from colour science (G4 Corrected vs G5A Corrected) on identical DNG bytes with \(developTextureMode.rawValue) and \(String(format: "%+.2f", developEV)) EV.")
                }

                Section {
                    Picker("Profile", selection: $developProfileChoice) {
                        Text("G4 Authentic").tag(ColorProfile.g4Authentic.rawValue)
                        Text("G4 Natural").tag(ColorProfile.g4Natural.rawValue)
                        Text("G4 Cinema").tag(ColorProfile.g4Cinema.rawValue)
                        Text("G5 Street").tag(ColorProfile.g5Street.rawValue)
                        Text("G5A Authentic (Exp)").tag(ColorProfile.g5Authentic.rawValue)
                        Text("G5A Natural (Exp)").tag(ColorProfile.g5Natural.rawValue)
                        Text("G5A Cinema (Exp)").tag(ColorProfile.g5Cinema.rawValue)
                        Text("All 3 G4 Profiles").tag("ALL_G4")
                    }
                    Picker("Decoding Path", selection: $developDecodingPolicy) {
                        ForEach(RawDecodingPolicy.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    Picker("Texture & Noise", selection: $developTextureMode) {
                        ForEach(TextureNoiseMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Exposure trim").font(.caption)
                            Spacer()
                            Text(String(format: "%+.2f EV", developEV)).font(.caption.monospacedDigit())
                        }
                        Slider(value: $developEV, in: -2.0...2.0, step: 0.05)
                    }
                } header: {
                    Text("Offline G4 / G5 Re-Render")
                } footer: {
                    Text("Uses the exact live-capture Metal pipeline (\(developDecodingPolicy.label), \(developTextureMode.rawValue)) on the original Bayer DNG without modifying the source capture.")
                }

                Section {
                    Button {
                        guard let dngURL else { return }
                        let profiles: [ColorProfile] = developProfileChoice == "ALL_G4"
                            ? [.g4Authentic, .g4Natural, .g4Cinema]
                            : [ColorProfile(rawValue: developProfileChoice) ?? .g4Authentic]
                        developBusy = true
                        developResult = nil
                        developPreview = nil
                        camera.renderOfflineG4(
                            dngURL: dngURL,
                            profiles: profiles,
                            textureMode: developTextureMode,
                            decodingPolicy: developDecodingPolicy,
                            ev: developEV,
                            lensDeviceType: inferredLensDeviceType,
                            captureISO: record.iso
                        ) { res, preview in
                            developBusy = false
                            developResult = res
                            developPreview = preview
                        }
                    } label: {
                        HStack {
                            if developBusy {
                                ProgressView().padding(.trailing, 6)
                                Text("Developing Metal…")
                            } else {
                                Label(developProfileChoice == "ALL_G4"
                                      ? "Render All 3 G4 Profiles"
                                      : "Render \(developProfileChoice)",
                                      systemImage: "sparkles")
                            }
                        }
                    }
                    .disabled(developBusy || dngURL == nil)

                    if let img = developPreview {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 200)
                            .frame(maxWidth: .infinity)
                    }

                    if let res = developResult {
                        Text(res.summary).font(.system(.caption, design: .monospaced))
                        if !res.shareURLs.isEmpty {
                            ShareLink(items: res.shareURLs) {
                                Label("Share Rendered JPEG(s) + JSON", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                }
            }
            .navigationTitle("G4 / G5 Validation Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showOfflineDevelop = false }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(CameraStyle.accent)
    }

    private func metaCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(0.45))
            Text(value)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
    }

    private func loadPreview() {
        let targetVariant = variant
        let jURL = jpegURL
        let dURL = dngURL
        let profileName = record.profile?.rawValue
        DispatchQueue.global(qos: .userInitiated).async {
            if targetVariant == .jpeg, let jURL, let data = try? Data(contentsOf: jURL),
               let img = autoreleasepool(invoking: { ThumbnailCache.thumbnail(from: data, maxPixelSize: 1800) }) {
                let label = profileName.map { "Rendered JPEG · \($0)" } ?? "Rendered JPEG"
                DispatchQueue.main.async {
                    self.previewImage = img
                    self.previewKindLabel = label
                }
                return
            }
            if let dURL, let data = try? Data(contentsOf: dURL),
               let img = autoreleasepool(invoking: { ThumbnailCache.thumbnail(from: data, maxPixelSize: 1600) }) {
                DispatchQueue.main.async {
                    self.previewImage = img
                    self.previewKindLabel = "Flat RAW · neutral sRGB"
                }
                return
            }
            DispatchQueue.main.async {
                self.previewImage = nil
                self.previewKindLabel = record.savedToPhotos ? "Saved in Photos" : "Preview Unavailable"
            }
        }
    }
}
