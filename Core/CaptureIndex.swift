import Foundation

struct CaptureRecord: Codable, Equatable, Identifiable {
    let id: UUID
    let capturedAt: Date
    var format: CaptureFormat
    var profile: ColorProfile?
    var lensName: String
    var lensFocalLength: String
    var rawWidth: Int32
    var rawHeight: Int32
    var iso: Double?
    var exposureSeconds: Double?
    var kelvin: Double?
    var decoderVersion: String?
    var renderingEngine: String? = nil
    var profileID: String? = nil
    var renderDurationSeconds: Double?
    var dngRelativePath: String?
    var jpegRelativePath: String?
    var jsonRelativePath: String?
    var savedToPhotos: Bool

    var hasLocalDNG: Bool { dngRelativePath != nil }
    var hasLocalJPEG: Bool { jpegRelativePath != nil }
    var hasLocalFiles: Bool { dngRelativePath != nil || jpegRelativePath != nil }

    var badgeText: String {
        switch format {
        case .raw: return "RAW"
        case .jpeg: return "JPG"
        case .rawAndJPEG: return "R+J"
        }
    }

    static func from(metadata: CaptureMetadata, documents: URL, saved: SavedCapture?, savedToPhotos: Bool) -> CaptureRecord {
        func rel(_ url: URL?) -> String? {
            guard let url else { return nil }
            let prefix = documents.standardizedFileURL.path
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(prefix) else { return nil }
            let stripped = String(full.dropFirst(prefix.count))
            return stripped.hasPrefix("/") ? String(stripped.dropFirst()) : stripped
        }
        return CaptureRecord(
            id: metadata.captureID,
            capturedAt: metadata.requestedAt,
            format: metadata.captureFormat ?? (saved?.jpeg != nil ? (saved?.dng != nil ? .rawAndJPEG : .jpeg) : .raw),
            profile: metadata.renderDiagnostics?.recipe.profile,
            lensName: metadata.lens.name,
            lensFocalLength: metadata.lens.focalLengthLabel,
            rawWidth: metadata.rawWidth,
            rawHeight: metadata.rawHeight,
            iso: metadata.isoSpeedRatings?.first ?? metadata.deviceAtRequest?.iso,
            exposureSeconds: metadata.exposureSeconds ?? metadata.deviceAtRequest?.seconds,
            kelvin: metadata.deviceAtRequest?.kelvin,
            decoderVersion: metadata.renderDiagnostics?.decoderVersion,
            renderingEngine: metadata.renderDiagnostics?.renderingEngine,
            profileID: metadata.renderDiagnostics?.profileID,
            renderDurationSeconds: metadata.renderDiagnostics?.renderDurationSeconds,
            dngRelativePath: rel(saved?.dng),
            jpegRelativePath: rel(saved?.jpeg),
            jsonRelativePath: rel(saved?.metadata),
            savedToPhotos: savedToPhotos
        )
    }
}

struct CaptureIndexDocument: Codable, Equatable {
    var schemaVersion: Int = 1
    var records: [CaptureRecord] = []
}
