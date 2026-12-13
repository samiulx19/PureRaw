import AVFoundation
import ImageIO

struct CaptureObservation {
    let request: ObservationRequest
    let preview: PreviewSelection
    let render = RenderObservation()

    private struct Manifest: Encodable {
        let schema = "PureRAW.Phase2A.1"
        let version: String
        let build: String
        let os: String
        let captureID: UUID
        let request: ObservationRequest
        let deliverySessionSeconds: Double?
        let previewStamp: PreviewStamp?
        let previewAgeMS: Double?
        let previewRejection: String?
        let previewGrid: ObservationGrid?
        let videoMatrix, videoPrimaries, videoTransfer: String?
        let modeAtRender: RenderingEngineMode?
        let overrideAtRender: Bool?
        let routeISO: Double?
        let isoSource: String?
        let decoder: DecoderReadback?
        let recipeLinearGain: Double?
        let jpegProfile: String?
        let jpegOrientation: Int?
        let stages: [String: RGBObservation]
        let durationsMS: [String: Double]
        let fileSHA256: [String: String]
        let outcome: String
    }

    func save(_ store: CaptureStore, raw: Data, jpeg: Data?, metadata: CaptureMetadata,
              started: Double, delivered: Double, failed: Bool) throws -> (URL, String) {
        guard metadata.requestID == request.requestID, metadata.lens == request.lens,
              metadata.byteCount == raw.count else { throw CameraFailure("Diagnostic identity mismatch.") }
        let start = ProcessInfo.processInfo.systemUptime
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        var files = ObservationFiles()
        files.add("original.dng", raw)
        files.add("capture.json", try encoder.encode(metadata))
        var stages = [String: RGBObservation]()
        let frame = preview.frame
        if let bytes = frame?.yCbCr, let grid = frame?.grid {
            files.add("preview.ycbcr", bytes)
            var pgm = Data("P5\n\(grid.columns) \(grid.rows)\n255\n".utf8)
            for i in stride(from: 0, to: bytes.count, by: 3) { pgm.append(bytes[i]) }
            files.add("preview.pgm", pgm)
        }
        var profile: String?
        var orientation: Int?
        if let jpeg { files.add("rendered.jpg", jpeg) }
        if let grid = render.grid {
            let native = render.linear != nil
            let domain = native ? "linear-Rec2020" : "linear-sRGB"
            if let inRGB = render.linear?.rgb ?? render.legacyRGB,
               inRGB.count == grid.columns * grid.rows * 3 {
                files.add("decoded.rgbf32", DecoderQualificationCodec.serializeLittleEndianFloat32(inRGB))
                stages["decoder"] = RGBObservation(rgb: inRGB, grid: grid, domain: domain, rec2020: native)
                if let gain = render.recipeGain {
                    stages["afterExposureDerived"] = RGBObservation(rgb: inRGB, grid: grid, domain: domain,
                        rec2020: native, gain: gain, floorNegative: render.floorNegative)
                }
            }
            func observeOutput(_ name: String, rgb: [Float]) {
                files.add(name + ".rgbf32", DecoderQualificationCodec.serializeLittleEndianFloat32(rgb))
                stages[name] = RGBObservation(rgb: rgb, grid: grid, domain: "encoded-sRGB")
                stages[name + "Linear"] = RGBObservation(rgb: rgb, grid: grid, domain: "linear-sRGB", linearize: true)
            }
            if let out = render.encodedRGB { observeOutput("preJPEG", rgb: out) }
            if let jpeg, let src = CGImageSourceCreateWithData(jpeg as CFData, nil) {
                let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
                profile = props?[kCGImagePropertyProfileName] as? String
                orientation = props?[kCGImagePropertyOrientation] as? Int
                if let image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                   let pixels = RenderObservation.sampleSRGB(image, grid: grid) {
                    observeOutput("jpeg", rgb: pixels)
                }
            }
        }
        var timing = ["shutterToDelivery": (delivered - request.uptimeSeconds) * 1000,
                      "processingQueue": (started - delivered) * 1000,
                      "processingThroughNormalSave": (start - started) * 1000,
                      "renderTaps": render.tapMS,
                      "statisticsAndHashes": (ProcessInfo.processInfo.systemUptime - start) * 1000]
        timing["previewSample"] = frame?.sampleMS
        if render.gpuDecodeMS > 0 { timing["gpuDecode"] = render.gpuDecodeMS }
        if render.gpuDevelopMS > 0 { timing["gpuDevelop"] = render.gpuDevelopMS }
        let bundle = Bundle.main
        let manifest = Manifest(version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            os: ProcessInfo.processInfo.operatingSystemVersionString, captureID: metadata.captureID, request: request,
            deliverySessionSeconds: metadata.captureClockSeconds, previewStamp: frame?.stamp,
            previewAgeMS: preview.ageMS, previewRejection: preview.rejection, previewGrid: frame?.grid,
            videoMatrix: frame?.matrix, videoPrimaries: frame?.primaries, videoTransfer: frame?.transfer,
            modeAtRender: render.selectedMode, overrideAtRender: render.overrideAtRender,
            routeISO: render.effectiveISO, isoSource: render.isoSource, decoder: render.decoder,
            recipeLinearGain: render.recipeGain, jpegProfile: profile, jpegOrientation: orientation,
            stages: stages, durationsMS: timing, fileSHA256: files.sha256,
            outcome: failed ? "renderFailed" : (jpeg == nil ? "rawOnly" : "rendered"))
        let folder = try store.publishObservation(id: metadata.captureID, files: files, manifest: encoder.encode(manifest))
        return (folder, files.sha256["original.dng"] ?? "")
    }

    static func zip(_ folder: URL) throws -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PureRAW-Phase2A-\(folder.lastPathComponent)-\(UUID().uuidString.prefix(8)).zip")
        let coordinator = NSFileCoordinator()
        var error: NSError?
        var failure: Error?
        coordinator.coordinate(readingItemAt: folder, options: .forUploading, error: &error) { archive in
            do { try FileManager.default.copyItem(at: archive, to: destination) }
            catch { failure = error }
        }
        if let error { throw error }
        if let failure { throw failure }
        return destination
    }
}
