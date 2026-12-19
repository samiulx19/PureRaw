import Foundation

struct SavedCapture {
    let dng: URL?
    let jpeg: URL?
    let metadata: URL?
}

struct CaptureStore {
    let documents: URL
    let stagingRoot: URL

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    private func localDirectory(_ name: String) throws -> URL {
        var directory = documents.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }

    func save(dng: Data?, jpeg: Data? = nil, metadata: CaptureMetadata, logJSON: Bool = true) throws -> SavedCapture {
        guard dng != nil || jpeg != nil else {
            throw CocoaError(.fileWriteUnknown)
        }
        let fm = FileManager.default
        let captures = try localDirectory("Captures")
        let name = metadata.captureID.uuidString
        let folder = captures.appendingPathComponent(name, isDirectory: true)
        let staging = stagingRoot.appendingPathComponent("PureRAW-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let dngName = name + ".dng"
        let jpegName = name + ".jpg"
        let metadataName = name + ".json"
        if let dng { try dng.write(to: staging.appendingPathComponent(dngName)) }
        if let jpeg { try jpeg.write(to: staging.appendingPathComponent(jpegName)) }
        if logJSON { try encode(metadata).write(to: staging.appendingPathComponent(metadataName)) }
        // tmp and Documents are on the same app data volume. Publish the set in one rename.
        try fm.moveItem(at: staging, to: folder)
        return SavedCapture(
            dng: dng != nil ? folder.appendingPathComponent(dngName) : nil,
            jpeg: jpeg != nil ? folder.appendingPathComponent(jpegName) : nil,
            metadata: logJSON ? folder.appendingPathComponent(metadataName) : nil
        )
    }

    func saveRenderedImport(jpeg: Data, stem: String, diagnostics: RenderDiagnostics?, logJSON: Bool) throws -> (jpeg: URL, diagnostics: URL?) {
        let fm = FileManager.default
        let rendered = try localDirectory("Rendered")
        let safeStem = stem.isEmpty ? UUID().uuidString : stem
        let unique = "\(safeStem)-\(UUID().uuidString.prefix(8))"
        let folder = rendered.appendingPathComponent(unique, isDirectory: true)
        let staging = stagingRoot.appendingPathComponent("PureRAW-Render-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let jpegName = unique + ".jpg"
        let jsonName = unique + ".json"
        try jpeg.write(to: staging.appendingPathComponent(jpegName))
        if logJSON, let diagnostics {
            try encode(diagnostics).write(to: staging.appendingPathComponent(jsonName))
        }
        try fm.moveItem(at: staging, to: folder)
        return (
            jpeg: folder.appendingPathComponent(jpegName),
            diagnostics: (logJSON && diagnostics != nil) ? folder.appendingPathComponent(jsonName) : nil
        )
    }

    func export(_ metadata: CaptureMetadata) throws -> URL {
        let directory = try localDirectory("Reports")
        let url = directory.appendingPathComponent("\(metadata.captureID.uuidString).json")
        try encode(metadata).write(to: url, options: .atomic)
        return url
    }

    func save(report: CapabilityReport) throws -> URL {
        let folder = try localDirectory("Reports")
        let url = folder.appendingPathComponent("capabilities-\(UUID().uuidString).json")
        try encode(report).write(to: url, options: .atomic)
        return url
    }

    func save(intervalReport: IntervalometerSessionReport) throws -> URL {
        let folder = try localDirectory("Reports")
        let url = folder.appendingPathComponent("interval-\(intervalReport.sessionID.uuidString).json")
        try encode(intervalReport).write(to: url, options: .atomic)
        return url
    }

    func availableStorageBytes() -> Int64? {
        let values = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values?.volumeAvailableCapacity, standard > 0 {
            return Int64(standard)
        }
        return nil
    }

    func resolveURL(relativePath: String?) -> URL? {
        guard let relativePath, !relativePath.isEmpty else { return nil }
        return documents.appendingPathComponent(relativePath)
    }

    private var indexURL: URL {
        documents.appendingPathComponent("Captures", isDirectory: true).appendingPathComponent("index.json")
    }

    func loadIndex() -> [CaptureRecord] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let doc = try? decoder.decode(CaptureIndexDocument.self, from: data) else { return [] }
        return doc.records.sorted { $0.capturedAt > $1.capturedAt }
    }

    func saveIndex(_ records: [CaptureRecord]) throws {
        _ = try localDirectory("Captures")
        let sorted = records.sorted { $0.capturedAt > $1.capturedAt }
        let data = try encode(CaptureIndexDocument(schemaVersion: 1, records: sorted))
        try data.write(to: indexURL, options: .atomic)
    }

    // Safely reconciles index.json with disk folders (discovering legacy V0.1-V0.4 captures and handling missing files).
    func reconcileIndex() -> [CaptureRecord] {
        let fm = FileManager.default
        let capturesDir = (try? localDirectory("Captures")) ?? documents.appendingPathComponent("Captures", isDirectory: true)
        var byID: [UUID: CaptureRecord] = [:]

        for var rec in loadIndex() {
            if let dng = rec.dngRelativePath, !fm.fileExists(atPath: documents.appendingPathComponent(dng).path) {
                rec.dngRelativePath = nil
            }
            if let jpg = rec.jpegRelativePath, !fm.fileExists(atPath: documents.appendingPathComponent(jpg).path) {
                rec.jpegRelativePath = nil
            }
            if let json = rec.jsonRelativePath, !fm.fileExists(atPath: documents.appendingPathComponent(json).path) {
                rec.jsonRelativePath = nil
            }
            if rec.hasLocalFiles || rec.savedToPhotos {
                byID[rec.id] = rec
            }
        }

        if let entries = try? fm.contentsOfDirectory(at: capturesDir, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey]) {
            for folder in entries {
                guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                      let uuid = UUID(uuidString: folder.lastPathComponent) else { continue }
                let stem = folder.lastPathComponent
                let dngRel = "Captures/\(stem)/\(stem).dng"
                let jpgRel = "Captures/\(stem)/\(stem).jpg"
                let jsonRel = "Captures/\(stem)/\(stem).json"

                let hasDNG = fm.fileExists(atPath: documents.appendingPathComponent(dngRel).path)
                let hasJPG = fm.fileExists(atPath: documents.appendingPathComponent(jpgRel).path)
                let hasJSON = fm.fileExists(atPath: documents.appendingPathComponent(jsonRel).path)
                guard hasDNG || hasJPG else { continue }

                if var existing = byID[uuid] {
                    existing.dngRelativePath = hasDNG ? dngRel : nil
                    existing.jpegRelativePath = hasJPG ? jpgRel : nil
                    existing.jsonRelativePath = hasJSON ? jsonRel : nil
                    byID[uuid] = existing
                } else {
                    byID[uuid] = discoverRecord(
                        id: uuid, folder: folder,
                        dngRel: hasDNG ? dngRel : nil,
                        jpgRel: hasJPG ? jpgRel : nil,
                        jsonRel: hasJSON ? jsonRel : nil
                    )
                }
            }
        }

        let merged = byID.values.sorted { $0.capturedAt > $1.capturedAt }
        try? saveIndex(merged)
        return merged
    }

    @discardableResult
    func upsertRecord(_ record: CaptureRecord) -> [CaptureRecord] {
        var records = loadIndex().filter { $0.id != record.id }
        records.insert(record, at: 0)
        try? saveIndex(records)
        return records.sorted { $0.capturedAt > $1.capturedAt }
    }

    func deleteLocalCapture(_ record: CaptureRecord) throws -> [CaptureRecord] {
        let fm = FileManager.default
        let folder = documents
            .appendingPathComponent("Captures", isDirectory: true)
            .appendingPathComponent(record.id.uuidString, isDirectory: true)
        if fm.fileExists(atPath: folder.path) {
            try fm.removeItem(at: folder)
        }
        let remaining = loadIndex().filter { $0.id != record.id }
        try saveIndex(remaining)
        return remaining
    }

    private func discoverRecord(id: UUID, folder: URL, dngRel: String?, jpgRel: String?, jsonRel: String?) -> CaptureRecord {
        let fallbackDate = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let inferredFormat: CaptureFormat = (dngRel != nil && jpgRel != nil) ? .rawAndJPEG : (jpgRel != nil ? .jpeg : .raw)
        var rec = CaptureRecord(
            id: id,
            capturedAt: fallbackDate,
            format: inferredFormat,
            profile: nil,
            lensName: "Camera",
            lensFocalLength: "26mm",
            rawWidth: 0,
            rawHeight: 0,
            iso: nil,
            exposureSeconds: nil,
            kelvin: nil,
            decoderVersion: nil,
            renderDurationSeconds: nil,
            dngRelativePath: dngRel,
            jpegRelativePath: jpgRel,
            jsonRelativePath: jsonRel,
            savedToPhotos: false
        )

        if let jsonRel,
           let data = try? Data(contentsOf: documents.appendingPathComponent(jsonRel)),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let dateStr = dict["requestedAt"] as? String {
                let fmt = ISO8601DateFormatter()
                if let parsed = fmt.date(from: dateStr) {
                    rec = CaptureRecord(
                        id: id, capturedAt: parsed, format: rec.format, profile: nil,
                        lensName: rec.lensName, lensFocalLength: rec.lensFocalLength,
                        rawWidth: rec.rawWidth, rawHeight: rec.rawHeight,
                        iso: nil, exposureSeconds: nil, kelvin: nil,
                        decoderVersion: nil, renderDurationSeconds: nil,
                        dngRelativePath: dngRel, jpegRelativePath: jpgRel, jsonRelativePath: jsonRel,
                        savedToPhotos: false
                    )
                }
            }
            if let fmtStr = dict["captureFormat"] as? String, let fmt = CaptureFormat(rawValue: fmtStr) {
                rec.format = fmt
            }
            if let lens = dict["lens"] as? [String: Any] {
                if let name = lens["name"] as? String { rec.lensName = name }
                if let type = lens["deviceType"] as? String {
                    rec.lensFocalLength = Lens(id: "", name: rec.lensName, deviceType: type).focalLengthLabel
                }
            }
            if let w = dict["rawWidth"] as? Int { rec.rawWidth = Int32(w) }
            if let h = dict["rawHeight"] as? Int { rec.rawHeight = Int32(h) }
            if let isos = dict["isoSpeedRatings"] as? [Double], let first = isos.first {
                rec.iso = first
            } else if let dev = dict["deviceAtRequest"] as? [String: Any], let iso = dev["iso"] as? Double {
                rec.iso = iso
            }
            if let exp = dict["exposureSeconds"] as? Double {
                rec.exposureSeconds = exp
            } else if let dev = dict["deviceAtRequest"] as? [String: Any], let exp = dev["seconds"] as? Double {
                rec.exposureSeconds = exp
            }
            if let dev = dict["deviceAtRequest"] as? [String: Any], let k = dev["kelvin"] as? Double {
                rec.kelvin = k
            }
            if let diag = dict["renderDiagnostics"] as? [String: Any] {
                rec.decoderVersion = diag["decoderVersion"] as? String
                rec.renderingEngine = diag["renderingEngine"] as? String
                rec.profileID = diag["profileID"] as? String
                rec.renderDurationSeconds = diag["renderDurationSeconds"] as? Double
                if let recipe = diag["recipe"] as? [String: Any],
                   let profStr = recipe["profile"] as? String,
                   let prof = ColorProfile(rawValue: profStr) {
                    rec.profile = prof
                }
            }
        }
        return rec
    }

    struct BatchExportResult {
        let folder: URL
        let jpegURLs: [URL]
        let diagnosticsURL: URL
    }

    /// Saves a 4-profile G3.1 batch export (4 labelled JPEGs + combined diagnostics JSON) into
    /// Documents/Exports/<stem>-G31-All4-<id>/ without ever touching the source DNG.
    func saveBatchG31Exports(
        stem: String,
        renders: [(profile: G31ProfileID, jpeg: Data, diagnostics: RenderDiagnostics)]
    ) throws -> BatchExportResult {
        let fm = FileManager.default
        let exportsDir = try localDirectory("Exports")
        let safeStem = stem.isEmpty ? "capture" : stem.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let folder = exportsDir.appendingPathComponent("\(safeStem)-G31-All4-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var jpegURLs: [URL] = []
        var diagList: [RenderDiagnostics] = []
        for item in renders {
            let tag = item.profile.displayName.replacingOccurrences(of: " ", with: "-")
            let url = folder.appendingPathComponent("\(safeStem)_\(tag).jpg")
            try item.jpeg.write(to: url, options: .atomic)
            jpegURLs.append(url)
            diagList.append(item.diagnostics)
        }
        let diagURL = folder.appendingPathComponent("\(safeStem)_G3.1-All4-Diagnostics.json")
        let data = try encode(diagList)
        try data.write(to: diagURL, options: .atomic)
        return BatchExportResult(folder: folder, jpegURLs: jpegURLs, diagnosticsURL: diagURL)
    }

    /// Saves offline G4/G5A re-rendered JPEGs (with explicit label tags for 3-way comparisons) + diagnostics JSON into
    /// Documents/Exports/<stem>-<batchTag>-<id>/ without ever touching the source DNG.
    func saveOfflineG4Exports(
        stem: String,
        textureMode: TextureNoiseMode,
        renders: [(profile: ColorProfile, jpeg: Data, diagnostics: RenderDiagnostics)]
    ) throws -> BatchExportResult {
        let labeled = renders.map { item -> (label: String, jpeg: Data, diagnostics: RenderDiagnostics) in
            let profTag = item.profile.rawValue.replacingOccurrences(of: " ", with: "-")
            let modeTag = textureMode.rawValue.replacingOccurrences(of: " ", with: "-")
            return ("\(profTag)_\(modeTag)", item.jpeg, item.diagnostics)
        }
        let modeTag = textureMode.rawValue.replacingOccurrences(of: " ", with: "-")
        return try saveLabeledValidationExports(stem: stem, batchTag: "G4-\(modeTag)", renders: labeled)
    }

    /// Saves labeled validation JPEGs (e.g. 3-way G4 Legacy / G4 Corrected / G5A Corrected from one identical DNG)
    /// + combined diagnostics JSON into Documents/Exports/<stem>-<batchTag>-<id>/ without altering the original DNG.
    func saveLabeledValidationExports(
        stem: String,
        batchTag: String,
        renders: [(label: String, jpeg: Data, diagnostics: RenderDiagnostics)]
    ) throws -> BatchExportResult {
        let fm = FileManager.default
        let exportsDir = try localDirectory("Exports")
        let safeStem = stem.isEmpty ? "capture" : stem.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let safeBatch = batchTag.replacingOccurrences(of: " ", with: "-")
        let folder = exportsDir.appendingPathComponent("\(safeStem)-\(safeBatch)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var jpegURLs: [URL] = []
        var diagList: [RenderDiagnostics] = []
        for item in renders {
            let safeLabel = item.label.replacingOccurrences(of: " ", with: "-")
            let url = folder.appendingPathComponent("\(safeStem)_\(safeLabel).jpg")
            try item.jpeg.write(to: url, options: .atomic)
            jpegURLs.append(url)
            diagList.append(item.diagnostics)
        }
        let diagURL = folder.appendingPathComponent("\(safeStem)_\(safeBatch)-Diagnostics.json")
        let data = try encode(diagList)
        try data.write(to: diagURL, options: .atomic)
        return BatchExportResult(folder: folder, jpegURLs: jpegURLs, diagnosticsURL: diagURL)
    }
}
