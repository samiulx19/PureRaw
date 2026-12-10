import SwiftUI
import UIKit

struct CaptureReviewView: View {
    @ObservedObject var camera: CameraController
    let shot: SavedShot
    @Environment(\.dismiss) private var dismiss

    @State private var previewImage: UIImage?
    @State private var previewKindLabel = "Loading preview…"
    @State private var showMetadata = true

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var record: CaptureMetadata { shot.record }
    private var currentShot: SavedShot {
        if camera.state.lastCapture?.record.captureID == shot.record.captureID,
           let latest = camera.state.lastCapture {
            return latest
        }
        return shot
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Zoomable & pannable image surface
            GeometryReader { geo in
                Group {
                    if let img = previewImage ?? camera.state.thumbnail {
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
                            Image(systemName: "photo").font(.largeTitle).foregroundStyle(.white.opacity(0.4))
                            Text("Preview unavailable").font(.caption).foregroundStyle(.white.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            // Top & bottom chrome
            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Label("Camera", systemImage: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.black.opacity(0.65), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(previewKindLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(CameraStyle.accent)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.65), in: Capsule())

                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showMetadata.toggle() }
                    } label: {
                        Image(systemName: showMetadata ? "info.circle.fill" : "info.circle")
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.black.opacity(0.65), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showMetadata ? "Hide capture metadata" : "Show capture metadata")
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Spacer()

                if showMetadata {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 14) {
                            metaCell("LENS", "\(record.lens.name) (\(record.lens.focalLengthLabel))")
                            metaCell("ISO", isoDisplay)
                            metaCell("SHUTTER", shutterDisplay)
                            metaCell("SIZE", resolutionDisplay)
                        }

                        HStack(spacing: 14) {
                            metaCell("FORMAT", record.captureFormat?.rawValue ?? "RAW")
                            if let diag = record.renderDiagnostics {
                                metaCell("PROFILE", diag.recipe.profile.rawValue)
                                metaCell("DECODER", "RAW \(diag.decoderVersion)")
                                metaCell("RENDER", "\(Int((diag.renderDurationSeconds * 1000).rounded())) ms")
                            }
                        }

                        if !currentShot.message.isEmpty {
                            Text(currentShot.message)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.72))
                        }

                        HStack(spacing: 10) {
                            if let dng = currentShot.shareableDNG {
                                ShareLink(item: dng) {
                                    Label("Export DNG", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(Color.white.opacity(0.12), in: Capsule())
                                }
                            }
                            if let jpg = currentShot.shareableJPEG {
                                ShareLink(item: jpg) {
                                    Label("Export JPEG", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(CameraStyle.accent, in: Capsule())
                                        .foregroundStyle(.black)
                                }
                            }
                            if let json = currentShot.sidecar {
                                ShareLink(item: json) {
                                    Label("JSON", systemImage: "doc.text")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(Color.white.opacity(0.10), in: Capsule())
                                }
                            } else {
                                Button {
                                    camera.exportLastMetadata()
                                } label: {
                                    Label("Save JSON", systemImage: "doc.badge.plus")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(Color.white.opacity(0.10), in: Capsule())
                                }
                            }
                            Spacer()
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
        .onAppear { loadPreview() }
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

    private var isoDisplay: String {
        if let exifISO = record.isoSpeedRatings?.first {
            return String(format: "%.0f", exifISO)
        }
        if let devISO = record.deviceAtRequest?.iso {
            return String(format: "%.0f", devISO)
        }
        return "—"
    }

    private var shutterDisplay: String {
        ShutterSpeedScale.format(record.exposureSeconds ?? record.deviceAtRequest?.seconds)
    }

    private var resolutionDisplay: String {
        if let diag = record.renderDiagnostics {
            return "\(diag.outputWidth)×\(diag.outputHeight)"
        }
        return "\(record.rawWidth)×\(record.rawHeight)"
    }

    private func loadPreview() {
        let jpegURL = currentShot.shareableJPEG
        let dngURL = currentShot.shareableDNG
        let profileName = record.renderDiagnostics?.recipe.profile.rawValue
        DispatchQueue.global(qos: .userInitiated).async {
            if let jpegURL, let data = try? Data(contentsOf: jpegURL),
               let img = autoreleasepool(invoking: { ThumbnailCache.thumbnail(from: data, maxPixelSize: 1800) }) {
                let label = profileName.map { "Rendered JPEG · \($0)" } ?? "Rendered JPEG"
                DispatchQueue.main.async {
                    self.previewImage = img
                    self.previewKindLabel = label
                }
                return
            }
            if let dngURL, let data = try? Data(contentsOf: dngURL),
               let img = autoreleasepool(invoking: { ThumbnailCache.thumbnail(from: data, maxPixelSize: 1600) }) {
                DispatchQueue.main.async {
                    self.previewImage = img
                    self.previewKindLabel = "RAW Preview (Embedded)"
                }
                return
            }
            DispatchQueue.main.async {
                self.previewKindLabel = record.captureFormat == .raw ? "RAW Preview" : "Capture Preview"
            }
        }
    }
}
