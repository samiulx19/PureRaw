import AVFoundation

struct PreviewEvidence {
    let stamp: PreviewStamp
    let telemetry: PreviewFrameTelemetry
    let grid: ObservationGrid?
    let yCbCr: Data?
    let matrix: String?
    let primaries: String?
    let transfer: String?
    let sampleMS: Double?

    static func sample(_ buffer: CVPixelBuffer, stamp: PreviewStamp, metadata: PreviewFrameTelemetry) -> PreviewEvidence? {
        let start = ProcessInfo.processInfo.systemUptime
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let grid = ObservationGrid(width: CVPixelBufferGetWidthOfPlane(buffer, 0),
                                   height: CVPixelBufferGetHeightOfPlane(buffer, 0))
        let pitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaPitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard grid.rows > 0, grid.columns > 0,
              CVPixelBufferGetWidthOfPlane(buffer, 1) * 2 >= grid.width,
              CVPixelBufferGetHeightOfPlane(buffer, 1) * 2 >= grid.height else { return nil }
        var samples = [UInt8]()
        samples.reserveCapacity(grid.rows * grid.columns * 3)
        var bins = [Int](repeating: 0, count: 256)
        for r in 0..<grid.rows {
            let row = grid.y(r)
            for c in 0..<grid.columns {
                let x = grid.x(c)
                let luma = y[row * pitch + x]
                let i = (row / 2) * chromaPitch + (x / 2) * 2
                samples.append(luma)
                samples.append(uv[i])
                samples.append(uv[i+1])
                bins[Int(luma)] += 1
            }
        }
        let n = Double(grid.rows * grid.columns)
        var sum = 0.0, shadow = 0.0, bright = 0.0, cumulative = 0.0
        var p10 = 1.0, p50 = 1.0, p90 = 1.0
        for i in bins.indices where bins[i] != 0 {
            let v = PreviewAnalysisMath.normalizedLuma(UInt8(i), videoRange: metadata.videoRange)
            let count = Double(bins[i])
            sum += v * count
            if v <= 0.06 { shadow += count }
            if v >= 0.94 { bright += count }
            if cumulative < n * 0.1 { p10 = v }
            if cumulative < n * 0.5 { p50 = v }
            if cumulative < n * 0.9 { p90 = v }
            cumulative += count
        }
        let tel = PreviewFrameTelemetry(meanLuma: sum/n, p10Luma: p10, p50Luma: p50, p90Luma: p90,
            shadowFraction: shadow/n, highlightFraction: bright/n, videoRange: metadata.videoRange,
            pixelFormatFourCC: metadata.pixelFormatFourCC, activeColorSpace: metadata.activeColorSpace,
            globalToneMappingSupported: metadata.globalToneMappingSupported,
            globalToneMappingEnabled: metadata.globalToneMappingEnabled,
            videoHDRSupported: metadata.videoHDRSupported, videoHDREnabled: metadata.videoHDREnabled,
            previewMode: metadata.previewMode)
        func attachment(_ key: CFString) -> String? {
            CVBufferCopyAttachment(buffer, key, nil) as? String
        }
        return PreviewEvidence(stamp: stamp, telemetry: tel, grid: grid, yCbCr: Data(samples),
            matrix: attachment(kCVImageBufferYCbCrMatrixKey), primaries: attachment(kCVImageBufferColorPrimariesKey),
            transfer: attachment(kCVImageBufferTransferFunctionKey),
            sampleMS: (ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
}

struct PreviewSelection {
    let frame: PreviewEvidence?
    let rejection: String?
    let ageMS: Double?
}
