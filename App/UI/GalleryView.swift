import SwiftUI
import UIKit

private struct GalleryTile: View {
    let record: CaptureRecord
    let store: CaptureStore
    let isSelecting: Bool
    let isSelected: Bool

    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color(white: 0.11)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 4) {
                    Image(systemName: record.savedToPhotos && !record.hasLocalFiles ? "photo.on.rectangle" : "camera.aperture")
                        .foregroundStyle(.white.opacity(0.4))
                    if record.savedToPhotos && !record.hasLocalFiles {
                        Text("Photos")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 4) {
                Text(record.badgeText)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(CameraStyle.accent, in: RoundedRectangle(cornerRadius: 3))

                if let prof = record.profile {
                    Text(prof.rawValue.prefix(4))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
                }
            }
            .padding(4)

            if isSelecting {
                VStack {
                    HStack {
                        Spacer()
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? CameraStyle.accent : .white.opacity(0.8))
                            .padding(6)
                    }
                    Spacer()
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .cornerRadius(4)
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(isSelected ? CameraStyle.accent : .clear, lineWidth: 2)
        )
        .onAppear { loadThumb() }
    }

    private func loadThumb() {
        let key = record.id.uuidString
        if let hit = GalleryThumbnailCache.shared.image(for: key) {
            image = hit
            return
        }
        let url = store.resolveURL(relativePath: record.jpegRelativePath)
            ?? store.resolveURL(relativePath: record.dngRelativePath)
        guard let url else { return }
        GalleryThumbnailCache.shared.load(key: key, url: url, maxPixelSize: 320) { loaded in
            image = loaded
        }
    }
}

struct GalleryView: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss

    @State private var selecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var activeRecord: CaptureRecord?
    @State private var confirmDelete = false

    private var records: [CaptureRecord] { camera.state.library }

    private var selectedRecords: [CaptureRecord] {
        records.filter { selectedIDs.contains($0.id) }
    }

    private var selectedShareURLs: [URL] {
        var urls: [URL] = []
        for rec in selectedRecords {
            if let dng = camera.store.resolveURL(relativePath: rec.dngRelativePath) { urls.append(dng) }
            if let jpg = camera.store.resolveURL(relativePath: rec.jpegRelativePath) { urls.append(jpg) }
        }
        return urls
    }

    private var hasPhotosOnlyRecords: Bool {
        records.contains { $0.savedToPhotos && !$0.hasLocalFiles }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let colCount = geo.size.width > geo.size.height ? 5 : 3
                let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: colCount)

                Group {
                    if records.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "photo.stack")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.35))
                            Text("No PureRAW captures yet")
                                .font(.headline)
                            Text("Captured DNG and JPEG photographs appear here automatically.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            if hasPhotosOnlyRecords {
                                Text("Photos-only captures are stored in Apple Photos without duplicating full-size originals inside PureRAW.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                            }

                            LazyVGrid(columns: columns, spacing: 3) {
                                ForEach(records) { rec in
                                    Button {
                                        if selecting {
                                            if selectedIDs.contains(rec.id) { selectedIDs.remove(rec.id) }
                                            else { selectedIDs.insert(rec.id) }
                                        } else {
                                            activeRecord = rec
                                        }
                                    } label: {
                                        GalleryTile(
                                            record: rec,
                                            store: camera.store,
                                            isSelecting: selecting,
                                            isSelected: selectedIDs.contains(rec.id)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(3)
                        }
                    }
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Library (\(records.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Camera") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if !records.isEmpty {
                        Button(selecting ? "Done" : "Select") {
                            selecting.toggle()
                            if !selecting { selectedIDs.removeAll() }
                        }
                    }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if selecting {
                        if !selectedShareURLs.isEmpty {
                            ShareLink(items: selectedShareURLs) {
                                Label("Export (\(selectedShareURLs.count))", systemImage: "square.and.arrow.up")
                            }
                        }
                        Spacer()
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("Delete (\(selectedIDs.count))", systemImage: "trash")
                        }
                        .disabled(selectedIDs.isEmpty)
                    }
                }
            }
            .confirmationDialog(
                "Delete \(selectedIDs.count) local PureRAW capture(s)?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Delete from PureRAW Files", role: .destructive) {
                    camera.deleteRecords(selectedRecords)
                    selectedIDs.removeAll()
                    selecting = false
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes local files in PureRAW’s Files folder. Copies already saved to Apple Photos are never deleted.")
            }
            .fullScreenCover(item: $activeRecord) { rec in
                CaptureReviewView(camera: camera, record: rec)
            }
            .onAppear { camera.refreshLibrary() }
        }
        .preferredColorScheme(.dark)
        .tint(CameraStyle.accent)
    }
}
