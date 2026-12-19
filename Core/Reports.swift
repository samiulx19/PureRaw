import Foundation

struct PixelFormat: Codable, Equatable, Hashable {
    let code: UInt32
    let fourCC: String?

    init(_ code: UInt32) {
        self.code = code
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        fourCC = bytes.allSatisfy { (32...126).contains($0) }
            ? String(bytes: bytes, encoding: .ascii) : nil
    }

    var displayName: String {
        let hex = String(format: "0x%08X", code)
        return fourCC.map { "\($0) · \(hex)" } ?? hex
    }
}

enum RAWSelection {
    static func dngCandidates(advertised: [UInt32], dngCompatible: [UInt32],
                              isBayer: (UInt32) -> Bool) -> [UInt32] {
        advertised.filter { isBayer($0) && dngCompatible.contains($0) }
    }
}

struct Lens: Codable, Identifiable, Equatable {
    let id: String       // Local discovery index, scoped to this session.
    let name: String
    let deviceType: String
}

struct FormatDescription: Codable {
    let width: Int32
    let height: Int32
    let mediaSubtype: PixelFormat
}

struct VideoProbe: Codable {
    let activeFormat: FormatDescription?
    let pixelFormats: [PixelFormat]
    let unavailableReason: String?
}

struct LensCapabilities: Codable {
    let measuredAt: Date
    let lens: Lens
    let activeFormat: FormatDescription
    let minISO: Double?
    let maxISO: Double?
    let minExposureSeconds: Double?
    let maxExposureSeconds: Double?
    let advertisedRAW: [PixelFormat]
    let bayerDNGFormats: [PixelFormat]
    let videoProbe: VideoProbe
    var controls: LensControlLimits?
}

struct CapabilityReport: Encodable {
    let schemaVersion = 1
    let exportedAt: Date
    let appVersion: String
    let operatingSystem: String
    let selectedLensID: String?
    let discoveredLenses: [Lens]
    let measurements: [LensCapabilities]
}

struct CaptureMetadata: Encodable {
    let schemaVersion = 4
    let captureID: UUID
    let requestID: Int64
    let requestedAt: Date
    let captureClockSeconds: Double?
    let lens: Lens
    let pixelFormat: PixelFormat
    let rawWidth: Int32
    let rawHeight: Int32
    let byteCount: Int
    let isoSpeedRatings: [Double]?
    let exposureSeconds: Double?
    let fNumber: Double?
    let focalLengthMM: Double?
    let orientation: Int?
    var deviceAtRequest: CameraReadings?
    var previewAtRequest: PreviewFrameTelemetry?
    var metalPreview: MonitorReading?
    var metalFrameAgeMS: Double?
    var metalFrameRejection: String?
    var decodedMinusVideoSampleEV: Double?
    var jpegMeanLinearY: Double?
    var jpegMinusPreviewEV: Double?
    var deliveredMinusPreviewExposureEV: Double?
    var captureFormat: CaptureFormat?
    var renderDiagnostics: RenderDiagnostics?
}
