import Foundation
import XCTest
@testable import PureRAWCore
#if canImport(Metal)
import Metal
#endif

final class ObservationTests: XCTestCase {
    func testProfilesAddNoFixedOffsetToMetering() throws {
        let range = try XCTUnwrap(AdjustmentRange(-3, 3))
        for strategy in ExposureStrategy.allCases {
            for preview in [-0.9, 0.0, 0.3] {
                let expected = strategy == .standard ? 0 : preview
                let policy = AutoMetering(strategy: strategy, mode: .auto, adaptiveEV: preview)
                XCTAssertEqual(policy.target(userEV: 0, range: range), expected)
                XCTAssertEqual(policy.target(userEV: 0.2, range: range), expected + 0.2)
                XCTAssertEqual(policy.target(userEV: -3, range: range), max(-3, -3 + expected))
                let manual = AutoMetering(strategy: strategy, mode: .manual, adaptiveEV: preview)
                XCTAssertNil(manual.target(userEV: 0, range: range))
                XCTAssertEqual(manual.assistanceEV, 0)
            }
        }
    }

    func testStandardClearsQueuedCompensation() throws {
        let range = try XCTUnwrap(AdjustmentRange(-3, 3))
        var pending = PendingAdjustments()
        for strategy in [ExposureStrategy.highlightPriority, .balancedRAW, .standard] {
            let policy = AutoMetering(strategy: strategy, mode: .auto, adaptiveEV: -1)
            pending.merge(.bias(try XCTUnwrap(policy.target(userEV: 0, range: range))))
        }
        XCTAssertEqual(pending.bias, 0)
        XCTAssertFalse(pending.isEmpty)
    }

    func testUserEVAndAdaptiveStrategies() throws {
        let range = try XCTUnwrap(AdjustmentRange(-3, 3))
        for strategy in ExposureStrategy.allCases {
            let normal = AutoMetering(strategy: strategy, mode: .auto, adaptiveEV: -0.4)
            XCTAssertEqual(normal.target(userEV: 0.1, range: range), strategy == .standard ? 0.1 : 0.1 - 0.4)
        }
    }

    // Characterization only. Revisit these expectations with evidence in Phase 2B.
    private func assisted() -> HighlightPriorityController {
        var controller = HighlightPriorityController()
        for _ in 0..<2 {
            _ = controller.update(brightFraction: 0.25, medianLuma: 0.55, strategy: .balancedRAW)
        }
        return controller
    }

    func testBetaDragReappliesAssist() throws {
        let controller = assisted()
        let range = try XCTUnwrap(AdjustmentRange(-3, 3))
        let readback = controller.effectiveBias(userBias: 0, range: range)
        XCTAssertEqual(readback, -0.4, accuracy: 1e-9)
        let user = BetaExposureDecision.drag(start: readback, delta: 0.1, range: range)
        let applied = controller.effectiveBias(userBias: user, range: range)
        XCTAssertEqual(applied, -0.7, accuracy: 1e-9)
        XCTAssertLessThan(applied, readback)
    }

    func testAssistanceReturnsToZeroAfterBrightAndDarkScenes() {
        for mode in [ExposureStrategy.balancedRAW, .highlightPriority] {
            var controller = HighlightPriorityController()
            for _ in 0..<20 {
                _ = controller.update(brightFraction: 0.04, medianLuma: 0.44, strategy: mode)
            }
            XCTAssertLessThan(controller.autoOffsetEV, 0)
            XCTAssertGreaterThanOrEqual(controller.autoOffsetEV, -0.2)
            for _ in 0..<4 {
                _ = controller.update(brightFraction: 0.25, medianLuma: 0.55, strategy: mode)
            }
            XCTAssertLessThan(controller.autoOffsetEV, -0.3)
            for _ in 0..<20 {
                _ = controller.update(brightFraction: 0, medianLuma: 0.45, strategy: mode)
            }
            XCTAssertEqual(controller.autoOffsetEV, 0)
            XCTAssertNil(controller.update(brightFraction: 0, medianLuma: 0.45, strategy: mode))
        }
        var dark = HighlightPriorityController()
        for _ in 0..<10 {
            _ = dark.update(brightFraction: 0, medianLuma: 0.10, strategy: .balancedRAW)
        }
        XCTAssertGreaterThan(dark.autoOffsetEV, 0)
        for _ in 0..<10 {
            _ = dark.update(brightFraction: 0, medianLuma: 0.45, strategy: .balancedRAW)
        }
        XCTAssertEqual(dark.autoOffsetEV, 0)
    }

    func testBetaStrategyResetDoesNotReconcileDeviceCommand() throws {
        var controller = assisted()
        let range = try XCTUnwrap(AdjustmentRange(-3, 3))
        var lastCommand = controller.effectiveBias(userBias: 0, range: range)
        controller.reset()
        if BetaExposureDecision.restoreBias(on: .highlightPriority, mode: .auto) { lastCommand = 0 }
        XCTAssertNil(controller.update(brightFraction: 0, medianLuma: 0.45, strategy: .highlightPriority))
        XCTAssertEqual(controller.autoOffsetEV, 0)
        XCTAssertEqual(lastCommand, -0.4, accuracy: 1e-9)
        XCTAssertTrue(BetaExposureDecision.restoreBias(on: .standard, mode: .auto))
    }

    func testRejectsStaleForeignPreControlOrFutureFrames() {
        let frame = PreviewStamp(lensID: "wide", generation: 5, presentationSeconds: 1, arrivalUptime: 100)
        func check(_ lens: String = "wide", _ epoch: UInt64 = 5, _ now: Double? = 1.05,
                   _ uptime: Double = 100.05, _ start: Double = 0.9) -> String? {
            frame.rejection(lens: lens, generation: epoch, sessionNow: now, uptime: uptime, validFrom: start)
        }
        XCTAssertNil(check())
        XCTAssertEqual(check("tele"), "lensMismatch")
        XCTAssertEqual(check("wide", 6), "configurationChanged")
        XCTAssertEqual(check("wide", 5, nil), "clockUnavailable")
        XCTAssertEqual(check("wide", 5, 1.11), "stale")
        XCTAssertEqual(check("wide", 5, 1.05, 100.11), "stale")
        XCTAssertEqual(check("wide", 5, 0.99), "future")
        XCTAssertEqual(check("wide", 5, 1.05, 100.05, 1.01), "beforeConfigurationOrControl")
    }

    func testSignedLinearAndEncodedStatistics() throws {
        let grid = ObservationGrid(width: 4, height: 1)
        let values: [Float] = [-0.1,0,0, 1.1,0,0, 1,1,1, .nan,0,0]
        let stats = try XCTUnwrap(RGBObservation(rgb: values, grid: grid, domain: "linear-Rec2020", rec2020: true))
        XCTAssertEqual(stats.invalidPixels, 1)
        XCTAssertEqual(stats.anyAtWhite, 2.0/3, accuracy: 1e-8)
        XCTAssertEqual(stats.allAtWhite, 1.0/3, accuracy: 1e-8)
        XCTAssertEqual(stats.channels["R"]?.belowZero, 1.0/3)
        XCTAssertEqual(stats.channels["R"]?.aboveOne, 1.0/3)
        XCTAssertEqual(try XCTUnwrap(stats.channels["Y"]).p50, 0.2627 * 1.1, accuracy: 1e-6)
        XCTAssertEqual(RGBObservation.inverseSRGB(0.5), 0.21404114, accuracy: 1e-7)
        XCTAssertNil(RGBObservation(rgb: [1], grid: grid, domain: "invalid"))
        XCTAssertNoThrow(try JSONEncoder().encode(stats))
    }

    func testPacketPreservesBytesAndRefusesReplacementOrEscape() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CaptureStore(documents: root, stagingRoot: root.appendingPathComponent("tmp"))
        let raw = Data([0, 255, 5, 2])
        var files = ObservationFiles()
        files.add("original.dng", raw)
        files.add("capture.json", Data("{}".utf8))
        let id = UUID()
        let folder = try store.publishObservation(id: id, files: files, manifest: Data("{}".utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("original.dng")), raw)
        XCTAssertEqual(files.sha256["original.dng"], DecoderQualificationCodec.sha256Hex(raw))
        XCTAssertThrowsError(try store.publishObservation(id: id, files: files, manifest: Data()))
        files.add("../bad", raw)
        XCTAssertThrowsError(try store.publishObservation(id: UUID(), files: files, manifest: Data()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("tmp/bad").path))
    }

    #if canImport(Metal)
    func testU8ProductionKernelIdenticalAcrossTappedAndUntappedRenders() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let renderer = try G31MetalRenderer(device: device)
        let width = 128, height = 300, halo = 6
        let pool = renderer.tilePool
        try pool.ensureAllocated(width: width, stripHeight: 256 + halo, outHeight: 256,
                                 needMicro: true, needFloatOut: false)
        let input = try XCTUnwrap(pool.inRec2020)
        let output = try XCTUnwrap(pool.outU8)
        func run(_ id: G31ProfileID, _ tapped: Bool) throws -> [UInt8] {
            var sampler = LinearTileSampler(width: width, height: height)
            var result = [UInt8]()
            let counts = try XCTUnwrap(device.makeBuffer(length: 8, options: .storageModeShared))
            counts.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 2)
            for start in [0, 256] {
                let top = start == 0 ? 0 : halo
                let rows = min(256, height - start)
                let strip = rows + halo
                var data = [Float](repeating: 1, count: width * strip * 4)
                for i in 0..<(width * strip) {
                    data[4*i] = Float(start + i / width - top) / 200
                    data[4*i+1] = Float(i % width) / 120
                    data[4*i+2] = 0.18
                }
                input.replace(region: MTLRegionMake2D(0,0,width,strip), mipmapLevel: 0,
                              withBytes: data, bytesPerRow: width * 16)
                let command = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
                try renderer.encodeTile(commandBuffer: command, profile: .frozen(id), width: width,
                    stripH: strip, outH: rows, fullHeight: height, rowStart: start, haloTop: top,
                    ev: -0.25, iso: 528, apply2DEffects: true, outputFloat: false,
                    outputEncodedSRGB: true, clipCounterBuffer: counts)
                command.commit()
                command.waitUntilCompleted()
                XCTAssertNil(command.error)
                var bytes = [UInt8](repeating: 0, count: width * rows * 4)
                output.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0,0,width,rows), mipmapLevel: 0)
                result.append(contentsOf: bytes)
                if tapped { sampler.append(input, start: start, count: rows, haloTop: top) }
            }
            if tapped {
                let grid = sampler.grid
                XCTAssertEqual(sampler.rgb.count, grid.rows * grid.columns * 3)
                for r in 0..<grid.rows {
                    XCTAssertEqual(sampler.rgb[r * grid.columns * 3], Float(grid.y(r)) / 200)
                }
            }
            return result
        }
        for id in [G31ProfileID.neutral, .documentary, .classic, .character] {
            let off = try run(id, false)
            XCTAssertEqual(try run(id, true), off)
            XCTAssertEqual(try run(id, false), off)
        }
        print("Phase 2A U8 observation parity passed on \(device.name)")
    }
    #endif
}
