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
}
