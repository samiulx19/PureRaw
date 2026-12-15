import Foundation

struct ObservationFiles {
    private(set) var data = [String: Data]()
    private(set) var sha256 = [String: String]()

    mutating func add(_ name: String, _ bytes: Data) {
        data[name] = bytes
        sha256[name] = DecoderQualificationCodec.sha256Hex(bytes)
    }
}

extension CaptureStore {
    // Publish only a complete packet. Never replace an existing capture or release.
    func publishObservation(id: UUID, files: ObservationFiles, manifest: Data) throws -> URL {
        let fm = FileManager.default
        var root = documents.appendingPathComponent("Diagnostics/Phase2A", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let staging = stagingRoot.appendingPathComponent("Observation-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        guard files.data["original.dng"] != nil, files.data["capture.json"] != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        for (name, bytes) in files.data {
            guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
                  name != "observation.json" else { throw CocoaError(.fileWriteInvalidFileName) }
            try bytes.write(to: staging.appendingPathComponent(name))
        }
        try manifest.write(to: staging.appendingPathComponent("observation.json"))
        let destination = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.moveItem(at: staging, to: destination)
        return destination
    }
}
