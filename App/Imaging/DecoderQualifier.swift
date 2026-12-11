import AVFoundation
import CoreImage
import Foundation
import ImageIO
import os
import UIKit

struct QualificationBundleResult {
    let directoryURL: URL
    let zipURL: URL
    let manifest: DecoderQualificationManifest
    let reportMarkdown: String
    let previewImage: UIImage?
}

/// Diagnostic-only CIRAWFilter qualification runner for physical iPhone hardware.
/// Never modifies original DNG files and never replaces production RawEngine (Imaging Engine 1.0).
final class DecoderQualifier {
    private let documentsRoot: URL
    private let stripRows = 256
    private let tileSize = 256
    private let latticeStride = 10

    init(documentsRoot: URL) {
        self.documentsRoot = documentsRoot
    }

    func qualify(
        dngData: Data,
        fileName: String,
        progress: @escaping @Sendable (String) -> Void
    ) throws -> QualificationBundleResult {
        let totalStart = ProcessInfo.processInfo.systemUptime
        let sourceSHA = DecoderQualificationCodec.sha256Hex(dngData)
        let sourceMeta = extractSourceMetadata(dngData: dngData, fileName: fileName, sha256: sourceSHA)
        let deviceMeta = captureDeviceEnvironment()

        progress("Probing runtime CIRAWFilter capabilities…")
        let capabilities = try probeCapabilities(dngData: dngData)

        let timestamp = Self.isoStamp()
        let shortHash = String(sourceSHA.prefix(10))
        let bundleName = "PureRAW-DecoderQual-\(shortHash)-\(timestamp)"
        let diagRoot = documentsRoot
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("DecoderQualification", isDirectory: true)
        let bundleDir = diagRoot.appendingPathComponent(bundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        var tileOrigins: [(name: String, x: Int, y: Int)]? = nil
        var variantResults: [QualificationVariantResult] = []
        var previewImage: UIImage? = nil

        let matrix = QualificationVariantSpec.standardMatrix
        for (idx, spec) in matrix.enumerated() {
            progress("Running variant \(idx + 1)/\(matrix.count): \(spec.id)…")
            let (result, maybePreview) = runVariant(
                spec: spec,
                dngData: dngData,
                bundleDir: bundleDir,
                fixedTileOrigins: &tileOrigins,
                capturePreview: (idx == 0)
            )
            if let maybePreview { previewImage = maybePreview }
            variantResults.append(result)
        }

        let totalMs = max(0, (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0)
        let manifest = DecoderQualificationManifest(
            schemaVersion: DecoderQualificationSchema.version,
            generatedAtUTC: Self.iso8601UTC(),
            coordinateConvention: "Top-down row-major RGB (y=0 top, x=0 left) in CIRAWFilter oriented output coordinates; Core Image bottom-left bitmap rows are flipped to top-down on extraction.",
            source: sourceMeta,
            device: deviceMeta,
            runtimeCapabilities: capabilities,
            variants: variantResults,
            totalDurationMs: totalMs
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: bundleDir.appendingPathComponent("qualification_manifest.json"), options: .atomic)

        let reportMD = DecoderQualificationCodec.renderMarkdownReport(manifest: manifest)
        try Data(reportMD.utf8).write(to: bundleDir.appendingPathComponent("REPORT.md"), options: .atomic)

        progress("Packaging local diagnostic ZIP archive…")
        let zipURL = try zipDirectoryNatively(bundleDir, to: diagRoot.appendingPathComponent("\(bundleName).zip"))

        return QualificationBundleResult(
            directoryURL: bundleDir,
            zipURL: zipURL,
            manifest: manifest,
            reportMarkdown: reportMD,
            previewImage: previewImage
        )
    }

    private func probeCapabilities(dngData: Data) throws -> CIRAWRuntimeCapabilities {
        guard let filter = CIRAWFilter(imageData: dngData, identifierHint: AVFileType.dng.rawValue) else {
            throw CameraFailure("CIRAWFilter could not open Bayer DNG data.")
        }
        let supported = filter.supportedDecoderVersions.map(\.rawValue)
        let defaultDec = filter.decoderVersion.rawValue
        let pre9 = RawDecoderPolicy.selectPreVersion9(from: supported)
        if let chosen = pre9, let match = filter.supportedDecoderVersions.first(where: { $0.rawValue == chosen }) {
            filter.decoderVersion = match
        }
        return CIRAWRuntimeCapabilities(
            supportedDecoderVersions: supported,
            defaultDecoderVersion: defaultDec,
            selectedPreVersion9Decoder: pre9,
            activeDecoderVersion: filter.decoderVersion.rawValue,
            availableInputKeys: filter.inputKeys.sorted(),
            isColorNoiseReductionSupported: filter.isColorNoiseReductionSupported,
            isLuminanceNoiseReductionSupported: filter.isLuminanceNoiseReductionSupported,
            isSharpnessSupported: filter.isSharpnessSupported,
            isContrastSupported: filter.isContrastSupported,
            isDetailSupported: filter.isDetailSupported,
            isMoireReductionSupported: filter.isMoireReductionSupported,
            isLocalToneMapSupported: filter.isLocalToneMapSupported,
            defaultExposure: filter.exposure,
            defaultBaselineExposure: filter.baselineExposure,
            defaultBoostAmount: filter.boostAmount,
            defaultBoostShadowAmount: filter.boostShadowAmount,
            defaultLocalToneMapAmount: filter.localToneMapAmount,
            defaultSharpnessAmount: filter.sharpnessAmount,
            defaultMoireReductionAmount: filter.moireReductionAmount,
            defaultLuminanceNoiseReductionAmount: filter.luminanceNoiseReductionAmount,
            defaultColorNoiseReductionAmount: filter.colorNoiseReductionAmount,
            defaultContrastAmount: filter.contrastAmount,
            defaultDetailAmount: filter.detailAmount,
            defaultShadowBias: filter.shadowBias,
            defaultGamutMappingEnabled: filter.isGamutMappingEnabled,
            defaultExtendedDynamicRangeAmount: filter.extendedDynamicRangeAmount,
            defaultNeutralTemperature: filter.neutralTemperature,
            defaultNeutralTint: filter.neutralTint,
            defaultNeutralChromaticityX: Double(filter.neutralChromaticity.x),
            defaultNeutralChromaticityY: Double(filter.neutralChromaticity.y),
            nativeWidth: Int(filter.nativeSize.width.rounded()),
            nativeHeight: Int(filter.nativeSize.height.rounded()),
            filterOrientationRawValue: filter.orientation.rawValue
        )
    }

    private func runVariant(
        spec: QualificationVariantSpec,
        dngData: Data,
        bundleDir: URL,
        fixedTileOrigins: inout [(name: String, x: Int, y: Int)]?,
        capturePreview: Bool
    ) -> (QualificationVariantResult, UIImage?) {
        let memBefore = availableMemoryBytes()
        let start = ProcessInfo.processInfo.systemUptime

        return autoreleasepool {
            do {
                guard let filter = CIRAWFilter(imageData: dngData, identifierHint: AVFileType.dng.rawValue) else {
                    throw CameraFailure("CIRAWFilter initialization failed.")
                }

                if spec.usePreVersion9Policy,
                   let chosen = RawDecoderPolicy.selectPreVersion9(from: filter.supportedDecoderVersions.map(\.rawValue)),
                   let match = filter.supportedDecoderVersions.first(where: { $0.rawValue == chosen }) {
                    filter.decoderVersion = match
                }

                filter.isDraftModeEnabled = false
                filter.scaleFactor = 1.0

                if spec.disableAppleEnhancements {
                    filter.exposure = 0.0
                    filter.boostAmount = 0.0
                    filter.boostShadowAmount = 0.0
                    filter.localToneMapAmount = 0.0
                    filter.sharpnessAmount = 0.0
                    filter.moireReductionAmount = 0.0
                    filter.luminanceNoiseReductionAmount = 0.0
                    filter.colorNoiseReductionAmount = 0.0
                    if filter.isContrastSupported { filter.contrastAmount = 0.0 }
                    if filter.isDetailSupported { filter.detailAmount = 0.0 }
                    filter.shadowBias = 0.0
                }
                if spec.forceBaselineExposureZero {
                    filter.baselineExposure = 0.0
                }
                if let gamut = spec.gamutMappingEnabled {
                    filter.isGamutMappingEnabled = gamut
                }
                if let edr = spec.extendedDynamicRangeAmount {
                    filter.extendedDynamicRangeAmount = edr
                }

                let cgSpaceName: CFString = (spec.colorSpace == .extendedLinearRec2020)
                    ? CGColorSpace.extendedLinearITUR_2020
                    : CGColorSpace.extendedLinearSRGB
                guard let targetColorSpace = CGColorSpace(name: cgSpaceName) else {
                    throw CameraFailure("Could not construct CGColorSpace \(spec.colorSpace.rawValue).")
                }

                let workingFormat: CIFormat = (spec.precision == .float16) ? .RGBAh : .RGBAf
                let ctx = CIContext(options: [
                    .workingColorSpace: targetColorSpace,
                    .workingFormat: workingFormat,
                    .outputColorSpace: targetColorSpace,
                    .cacheIntermediates: false,
                    .useSoftwareRenderer: false
                ])

                guard let outputImage = filter.outputImage else {
                    throw CameraFailure("CIRAWFilter produced nil outputImage.")
                }

                let extent = outputImage.extent.integral
                let width = Int(extent.width)
                let height = Int(extent.height)
                guard width > 0, height > 0 else {
                    throw CameraFailure("CIRAWFilter produced empty extent.")
                }

                // Stream 256-row strips to compute exact full-frame stats + exact integer-strided lattice without allocating full-frame Float32 RGBA.
                let latticeW = (width + latticeStride - 1) / latticeStride
                let latticeH = (height + latticeStride - 1) / latticeStride
                var latticeRGB = [Float](repeating: 0, count: latticeW * latticeH * 3)

                var mins = [Double.infinity, Double.infinity, Double.infinity]
                var maxs = [-Double.infinity, -Double.infinity, -Double.infinity]
                var sums = [0.0, 0.0, 0.0]
                var negs = [0, 0, 0]
                var zeros = [0, 0, 0]
                var gtOne = [0, 0, 0]
                var ge99 = [0, 0, 0]
                var nonFinite = 0

                // Track brightest and darkest tile candidate coordinates on first variant (grid of 256x256 blocks)
                var bestBrightY = -Double.infinity
                var bestBrightOrigin = (x: max(0, (width - tileSize) / 2), y: max(0, (height - tileSize) / 2))
                var bestDarkY = Double.infinity
                var bestDarkOrigin = (x: max(0, (width - tileSize) / 2), y: max(0, (height - tileSize) / 2))

                let maxStripBytesF32 = width * stripRows * 4 * MemoryLayout<Float>.size
                let maxStripBytesF16 = width * stripRows * 4 * MemoryLayout<UInt16>.size
                var f32Strip = spec.precision == .float32 ? [Float](repeating: 0, count: width * stripRows * 4) : []
                var f16Strip = spec.precision == .float16 ? [UInt16](repeating: 0, count: width * stripRows * 4) : []
                _ = (maxStripBytesF32, maxStripBytesF16)

                var topYStart = 0
                while topYStart < height {
                    let hStrip = min(stripRows, height - topYStart)
                    // Core Image bottom-left origin: topYStart..<(topYStart+hStrip) maps to ciMinY = extent.minY + (height - (topYStart + hStrip))
                    let ciMinY = extent.minY + CGFloat(height - (topYStart + hStrip))
                    let stripBounds = CGRect(x: extent.minX, y: ciMinY, width: CGFloat(width), height: CGFloat(hStrip))

                    autoreleasepool {
                        if spec.precision == .float32 {
                            f32Strip.withUnsafeMutableBytes { rawBuf in
                                ctx.render(
                                    outputImage,
                                    toBitmap: rawBuf.baseAddress!,
                                    rowBytes: width * 4 * MemoryLayout<Float>.size,
                                    bounds: stripBounds,
                                    format: .RGBAf,
                                    colorSpace: targetColorSpace
                                )
                            }
                        } else {
                            f16Strip.withUnsafeMutableBytes { rawBuf in
                                ctx.render(
                                    outputImage,
                                    toBitmap: rawBuf.baseAddress!,
                                    rowBytes: width * 4 * MemoryLayout<UInt16>.size,
                                    bounds: stripBounds,
                                    format: .RGBAh,
                                    colorSpace: targetColorSpace
                                )
                            }
                        }
                    }

                    for localTop in 0..<hStrip {
                        let globalY = topYStart + localTop
                        // Flip Core Image bottom-up strip row to top-down row index
                        let bmpRow = (hStrip - 1) - localTop
                        let rowOffset = bmpRow * width * 4
                        let takeLatticeRow = (globalY % latticeStride == 0)
                        let latRow = globalY / latticeStride

                        for x in 0..<width {
                            let idx = rowOffset + x * 4
                            let r: Float
                            let g: Float
                            let b: Float
                            if spec.precision == .float32 {
                                r = f32Strip[idx]
                                g = f32Strip[idx + 1]
                                b = f32Strip[idx + 2]
                            } else {
                                r = DecoderQualificationCodec.float16BitsToFloat32(f16Strip[idx])
                                g = DecoderQualificationCodec.float16BitsToFloat32(f16Strip[idx + 1])
                                b = DecoderQualificationCodec.float16BitsToFloat32(f16Strip[idx + 2])
                            }

                            let vals = (Double(r), Double(g), Double(b))
                            let arr3 = [vals.0, vals.1, vals.2]
                            for c in 0..<3 {
                                let v = arr3[c]
                                if !v.isFinite {
                                    nonFinite += 1
                                    continue
                                }
                                if v < mins[c] { mins[c] = v }
                                if v > maxs[c] { maxs[c] = v }
                                sums[c] += v
                                if v < 0.0 { negs[c] += 1 }
                                if v == 0.0 { zeros[c] += 1 }
                                if v > 1.0 { gtOne[c] += 1 }
                                if v >= 0.99 { ge99[c] += 1 }
                            }

                            if takeLatticeRow && (x % latticeStride == 0) {
                                let latCol = x / latticeStride
                                let outBase = (latRow * latticeW + latCol) * 3
                                latticeRGB[outBase] = r
                                latticeRGB[outBase + 1] = g
                                latticeRGB[outBase + 2] = b
                            }
                        }
                    }

                    topYStart += hStrip
                }

                // Release strip buffers before tile extraction
                f32Strip.removeAll(keepingCapacity: false)
                f16Strip.removeAll(keepingCapacity: false)

                // Select deterministic tile origins once on the first variant using the strided lattice
                if fixedTileOrigins == nil {
                    let cx = max(0, (width - tileSize) / 2)
                    let cy = max(0, (height - tileSize) / 2)
                    let blockLat = max(4, tileSize / latticeStride)
                    let stepLat = max(2, blockLat / 2)
                    var ly = 0
                    while ly + blockLat <= latticeH {
                        var lx = 0
                        while lx + blockLat <= latticeW {
                            var sumY = 0.0
                            var maxY = 0.0
                            var n = 0
                            for dy in 0..<blockLat {
                                for dx in 0..<blockLat {
                                    let p = ((ly + dy) * latticeW + (lx + dx)) * 3
                                    let luma = 0.2627 * Double(latticeRGB[p]) + 0.6780 * Double(latticeRGB[p + 1]) + 0.0593 * Double(latticeRGB[p + 2])
                                    if luma.isFinite {
                                        sumY += luma
                                        if luma > maxY { maxY = luma }
                                        n += 1
                                    }
                                }
                            }
                            if n > 0 {
                                let meanY = sumY / Double(n)
                                let brightScore = meanY * 0.4 + maxY * 0.6
                                let ox = min(max(0, lx * latticeStride), max(0, width - tileSize))
                                let oy = min(max(0, ly * latticeStride), max(0, height - tileSize))
                                if brightScore > bestBrightY {
                                    bestBrightY = brightScore
                                    bestBrightOrigin = (ox, oy)
                                }
                                if meanY < bestDarkY {
                                    bestDarkY = meanY
                                    bestDarkOrigin = (ox, oy)
                                }
                            }
                            lx += stepLat
                        }
                        ly += stepLat
                    }
                    fixedTileOrigins = [
                        (name: "tile_0_center", x: cx, y: cy),
                        (name: "tile_1_brightest", x: bestBrightOrigin.x, y: bestBrightOrigin.y),
                        (name: "tile_2_darkest", x: bestDarkOrigin.x, y: bestDarkOrigin.y),
                    ]
                }

                // Write strided lattice + 3 exact 256x256 lossless Float32 RGB tiles
                let variantDir = bundleDir.appendingPathComponent(spec.id, isDirectory: true)
                try FileManager.default.createDirectory(at: variantDir, withIntermediateDirectories: true)
                var descriptors: [SampleArrayDescriptor] = []

                let latData = DecoderQualificationCodec.serializeLittleEndianFloat32(latticeRGB)
                let latRel = "\(spec.id)/strided_lattice.f32"
                try latData.write(to: bundleDir.appendingPathComponent(latRel), options: .atomic)
                descriptors.append(SampleArrayDescriptor(
                    name: "strided_lattice",
                    relativePath: latRel,
                    kind: "strided_lattice",
                    originX: 0,
                    originY: 0,
                    width: latticeW,
                    height: latticeH,
                    strideX: latticeStride,
                    strideY: latticeStride,
                    byteLength: latData.count,
                    sha256: DecoderQualificationCodec.sha256Hex(latData)
                ))

                for tile in (fixedTileOrigins ?? []) {
                    let tw = min(tileSize, width - tile.x)
                    let th = min(tileSize, height - tile.y)
                    guard tw > 0, th > 0 else { continue }
                    let tileRGB = extractTileTopDownRGB(
                        image: outputImage,
                        extent: extent,
                        fullHeight: height,
                        originX: tile.x,
                        originY: tile.y,
                        tileWidth: tw,
                        tileHeight: th,
                        precision: spec.precision,
                        colorSpace: targetColorSpace,
                        context: ctx
                    )
                    let tData = DecoderQualificationCodec.serializeLittleEndianFloat32(tileRGB)
                    let rel = "\(spec.id)/\(tile.name).f32"
                    try tData.write(to: bundleDir.appendingPathComponent(rel), options: .atomic)
                    descriptors.append(SampleArrayDescriptor(
                        name: tile.name,
                        relativePath: rel,
                        kind: "crop_tile",
                        originX: tile.x,
                        originY: tile.y,
                        width: tw,
                        height: th,
                        strideX: 1,
                        strideY: 1,
                        byteLength: tData.count,
                        sha256: DecoderQualificationCodec.sha256Hex(tData)
                    ))
                }

                var previewImg: UIImage? = nil
                if capturePreview, let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) {
                    let scale = min(1.0, 640.0 / Double(max(width, height)))
                    let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    if let cg = ctx.createCGImage(scaled, from: scaled.extent.integral, format: .RGBA8, colorSpace: srgbSpace) {
                        previewImg = UIImage(cgImage: cg)
                    }
                }

                let totalPx = width * height
                let inv = 1.0 / Double(max(1, totalPx))
                func makeCh(_ c: Int) -> ChannelStats {
                    ChannelStats(
                        min: mins[c].isFinite ? mins[c] : 0,
                        max: maxs[c].isFinite ? maxs[c] : 0,
                        mean: sums[c] * inv,
                        negativeFraction: Double(negs[c]) * inv,
                        exactZeroFraction: Double(zeros[c]) * inv,
                        aboveOneFraction: Double(gtOne[c]) * inv,
                        nearOrAboveOneFraction: Double(ge99[c]) * inv
                    )
                }
                let stats = LinearSampleStats(pixelCount: totalPx, red: makeCh(0), green: makeCh(1), blue: makeCh(2), nonFiniteCount: nonFinite)

                let applied = AppliedCIRAWSettings(
                    decoderVersion: filter.decoderVersion.rawValue,
                    exposure: filter.exposure,
                    baselineExposure: filter.baselineExposure,
                    boostAmount: filter.boostAmount,
                    boostShadowAmount: filter.boostShadowAmount,
                    localToneMapAmount: filter.localToneMapAmount,
                    sharpnessAmount: filter.sharpnessAmount,
                    moireReductionAmount: filter.moireReductionAmount,
                    luminanceNoiseReductionAmount: filter.luminanceNoiseReductionAmount,
                    colorNoiseReductionAmount: filter.colorNoiseReductionAmount,
                    contrastAmount: filter.isContrastSupported ? filter.contrastAmount : 0,
                    detailAmount: filter.isDetailSupported ? filter.detailAmount : 0,
                    shadowBias: filter.shadowBias,
                    gamutMappingEnabled: filter.isGamutMappingEnabled,
                    extendedDynamicRangeAmount: filter.extendedDynamicRangeAmount,
                    neutralTemperature: filter.neutralTemperature,
                    neutralTint: filter.neutralTint,
                    workingColorSpace: spec.colorSpace.rawValue,
                    workingFormat: spec.precision == .float16 ? "CIFormat.RGBAh" : "CIFormat.RGBAf",
                    outputColorSpace: spec.colorSpace.rawValue,
                    outputFormat: spec.precision == .float16 ? "CIFormat.RGBAh->Float32" : "CIFormat.RGBAf"
                )

                let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000.0)
                let res = QualificationVariantResult(
                    spec: spec,
                    appliedSettings: applied,
                    outputWidth: width,
                    outputHeight: height,
                    orientationApplied: Int(filter.orientation.rawValue),
                    decodeDurationMs: elapsedMs,
                    availableMemoryBeforeBytes: memBefore,
                    availableMemoryAfterBytes: availableMemoryBytes(),
                    fullFrameStats: stats,
                    samples: descriptors,
                    error: nil
                )
                return (res, previewImg)
            } catch {
                let emptyCh = ChannelStats(min: 0, max: 0, mean: 0, negativeFraction: 0, exactZeroFraction: 0, aboveOneFraction: 0, nearOrAboveOneFraction: 0)
                let emptyStats = LinearSampleStats(pixelCount: 0, red: emptyCh, green: emptyCh, blue: emptyCh, nonFiniteCount: 0)
                let emptyApplied = AppliedCIRAWSettings(
                    decoderVersion: "error", exposure: 0, baselineExposure: 0, boostAmount: 0,
                    boostShadowAmount: 0, localToneMapAmount: 0, sharpnessAmount: 0, moireReductionAmount: 0,
                    luminanceNoiseReductionAmount: 0, colorNoiseReductionAmount: 0, contrastAmount: 0, detailAmount: 0,
                    shadowBias: 0, gamutMappingEnabled: false, extendedDynamicRangeAmount: 0, neutralTemperature: 0,
                    neutralTint: 0, workingColorSpace: spec.colorSpace.rawValue, workingFormat: "",
                    outputColorSpace: spec.colorSpace.rawValue, outputFormat: ""
                )
                let errRes = QualificationVariantResult(
                    spec: spec,
                    appliedSettings: emptyApplied,
                    outputWidth: 0,
                    outputHeight: 0,
                    orientationApplied: 1,
                    decodeDurationMs: max(0, (ProcessInfo.processInfo.systemUptime - start) * 1000.0),
                    availableMemoryBeforeBytes: memBefore,
                    availableMemoryAfterBytes: availableMemoryBytes(),
                    fullFrameStats: emptyStats,
                    samples: [],
                    error: error.localizedDescription
                )
                return (errRes, nil)
            }
        }
    }

    private func extractTileTopDownRGB(
        image: CIImage,
        extent: CGRect,
        fullHeight: Int,
        originX: Int,
        originY: Int,
        tileWidth: Int,
        tileHeight: Int,
        precision: QualificationPrecision,
        colorSpace: CGColorSpace,
        context: CIContext
    ) -> [Float] {
        let ciMinY = extent.minY + CGFloat(fullHeight - (originY + tileHeight))
        let bounds = CGRect(x: extent.minX + CGFloat(originX), y: ciMinY, width: CGFloat(tileWidth), height: CGFloat(tileHeight))
        var outRGB = [Float](repeating: 0, count: tileWidth * tileHeight * 3)

        if precision == .float32 {
            var rgba = [Float](repeating: 0, count: tileWidth * tileHeight * 4)
            rgba.withUnsafeMutableBytes { buf in
                context.render(image, toBitmap: buf.baseAddress!, rowBytes: tileWidth * 4 * MemoryLayout<Float>.size, bounds: bounds, format: .RGBAf, colorSpace: colorSpace)
            }
            for topRow in 0..<tileHeight {
                let bmpRow = (tileHeight - 1) - topRow
                for x in 0..<tileWidth {
                    let src = (bmpRow * tileWidth + x) * 4
                    let dst = (topRow * tileWidth + x) * 3
                    outRGB[dst] = rgba[src]
                    outRGB[dst + 1] = rgba[src + 1]
                    outRGB[dst + 2] = rgba[src + 2]
                }
            }
        } else {
            var rgba = [UInt16](repeating: 0, count: tileWidth * tileHeight * 4)
            rgba.withUnsafeMutableBytes { buf in
                context.render(image, toBitmap: buf.baseAddress!, rowBytes: tileWidth * 4 * MemoryLayout<UInt16>.size, bounds: bounds, format: .RGBAh, colorSpace: colorSpace)
            }
            for topRow in 0..<tileHeight {
                let bmpRow = (tileHeight - 1) - topRow
                for x in 0..<tileWidth {
                    let src = (bmpRow * tileWidth + x) * 4
                    let dst = (topRow * tileWidth + x) * 3
                    outRGB[dst] = DecoderQualificationCodec.float16BitsToFloat32(rgba[src])
                    outRGB[dst + 1] = DecoderQualificationCodec.float16BitsToFloat32(rgba[src + 1])
                    outRGB[dst + 2] = DecoderQualificationCodec.float16BitsToFloat32(rgba[src + 2])
                }
            }
        }
        return outRGB
    }

    private func extractSourceMetadata(dngData: Data, fileName: String, sha256: String) -> SourceDNGMetadataSummary {
        var orientation: Int?
        var pixelWidth: Int?
        var pixelHeight: Int?
        var iso: Double?
        var exposureSeconds: Double?
        var fNumber: Double?
        var lensModel: String?
        var make: String?
        var model: String?
        var baselineExposure: Double?
        var asShotNeutral: [Double]?

        if let src = CGImageSourceCreateWithData(dngData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            orientation = props[kCGImagePropertyOrientation] as? Int
            pixelWidth = props[kCGImagePropertyPixelWidth] as? Int
            pixelHeight = props[kCGImagePropertyPixelHeight] as? Int

            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                make = tiff[kCGImagePropertyTIFFMake] as? String
                model = tiff[kCGImagePropertyTIFFModel] as? String
                if orientation == nil {
                    orientation = tiff[kCGImagePropertyTIFFOrientation] as? Int
                }
            }
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = isos.first {
                    iso = first.doubleValue
                }
                exposureSeconds = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue
                fNumber = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue
                lensModel = exif[kCGImagePropertyExifLensModel] as? String
            }
            if let dng = props[kCGImagePropertyDNGDictionary] as? [CFString: Any] {
                baselineExposure = (dng[kCGImagePropertyDNGBaselineExposure] as? NSNumber)?.doubleValue
                if let neutral = dng[kCGImagePropertyDNGAsShotNeutral] as? [NSNumber] {
                    asShotNeutral = neutral.map(\.doubleValue)
                }
            }
        }

        return SourceDNGMetadataSummary(
            fileName: fileName,
            byteCount: dngData.count,
            sha256: sha256,
            exifOrientation: orientation,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            iso: iso,
            exposureSeconds: exposureSeconds,
            fNumber: fNumber,
            lensModel: lensModel,
            make: make,
            model: model,
            dngBaselineExposure: baselineExposure,
            dngAsShotNeutral: asShotNeutral
        )
    }

    private func captureDeviceEnvironment() -> DeviceEnvironmentSummary {
        var sysInfo = utsname()
        uname(&sysInfo)
        let machine = withUnsafePointer(to: &sysInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "5"
        let bundleID = bundle.bundleIdentifier ?? "org.pureraw.camera"
        return DeviceEnvironmentSummary(
            machineIdentifier: machine,
            marketingModel: UIDevice.current.model,
            systemName: UIDevice.current.systemName,
            systemVersion: UIDevice.current.systemVersion,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            availableMemoryStartBytes: availableMemoryBytes(),
            appVersion: version,
            buildNumber: build,
            bundleIdentifier: bundleID
        )
    }

    private func availableMemoryBytes() -> UInt64? {
        let avail = os_proc_available_memory()
        return avail > 0 ? UInt64(avail) : nil
    }

    private func zipDirectoryNatively(_ folderURL: URL, to destinationZipURL: URL) throws -> URL {
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: folderURL, options: [.forUploading], error: &coordError) { tempZipURL in
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destinationZipURL.path) {
                    try fm.removeItem(at: destinationZipURL)
                }
                try fm.copyItem(at: tempZipURL, to: destinationZipURL)
            } catch {
                copyError = error
            }
        }
        if let coordError { throw coordError }
        if let copyError { throw copyError }
        return destinationZipURL
    }

    private static func iso8601UTC() -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: Date())
    }

    private static func isoStamp() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return fmt.string(from: Date())
    }
}
