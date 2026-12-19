import Foundation
import CoreImage
import Metal
import ImageIO

struct DecoderReadback: Encodable {
    let applied: AppliedCIRAWSettings
    let lensCorrection: Bool
    let orientation: UInt32
    let scale: Float
    let draft: Bool
    let detailSupported: Bool
    let contrastSupported: Bool
    let defaultExposure: Float
    let defaultBaseline: Float
    let defaultVersion: String
}

// Confined to one render on the processing queue. Observations are read-only taps.
final class RenderObservation {
    var effectiveISO: Double?
    var isoSource: String?
    var selectedMode: RenderingEngineMode?
    var overrideAtRender: Bool?
    var decoder: DecoderReadback?
    var defaults: (Float, Float, String)?
    var grid: ObservationGrid?
    var linear: LinearTileSampler?
    var legacyRGB: [Float]?
    var encodedRGB: [Float]?
    var recipeGain: Double?
    var floorNegative = false
    var tapMS = 0.0
    var gpuDecodeMS = 0.0
    var gpuDevelopMS = 0.0

    func measure(_ body: () -> Void) {
        let start = ProcessInfo.processInfo.systemUptime
        body()
        tapMS += (ProcessInfo.processInfo.systemUptime - start) * 1000
    }

    func configure(_ filter: CIRAWFilter, extent: CGRect, native: Bool) {
        measure {
            let space = native ? "extendedLinearITUR_2020" : "extendedLinearSRGB"
            let format = native ? "RGBAf" : "RGBAh"
            let applied = AppliedCIRAWSettings(decoderVersion: filter.decoderVersion.rawValue,
                exposure: filter.exposure, baselineExposure: filter.baselineExposure,
                boostAmount: filter.boostAmount, boostShadowAmount: filter.boostShadowAmount,
                localToneMapAmount: filter.localToneMapAmount, sharpnessAmount: filter.sharpnessAmount,
                moireReductionAmount: filter.moireReductionAmount,
                luminanceNoiseReductionAmount: filter.luminanceNoiseReductionAmount,
                colorNoiseReductionAmount: filter.colorNoiseReductionAmount,
                contrastAmount: filter.isContrastSupported ? filter.contrastAmount : 0,
                detailAmount: filter.isDetailSupported ? filter.detailAmount : 0,
                shadowBias: filter.shadowBias, gamutMappingEnabled: filter.isGamutMappingEnabled,
                extendedDynamicRangeAmount: filter.extendedDynamicRangeAmount,
                neutralTemperature: filter.neutralTemperature, neutralTint: filter.neutralTint,
                workingColorSpace: space, workingFormat: format, outputColorSpace: space, outputFormat: format)
            if let defaults {
                decoder = DecoderReadback(applied: applied, lensCorrection: filter.isLensCorrectionEnabled,
                    orientation: filter.orientation.rawValue, scale: Float(filter.scaleFactor),
                    draft: filter.isDraftModeEnabled, detailSupported: filter.isDetailSupported,
                    contrastSupported: filter.isContrastSupported, defaultExposure: defaults.0,
                    defaultBaseline: defaults.1, defaultVersion: defaults.2)
            }
            grid = ObservationGrid(width: Int(extent.width), height: Int(extent.height))
            if native { linear = LinearTileSampler(width: Int(extent.width), height: Int(extent.height)) }
        }
    }

    func preTextureTile(_ input: MTLTexture, start: Int, rows: Int, halo: Int) {
        measure {
            linear?.append(input, start: start, count: rows, haloTop: halo)
        }
    }

    func recordTimings(decode: MTLCommandBuffer, develop: MTLCommandBuffer) {
        measure {
            gpuDecodeMS += max(0, decode.gpuEndTime - decode.gpuStartTime) * 1000
            gpuDevelopMS += max(0, develop.gpuEndTime - develop.gpuStartTime) * 1000
        }
    }

    func tile(_ input: MTLTexture, start: Int, rows: Int, halo: Int,
              decode: MTLCommandBuffer, develop: MTLCommandBuffer) {
        measure {
            linear?.append(input, start: start, count: rows, haloTop: halo)
            gpuDecodeMS += max(0, decode.gpuEndTime - decode.gpuStartTime) * 1000
            gpuDevelopMS += max(0, develop.gpuEndTime - develop.gpuStartTime) * 1000
        }
    }

    func output(_ bytes: Data) {
        guard let grid, bytes.count == grid.width * grid.height * 4 else { return }
        measure {
            var result = [Float]()
            result.reserveCapacity(grid.rows * grid.columns * 3)
            for r in 0..<grid.rows {
                for c in 0..<grid.columns {
                    let index = 4 * (grid.y(r) * grid.width + grid.x(c))
                    for k in 0..<3 { result.append(Float(bytes[index+k]) / 255) }
                }
            }
            encodedRGB = result
        }
    }

    // CI legacy has no materialized linear buffer. Sample its original lazy graph
    // only after JPEG creation, without replacing the image sent to the encoder.
    func legacy(_ input: CIImage, context: CIContext, space: CGColorSpace, output: CGImage) {
        guard let grid else { return }
        measure {
            let extent = input.extent.integral
            let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            let scale = CGAffineTransform(scaleX: CGFloat(grid.columns) / extent.width,
                                          y: CGFloat(grid.rows) / extent.height)
            let sample = input.transformed(by: transform).samplingNearest().transformed(by: scale)
            var rgba = [Float](repeating: 0, count: grid.rows * grid.columns * 4)
            rgba.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                context.render(sample, toBitmap: base, rowBytes: grid.columns * 16,
                    bounds: CGRect(x: 0, y: 0, width: grid.columns, height: grid.rows),
                    format: .RGBAf, colorSpace: space)
            }
            legacyRGB = rgba.indices.compactMap { $0 % 4 == 3 ? nil : rgba[$0] }
            encodedRGB = Self.sampleSRGB(output, grid: grid)
        }
    }

    static func sampleSRGB(_ image: CGImage, grid: ObservationGrid) -> [Float]? {
        guard image.width == grid.width, image.height == grid.height,
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: grid.columns, height: grid.rows,
                  bitsPerComponent: 8, bytesPerRow: grid.columns * 4, space: color,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: grid.columns, height: grid.rows))
        var rgb = [Float]()
        for i in 0..<(grid.columns * grid.rows) {
            for c in 0..<3 { rgb.append(Float(bytes[4*i+c]) / 255) }
        }
        return rgb
    }
}
