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
    var shareableJPEG: URL?
    var sidecar: URL?
    var message = ""
}

enum CaptureWriter {
    static var photosAllowed: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return status == .authorized || status == .limited
    }

    // Processing / file queue only. Preserves original DNG bytes and retains recovery DNG if JPEG rendering fails.
    static func processAndSave(_ raw: CapturedRAW, options: SaveOptions, engine: RawEngine,
                               store: CaptureStore) -> (shot: SavedShot, thumbnail: UIImage?) {
        var metadata = raw.metadata
        metadata.captureFormat = options.format
        var renderedJPEG: RenderedJPEG?
        var renderError: Error?

        if options.format.rendersJPEG {
            do {
                let rendered = try engine.render(dngData: raw.data, recipe: options.recipe)
                renderedJPEG = rendered
                metadata.renderDiagnostics = rendered.diagnostics
            } catch {
                renderError = error
            }
        }

        // If JPEG rendering failed, fall back to preserving the original DNG so the exposure is never lost.
        let saveDNG = options.format.savesDNG || renderError != nil
        let dngPayload: Data? = saveDNG ? raw.data : nil
        let jpegPayload: Data? = renderedJPEG?.data

        var shot = SavedShot(record: metadata)
        var locations: [String] = []
        var issues: [String] = []

        if let renderError {
            issues.append("JPEG render failed (\(renderError.localizedDescription)). Retained original DNG.")
        }

        if options.destination.includesFiles || (renderError != nil && !options.destination.includesFiles) {
            do {
                let files = try store.save(dng: dngPayload, jpeg: jpegPayload, metadata: metadata, logJSON: options.logJSON)
                shot.shareableDNG = files.dng
                shot.shareableJPEG = files.jpeg
                shot.sidecar = files.metadata
                if options.destination.includesFiles {
                    locations.append("Files")
                } else if renderError != nil {
                    issues.append("Recovery DNG saved to Files.")
                }
            } catch {
                issues.append("Files save failed. \(error.localizedDescription)")
            }
        }

        if options.destination.includesPhotos && (dngPayload != nil || jpegPayload != nil) {
            do {
                guard photosAllowed else {
                    throw CameraFailure("Photos access is off. Allow adding photos in Settings.")
                }
                try PHPhotoLibrary.shared().performChangesAndWait {
                    if let dngData = dngPayload {
                        let resource = PHAssetResourceCreationOptions()
                        resource.originalFilename = metadata.captureID.uuidString + ".dng"
                        resource.uniformTypeIdentifier = AVFileType.dng.rawValue
                        let request = PHAssetCreationRequest.forAsset()
                        if let file = shot.shareableDNG {
                            request.addResource(with: .photo, fileURL: file, options: resource)
                        } else {
                            request.addResource(with: .photo, data: dngData, options: resource)
                        }
                    }
                    if let jpgData = jpegPayload {
                        let resource = PHAssetResourceCreationOptions()
                        resource.originalFilename = metadata.captureID.uuidString + ".jpg"
                        resource.uniformTypeIdentifier = UTType.jpeg.identifier
                        let request = PHAssetCreationRequest.forAsset()
                        if let file = shot.shareableJPEG {
                            request.addResource(with: .photo, fileURL: file, options: resource)
                        } else {
                            request.addResource(with: .photo, data: jpgData, options: resource)
                        }
                    }
                }
                locations.append("Photos")
            } catch {
                issues.append("Photos save failed. \(error.localizedDescription)")
            }
        }

        if options.logJSON, shot.sidecar == nil, !locations.isEmpty {
            do { shot.sidecar = try store.export(metadata) }
            catch { issues.append("JSON save failed. \(error.localizedDescription)") }
        }

        if locations.isEmpty && shot.shareableDNG == nil {
            // Explicit recovery through the share sheet if neither requested destination succeeded.
            let recovery = store.stagingRoot.appendingPathComponent(metadata.captureID.uuidString + ".dng")
            do {
                try raw.data.write(to: recovery, options: .atomic)
                shot.shareableDNG = recovery
                issues.append("A temporary original DNG is available under Latest capture. Export it before leaving.")
            } catch {
                issues.append("Unable to retain a temporary original. \(error.localizedDescription)")
            }
        } else if !locations.isEmpty {
            let label: String
            switch options.format {
            case .raw: label = "DNG"
            case .jpeg: label = renderError == nil ? "JPEG" : "recovery DNG"
            case .rawAndJPEG: label = renderError == nil ? "DNG + JPEG" : "DNG"
            }
            issues.insert("Saved \(label) to \(locations.joined(separator: " and ")).", at: 0)
        }

        shot.message = issues.joined(separator: " ")

        let thumbnail: UIImage?
        if let jpg = jpegPayload {
            thumbnail = autoreleasepool { ThumbnailCache.update(from: jpg) }
        } else {
            thumbnail = autoreleasepool { ThumbnailCache.update(from: raw.data) }
        }
        return (shot, thumbnail)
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

    static func thumbnail(from imageData: Data, maxPixelSize: Int = 512) -> UIImage? {
        let inputOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, inputOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func update(from imageData: Data) -> UIImage? {
        guard let small = thumbnail(from: imageData, maxPixelSize: 192) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        try? small.jpegData(compressionQuality: 0.8)?.write(to: url, options: .atomic)
        return small
    }
}
