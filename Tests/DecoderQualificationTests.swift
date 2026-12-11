import Foundation
import XCTest
@testable import PureRAWCore

final class DecoderQualificationTests: XCTestCase {
    func testFloat16ToFloat32KnownValues() {
        // 0.0, -0.0, 1.0, -2.0, 0.5, smallest normal (2^-14), smallest subnormal (2^-24)
        XCTAssertEqual(DecoderQualificationCodec.float16BitsToFloat32(0x0000), 0.0)
        XCTAssertEqual(DecoderQualificationCodec.float16BitsToFloat32(0x3C00), 1.0, accuracy: 1e-7)
        XCTAssertEqual(DecoderQualificationCodec.float16BitsToFloat32(0xC000), -2.0, accuracy: 1e-7)
        XCTAssertEqual(DecoderQualificationCodec.float16BitsToFloat32(0x3800), 0.5, accuracy: 1e-7)
        XCTAssertEqual(DecoderQualificationCodec.float16BitsToFloat32(0x0400), powf(2.0, -14), accuracy: 1e-9)
        XCTAssertEqual(DecoderQualificationCodec.float16BitsToFloat32(0x0001), powf(2.0, -24), accuracy: 1e-10)
        XCTAssertTrue(DecoderQualificationCodec.float16BitsToFloat32(0x7C00).isInfinite)
        XCTAssertTrue(DecoderQualificationCodec.float16BitsToFloat32(0x7E00).isNaN)
    }

    func testLittleEndianFloat32SerializationAndSHA256() {
        let vals: [Float] = [0.0, 0.18, 1.0, -0.25, 2.5, 0.5]
        let bytes = DecoderQualificationCodec.serializeLittleEndianFloat32(vals)
        XCTAssertEqual(bytes.count, vals.count * 4)
        // Verify little-endian IEEE-754 decoding round-trip
        for (i, expected) in vals.enumerated() {
            let offset = i * 4
            let raw = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            XCTAssertEqual(Float(bitPattern: raw), expected)
        }
        let hash = DecoderQualificationCodec.sha256Hex(bytes)
        XCTAssertEqual(hash.count, 64)
        XCTAssertEqual(hash, DecoderQualificationCodec.sha256Hex(bytes))
    }

    func testLinearStatsAndManifestRoundTrip() throws {
        let pixels: [Float] = [
            -0.05, 0.0, 0.5,
             0.18, 0.18, 0.18,
             1.25, 0.995, 2.0,
             0.0, 0.5, 0.25
        ]
        let stats = DecoderQualificationCodec.computeStats(rgbValues: pixels)
        XCTAssertEqual(stats.pixelCount, 4)
        XCTAssertEqual(stats.nonFiniteCount, 0)
        XCTAssertEqual(stats.red.negativeFraction, 0.25, accuracy: 1e-6)
        XCTAssertEqual(stats.red.aboveOneFraction, 0.25, accuracy: 1e-6)
        XCTAssertEqual(stats.green.exactZeroFraction, 0.25, accuracy: 1e-6)
        XCTAssertEqual(stats.green.nearOrAboveOneFraction, 0.25, accuracy: 1e-6)
        XCTAssertEqual(stats.blue.max, 2.0, accuracy: 1e-6)

        XCTAssertEqual(QualificationVariantSpec.standardMatrix.count, 7)
        let data = try JSONEncoder().encode(QualificationVariantSpec.standardMatrix)
        let decoded = try JSONDecoder().decode([QualificationVariantSpec].self, from: data)
        XCTAssertEqual(decoded, QualificationVariantSpec.standardMatrix)
    }

    /// Regression test for V0.5.1 256-row strip vertical-inversion bug using an asymmetric multi-strip synthetic image.
    func testAsymmetricMultiStripTopDownLatticeAndTileExtractionPreservesGlobalCoordinates() {
        let width = 64
        let height = 600 // Spans 3 strips of 256 rows: [0..255], [256..511], [512..599]
        let stripRows = 256
        let stride = 10
        let latticeW = (width + stride - 1) / stride
        let latticeH = (height + stride - 1) / stride
        var latticeRGB = [Float](repeating: -1, count: latticeW * latticeH * 3)

        // Asymmetric pixel encoding: R = y / 1000, G = x / 100, B = (y * 100 + x) / 100000
        func makeStripRGBA(topYStart: Int, hStrip: Int) -> [Float] {
            var buf = [Float](repeating: 0, count: width * hStrip * 4)
            for localTop in 0..<hStrip {
                let gy = topYStart + localTop
                for x in 0..<width {
                    let idx = (localTop * width + x) * 4
                    buf[idx] = Float(gy) / 1000.0
                    buf[idx + 1] = Float(x) / 100.0
                    buf[idx + 2] = Float(gy * 100 + x) / 100000.0
                    buf[idx + 3] = 1.0
                }
            }
            return buf
        }

        var topY = 0
        while topY < height {
            let hStrip = min(stripRows, height - topY)
            let strip = makeStripRGBA(topYStart: topY, hStrip: hStrip)
            DecoderQualificationCodec.sampleTopDownStripIntoLattice(
                stripRGBAFloat32: strip,
                width: width,
                stripHeight: hStrip,
                topYStart: topY,
                stride: stride,
                latticeWidth: latticeW,
                latticeRGB: &latticeRGB
            )
            topY += hStrip
        }

        // Verify EVERY lattice row across all 3 strips increases monotonically and matches exact global (x, y)
        for lr in 0..<latticeH {
            let expectedY = lr * stride
            for lc in 0..<latticeW {
                let expectedX = lc * stride
                let base = (lr * latticeW + lc) * 3
                XCTAssertEqual(latticeRGB[base], Float(expectedY) / 1000.0, accuracy: 1e-6, "Y mismatch at row \(lr)")
                XCTAssertEqual(latticeRGB[base + 1], Float(expectedX) / 100.0, accuracy: 1e-6, "X mismatch at col \(lc)")
                XCTAssertEqual(latticeRGB[base + 2], Float(expectedY * 100 + expectedX) / 100000.0, accuracy: 1e-6)
            }
        }

        // Verify top-down tile extraction preserves exact row ordering without vertical inversion
        let tileBuf = makeStripRGBA(topYStart: 240, hStrip: 32)
        let tileRGB = DecoderQualificationCodec.extractTopDownRGB(fromTopDownRGBAFloat32: tileBuf, width: width, height: 32)
        // Top row of tile (local row 0) must be y=240, bottom row (local row 31) must be y=271
        XCTAssertEqual(tileRGB[0], 0.240, accuracy: 1e-6)
        XCTAssertEqual(tileRGB[(31 * width + 17) * 3], 0.271, accuracy: 1e-6)
        XCTAssertEqual(tileRGB[(31 * width + 17) * 3 + 1], 0.17, accuracy: 1e-6)
    }
}
