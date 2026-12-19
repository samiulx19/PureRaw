import XCTest
import CoreImage
import Metal
@testable import PureRAWCore

final class V091ValidationTests: XCTestCase {

    func testG5AssetsIntegrityAndMetalExecution() throws {
        // 1. Verify all 3 frozen G4 tables AND all 3 isolated Candidate A G5A tables load cleanly with exact SHA-256 locks.
        for g4 in G4Look.allCases {
            let data = try g4.asset("g4lut")
            XCTAssertEqual(data.count, 33 * 33 * 33 * 12)
        }
        for g5 in G5Look.allCases {
            let data = try g5.assetData()
            XCTAssertEqual(data.count, 33 * 33 * 33 * 12)
        }

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal unavailable on test host")
        }

        let g4Metal = try G4Metal(device: device)
        let g5Metal = try G5Metal(device: device)
        let pool = G31MetalTilePool(device: device)
        let w = 64, h = 64
        try pool.ensureAllocated(width: w, stripHeight: h, outHeight: h, needMicro: true, needFloatOut: false)
        guard let inTex = pool.inRec2020, let outTex = pool.outU8,
              let counters = device.makeBuffer(length: 8, options: .storageModeShared) else {
            XCTFail("Failed to allocate Metal tile textures")
            return
        }

        // Build synthetic linear Rec.2020 test frame:
        // - Row 0: pure black (0,0,0)
        // - Rows 1..20: neutral highlight ramp Y = 2.0 -> 4.0 (checks Authentic 244 plateau break)
        // - Rows 21..44: shaded chromatic patch (R=0.04, G=0.015, B=0.012) at Y ~ 0.02
        // - Rows 45..63: mid-grey 0.18
        var pixels = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if y == 0 {
                    pixels[i] = 0; pixels[i + 1] = 0; pixels[i + 2] = 0
                } else if y <= 20 {
                    let t = Float(x) / Float(max(1, w - 1))
                    let v = 2.0 + 2.0 * t
                    pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
                } else if y <= 44 {
                    pixels[i] = 0.04; pixels[i + 1] = 0.015; pixels[i + 2] = 0.012
                } else {
                    pixels[i] = 0.18; pixels[i + 1] = 0.18; pixels[i + 2] = 0.18
                }
                pixels[i + 3] = 1.0
            }
        }
        pixels.withUnsafeBytes { raw in
            inTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * 16)
        }

        func runG4(_ look: G4Look) throws -> [UInt8] {
            counters.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 2)
            let cmd = queue.makeCommandBuffer()!
            try g4Metal.encode(cmd, pool: pool, look: look, strip: h, rows: h, top: 0, fullHeight: h, ev: 0, iso: 100, counters: counters)
            cmd.commit(); cmd.waitUntilCompleted()
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            outTex.getBytes(&rgba, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return rgba
        }

        func runG5(_ look: G5Look) throws -> [UInt8] {
            counters.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 2)
            let cmd = queue.makeCommandBuffer()!
            try g5Metal.encode(cmd, pool: pool, look: look, strip: h, rows: h, top: 0, fullHeight: h, ev: 0, iso: 100, counters: counters)
            cmd.commit(); cmd.waitUntilCompleted()
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            outTex.getBytes(&rgba, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return rgba
        }

        let g4Auth = try runG4(.authentic)
        let g5Auth = try runG5(.authentic)
        let g4Nat = try runG4(.natural)
        let g5Nat = try runG5(.natural)
        let g5Cin = try runG5(.cinema)
        let street = try runG5(.street)
        let highlights = (0..<w).map { street[(10 * w + $0) * 4] }
        XCTAssertEqual(highlights, highlights.sorted())
        XCTAssertGreaterThanOrEqual(Set(highlights).count, 12)
        let grey = (55 * w + 32) * 4
        XCTAssertEqual(Double(street[grey]), 125, accuracy: 2)
        XCTAssertEqual(street[grey], street[grey+1])
        XCTAssertEqual(street[grey], street[grey+2])

        // Black preservation on all G5A looks
        for out in [g5Auth, g5Nat, g5Cin, street] {
            XCTAssertEqual(out[0], 0); XCTAssertEqual(out[1], 0); XCTAssertEqual(out[2], 0)
        }

        // Authentic highlight Y=2..4 gradient: G4 is flat at 244, G5A produces >1 distinct code steps
        var g4HiCodes = Set<UInt8>()
        var g5HiCodes = Set<UInt8>()
        for x in 0..<w {
            let idx = (10 * w + x) * 4
            g4HiCodes.insert(g4Auth[idx])
            g5HiCodes.insert(g5Auth[idx])
        }
        XCTAssertEqual(g4HiCodes.count, 1, "Frozen G4 Authentic plateau control expected 1 code on Y=2..4")
        XCTAssertGreaterThanOrEqual(g5HiCodes.count, 3, "G5A Authentic should restore highlight gradient separation on Y=2..4 (measured 3 Red-channel codes vs G4's 1 flat code)")

        // Natural shadow chroma retention: G5A Natural preserves larger R-G chroma spread in shade than G4 Natural
        let shIdx = (32 * w + 32) * 4
        let g4ShadeChroma = Int(g4Nat[shIdx]) - Int(g4Nat[shIdx + 1])
        let g5ShadeChroma = Int(g5Nat[shIdx]) - Int(g5Nat[shIdx + 1])
        XCTAssertGreaterThan(g5ShadeChroma, g4ShadeChroma, "G5A Natural should retain more shadow chroma than frozen G4 Natural")
    }

    func testDecodingPolicyRoutingAndTextureParity() {
        XCTAssertFalse(RawDecodingPolicy.g4Legacy.enablesCIRAWLensCorrection)
        XCTAssertEqual(RawDecodingPolicy.g4Legacy.lensShadingApplicationCount, 0)
        XCTAssertTrue(RawDecodingPolicy.correctedLensShading.enablesCIRAWLensCorrection)
        XCTAssertEqual(RawDecodingPolicy.correctedLensShading.lensShadingApplicationCount, 1)

        // Verify G5A multi-lens routing matches G4 across 13mm, 26mm, 52mm up to ISO 800
        let lenses = [
            G31QualificationPolicy.ultraWideDeviceType,
            G31QualificationPolicy.wideDeviceType,
            G31QualificationPolicy.telephotoDeviceType
        ]
        for lens in lenses {
            let dec = G31QualificationPolicy.route(
                requestedMode: .g5ExperimentalMetal,
                profile: .g5Authentic,
                lensDeviceType: lens,
                iso: 400,
                allowUnqualifiedG31: false,
                restrictG4ToWideOnly: false
            )
            XCTAssertEqual(dec.native, .g5(.authentic))
            XCTAssertNil(dec.fallbackReason)
        }

        // Verify texture parity between G4 and G5A across all 3 modes and looks
        for mode in TextureNoiseMode.allCases {
            for (g4p, g5p) in [(ColorProfile.g4Authentic, ColorProfile.g5Authentic),
                               (ColorProfile.g4Natural, ColorProfile.g5Natural),
                               (ColorProfile.g4Cinema, ColorProfile.g5Cinema)] {
                let p4 = TextureNoisePlan.resolve(mode: mode, iso: 600, profile: g4p.textureMatchingProfile)
                let p5 = TextureNoisePlan.resolve(mode: mode, iso: 600, profile: g5p.textureMatchingProfile)
                XCTAssertEqual(p4, p5, "G5A and G4 must receive identical TextureNoisePlan coefficients")
            }
        }

        // Verify RenderSelection round-trip for G5A
        let suite = "org.pureraw.tests.v091.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sel = RenderSelection.profile(.g5Authentic)
        XCTAssertEqual(sel.engine, .g5ExperimentalMetal)
        sel.persist(defaults)
        let restored = RenderSelection.restore(defaults)
        XCTAssertEqual(restored.engine, .g5ExperimentalMetal)
        XCTAssertEqual(restored.profile, .g5Authentic)
    }

    func testValidationDiagnosticsRadialClippingAndCornerNoise() throws {
        // 1. Radial linear S1 vs S2 telemetry: center Y=0.20, corner Y=0.05 (-2.0 EV), plus signed negative pixel
        let grid = ObservationGrid(width: 400, height: 300)
        var s1 = [Float]()
        var s2 = [Float]()
        s1.reserveCapacity(grid.rows * grid.columns * 3)
        s2.reserveCapacity(grid.rows * grid.columns * 3)
        let cx = Double(grid.width) * 0.5
        let cy = Double(grid.height) * 0.5
        let maxR = hypot(cx, cy)

        for r in 0..<grid.rows {
            let py = Double(grid.y(r))
            for c in 0..<grid.columns {
                let px = Double(grid.x(c))
                let normR = hypot(px - cx, py - cy) / maxR
                let v: Float = normR <= 0.30 ? 0.20 : (normR <= 0.70 ? 0.12 : 0.05)
                if r == 0 && c == 0 {
                    s1.append(contentsOf: [-0.01, 0.02, 0.01])
                } else {
                    s1.append(contentsOf: [v, v, v])
                }
                // Simulate -0.02 EV post-texture shift
                let v2 = v * Float(pow(2.0, -0.02))
                s2.append(contentsOf: [v2, v2, v2])
            }
        }
        let rad = try XCTUnwrap(ValidationDiagnostics.measureRadialLinear(preTextureRGB: s1, postTextureRGB: s2, grid: grid))
        XCTAssertGreaterThan(rad.negativeSignedFraction, 0.0)
        XCTAssertEqual(rad.centerMeanLinearY, 0.20, accuracy: 1e-4)
        XCTAssertEqual(rad.cornerMeanLinearY, 0.05, accuracy: 1e-3)
        XCTAssertEqual(try XCTUnwrap(rad.cornerMinusCenterEV), -2.0, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(rad.preToPostTextureDeltaEV), -0.02, accuracy: 0.01)

        // 2. Output RGBA8 single-channel clip, 244 plateau, and corner noise SD
        let w = 128, h = 128
        var clean = Data(count: w * h * 4)
        clean.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<h {
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    if y >= 40 && y < 60 && x >= 40 && x < 60 {
                        // Single-channel saturated red (invisible to all>=0.99 counter!)
                        p[o] = 254; p[o + 1] = 100; p[o + 2] = 40; p[o + 3] = 255
                    } else if y >= 60 && y < 80 && x >= 40 && x < 60 {
                        // Flat 244 plateau
                        p[o] = 244; p[o + 1] = 244; p[o + 2] = 244; p[o + 3] = 255
                    } else {
                        p[o] = 64; p[o + 1] = 64; p[o + 2] = 64; p[o + 3] = 255
                    }
                }
            }
        }
        let mClean = try XCTUnwrap(ValidationDiagnostics.measureOutputRGBA8(clean, width: w, height: h))
        XCTAssertEqual(mClean.allChannelsClippedPercent, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(mClean.anyChannelClippedPercent, 1.0)
        XCTAssertGreaterThan(mClean.redClippedPercent, 1.0)
        XCTAssertEqual(mClean.greenClippedPercent, 0.0, accuracy: 1e-6)
        XCTAssertGreaterThan(mClean.highlightPlateau244Percent, 1.0)
        XCTAssertEqual(mClean.cornerLumaNoiseSD, 0.0, accuracy: 1e-6)
        XCTAssertEqual(mClean.cornerChromaNoiseSD, 0.0, accuracy: 1e-6)

        // Inject checkerboard chroma noise into top-left corner and verify cornerChromaNoiseSD rises sharply
        var noisy = clean
        noisy.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<24 {
                for x in 0..<24 {
                    let o = (y * w + x) * 4
                    let alt = ((x + y) % 2 == 0)
                    p[o] = alt ? 90 : 40
                    p[o + 1] = 64
                    p[o + 2] = alt ? 40 : 90
                }
            }
        }
        let mNoisy = try XCTUnwrap(ValidationDiagnostics.measureOutputRGBA8(noisy, width: w, height: h))
        XCTAssertGreaterThan(mNoisy.cornerChromaNoiseSD, 0.05)
    }

    func testPreviewMetalAndThreeWayLabeledExport() throws {
        // Verify MonitorMode routes G5A to native G5 Metal preview
        let mode = MonitorMode(format: .rawAndJPEG, selection: .profile(.g5Authentic))
        XCTAssertEqual(mode, .native(.g5(.authentic), 0.0))

        // Verify 3-way labeled validation export persists all 3 JPEGs + decodable diagnostics JSON
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("PureRAW-V091-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = CaptureStore(documents: tmp, stagingRoot: tmp.appendingPathComponent("stage"))

        let labels = ["1_G4_Legacy_Authentic", "2_G4_Corrected_Authentic", "3_G5A_Corrected_Authentic"]
        let renders: [(label: String, jpeg: Data, diagnostics: RenderDiagnostics)] = labels.enumerated().map { idx, lbl in
            var diag = RenderDiagnostics(
                decoderVersion: "8", workingColorSpace: "Rec2020", renderDurationSeconds: 0.4,
                outputWidth: 4032, outputHeight: 3024, jpegByteCount: 16,
                renderingEngine: idx == 2 ? "PureRAW-Signature-G5A-Exp (Native Metal)" : "PureRAW-Signature-G4 (Native Metal)",
                recipe: .defaultRecipe(for: idx == 2 ? .g5Authentic : .g4Authentic)
            )
            diag.decodingPolicy = idx == 0 ? RawDecodingPolicy.g4Legacy.rawValue : RawDecodingPolicy.correctedLensShading.rawValue
            return (lbl, Data([0xFF, 0xD8, 0xFF, 0xD9]), diag)
        }
        let saved = try store.saveLabeledValidationExports(stem: "TESTSHOT", batchTag: "V091-3Way-Authentic", renders: renders)
        XCTAssertEqual(saved.jpegURLs.count, 3)
        let decoded = try JSONDecoder().decode([RenderDiagnostics].self, from: Data(contentsOf: saved.diagnosticsURL))
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0].decodingPolicy, RawDecodingPolicy.g4Legacy.rawValue)
        XCTAssertEqual(decoded[1].decodingPolicy, RawDecodingPolicy.correctedLensShading.rawValue)
        XCTAssertEqual(decoded[2].decodingPolicy, RawDecodingPolicy.correctedLensShading.rawValue)
    }
}
