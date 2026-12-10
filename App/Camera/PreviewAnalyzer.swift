import AVFoundation
import Combine
import CoreGraphics
import UIKit

// Single shared preview-analysis output for Histogram (Luma & RGB), Focus Peaking,
// Exposure Zebras (+ Shadow Warning), and Highlight Priority preview metering.
// Note: All analysis operates on downsampled preview frames, never RAW sensor data or saved captures.
final class PreviewAnalyzer: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published private(set) var histogram = HistogramData()
    @Published private(set) var overlayImage: CGImage?

    private let output = AVCaptureVideoDataOutput()
    private let samples = DispatchQueue(label: "org.pureraw.preview.analysis", qos: .utility)
    private let stateLock = NSLock()
    private var settings = AnalysisSettings()
    private var thermalConstrained = false

    private var lastAnalysisTime: Double = -Double.infinity
    private var lastFrameTime: Double = 0
    private var smoothedFPS: Double = 0
    private var droppedCount: Int = 0
    private var isAttached = false

    // Reused RGBA buffer for compact 160x120 overlay (zero per-frame heap churn).
    private let overlayW = 160
    private let overlayH = 120
    private var rgbaBuffer: [UInt8]
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    var onBrightFraction: ((Double) -> Void)?
    var onMetrics: ((Double, Double, Int) -> Void)?

    override init() {
        rgbaBuffer = [UInt8](repeating: 0, count: 160 * 120 * 4)
        super.init()
    }

    func updateSettings(_ newSettings: AnalysisSettings, thermalConstrained: Bool) {
        stateLock.lock()
        settings = newSettings
        self.thermalConstrained = thermalConstrained
        let needsOverlay = newSettings.needsOverlayImage
        let needsHist = newSettings.histogramMode.isEnabled
        stateLock.unlock()

        if !needsOverlay {
            DispatchQueue.main.async {
                if self.overlayImage != nil { self.overlayImage = nil }
            }
        }
        if !needsHist {
            DispatchQueue.main.async {
                if !self.histogram.luma.isEmpty || !self.histogram.red.isEmpty {
                    self.histogram = HistogramData()
                }
            }
        }
    }

    // Session queue owns attachment. Rejects any graph change that compromises Bayer DNG still formats.
    func attach(to session: AVCaptureSession, device: AVCaptureDevice, photos: AVCapturePhotoOutput) throws {
        guard !isAttached else { return }
        let before = Set(CapabilityReader.candidates(photos))
        let format = device.activeFormat
        session.beginConfiguration()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CameraFailure("This lens cannot attach the preview analysis output.")
        }
        output.alwaysDiscardsLateVideoFrames = true
        session.addOutput(output)
        session.commitConfiguration()

        let supported = output.availableVideoPixelFormatTypes
        let choices = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        guard let type = choices.first(where: supported.contains), output.connection(with: .video) != nil else {
            detach(from: session)
            throw CameraFailure("No supported YCbCr preview plane is available for this lens.")
        }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: type]
        guard device.activeFormat == format, before.isSubset(of: Set(CapabilityReader.candidates(photos))) else {
            detach(from: session)
            throw CameraFailure("Preview analysis unavailable with this lens’s still-photo format.")
        }
        output.setSampleBufferDelegate(self, queue: samples)
        isAttached = true
    }

    func detach(from session: AVCaptureSession) {
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.outputs.contains(where: { $0 === output }) {
            session.beginConfiguration()
            session.removeOutput(output)
            session.commitConfiguration()
        }
        isAttached = false
        DispatchQueue.main.async {
            self.overlayImage = nil
            self.histogram = HistogramData()
        }
    }

    func updateRotation(angle: CGFloat, fallbackOrientation: AVCaptureVideoOrientation) {
        guard let connection = output.connection(with: .video) else { return }
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = fallbackOrientation
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        droppedCount += 1
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastFrameTime > 0 {
            let dt = now - lastFrameTime
            if dt > 0.001 && dt < 1.0 {
                let instantFPS = 1.0 / dt
                smoothedFPS = smoothedFPS == 0 ? instantFPS : (smoothedFPS * 0.8 + instantFPS * 0.2)
            }
        }
        lastFrameTime = now

        stateLock.lock()
        let active = settings
        let constrained = thermalConstrained
        stateLock.unlock()

        guard active.needsVideoFeed else { return }

        let minInterval: Double = constrained ? 0.33 : (active.needsOverlayImage ? 0.11 : 0.20)
        guard now - lastAnalysisTime >= minInterval else { return }
        lastAnalysisTime = now

        let analysisStart = ProcessInfo.processInfo.systemUptime
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPlaneCount(buffer) == 2 else { return }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        guard let yAddr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let yPtr = yAddr.assumingMemoryBound(to: UInt8.self)
        let yW = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard yW > 4, yH > 4 else { return }

        let uvPtr = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self)
        let uvW = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)

        let videoRange = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        // 1. Histograms + Highlight Priority bright fraction
        var histData = HistogramData()
        var brightPixels = 0
        var totalSampled = 0
        let wantsRGB = active.histogramMode == .rgb && uvPtr != nil
        if active.histogramMode == .luma {
            histData.luma = [Int](repeating: 0, count: PreviewLuma.binCount)
        } else if wantsRGB {
            histData.red = [Int](repeating: 0, count: PreviewLuma.binCount)
            histData.green = [Int](repeating: 0, count: PreviewLuma.binCount)
            histData.blue = [Int](repeating: 0, count: PreviewLuma.binCount)
        }

        if active.histogramMode.isEnabled || active.highlightPriorityActive {
            let stepY = max(1, yH / 48)
            let stepX = max(1, yW / 64)
            for y in stride(from: 0, to: yH, by: stepY) {
                let rowOffset = y * yRow
                let uvY = min(uvH - 1, y / 2)
                let uvRowOffset = uvY * uvRow
                for x in stride(from: 0, to: yW, by: stepX) {
                    let ySample = yPtr[rowOffset + x]
                    totalSampled += 1
                    if active.highlightPriorityActive {
                        let norm = PreviewAnalysisMath.normalizedLuma(ySample, videoRange: videoRange)
                        if norm >= 0.94 { brightPixels += 1 }
                    }
                    if active.histogramMode == .luma {
                        histData.luma[PreviewLuma.bin(ySample, videoRange: videoRange)] += 1
                    } else if wantsRGB, let uvPtr {
                        let uvX = min(uvW - 1, x / 2) * 2
                        let cb = uvPtr[uvRowOffset + uvX]
                        let cr = uvPtr[uvRowOffset + uvX + 1]
                        let rgb = PreviewAnalysisMath.rgbFromYCbCr(y: ySample, cb: cb, cr: cr, videoRange: videoRange)
                        histData.red[PreviewLuma.bin(rgb.r, videoRange: false)] += 1
                        histData.green[PreviewLuma.bin(rgb.g, videoRange: false)] += 1
                        histData.blue[PreviewLuma.bin(rgb.b, videoRange: false)] += 1
                    }
                }
            }
        }

        // 2. Focus Peaking + Exposure Zebras overlay into reused 160x120 RGBA buffer
        var builtOverlay: CGImage?
        if active.needsOverlayImage {
            let outW = overlayW
            let outH = overlayH
            let peakingRGB: (UInt8, UInt8, UInt8)
            switch active.peakingColor {
            case .red: peakingRGB = (255, 58, 48)
            case .yellow: peakingRGB = (255, 214, 10)
            case .white, .off: peakingRGB = (255, 255, 255)
            }
            let doPeaking = active.peakingColor.isEnabled
            let doZebra = active.zebraThreshold.isEnabled
            let doShadow = active.shadowWarning

            rgbaBuffer.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for oy in 0..<outH {
                    let sy = min(yH - 2, max(1, (oy * yH) / outH))
                    let row = sy * yRow
                    let upRow = (sy - 1) * yRow
                    let dnRow = (sy + 1) * yRow
                    for ox in 0..<outW {
                        let sx = min(yW - 2, max(1, (ox * yW) / outW))
                        let cLuma = PreviewAnalysisMath.normalizedLuma(yPtr[row + sx], videoRange: videoRange)
                        let idx = (oy * outW + ox) * 4

                        var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 0

                        // Diagonal zebra pattern ((ox + oy) % 6 < 2)
                        let isStripe = ((ox + oy) % 6) < 2
                        if doZebra && isStripe && PreviewAnalysisMath.isHighlightZebra(luma: cLuma, threshold: active.zebraThreshold) {
                            r = 255; g = 210; b = 60; a = 215
                        } else if doShadow && isStripe && PreviewAnalysisMath.isShadowWarning(luma: cLuma, enabled: true) {
                            r = 64; g = 166; b = 255; a = 195
                        } else if doPeaking {
                            let l = PreviewAnalysisMath.normalizedLuma(yPtr[row + sx - 1], videoRange: videoRange)
                            let ri = PreviewAnalysisMath.normalizedLuma(yPtr[row + sx + 1], videoRange: videoRange)
                            let u = PreviewAnalysisMath.normalizedLuma(yPtr[upRow + sx], videoRange: videoRange)
                            let d = PreviewAnalysisMath.normalizedLuma(yPtr[dnRow + sx], videoRange: videoRange)
                            if PreviewAnalysisMath.isPeakingEdge(centerLuma: cLuma, left: l, right: ri, up: u, down: d,
                                                                 sensitivity: active.peakingSensitivity) {
                                r = peakingRGB.0; g = peakingRGB.1; b = peakingRGB.2; a = 230
                            }
                        }
                        base[idx] = r
                        base[idx + 1] = g
                        base[idx + 2] = b
                        base[idx + 3] = a
                    }
                }
            }

            let data = Data(rgbaBuffer)
            if let provider = CGDataProvider(data: data as CFData) {
                builtOverlay = CGImage(
                    width: outW, height: outH,
                    bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outW * 4,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                )
            }
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - analysisStart) * 1000.0
        let fps = smoothedFPS
        let drops = droppedCount
        let brightFraction = totalSampled > 0 ? Double(brightPixels) / Double(totalSampled) : 0

        if active.highlightPriorityActive {
            onBrightFraction?(brightFraction)
        }
        onMetrics?(fps, elapsedMs, drops)

        DispatchQueue.main.async {
            if active.histogramMode.isEnabled {
                self.histogram = histData
            }
            if active.needsOverlayImage {
                self.overlayImage = builtOverlay
            }
        }
    }
}
