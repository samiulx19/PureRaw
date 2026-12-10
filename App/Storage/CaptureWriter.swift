import AVFoundation
import Photos
import ImageIO
import UniformTypeIdentifiers
import UIKit

struct CapturedRAW {
    let data: Data
    let metadata: CaptureMetadata
}

struct SavedShot {
    let record: CaptureMetadata
    var shareableDNG: URL?
    var sidecar: URL?
    var message = ""
}

enum CaptureWriter {
    static var photosAllowed: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return status == .authorized || status == .limited
    }

    // File queue only. A failed destination cannot invalidate a successful one.
    static func save(_ raw: CapturedRAW, options: SaveOptions, store: CaptureStore) -> SavedShot {
        var shot = SavedShot(record: raw.metadata)
        var locations: [String] = []
        var issues: [String] = []
        if options.destination.includesFiles {
            do {
                let files = try store.save(dng: raw.data, metadata: raw.metadata, logJSON: options.logJSON)
                shot.shareableDNG = files.dng
                shot.sidecar = files.metadata
                locations.append("Files")
            } catch { issues.append("Files save failed. \(error.localizedDescription)") }
        }
        if options.destination.includesPhotos {
            do {
                guard photosAllowed else {
                    throw CameraFailure("Photos access is off. Allow adding photos in Settings.")
                }
                try PHPhotoLibrary.shared().performChangesAndWait {
                    let resource = PHAssetResourceCreationOptions()
                    resource.originalFilename = raw.metadata.captureID.uuidString + ".dng"
                    resource.uniformTypeIdentifier = AVFileType.dng.rawValue
                    let request = PHAssetCreationRequest.forAsset()
                    if let file = shot.shareableDNG {
                        request.addResource(with: .photo, fileURL: file, options: resource)
                    } else {
                        request.addResource(with: .photo, data: raw.data, options: resource)
                    }
                }
                locations.append("Photos")
            } catch { issues.append("Photos save failed. \(error.localizedDescription)") }
        }
        if options.logJSON, shot.sidecar == nil, !locations.isEmpty {
            do { shot.sidecar = try store.export(raw.metadata) }
            catch { issues.append("JSON save failed. \(error.localizedDescription)") }
        }
        if locations.isEmpty {
            // Explicit recovery through the share sheet if neither requested destination succeeded.
            let recovery = store.stagingRoot.appendingPathComponent(raw.metadata.captureID.uuidString + ".dng")
            do {
                try raw.data.write(to: recovery, options: .atomic)
                shot.shareableDNG = recovery
                issues.append("A temporary original is available under Latest capture. Export it before leaving.")
            } catch { issues.append("Unable to retain a temporary original. \(error.localizedDescription)") }
        } else {
            issues.insert("Saved to \(locations.joined(separator: " and ")).", at: 0)
        }
        shot.message = issues.joined(separator: " ")
        return shot
    }
}

enum ThumbnailCache {
    private static var url: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("last-capture.jpg")
    }

    static func load() -> UIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    static func update(from dng: Data) -> UIImage? {
        // Prefer an embedded preview. ImageIO limits the fallback thumbnail to 192 pixels.
        let inputOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(dng as CFData, inputOptions) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true, kCGImageSourceThumbnailMaxPixelSize: 192,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let small = UIImage(cgImage: cg)
        try? small.jpegData(compressionQuality: 0.8)?.write(to: url, options: .atomic)
        return small
    }
}
