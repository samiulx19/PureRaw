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
            let dngURL = try XCTUnwrap(saved.dng)
            XCTAssertEqual(try Data(contentsOf: dngURL), bytes)
            let sidecar = try XCTUnwrap(saved.metadata)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
            XCTAssertEqual(json["captureID"] as? String, record.captureID.uuidString)
            XCTAssertEqual(json["byteCount"] as? Int, bytes.count)
            XCTAssertNil(json["exposureSeconds"])
            XCTAssertThrowsError(try store.save(dng: Data([3]), metadata: record))
            XCTAssertEqual(try Data(contentsOf: dngURL), bytes)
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

    func testAdjustmentRangeValidatesClampsAndScales() throws {
        XCTAssertNil(AdjustmentRange(10, 10))
        XCTAssertNil(AdjustmentRange(20, 10))
        XCTAssertNil(AdjustmentRange(.nan, 10))
        XCTAssertNil(AdjustmentRange(1, .infinity))

        let linear = try XCTUnwrap(AdjustmentRange(-2, 2))
        XCTAssertEqual(linear.clamp(-5), -2)
        XCTAssertEqual(linear.clamp(5), 2)
        XCTAssertEqual(linear.value(at: 0.5, logarithmic: false), 0, accuracy: 1e-9)
        XCTAssertEqual(linear.fraction(of: 0, logarithmic: false), 0.5, accuracy: 1e-9)

        let iso = try XCTUnwrap(AdjustmentRange(50, 800))
        let mid = iso.value(at: 0.5, logarithmic: true)
        XCTAssertEqual(mid, 200, accuracy: 1e-6)
        XCTAssertEqual(iso.fraction(of: mid, logarithmic: true), 0.5, accuracy: 1e-6)
        XCTAssertEqual(iso.value(at: -1, logarithmic: true), 50, accuracy: 1e-9)
        XCTAssertEqual(iso.value(at: 2, logarithmic: true), 800, accuracy: 1e-9)
    }

    func testPreviewLumaBinsStayWithinBounds() {
        for sample in UInt8.min...UInt8.max {
            let full = PreviewLuma.bin(sample, videoRange: false)
            let video = PreviewLuma.bin(sample, videoRange: true)
            XCTAssertTrue((0..<PreviewLuma.binCount).contains(full))
            XCTAssertTrue((0..<PreviewLuma.binCount).contains(video))
        }
        XCTAssertEqual(PreviewLuma.bin(0, videoRange: false), 0)
        XCTAssertEqual(PreviewLuma.bin(255, videoRange: false), PreviewLuma.binCount - 1)
        XCTAssertEqual(PreviewLuma.bin(16, videoRange: true), 0)
        XCTAssertEqual(PreviewLuma.bin(235, videoRange: true), PreviewLuma.binCount - 1)
    }

    func testStorageDestinationAndOptionalJSONLogging() throws {
        XCTAssertTrue(StorageDestination.files.includesFiles)
        XCTAssertFalse(StorageDestination.files.includesPhotos)
        XCTAssertFalse(StorageDestination.photos.includesFiles)
        XCTAssertTrue(StorageDestination.photos.includesPhotos)
        XCTAssertTrue(StorageDestination.both.includesFiles)
        XCTAssertTrue(StorageDestination.both.includesPhotos)

        try withStore { store in
            let bytes = Data([9, 8, 7, 6])
            var record = metadata(count: bytes.count)
            record.deviceAtRequest = CameraReadings(
                iso: 100, seconds: 0.01, bias: 0, position: 0.5, kelvin: 5200,
                aperture: 1.6, customExposure: true, automaticExposure: false,
                lockedFocus: true, lockedWB: true
            )
            let saved = try store.save(dng: bytes, metadata: record, logJSON: false)
            let dngURL = try XCTUnwrap(saved.dng)
            XCTAssertEqual(try Data(contentsOf: dngURL), bytes)
            XCTAssertNil(saved.metadata)
            let folderContents = try FileManager.default.contentsOfDirectory(
                atPath: dngURL.deletingLastPathComponent().path
            )
            XCTAssertEqual(folderContents, [record.captureID.uuidString + ".dng"])

            let exported = try store.export(record)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: exported)) as? [String: Any])
            XCTAssertEqual(json["schemaVersion"] as? Int, 3)
            let device = try XCTUnwrap(json["deviceAtRequest"] as? [String: Any])
            XCTAssertEqual(device["iso"] as? Double, 100)
            XCTAssertEqual(device["kelvin"] as? Double, 5200)
        }
    }

    func testPendingAdjustmentsCoalescingAndManualSeeding() throws {
        let limits = LensControlLimits(
            iso: AdjustmentRange(50, 1600),
            seconds: AdjustmentRange(0.001, 0.5),
            autoExposure: true,
            bias: AdjustmentRange(-2, 2),
            manualFocus: true,
            autoFocus: true,
            tapFocus: true,
            autoWB: true,
            kelvin: AdjustmentRange(2500, 9000)
        )
        let readings = CameraReadings(
            iso: 200, seconds: 0.02, bias: 0.3, position: 0.4, kelvin: 5400,
            aperture: 1.6, customExposure: false, automaticExposure: true,
            lockedFocus: false, lockedWB: false
        )
        let seeded = ManualTargets.seeded(from: readings, limits: limits)
        XCTAssertEqual(seeded.iso, 200)
        XCTAssertEqual(seeded.seconds, 0.02)
        XCTAssertEqual(seeded.focus, 0.4)
        XCTAssertEqual(seeded.kelvin, 5400)

        var batch = PendingAdjustments()
        XCTAssertTrue(batch.isEmpty)
        batch.merge(.manualExposure(iso: 400, seconds: nil))
        batch.merge(.manualExposure(iso: 800, seconds: nil))
        batch.merge(.manualExposure(iso: nil, seconds: 0.01))
        batch.merge(.focus(0.6))
        batch.merge(.autofocus)
        XCTAssertEqual(batch.iso, 800)
        XCTAssertEqual(batch.seconds, 0.01)
        XCTAssertNil(batch.focus)
        XCTAssertTrue(batch.autofocus)

        batch.merge(.setMode(.auto))
        XCTAssertEqual(batch.mode, .auto)
        XCTAssertNil(batch.iso)
        XCTAssertNil(batch.seconds)
        XCTAssertFalse(batch.autofocus)
    }

    func testRawDecoderPolicyAvoidsRAW9() {
        XCTAssertEqual(RawDecoderPolicy.selectPreVersion9(from: ["9", "9.dng", "8", "8.dng", "7"]), "8")
        XCTAssertEqual(RawDecoderPolicy.selectPreVersion9(from: ["10", "9", "7.dng", "7", "6"]), "7")
        XCTAssertEqual(RawDecoderPolicy.selectPreVersion9(from: ["9", "8.dng"]), "8.dng")
        XCTAssertNil(RawDecoderPolicy.selectPreVersion9(from: ["9", "9.dng", "10"]))
        XCTAssertNil(RawDecoderPolicy.selectPreVersion9(from: []))
    }

    func testProcessingRecipeDefaultsClampingAndCodable() throws {
        for profile in ColorProfile.allCases {
            let recipe = ProcessingRecipe.defaultRecipe(for: profile)
            XCTAssertEqual(recipe.schemaVersion, 1)
            XCTAssertEqual(recipe.profile, profile)
            XCTAssertEqual(recipe, recipe.clamped())
            let data = try JSONEncoder().encode(recipe)
            let decoded = try JSONDecoder().decode(ProcessingRecipe.self, from: data)
            XCTAssertEqual(decoded, recipe)
        }

        let extreme = ProcessingRecipe(
            profile: .monochrome,
            exposure: 9.0, contrast: -5.0, saturation: 0.4,
            shadows: .nan, highlights: 4.0, sharpness: -1.0,
            noiseReduction: 2.0, grain: 3.0, warmth: -2.0
        ).clamped()
        XCTAssertEqual(extreme.exposure, 2.0)
        XCTAssertEqual(extreme.contrast, -0.5)
        XCTAssertEqual(extreme.saturation, -1.0)
        XCTAssertEqual(extreme.shadows, 0.0)
        XCTAssertEqual(extreme.highlights, 1.0)
        XCTAssertEqual(extreme.sharpness, 0.0)
        XCTAssertEqual(extreme.noiseReduction, 1.0)
        XCTAssertEqual(extreme.grain, 1.0)
        XCTAssertEqual(extreme.warmth, -0.5)
    }

    func testToneCurveRemainsMonotonicAndAvoidsClipping() {
        for profile in ColorProfile.allCases {
            let defaults = ToneCurve.points(for: ProcessingRecipe.defaultRecipe(for: profile))
            XCTAssertTrue(ToneCurve.isValidMonotonic(defaults))
            XCTAssertEqual(defaults.first?.y, 0.0)
            XCTAssertLessThanOrEqual(defaults.last?.y ?? 2.0, 1.0)
        }
        for contrast in [-0.5, 0.0, 0.5] {
            for shadows in [-0.5, 0.0, 0.5] {
                for highlights in [0.0, 0.5, 1.0] {
                    var r = ProcessingRecipe.defaultRecipe(for: .authentic)
                    r.contrast = contrast
                    r.shadows = shadows
                    r.highlights = highlights
                    let pts = ToneCurve.points(for: r)
                    XCTAssertTrue(ToneCurve.isValidMonotonic(pts),
                                  "Non-monotonic curve for c=\(contrast), s=\(shadows), h=\(highlights)")
                }
            }
        }
    }

    func testCaptureFormatRoutingAndStorePersistence() throws {
        XCTAssertTrue(CaptureFormat.raw.savesDNG)
        XCTAssertFalse(CaptureFormat.raw.rendersJPEG)
        XCTAssertFalse(CaptureFormat.jpeg.savesDNG)
        XCTAssertTrue(CaptureFormat.jpeg.rendersJPEG)
        XCTAssertTrue(CaptureFormat.rawAndJPEG.savesDNG)
        XCTAssertTrue(CaptureFormat.rawAndJPEG.rendersJPEG)

        try withStore { store in
            let dngBytes = Data([0x49, 0x49, 0x2A, 0x00])
            let jpgBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
            let diag = RenderDiagnostics(
                decoderVersion: "8",
                workingColorSpace: "kCGColorSpaceExtendedLinearSRGB (RGBAh)",
                renderDurationSeconds: 0.42,
                outputWidth: 4032,
                outputHeight: 3024,
                jpegByteCount: jpgBytes.count,
                recipe: ProcessingRecipe.defaultRecipe(for: .authentic)
            )
            var record = metadata(count: dngBytes.count)
            record.captureFormat = .rawAndJPEG
            record.renderDiagnostics = diag

            let both = try store.save(dng: dngBytes, jpeg: jpgBytes, metadata: record, logJSON: true)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(both.dng)), dngBytes)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(both.jpeg)), jpgBytes)
            let sidecar = try XCTUnwrap(both.metadata)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
            XCTAssertEqual(json["captureFormat"] as? String, "RAW+JPEG")
            let render = try XCTUnwrap(json["renderDiagnostics"] as? [String: Any])
            XCTAssertEqual(render["decoderVersion"] as? String, "8")
            XCTAssertEqual(render["outputWidth"] as? Int, 4032)

            let jpegOnlyRecord = metadata(count: dngBytes.count)
            let jpegOnly = try store.save(dng: nil, jpeg: jpgBytes, metadata: jpegOnlyRecord, logJSON: false)
            XCTAssertNil(jpegOnly.dng)
            XCTAssertNil(jpegOnly.metadata)
            XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(jpegOnly.jpeg)), jpgBytes)

            let imported = try store.saveRenderedImport(jpeg: jpgBytes, stem: "sample", diagnostics: diag, logJSON: true)
            XCTAssertEqual(try Data(contentsOf: imported.jpeg), jpgBytes)
            XCTAssertNotNil(imported.diagnostics)
        }
    }
}
