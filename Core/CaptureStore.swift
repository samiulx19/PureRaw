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
}
