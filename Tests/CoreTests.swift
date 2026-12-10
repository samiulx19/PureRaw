import Foundation
import XCTest
@testable import PureRAWCore

final class CoreTests: XCTestCase {
    func testOnlyAdvertisedBayerFormatsCompatibleWithDNGSurvive() {
        // Synthetic identifiers exercise policy without implying any hardware support.
        let candidates = RAWSelection.dngCandidates(advertised: [3, 7, 8, 2], dngCompatible: [7, 2, 3, 9]) {
            [2, 3, 8, 9].contains($0)
        }
        XCTAssertEqual(candidates, [3, 2])
        XCTAssertTrue(RAWSelection.dngCandidates(advertised: [7], dngCompatible: [7]) { _ in false }.isEmpty)
        XCTAssertTrue(RAWSelection.dngCandidates(advertised: [8], dngCompatible: []) { _ in true }.isEmpty)
    }

    func testPixelFormatKeepsNonPrintableCodes() throws {
        XCTAssertEqual(PixelFormat(0x34323076).fourCC, "420v")
        let numeric = PixelFormat(32)
        XCTAssertNil(numeric.fourCC)
        let bytes = try JSONEncoder().encode(numeric)
        XCTAssertEqual(try JSONDecoder().decode(PixelFormat.self, from: bytes).code, 32)
    }

    private let lens = Lens(id: "lens-1", name: "Test", deviceType: "test")
    private func withStore(_ body: (CaptureStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(CaptureStore(documents: root.appendingPathComponent("Documents"),
                              stagingRoot: root.appendingPathComponent("tmp")))
    }

    private func metadata(count: Int, exposure: Double? = nil) -> CaptureMetadata {
        CaptureMetadata(captureID: UUID(), requestID: 1, requestedAt: Date(), captureClockSeconds: nil,
                        lens: lens, pixelFormat: PixelFormat(1), rawWidth: 2, rawHeight: 2, byteCount: count,
                        isoSpeedRatings: nil, exposureSeconds: exposure, fNumber: nil, focalLengthMM: nil,
                        orientation: nil)
    }

    func testFilePairPreservesBytesAndRejectsDuplicateIDs() throws {
        try withStore { store in
            let bytes = Data([0, 255, 1, 2])
            let record = metadata(count: bytes.count)
            let saved = try store.save(dng: bytes, metadata: record)
            XCTAssertEqual(try Data(contentsOf: saved.dng), bytes)
            let sidecar = try XCTUnwrap(saved.metadata)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
            XCTAssertEqual(json["captureID"] as? String, record.captureID.uuidString)
            XCTAssertEqual(json["byteCount"] as? Int, bytes.count)
            XCTAssertNil(json["exposureSeconds"])
            XCTAssertThrowsError(try store.save(dng: Data([3]), metadata: record))
            XCTAssertEqual(try Data(contentsOf: saved.dng), bytes)
        }
    }

    func testSidecarFailurePublishesNeitherFile() throws {
        try withStore { store in
            // JSONEncoder rejects non-finite numbers after the DNG has been staged.
            XCTAssertThrowsError(try store.save(dng: Data([1]), metadata: metadata(count: 1, exposure: .nan)))
            let fm = FileManager.default
            let captures = store.documents.appendingPathComponent("Captures")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: captures.path), [])
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.stagingRoot.path), [])
        }
    }

    func testReportDistinguishesDiscoveredAndMeasuredLenses() throws {
        try withStore { store in
            let report = CapabilityReport(exportedAt: Date(), appVersion: "test", operatingSystem: "test",
                                          selectedLensID: nil, discoveredLenses: [lens], measurements: [])
            let url = try store.save(report: report)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertEqual(json["schemaVersion"] as? Int, 1)
            XCTAssertEqual((json["discoveredLenses"] as? [[String: Any]])?.count, 1)
            XCTAssertEqual((json["measurements"] as? [[String: Any]])?.count, 0)
        }
    }
}
