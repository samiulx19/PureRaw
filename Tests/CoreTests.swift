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
            XCTAssertEqual(json["schemaVersion"] as? Int, 4)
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
            let expectedSchema: Int
            switch profile {
            case .documentary, .classic, .character, .g4Natural, .g4Authentic, .g4Cinema, .g5Natural, .g5Authentic, .g5Cinema, .g5Street:
                expectedSchema = 2
            case .neutral, .authentic, .monochrome:
                expectedSchema = 1
            }
            XCTAssertEqual(recipe.schemaVersion, expectedSchema)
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

    func testCameraPreferencesPersistenceClampingAndLensRestoration() throws {
        var prefs = CameraPreferences()
        prefs.lastLensDeviceType = "AVCaptureDeviceTypeBuiltInTelephotoCamera"
        prefs.mode = .manual
        prefs.captureFormat = .rawAndJPEG
        prefs.colorProfile = .authentic
        prefs.storageDestination = .both
        prefs.timer = .five
        prefs.showGrid = true
        prefs.showHistogram = true
        prefs.hapticsEnabled = false
        prefs.persistedManualISO = 99999
        prefs.persistedManualSeconds = 0.00001
        prefs.persistedManualKelvin = 1500

        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(CameraPreferences.self, from: encoded)
        XCTAssertEqual(decoded, prefs)

        let limits = LensControlLimits(
            iso: AdjustmentRange(34, 3072),
            seconds: AdjustmentRange(0.0001, 1.0),
            autoExposure: true,
            bias: AdjustmentRange(-8, 8),
            manualFocus: false,
            autoFocus: false,
            tapFocus: false,
            autoWB: true,
            kelvin: AdjustmentRange(2200, 10000)
        )
        let fallback = CameraReadings(
            iso: 100, seconds: 0.01, bias: 0, position: 0.5, kelvin: 5200,
            aperture: 2.4, customExposure: false, automaticExposure: true,
            lockedFocus: false, lockedWB: false
        )
        let clamped = decoded.clampedManualTargets(for: limits, fallback: fallback)
        XCTAssertEqual(clamped.iso, 3072)
        XCTAssertEqual(clamped.seconds, 0.0001)
        XCTAssertNil(clamped.focus)
        XCTAssertEqual(clamped.kelvin, 2200)

        let lenses = [
            Lens(id: "lens-1", name: "Ultra Wide", deviceType: "AVCaptureDeviceTypeBuiltInUltraWideCamera"),
            Lens(id: "lens-2", name: "Wide", deviceType: "AVCaptureDeviceTypeBuiltInWideAngleCamera"),
            Lens(id: "lens-3", name: "Telephoto", deviceType: "AVCaptureDeviceTypeBuiltInTelephotoCamera")
        ]
        XCTAssertEqual(lenses.map(\.focalLengthLabel), ["13mm", "26mm", "52mm"])
        XCTAssertEqual(decoded.preferredLens(from: lenses, wideDeviceType: lenses[1].deviceType)?.id, "lens-3")
        prefs.lastLensDeviceType = "NonExistentCamera"
        XCTAssertEqual(prefs.preferredLens(from: lenses, wideDeviceType: lenses[1].deviceType)?.id, "lens-2")
    }

    func testSelfTimerStateTransitions() {
        XCTAssertEqual(SelfTimerOption.off.next, .three)
        XCTAssertEqual(SelfTimerOption.three.next, .five)
        XCTAssertEqual(SelfTimerOption.five.next, .ten)
        XCTAssertEqual(SelfTimerOption.ten.next, .off)

        var state = TimerState.idle
        XCTAssertFalse(state.start(.off))
        XCTAssertFalse(state.isCounting)

        XCTAssertTrue(state.start(.three))
        XCTAssertEqual(state, .counting(remaining: 3))
        XCTAssertFalse(state.tick())
        XCTAssertEqual(state, .counting(remaining: 2))
        XCTAssertFalse(state.tick())
        XCTAssertEqual(state, .counting(remaining: 1))
        XCTAssertTrue(state.tick())
        XCTAssertEqual(state, .idle)

        XCTAssertTrue(state.start(.five))
        state.cancel()
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(state.tick())
    }

    func testShutterSpeedScaleSnappingAndFormatting() throws {
        let range = try XCTUnwrap(AdjustmentRange(1.0 / 8000, 1.0))
        let near125 = ShutterSpeedScale.snapIfClose(1.0 / 127.0, in: range)
        XCTAssertEqual(near125, 1.0 / 125.0, accuracy: 1e-9)
        XCTAssertEqual(ShutterSpeedScale.format(1.0 / 125.0), "1/125")
        XCTAssertEqual(ShutterSpeedScale.format(1.0), "1.0\"")
        XCTAssertEqual(ShutterSpeedScale.format(0.5), "0.50\"")
        XCTAssertEqual(ShutterSpeedScale.format(nil), "—")
    }

    func testAEAFCoalescingAndCaptureQueueGate() {
        var batch = PendingAdjustments()
        batch.merge(.lockAEAF(x: 0.4, y: 0.6))
        XCTAssertEqual(batch.lockAEAFPoint?.x, 0.4)
        XCTAssertFalse(batch.unlockAEAF)
        batch.merge(.unlockAEAF)
        XCTAssertNil(batch.lockAEAFPoint)
        XCTAssertTrue(batch.unlockAEAF)

        var gate = CaptureQueueGate()
        XCTAssertTrue(gate.canAccept(thermalConstrained: false))
        gate.begin()
        XCTAssertTrue(gate.canAccept(thermalConstrained: false))
        XCTAssertFalse(gate.canAccept(thermalConstrained: true))
        gate.begin()
        XCTAssertFalse(gate.canAccept(thermalConstrained: false))
        gate.end()
        XCTAssertTrue(gate.canAccept(thermalConstrained: false))
        gate.end()
        gate.end()
        XCTAssertEqual(gate.inFlight, 0)
    }

    func testFrozenV03RecipeDefaultsPreserved() {
        let auth = ProcessingRecipe.defaultRecipe(for: .authentic)
        XCTAssertEqual(auth.contrast, 0.10, accuracy: 1e-9)
        XCTAssertEqual(auth.saturation, -0.08, accuracy: 1e-9)
        XCTAssertEqual(auth.shadows, -0.05, accuracy: 1e-9)
        XCTAssertEqual(auth.highlights, 0.35, accuracy: 1e-9)
        XCTAssertEqual(auth.warmth, 0.06, accuracy: 1e-9)

        let neutral = ProcessingRecipe.defaultRecipe(for: .neutral)
        XCTAssertEqual(neutral.contrast, 0.02, accuracy: 1e-9)
        XCTAssertEqual(neutral.saturation, 0.0, accuracy: 1e-9)
        XCTAssertEqual(neutral.grain, 0.0, accuracy: 1e-9)

        let mono = ProcessingRecipe.defaultRecipe(for: .monochrome)
        XCTAssertEqual(mono.saturation, -1.0, accuracy: 1e-9)
        XCTAssertEqual(mono.contrast, 0.18, accuracy: 1e-9)
        XCTAssertEqual(mono.grain, 0.18, accuracy: 1e-9)
    }

    func testHighlightPriorityBoundsSpecularRejectionAndHysteresis() throws {
        var controller = HighlightPriorityController()
        // Tiny specular highlight (1%) must not darken scene
        XCTAssertNil(controller.update(brightFraction: 0.01))
        XCTAssertEqual(controller.autoOffsetEV, 0.0)

        // Large clipped region triggers bounded negative EV
        var lastEV: Double?
        for _ in 0..<8 {
            if let ev = controller.update(brightFraction: 0.25) { lastEV = ev }
        }
        let applied = try XCTUnwrap(lastEV)
        XCTAssertLessThan(applied, 0.0)
        XCTAssertGreaterThanOrEqual(applied, -2.0)

        // Preserve user EV within hardware bounds
        let range = try XCTUnwrap(AdjustmentRange(-8, 8))
        let eff = controller.effectiveBias(userBias: 0.5, range: range)
        XCTAssertEqual(eff, 0.5 + controller.autoOffsetEV, accuracy: 1e-9)

        // Recovery toward 0 when highlights drop below recovery floor
        for _ in 0..<25 {
            _ = controller.update(brightFraction: 0.0)
        }
        XCTAssertGreaterThan(controller.autoOffsetEV, applied)
    }

    func testPreviewAnalysisMathHistogramsZebrasAndPeaking() {
        XCTAssertEqual(PreviewAnalysisMath.normalizedLuma(16, videoRange: true), 0.0, accuracy: 1e-6)
        XCTAssertEqual(PreviewAnalysisMath.normalizedLuma(235, videoRange: true), 1.0, accuracy: 1e-6)
        XCTAssertEqual(PreviewAnalysisMath.normalizedLuma(255, videoRange: false), 1.0, accuracy: 1e-6)

        let gray = PreviewAnalysisMath.rgbFromYCbCr(y: 128, cb: 128, cr: 128, videoRange: false)
        XCTAssertEqual(Int(gray.r), Int(gray.g), accuracy: 2)
        XCTAssertEqual(Int(gray.g), Int(gray.b), accuracy: 2)

        XCTAssertFalse(PreviewAnalysisMath.isHighlightZebra(luma: 0.99, threshold: .off))
        XCTAssertTrue(PreviewAnalysisMath.isHighlightZebra(luma: 0.72, threshold: .p70))
        XCTAssertFalse(PreviewAnalysisMath.isHighlightZebra(luma: 0.85, threshold: .p90))
        XCTAssertTrue(PreviewAnalysisMath.isHighlightZebra(luma: 0.96, threshold: .p95))
        XCTAssertTrue(PreviewAnalysisMath.isShadowWarning(luma: 0.02, enabled: true))
        XCTAssertFalse(PreviewAnalysisMath.isShadowWarning(luma: 0.10, enabled: true))

        // Low-light noise floor (< 0.08) rejects false edges
        XCTAssertFalse(PreviewAnalysisMath.isPeakingEdge(centerLuma: 0.05, left: 0.0, right: 0.5, up: 0.0, down: 0.5, sensitivity: 1.0))
        // Clear edge in midtones triggers peaking
        XCTAssertTrue(PreviewAnalysisMath.isPeakingEdge(centerLuma: 0.5, left: 0.2, right: 0.8, up: 0.5, down: 0.5, sensitivity: 0.5))
        // Flat region does not trigger peaking
        XCTAssertFalse(PreviewAnalysisMath.isPeakingEdge(centerLuma: 0.5, left: 0.5, right: 0.5, up: 0.5, down: 0.5, sensitivity: 1.0))
    }

    func testIntervalometerSchedulingEffectiveIntervalAndStopReasons() {
        var state = IntervalometerState()
        let cfg = IntervalometerConfig(intervalSeconds: 3.0, frameLimit: 2, initialDelaySeconds: 5, lockAEAF: true)
        _ = state.start(config: cfg)
        XCTAssertTrue(state.isRunning)
        XCTAssertEqual(state.initialDelayRemaining, 5)

        // Cycle took 4.2s (> requested 3.0s) -> effectiveInterval adapts
        XCTAssertFalse(state.recordFrame(actualCycleSeconds: 4.2))
        XCTAssertEqual(state.capturedFrames, 1)
        XCTAssertEqual(state.effectiveInterval, 4.2, accuracy: 1e-6)
        XCTAssertTrue(state.isRunning)

        // Second frame completes target count
        XCTAssertTrue(state.recordFrame(actualCycleSeconds: 3.0))
        XCTAssertFalse(state.isRunning)
        XCTAssertEqual(state.stopReason, .completed)

        // Continuous mode stops cleanly on thermal critical
        _ = state.start(config: IntervalometerConfig(intervalSeconds: 2.0, frameLimit: nil, initialDelaySeconds: 0, lockAEAF: false))
        XCTAssertFalse(state.recordFrame(actualCycleSeconds: 2.0))
        state.stop(reason: .thermalCritical)
        XCTAssertFalse(state.isRunning)
        XCTAssertEqual(state.stopReason, .thermalCritical)
    }

    func testCaptureIndexReconciliationGroupingAndMissingAssetRecovery() throws {
        try withStore { store in
            let dngBytes = Data([0x49, 0x49, 0x2A, 0x00])
            let jpgBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
            var record = metadata(count: dngBytes.count, exposure: 0.01)
            record.captureFormat = .rawAndJPEG
            record.renderDiagnostics = RenderDiagnostics(
                decoderVersion: "8", workingColorSpace: "kCGColorSpaceExtendedLinearSRGB (RGBAh)",
                renderDurationSeconds: 0.35, outputWidth: 4032, outputHeight: 3024,
                jpegByteCount: jpgBytes.count, recipe: ProcessingRecipe.defaultRecipe(for: .authentic)
            )
            // Save legacy/unindexed folder directly without touching index.json
            let saved = try store.save(dng: dngBytes, jpeg: jpgBytes, metadata: record, logJSON: true)
            let reconciled = store.reconcileIndex()
            XCTAssertEqual(reconciled.count, 1)
            let item = try XCTUnwrap(reconciled.first)
            XCTAssertEqual(item.id, record.captureID)
            XCTAssertEqual(item.format, .rawAndJPEG)
            XCTAssertEqual(item.profile, .authentic)
            XCTAssertTrue(item.hasLocalDNG)
            XCTAssertTrue(item.hasLocalJPEG)

            // Simulate external deletion of the JPEG -> DNG still recovered gracefully
            try FileManager.default.removeItem(at: try XCTUnwrap(saved.jpeg))
            let afterPartial = store.reconcileIndex()
            XCTAssertEqual(afterPartial.count, 1)
            XCTAssertTrue(afterPartial[0].hasLocalDNG)
            XCTAssertFalse(afterPartial[0].hasLocalJPEG)

            // Delete via store removes local folder and index entry
            let afterDelete = try store.deleteLocalCapture(afterPartial[0])
            XCTAssertTrue(afterDelete.isEmpty)
        }
    }

    func testExtendedShutterRangeRespectsHardwareBounds() throws {
        let shortRange = try XCTUnwrap(AdjustmentRange(1.0 / 8000, 1.0))
        XCTAssertEqual(ShutterSpeedScale.snapIfClose(5.0, in: shortRange), 1.0, accuracy: 1e-9)

        let longRange = try XCTUnwrap(AdjustmentRange(1.0 / 8000, 10.0))
        XCTAssertEqual(ShutterSpeedScale.snapIfClose(3.95, in: longRange), 4.0, accuracy: 1e-9)
        XCTAssertEqual(ShutterSpeedScale.format(4.0), "4.0\"")
    }

    func testManualExposureMeterReadingClassificationAndSafety() {
        let balanced = ExposureMeterReading.from(exposureTargetOffset: 0.02)
        XCTAssertEqual(balanced.severity, .balanced)
        XCTAssertEqual(balanced.label, "0.0 EV")
        XCTAssertEqual(balanced.clampedFraction, 0.02 / 3.0, accuracy: 1e-9)

        let under = ExposureMeterReading.from(exposureTargetOffset: -0.9)
        XCTAssertEqual(under.severity, .underexposed)
        XCTAssertEqual(under.label, "-0.9 EV")

        let severeUnder = ExposureMeterReading.from(exposureTargetOffset: -4.2)
        XCTAssertEqual(severeUnder.severity, .underexposedSevere)
        XCTAssertEqual(severeUnder.clampedFraction, -1.0, accuracy: 1e-9)

        let over = ExposureMeterReading.from(exposureTargetOffset: 1.0)
        XCTAssertEqual(over.severity, .overexposed)

        let severeOver = ExposureMeterReading.from(exposureTargetOffset: 3.8)
        XCTAssertEqual(severeOver.severity, .overexposedSevere)
        XCTAssertEqual(severeOver.clampedFraction, 1.0, accuracy: 1e-9)

        let nanMeter = ExposureMeterReading.from(exposureTargetOffset: .nan)
        XCTAssertEqual(nanMeter.severity, .balanced)
        XCTAssertEqual(nanMeter.offsetEV, 0.0)
    }

    func testBalancedRAWExposureStrategyGuardsMidtonesAndProtectsHighlights() throws {
        var controller = HighlightPriorityController()

        // 1. Balanced daylight/indoor scene: zero universal boost applied
        XCTAssertNil(controller.update(brightFraction: 0.01, medianLuma: 0.38, strategy: .balancedRAW))
        XCTAssertEqual(controller.autoOffsetEV, 0.0, accuracy: 1e-9)

        // 2. Indoor room facing bright window (low midtones p50=0.20, bright=0.12):
        // Midtone floor guard must refuse to darken the room further!
        for _ in 0..<8 {
            _ = controller.update(brightFraction: 0.12, medianLuma: 0.20, strategy: .balancedRAW)
        }
        XCTAssertGreaterThanOrEqual(controller.autoOffsetEV, 0.0)

        // 3. Severe backlit underexposure trap (p50=0.10, bright=0.04):
        // Bounded positive lift <= +0.7 EV
        for _ in 0..<12 {
            _ = controller.update(brightFraction: 0.04, medianLuma: 0.10, strategy: .balancedRAW)
        }
        XCTAssertGreaterThan(controller.autoOffsetEV, 0.0)
        XCTAssertLessThanOrEqual(controller.autoOffsetEV, 0.7 + 1e-9)

        // 4. Bright clipped outdoor sky with healthy midtones (p50=0.55, bright=0.25):
        // Bounded negative highlight protection >= -1.0 EV
        controller.reset()
        for _ in 0..<12 {
            _ = controller.update(brightFraction: 0.25, medianLuma: 0.55, strategy: .balancedRAW)
        }
        XCTAssertLessThan(controller.autoOffsetEV, 0.0)
        XCTAssertGreaterThanOrEqual(controller.autoOffsetEV, -1.0 - 1e-9)

        // 5. Standard Auto always resets offset to 0.0
        let resetEV = controller.update(brightFraction: 0.25, medianLuma: 0.55, strategy: .standard)
        XCTAssertEqual(resetEV, 0.0)
        XCTAssertEqual(controller.autoOffsetEV, 0.0)
    }

    func testPreviewTelemetryAndEDRDiagnosticsSerialization() throws {
        try withStore { store in
            let telemetry = PreviewFrameTelemetry(
                meanLuma: 0.36, p10Luma: 0.08, p50Luma: 0.32, p90Luma: 0.74,
                shadowFraction: 0.04, highlightFraction: 0.02, videoRange: false,
                pixelFormatFourCC: "420f", activeColorSpace: "sRGB",
                globalToneMappingSupported: true, globalToneMappingEnabled: true,
                videoHDRSupported: true, videoHDREnabled: false,
                previewMode: .exposureAwareMetal
            )
            var record = metadata(count: 4, exposure: 1.0 / 60.0)
            record.deviceAtRequest = CameraReadings(
                iso: 200, seconds: 1.0 / 60.0, bias: 0.0, position: 0.5, kelvin: 5000,
                aperture: 1.6,
                exposureTargetOffset: -1.25,
                globalToneMappingEnabled: true,
                videoHDREnabled: false,
                customExposure: true, automaticExposure: false,
                lockedFocus: false, lockedWB: true
            )
            record.previewAtRequest = telemetry
            record.renderDiagnostics = RenderDiagnostics(
                decoderVersion: "8", workingColorSpace: "kCGColorSpaceExtendedLinearSRGB (RGBAh)",
                renderDurationSeconds: 0.31, outputWidth: 4032, outputHeight: 3024,
                jpegByteCount: 1234,
                extendedDynamicRangeAmount: 1.0, baselineExposureEV: 0.457,
                recipe: ProcessingRecipe.defaultRecipe(for: .authentic)
            )

            let exported = try store.export(record)
            let data = try Data(contentsOf: exported)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["schemaVersion"] as? Int, 4)

            let preview = try XCTUnwrap(json["previewAtRequest"] as? [String: Any])
            XCTAssertEqual(try XCTUnwrap(preview["p50Luma"] as? Double), 0.32, accuracy: 1e-6)
            XCTAssertEqual(preview["globalToneMappingEnabled"] as? Bool, true)
            XCTAssertEqual(preview["videoHDREnabled"] as? Bool, false)

            let device = try XCTUnwrap(json["deviceAtRequest"] as? [String: Any])
            XCTAssertEqual(try XCTUnwrap(device["exposureTargetOffset"] as? Double), -1.25, accuracy: 1e-6)

            let render = try XCTUnwrap(json["renderDiagnostics"] as? [String: Any])
            XCTAssertEqual(try XCTUnwrap(render["extendedDynamicRangeAmount"] as? Double), 1.0, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(render["baselineExposureEV"] as? Double), 0.457, accuracy: 1e-6)

            var settings = AnalysisSettings()
            XCTAssertFalse(settings.needsVideoFeed)
            settings.balancedRAWActive = true
            XCTAssertTrue(settings.needsVideoFeed)
            settings.balancedRAWActive = false
            settings.metalPreviewActive = true
            XCTAssertTrue(settings.needsVideoFeed)
        }
    }
}
