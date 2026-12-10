import AVFoundation
import Combine

final class HistogramFeed: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published private(set) var bins = [Int]()
    private let output = AVCaptureVideoDataOutput()
    private let samples = DispatchQueue(label: "org.pureraw.preview.luma", qos: .utility)
    private var lastTime = -Double.infinity

    // The session queue owns attachment. Reject a graph that compromises the existing still path.
    func attach(to session: AVCaptureSession, device: AVCaptureDevice, photos: AVCapturePhotoOutput) throws {
        let before = Set(CapabilityReader.candidates(photos))
        let format = device.activeFormat
        session.beginConfiguration()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CameraFailure("This lens cannot add the histogram output.")
        }
        output.alwaysDiscardsLateVideoFrames = true
        session.addOutput(output)
        session.commitConfiguration()
        let supported = output.availableVideoPixelFormatTypes
        let choices = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        guard let type = choices.first(where: supported.contains), output.connection(with: .video) != nil else {
            detach(from: session)
            throw CameraFailure("No supported luma plane is available for this lens.")
        }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: type]
        guard device.activeFormat == format, before.isSubset(of: Set(CapabilityReader.candidates(photos))) else {
            detach(from: session)
            throw CameraFailure("Histogram unavailable with this lens’s still-photo format.")
        }
        output.setSampleBufferDelegate(self, queue: samples)
    }

    func detach(from session: AVCaptureSession) {
        output.setSampleBufferDelegate(nil, queue: nil)
        session.beginConfiguration()
        session.removeOutput(output)
        session.commitConfiguration()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastTime >= 0.20, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPlaneCount(buffer) == 2 else { return }
        lastTime = now
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let p = address.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let limited = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var counts = Array(repeating: 0, count: PreviewLuma.binCount)
        for y in stride(from: 0, to: height, by: max(1, height / 48)) {
            for x in stride(from: 0, to: width, by: max(1, width / 80)) {
                counts[PreviewLuma.bin(p[y * rowBytes + x], videoRange: limited)] += 1
            }
        }
        let result = counts
        DispatchQueue.main.async { self.bins = result }
    }
}
