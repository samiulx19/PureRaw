import AVFoundation
import ImageIO

struct CameraFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// A new delegate and settings object belong to each shutter request.
final class RAWPhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let requestID: Int64
    private let requestedFormat: OSType
    private let lens: Lens
    private let requestedAt = Date()
    private let readings: CameraReadings
    private let previewTelemetry: PreviewFrameTelemetry?
    private let workQueue: DispatchQueue
    private let completion: (Result<CapturedRAW, Error>) -> Void
    private var processed: Result<CapturedRAW, Error>?
    private var completed = false

    init(requestID: Int64, format: OSType, lens: Lens, readings: CameraReadings,
         previewTelemetry: PreviewFrameTelemetry? = nil,
         workQueue: DispatchQueue, completion: @escaping (Result<CapturedRAW, Error>) -> Void) {
        self.requestID = requestID
        self.requestedFormat = format
        self.lens = lens
        self.readings = readings
        self.previewTelemetry = previewTelemetry
        self.workQueue = workQueue
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        workQueue.async {
            self.processed = Result {
                if let error { throw error }
                guard photo.resolvedSettings.uniqueID == self.requestID, photo.isRawPhoto,
                      let buffer = photo.pixelBuffer else {
                    throw CameraFailure("The camera did not deliver the requested RAW buffer.")
                }
                let type = CVPixelBufferGetPixelFormatType(buffer)
                guard type == self.requestedFormat, AVCapturePhotoOutput.isBayerRAWPixelFormat(type) else {
                    throw CameraFailure("The delivered pixel format did not match the requested Bayer format.")
                }
                guard let data = photo.fileDataRepresentation(), !data.isEmpty else {
                    throw CameraFailure("AVFoundation could not produce DNG file data.")
                }
                let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
                func numeric(_ key: CFString) -> Double? {
                    guard let value = (exif?[key as String] as? NSNumber)?.doubleValue,
                          value.isFinite else { return nil }
                    return value
                }
                let iso = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber]
                let size = photo.resolvedSettings.rawPhotoDimensions
                let time = photo.timestamp.seconds
                let metadata = CaptureMetadata(
                    captureID: UUID(), requestID: self.requestID, requestedAt: self.requestedAt,
                    captureClockSeconds: time.isFinite ? time : nil, lens: self.lens,
                    pixelFormat: PixelFormat(type), rawWidth: size.width, rawHeight: size.height,
                    byteCount: data.count, isoSpeedRatings: iso?.map(\.doubleValue),
                    exposureSeconds: numeric(kCGImagePropertyExifExposureTime),
                    fNumber: numeric(kCGImagePropertyExifFNumber),
                    focalLengthMM: numeric(kCGImagePropertyExifFocalLength),
                    orientation: (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue,
                    deviceAtRequest: self.readings,
                    previewAtRequest: self.previewTelemetry
                )
                return CapturedRAW(data: data, metadata: metadata)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        workQueue.async {
            guard !self.completed else { return }
            self.completed = true
            let result: Result<CapturedRAW, Error> = Result {
                if let error { throw error }
                guard settings.uniqueID == self.requestID, let processed = self.processed else {
                    throw CameraFailure("Capture ended without a matching RAW result.")
                }
                return try processed.get()
            }
            self.processed = nil
            self.completion(result)
        }
    }
}
