import CryptoKit
import Foundation

/// Schema version for iOS CIRAWFilter decoder qualification bundles consumed by PureRAW Desktop Lab.
public enum DecoderQualificationSchema {
    public static let version = "PureRAW-iOS-DecoderQual-v1.1"
}

public enum QualificationColorSpace: String, Codable, Equatable, CaseIterable {
    case extendedLinearSRGB = "kCGColorSpaceExtendedLinearSRGB"
    case extendedLinearRec2020 = "kCGColorSpaceExtendedLinearITUR_2020"
}

public enum QualificationPrecision: String, Codable, Equatable {
    case float32 = "RGBAf_float32"
    case float16 = "RGBAh_float16_decoded_to_float32"
}

public struct QualificationVariantSpec: Codable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let usePreVersion9Policy: Bool
    public let disableAppleEnhancements: Bool
    public let forceBaselineExposureZero: Bool
    public let gamutMappingEnabled: Bool?
    public let extendedDynamicRangeAmount: Float?
    public let colorSpace: QualificationColorSpace
    public let precision: QualificationPrecision

    public static let standardMatrix: [QualificationVariantSpec] = [
        QualificationVariantSpec(
            id: "pre9_neutral_linear_srgb_f32",
            title: "Pre-RAW-9 Neutral · Extended Linear sRGB · Float32",
            usePreVersion9Policy: true,
            disableAppleEnhancements: true,
            forceBaselineExposureZero: false,
            gamutMappingEnabled: nil,
            extendedDynamicRangeAmount: 0.0,
            colorSpace: .extendedLinearSRGB,
            precision: .float32
        ),
        QualificationVariantSpec(
            id: "pre9_neutral_linear_rec2020_f32",
            title: "Pre-RAW-9 Neutral · Extended Linear Rec.2020 · Float32",
            usePreVersion9Policy: true,
            disableAppleEnhancements: true,
            forceBaselineExposureZero: false,
            gamutMappingEnabled: nil,
            extendedDynamicRangeAmount: 0.0,
            colorSpace: .extendedLinearRec2020,
            precision: .float32
        ),
        QualificationVariantSpec(
            id: "pre9_neutral_linear_srgb_f16",
            title: "Pre-RAW-9 Neutral · Extended Linear sRGB · Float16",
            usePreVersion9Policy: true,
            disableAppleEnhancements: true,
            forceBaselineExposureZero: false,
            gamutMappingEnabled: nil,
            extendedDynamicRangeAmount: 0.0,
            colorSpace: .extendedLinearSRGB,
            precision: .float16
        ),
        QualificationVariantSpec(
            id: "pre9_baseline_exp_zero_f32",
            title: "Pre-RAW-9 Neutral · BaselineExposure=0 · Linear Rec.2020 · Float32",
            usePreVersion9Policy: true,
            disableAppleEnhancements: true,
            forceBaselineExposureZero: true,
            gamutMappingEnabled: nil,
            extendedDynamicRangeAmount: 0.0,
            colorSpace: .extendedLinearRec2020,
            precision: .float32
        ),
        QualificationVariantSpec(
            id: "pre9_gamut_map_off_f32",
            title: "Pre-RAW-9 Neutral · GamutMapping=OFF · Linear Rec.2020 · Float32",
            usePreVersion9Policy: true,
            disableAppleEnhancements: true,
            forceBaselineExposureZero: false,
            gamutMappingEnabled: false,
            extendedDynamicRangeAmount: 0.0,
            colorSpace: .extendedLinearRec2020,
            precision: .float32
        ),
        QualificationVariantSpec(
            id: "pre9_edr_enabled_f32",
            title: "Pre-RAW-9 Neutral · EDR=1.0 · Linear Rec.2020 · Float32",
            usePreVersion9Policy: true,
            disableAppleEnhancements: true,
            forceBaselineExposureZero: false,
            gamutMappingEnabled: nil,
            extendedDynamicRangeAmount: 1.0,
            colorSpace: .extendedLinearRec2020,
            precision: .float32
        ),
        QualificationVariantSpec(
            id: "pre9_apple_defaults_f32",
            title: "Pre-RAW-9 Apple Defaults (Control) · Linear Rec.2020 · Float32",
            usePreVersion9Policy: true,
            disableAppleEnhancements: false,
            forceBaselineExposureZero: false,
            gamutMappingEnabled: nil,
            extendedDynamicRangeAmount: nil,
            colorSpace: .extendedLinearRec2020,
            precision: .float32
        ),
    ]
}

public struct ChannelStats: Codable, Equatable {
    public let min: Double
    public let max: Double
    public let mean: Double
    public let negativeFraction: Double
    public let exactZeroFraction: Double
    public let aboveOneFraction: Double
    public let nearOrAboveOneFraction: Double

    public init(
        min: Double,
        max: Double,
        mean: Double,
        negativeFraction: Double,
        exactZeroFraction: Double,
        aboveOneFraction: Double,
        nearOrAboveOneFraction: Double
    ) {
        self.min = min
        self.max = max
        self.mean = mean
        self.negativeFraction = negativeFraction
        self.exactZeroFraction = exactZeroFraction
        self.aboveOneFraction = aboveOneFraction
        self.nearOrAboveOneFraction = nearOrAboveOneFraction
    }
}

public struct LinearSampleStats: Codable, Equatable {
    public let pixelCount: Int
    public let red: ChannelStats
    public let green: ChannelStats
    public let blue: ChannelStats
    public let nonFiniteCount: Int

    public init(pixelCount: Int, red: ChannelStats, green: ChannelStats, blue: ChannelStats, nonFiniteCount: Int) {
        self.pixelCount = pixelCount
        self.red = red
        self.green = green
        self.blue = blue
        self.nonFiniteCount = nonFiniteCount
    }
}

public struct SampleArrayDescriptor: Codable, Equatable {
    public let name: String
    public let relativePath: String
    public let kind: String  // "crop_tile" or "strided_lattice"
    public let originX: Int  // top-left x in oriented output image coordinates (top-down row order)
    public let originY: Int  // top-left y in oriented output image coordinates (top-down row order)
    public let width: Int
    public let height: Int
    public let strideX: Int
    public let strideY: Int
    public let channels: Int
    public let dtype: String
    public let byteOrder: String
    public let layout: String
    public let byteLength: Int
    public let sha256: String

    public init(
        name: String,
        relativePath: String,
        kind: String,
        originX: Int,
        originY: Int,
        width: Int,
        height: Int,
        strideX: Int,
        strideY: Int,
        channels: Int = 3,
        dtype: String = "ieee754_float32",
        byteOrder: String = "little",
        layout: String = "row_major_C_top_down_RGB",
        byteLength: Int,
        sha256: String
    ) {
        self.name = name
        self.relativePath = relativePath
        self.kind = kind
        self.originX = originX
        self.originY = originY
        self.width = width
        self.height = height
        self.strideX = strideX
        self.strideY = strideY
        self.channels = channels
        self.dtype = dtype
        self.byteOrder = byteOrder
        self.layout = layout
        self.byteLength = byteLength
        self.sha256 = sha256
    }
}

public struct CIRAWRuntimeCapabilities: Codable, Equatable {
    public let supportedDecoderVersions: [String]
    public let defaultDecoderVersion: String
    public let selectedPreVersion9Decoder: String?
    public let activeDecoderVersion: String
    public let availableInputKeys: [String]
    public let isColorNoiseReductionSupported: Bool
    public let isLuminanceNoiseReductionSupported: Bool
    public let isSharpnessSupported: Bool
    public let isContrastSupported: Bool
    public let isDetailSupported: Bool
    public let isMoireReductionSupported: Bool
    public let isLocalToneMapSupported: Bool
    public let defaultExposure: Float
    public let defaultBaselineExposure: Float
    public let defaultBoostAmount: Float
    public let defaultBoostShadowAmount: Float
    public let defaultLocalToneMapAmount: Float
    public let defaultSharpnessAmount: Float
    public let defaultMoireReductionAmount: Float
    public let defaultLuminanceNoiseReductionAmount: Float
    public let defaultColorNoiseReductionAmount: Float
    public let defaultContrastAmount: Float
    public let defaultDetailAmount: Float
    public let defaultShadowBias: Float
    public let defaultGamutMappingEnabled: Bool
    public let defaultExtendedDynamicRangeAmount: Float
    public let defaultNeutralTemperature: Float
    public let defaultNeutralTint: Float
    public let defaultNeutralChromaticityX: Double
    public let defaultNeutralChromaticityY: Double
    public let nativeWidth: Int
    public let nativeHeight: Int
    public let filterOrientationRawValue: UInt32
}

public struct AppliedCIRAWSettings: Codable, Equatable {
    public let decoderVersion: String
    public let exposure: Float
    public let baselineExposure: Float
    public let boostAmount: Float
    public let boostShadowAmount: Float
    public let localToneMapAmount: Float
    public let sharpnessAmount: Float
    public let moireReductionAmount: Float
    public let luminanceNoiseReductionAmount: Float
    public let colorNoiseReductionAmount: Float
    public let contrastAmount: Float
    public let detailAmount: Float
    public let shadowBias: Float
    public let gamutMappingEnabled: Bool
    public let extendedDynamicRangeAmount: Float
    public let neutralTemperature: Float
    public let neutralTint: Float
    public let workingColorSpace: String
    public let workingFormat: String
    public let outputColorSpace: String
    public let outputFormat: String
}

public struct QualificationVariantResult: Codable, Equatable {
    public let spec: QualificationVariantSpec
    public let appliedSettings: AppliedCIRAWSettings
    public let outputWidth: Int
    public let outputHeight: Int
    public let orientationApplied: Int
    public let decodeDurationMs: Double
    public let availableMemoryBeforeBytes: UInt64?
    public let availableMemoryAfterBytes: UInt64?
    public let fullFrameStats: LinearSampleStats
    public let samples: [SampleArrayDescriptor]
    public let error: String?
}

public struct SourceDNGMetadataSummary: Codable, Equatable {
    public let fileName: String
    public let byteCount: Int
    public let sha256: String
    public let exifOrientation: Int?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let iso: Double?
    public let exposureSeconds: Double?
    public let fNumber: Double?
    public let lensModel: String?
    public let make: String?
    public let model: String?
    public let dngBaselineExposure: Double?
    public let dngAsShotNeutral: [Double]?
}

public struct DeviceEnvironmentSummary: Codable, Equatable {
    public let machineIdentifier: String
    public let marketingModel: String
    public let systemName: String
    public let systemVersion: String
    public let physicalMemoryBytes: UInt64
    public let availableMemoryStartBytes: UInt64?
    public let appVersion: String
    public let buildNumber: String
    public let bundleIdentifier: String
}

public struct DecoderQualificationManifest: Codable, Equatable {
    public let schemaVersion: String
    public let generatedAtUTC: String
    public let coordinateConvention: String
    public let source: SourceDNGMetadataSummary
    public let device: DeviceEnvironmentSummary
    public let runtimeCapabilities: CIRAWRuntimeCapabilities
    public let variants: [QualificationVariantResult]
    public let totalDurationMs: Double
}

public enum DecoderQualificationCodec {
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Convert IEEE-754 binary16 bit pattern to Float32 portably across macOS and iOS architectures.
    public static func float16BitsToFloat32(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = UInt32((bits & 0x7C00) >> 10)
        let frac = UInt32(bits & 0x03FF)

        if exp == 0 {
            if frac == 0 {
                return Float(bitPattern: sign)
            }
            // Subnormal half-float
            var m = frac
            var e: Int32 = -14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            let fFrac = m << 13
            return Float(bitPattern: sign | fExp | fFrac)
        } else if exp == 31 {
            // Inf or NaN
            let fExp: UInt32 = 0xFF << 23
            let fFrac = frac << 13
            return Float(bitPattern: sign | fExp | fFrac)
        } else {
            let fExp = (exp + 112) << 23
            let fFrac = frac << 13
            return Float(bitPattern: sign | fExp | fFrac)
        }
    }

    /// Extract top-down interleaved RGB Float32 from a top-down RGBA Float32 bitmap produced by CIContext.render(_:toBitmap:...).
    /// Note: CIContext.render(_:toBitmap:...) writes scanlines top-to-bottom (row 0 = top of bounds), so NO per-strip vertical flip is applied.
    public static func extractTopDownRGB(fromTopDownRGBAFloat32 rgba: [Float], width: Int, height: Int) -> [Float] {
        var outRGB = [Float](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            let srcRow = row * width * 4
            let dstRow = row * width * 3
            for x in 0..<width {
                let s = srcRow + x * 4
                let d = dstRow + x * 3
                outRGB[d] = rgba[s]
                outRGB[d + 1] = rgba[s + 1]
                outRGB[d + 2] = rgba[s + 2]
            }
        }
        return outRGB
    }

    /// Extract top-down interleaved RGB Float32 from a top-down RGBA Float16 (UInt16 bit pattern) bitmap produced by CIContext.render(_:toBitmap:...).
    public static func extractTopDownRGB(fromTopDownRGBAFloat16 rgba: [UInt16], width: Int, height: Int) -> [Float] {
        var outRGB = [Float](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            let srcRow = row * width * 4
            let dstRow = row * width * 3
            for x in 0..<width {
                let s = srcRow + x * 4
                let d = dstRow + x * 3
                outRGB[d] = float16BitsToFloat32(rgba[s])
                outRGB[d + 1] = float16BitsToFloat32(rgba[s + 1])
                outRGB[d + 2] = float16BitsToFloat32(rgba[s + 2])
            }
        }
        return outRGB
    }

    /// Copy strided top-down pixels from one horizontal strip [topYStart ..< topYStart + stripHeight) into a global top-down lattice buffer.
    public static func sampleTopDownStripIntoLattice(
        stripRGBAFloat32: [Float],
        width: Int,
        stripHeight: Int,
        topYStart: Int,
        stride: Int,
        latticeWidth: Int,
        latticeRGB: inout [Float]
    ) {
        for localTop in 0..<stripHeight {
            let globalY = topYStart + localTop
            guard globalY % stride == 0 else { continue }
            let latRow = globalY / stride
            let rowOffset = localTop * width * 4
            var x = 0
            var latCol = 0
            while x < width && latCol < latticeWidth {
                let idx = rowOffset + x * 4
                let outBase = (latRow * latticeWidth + latCol) * 3
                latticeRGB[outBase] = stripRGBAFloat32[idx]
                latticeRGB[outBase + 1] = stripRGBAFloat32[idx + 1]
                latticeRGB[outBase + 2] = stripRGBAFloat32[idx + 2]
                x += stride
                latCol += 1
            }
        }
    }

    /// Serialize interleaved Float32 RGB samples into explicit little-endian IEEE-754 bytes.
    public static func serializeLittleEndianFloat32(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * MemoryLayout<UInt32>.size)
        for v in values {
            var le = v.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Compute exact per-channel statistics over interleaved RGB Float32 values.
    public static func computeStats(rgbValues: [Float]) -> LinearSampleStats {
        let count = rgbValues.count / 3
        guard count > 0 else {
            let zero = ChannelStats(min: 0, max: 0, mean: 0, negativeFraction: 0, exactZeroFraction: 0, aboveOneFraction: 0, nearOrAboveOneFraction: 0)
            return LinearSampleStats(pixelCount: 0, red: zero, green: zero, blue: zero, nonFiniteCount: 0)
        }
        var mins = [Double.infinity, Double.infinity, Double.infinity]
        var maxs = [-Double.infinity, -Double.infinity, -Double.infinity]
        var sums = [0.0, 0.0, 0.0]
        var negs = [0, 0, 0]
        var zeros = [0, 0, 0]
        var gtOne = [0, 0, 0]
        var ge99 = [0, 0, 0]
        var nonFinite = 0

        for i in 0..<count {
            let base = i * 3
            for c in 0..<3 {
                let v = Double(rgbValues[base + c])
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
        }
        let inv = 1.0 / Double(count)
        func make(_ c: Int) -> ChannelStats {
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
        return LinearSampleStats(pixelCount: count, red: make(0), green: make(1), blue: make(2), nonFiniteCount: nonFinite)
    }

    /// Generate a concise human-readable Markdown diagnostic report for local inspection.
    public static func renderMarkdownReport(manifest: DecoderQualificationManifest) -> String {
        var lines: [String] = []
        lines.append("# PureRAW iOS CIRAWFilter Decoder Qualification Report")
        lines.append("")
        lines.append("- **Schema:** `\(manifest.schemaVersion)`")
        lines.append("- **Generated (UTC):** `\(manifest.generatedAtUTC)`")
        lines.append("- **Device:** `\(manifest.device.machineIdentifier)` (\(manifest.device.marketingModel)), \(manifest.device.systemName) \(manifest.device.systemVersion)")
        lines.append("- **App:** `\(manifest.device.bundleIdentifier)` v\(manifest.device.appVersion) (\(manifest.device.buildNumber))")
        lines.append("- **Source DNG:** `\(manifest.source.fileName)` (\(manifest.source.byteCount) bytes)")
        lines.append("- **Source SHA-256:** `\(manifest.source.sha256)`")
        lines.append("- **EXIF Orientation:** `\(manifest.source.exifOrientation.map(String.init) ?? "unknown")` · **DNG BaselineExposure:** `\(manifest.source.dngBaselineExposure.map { String(format: "%+.4f EV", $0) } ?? "unknown")`")
        lines.append("- **Total Qualification Duration:** \(String(format: "%.1f ms", manifest.totalDurationMs))")
        lines.append("")
        lines.append("## Runtime CIRAWFilter Capabilities")
        let cap = manifest.runtimeCapabilities
        lines.append("- **Supported Decoder Versions:** `\(cap.supportedDecoderVersions.joined(separator: ", "))`")
        lines.append("- **Default Decoder:** `\(cap.defaultDecoderVersion)` · **Selected Pre-RAW-9:** `\(cap.selectedPreVersion9Decoder ?? "none")` · **Active:** `\(cap.activeDecoderVersion)`")
        lines.append("- **Native Size:** \(cap.nativeWidth) × \(cap.nativeHeight) · **Filter Orientation:** `\(cap.filterOrientationRawValue)`")
        lines.append("- **Default BaselineExposure:** `\(String(format: "%+.4f", cap.defaultBaselineExposure))` · **Boost:** `\(cap.defaultBoostAmount)` · **LocalToneMap:** `\(cap.defaultLocalToneMapAmount)` · **GamutMap:** `\(cap.defaultGamutMappingEnabled)` · **EDR:** `\(cap.defaultExtendedDynamicRangeAmount)`")
        lines.append("- **Supported Controls:** ColorNR=\(cap.isColorNoiseReductionSupported), LumaNR=\(cap.isLuminanceNoiseReductionSupported), Sharpness=\(cap.isSharpnessSupported), Contrast=\(cap.isContrastSupported), Detail=\(cap.isDetailSupported), Moire=\(cap.isMoireReductionSupported), LocalToneMap=\(cap.isLocalToneMapSupported)")
        lines.append("")
        lines.append("## Variant Telemetry")
        lines.append("| Variant | Decoder | Space / Precision | Decode (ms) | Mean RGB | Max RGB | `> 1.0` % (R/G/B) | `< 0` % (R/G/B) |")
        lines.append("| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |")
        for v in manifest.variants {
            if let err = v.error {
                lines.append("| `\(v.spec.id)` | — | — | — | ERROR: \(err) | — | — | — |")
                continue
            }
            let s = v.fullFrameStats
            let meanStr = String(format: "%.4f / %.4f / %.4f", s.red.mean, s.green.mean, s.blue.mean)
            let maxStr = String(format: "%.3f / %.3f / %.3f", s.red.max, s.green.max, s.blue.max)
            let gtStr = String(format: "%.3f / %.3f / %.3f", s.red.aboveOneFraction * 100, s.green.aboveOneFraction * 100, s.blue.aboveOneFraction * 100)
            let negStr = String(format: "%.3f / %.3f / %.3f", s.red.negativeFraction * 100, s.green.negativeFraction * 100, s.blue.negativeFraction * 100)
            lines.append("| `\(v.spec.id)` | `\(v.appliedSettings.decoderVersion)` | `\(v.spec.colorSpace.rawValue)` / `\(v.spec.precision.rawValue)` | \(String(format: "%.1f", v.decodeDurationMs)) | \(meanStr) | \(maxStr) | \(gtStr) | \(negStr) |")
        }
        lines.append("")
        lines.append("Compare this bundle on desktop against `PureRAW-decoder-v2-r2` using `python lab/compare_ios_decoder.py --bundle <bundle.zip> --dng <original.dng>`.")
        return lines.joined(separator: "\n") + "\n"
    }
}
