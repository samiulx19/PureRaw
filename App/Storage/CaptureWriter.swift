import AVFoundation
import Photos
import ImageIO
import CoreImage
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
    var reviewJPEG: UIImage?
    var sidecar: URL?
    var packet: URL?
    var replay: ObservationReplay?
    var diagnosticSummary: String?
    var message = ""
}

enum CaptureWriter {
    static var photosAllowed: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return status == .authorized || status == .limited
    }

    // Processing / file queue only. Preserves original DNG bytes and retains recovery DNG if JPEG rendering fails.
    static func processAndSave(_ raw: CapturedRAW, options: SaveOptions, engine: RawEngine,
                               store: CaptureStore,
                               allowUnqualifiedG31: Bool = false,
                               restrictG4ToWideOnly: Bool = false,
                               textureMode: TextureNoiseMode = .leicaOrganic,
                               decodingPolicy: RawDecodingPolicy = .g4Legacy,
                               observation: CaptureObservation? = nil,
                               delivered: Double, monitor pair: MonitorPair? = nil) -> (shot: SavedShot, thumbnail: UIImage?, record: CaptureRecord, failed: Bool) {
        let engineMode = options.selection.engine
        let started = ProcessInfo.processInfo.systemUptime
        var metadata = raw.metadata
        metadata.captureFormat = options.format
        let monitor = pair?.reading
        metadata.metalPreview = monitor
        metadata.metalFrameAgeMS = pair?.ageMS
        metadata.metalFrameRejection = pair == nil ? "standardISP" : pair?.rejection
        if let monitor, let iso = metadata.isoSpeedRatings?.first, let seconds = metadata.exposureSeconds {
            metadata.deliveredMinusPreviewExposureEV = MonitorLuma.delta(
                saved: iso * seconds, preview: monitor.iso * monitor.seconds)
        }
        var renderedJPEG: RenderedJPEG?
        var renderError: Error?

        if options.format.rendersJPEG {
            do {
                let renderCtx = RenderContext(
                    engineMode: engineMode,
                    lensDeviceType: metadata.lens.deviceType,
                    captureISO: metadata.isoSpeedRatings?.first ?? metadata.deviceAtRequest?.iso,
                    allowUnqualifiedG31: allowUnqualifiedG31,
                    restrictG4ToWideOnly: restrictG4ToWideOnly,
                    textureMode: textureMode,
                    decodingPolicy: decodingPolicy,
                    observation: observation?.render
                )
                let rendered = try engine.render(dngData: raw.data, recipe: options.recipe, context: renderCtx)
                renderedJPEG = rendered
                metadata.renderDiagnostics = rendered.diagnostics
                if let monitor, let decoded = rendered.diagnostics.decodedSampleMeanLinearY {
                    metadata.decodedMinusVideoSampleEV = MonitorLuma.delta(saved: decoded, preview: monitor.inputLinearY)
                }
                if (options.logJSON || monitor != nil), let jpeg = CIImage(data: rendered.data),
                   let mean = MonitorLuma.mean(jpeg, context: FlatRAW.context) {
                    metadata.jpegMeanLinearY = mean
                    if let monitor {
                        metadata.jpegMinusPreviewEV = MonitorLuma.delta(saved: mean, preview: monitor.meanLinearY)
                    }
                }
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

        if let reason = renderedJPEG?.diagnostics.fallbackReason {
            issues.append("JPEG used Engine 1.0. " + reason)
        }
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

        // Publish a derived copy only after the exact camera original is safe.
        // A failed flat export must never roll back or replace a successful capture.
        var flatURL: URL?
        if options.format.savesDNG, let original = shot.shareableDNG, let dngPayload {
            if let flat = FlatRAW.export(dngPayload) {
                do {
                    let url = FlatRAW.companion(for: original)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try flat.write(to: url, options: .atomic)
                    flatURL = url
                } catch {
                    issues.append("Flat copy unavailable. Original DNG retained.")
                }
            } else {
                issues.append("Unsupported flat export layout. Original DNG retained.")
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
                        resource.originalFilename = flatURL?.lastPathComponent ?? (metadata.captureID.uuidString + ".dng")
                        resource.uniformTypeIdentifier = AVFileType.dng.rawValue
                        let request = PHAssetCreationRequest.forAsset()
                        if let file = flatURL ?? shot.shareableDNG {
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

        // Photos-only shots can still have a diagnostics file in Reports.
        let savedFiles = SavedCapture(dng: shot.shareableDNG, jpeg: shot.shareableJPEG, metadata: shot.sidecar)
        let indexed = CaptureRecord.from(
            metadata: metadata,
            documents: store.documents,
            saved: savedFiles,
            savedToPhotos: locations.contains("Photos")
        )
        _ = store.upsertRecord(indexed)

        let thumbnail: UIImage?
        if let jpg = jpegPayload {
            thumbnail = autoreleasepool { ThumbnailCache.update(from: jpg) }
            // Keep just the latest developed proof in memory, including Photos-only saves.
            shot.reviewJPEG = autoreleasepool { ThumbnailCache.thumbnail(from: jpg, maxPixelSize: 1080) }
        } else {
            thumbnail = autoreleasepool { ThumbnailCache.update(from: raw.data) }
        }
        if let observation {
            let exportStart = ProcessInfo.processInfo.systemUptime
            do {
                let (folder, originalHash) = try observation.save(store, raw: raw.data, jpeg: jpegPayload, metadata: metadata,
                    started: started, delivered: delivered, failed: renderError != nil)
                shot.packet = folder
                if jpegPayload != nil {
                    shot.replay = ObservationReplay(folder: folder, recipe: options.recipe, mode: engineMode,
                        lens: metadata.lens.deviceType, iso: metadata.isoSpeedRatings?.first ?? metadata.deviceAtRequest?.iso,
                        overrideEnabled: allowUnqualifiedG31,
                        restrictG4ToWideOnly: restrictG4ToWideOnly,
                        textureMode: textureMode,
                        decodingPolicy: decodingPolicy,
                        dngHash: originalHash)
                }
                let totalMS = (ProcessInfo.processInfo.systemUptime - exportStart) * 1000
                let preview = observation.preview.rejection ?? "matched"
                shot.diagnosticSummary = String(format: "Preview %@ · taps %.1f ms · packet %.1f ms",
                                                preview, observation.render.tapMS, totalMS)
            } catch {
                shot.diagnosticSummary = "Evidence export failed. " + error.localizedDescription
                shot.message += " " + (shot.diagnosticSummary ?? "")
            }
        }
        let hadFailure = renderError != nil || locations.isEmpty
        return (shot, thumbnail, indexed, hadFailure)
    }
}

final class GalleryThumbnailCache {
    static let shared = GalleryThumbnailCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 60
        c.totalCostLimit = 24 * 1024 * 1024 // 24 MB bound for A14 Bionic
        return c
    }()
    private let queue = DispatchQueue(label: "org.pureraw.gallery.thumbs", qos: .userInitiated)

    func image(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func load(key: String, url: URL, maxPixelSize: Int = 320, completion: @escaping (UIImage?) -> Void) {
        if let hit = cache.object(forKey: key as NSString) {
            completion(hit)
            return
        }
        queue.async { [weak self] in
            let image: UIImage? = autoreleasepool {
                if url.pathExtension.lowercased() == "dng", let data = try? Data(contentsOf: url) {
                    return ThumbnailCache.flat(from: data, maxPixelSize: maxPixelSize)
                }
                guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                    return nil
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    return nil
                }
                return UIImage(cgImage: cg)
            }
            if let image {
                let cost = Int(image.size.width * image.size.height * 4)
                self?.cache.setObject(image, forKey: key as NSString, cost: cost)
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    func remove(key: String) {
        cache.removeObject(forKey: key as NSString)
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

    static func flat(from data: Data, maxPixelSize: Int) -> UIImage? {
        FlatRAW.thumbnail(data, maxEdge: maxPixelSize).map { UIImage(cgImage: $0) }
    }

    static func thumbnail(from imageData: Data, maxPixelSize: Int = 512) -> UIImage? {
        if imageData.starts(with: [0x4d,0x4d,0,42]) || imageData.starts(with: [0x49,0x49,42,0]) {
            return flat(from: imageData, maxPixelSize: maxPixelSize)
        }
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
