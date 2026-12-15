import CoreImage
import ImageIO

enum FlatRAW {
    static func companion(for original: URL) -> URL {
        original.deletingLastPathComponent().appendingPathComponent("Flat", isDirectory: true)
            .appendingPathComponent(original.deletingPathExtension().lastPathComponent + "-flat.dng")
    }

    // An export copy only. Support the camera's single-IFD classic TIFF Bayer
    // layout. Never guess offsets for thumbnail-first DNGs, BigTIFF or SubIFDs.
    static func export(_ original: Data) -> Data? {
        guard original.count >= 14, original.count < Int(UInt32.max)-10 else { return nil }
        return original.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Data? in
            guard bytes[0] == bytes[1], bytes[0] == 73 || bytes[0] == 77 else { return nil }
            let le = bytes[0] == 73
            func number(_ p: Int, _ n: Int) -> Int {
                var value = 0
                for i in 0..<n { value = (value << 8) | Int(bytes[p + (le ? n-1-i : i)]) }
                return value
            }
            let start = number(4,4)
            guard number(2,2) == 42, start >= 8, start <= bytes.count-6 else { return nil }
            let end = start+2+12*number(start,2)
            guard end <= bytes.count-4, number(end,4) == 0 else { return nil }
            var cfa = false, dng = false
            var field: Int?
            for tag in stride(from: start+2, to: end, by: 12) {
                switch number(tag,2) {
                case 262: cfa = number(tag+2,2) == 3 && number(tag+4,4) == 1 && number(tag+8,2) == 32803
                case 330, 513, 514, 50940: return nil
                case 50706: dng = number(tag+2,2) == 1 && number(tag+4,4) == 4
                case 50730:
                    let offset = number(tag+8,4)
                    guard field == nil, number(tag+2,2) == 10, number(tag+4,4) == 1,
                          offset >= end+4, offset <= bytes.count-8, number(offset+4,4) != 0 else { return nil }
                    field = tag+8
                default: break
                }
            }
            guard dng, cfa, let field else { return nil }
            // Redirect just BaselineExposure to a new 0/1 SRATIONAL. Never
            // overwrite a potentially shared rational, raw strip or tile.
            var copy = original
            if !copy.count.isMultiple(of: 2) { copy.append(0) }
            let offset = copy.count
            for i in 0..<4 {
                copy[copy.startIndex+field+i] = UInt8(truncatingIfNeeded: offset >> (8*(le ? i : 3-i)))
            }
            copy.append(contentsOf: le ? [0,0,0,0,1,0,0,0] : [0,0,0,0,0,0,0,1])
            return copy
        }
    }

    static let context = CIContext(options: [
        .workingColorSpace: NativeLinearPipeline.rec2020LinearSpace,
        .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false
    ])

    static func thumbnail(_ data: Data, maxEdge: Int) -> CGImage? {
        guard maxEdge > 0, let raw = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else { return nil }
        NativeLinearPipeline.configure(raw, for: .g4(.natural))
        raw.baselineExposure = 0
        // The filter only supplies the neutral decode. No profile is evaluated.
        let edge = max(raw.nativeSize.width, raw.nativeSize.height)
        guard edge > 0 else { return nil }
        raw.scaleFactor = Float(min(1, CGFloat(maxEdge) / edge))
        guard let image = raw.outputImage else { return nil }
        let scale = min(1,CGFloat(maxEdge)/max(image.extent.width,image.extent.height))
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(resized, from: resized.extent,
                                     format: .RGBA8, colorSpace: MonitorLuma.srgb)
    }
}
