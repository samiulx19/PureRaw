import Foundation
import simd
import XCTest
@testable import PureRAWCore

#if canImport(Metal) && canImport(CoreImage)
import CoreImage
import Metal
#endif

/// Cross-platform numerical parity suite verifying native Swift Float32 (and Metal GPU where available)
/// against the frozen Python float64 oracle across all 79 portable binary fixtures in `fixtures/g3_1_parity/`.
/// Thresholds match `fixtures/g3_1_parity/manifest.json` verbatim — never relaxed.
final class G31ParityTests: XCTestCase {
    private static let float32Tol: Float = 3.0e-5
    private static let max8BitCodeErr: Int = 1

    private var fixturesDir: URL {
        // Tests/G31ParityTests.swift -> repo root -> fixtures/g3_1_parity
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("g3_1_parity", isDirectory: true)
    }

    private func loadFloat32(_ filename: String) throws -> [Float] {
        let url = fixturesDir.appendingPathComponent(filename)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count % 4, 0, "Expected multiple of 4 bytes for \(filename)")
        let count = data.count / 4
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt32.self)
            for i in 0..<count {
                out[i] = Float(bitPattern: UInt32(littleEndian: ptr[i]))
            }
        }
        return out
    }

    private func maxAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
        XCTAssertEqual(a.count, b.count)
        var worst: Float = 0
        for i in 0..<a.count {
            let d = abs(a[i] - b[i])
            if d > worst { worst = d }
        }
        return worst
    }

    private func max8BitCodeDiff(_ a: [Float], _ b: [Float]) -> Int {
        XCTAssertEqual(a.count, b.count)
        var worst = 0
        for i in 0..<a.count {
            let ca = Int((min(1, max(0, a[i])) * 255.0).rounded())
            let cb = Int((min(1, max(0, b[i])) * 255.0).rounded())
            let d = abs(ca - cb)
            if d > worst { worst = d }
        }
        return worst
    }

    // MARK: - Suite 0: Manifest & 79-File Presence + Byte Length Check

    func testManifestAndAll79FixtureFilesPresent() throws {
        let manifestURL = fixturesDir.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["schema_version"] as? String, "PureRAW-G3.1-Parity-Fixtures-v1")
        XCTAssertEqual(json["byte_order"] as? String, "little")

        var count = 0
        func walk(_ node: Any) throws {
            if let dict = node as? [String: Any] {
                if let file = dict["file"] as? String, let expectedBytes = dict["byte_length"] as? Int {
                    let url = fixturesDir.appendingPathComponent(file)
                    let raw = try Data(contentsOf: url)
                    XCTAssertEqual(raw.count, expectedBytes, "Byte length mismatch for \(file)")
                    count += 1
                } else {
                    for val in dict.values { try walk(val) }
                }
            } else if let arr = node as? [Any] {
                for item in arr { try walk(item) }
            }
        }
        try walk(try XCTUnwrap(json["suites"]))
        XCTAssertEqual(count, 79, "Expected all 79 portable fixture binaries")
    }

    // MARK: - Suite 1: 8,192 Random HDR Rec.2020 Pixels + All Intermediate Stages

    func testSuite1RandomHDR8192AllStagesAndProfiles() throws {
        let input = try loadFloat32("s1_random_hdr_8192_in_rec2020.bin")
        let n = 8192
        XCTAssertEqual(input.count, n * 3)

        let g3Profiles: [(G31ProfileID, String)] = [
            (.documentary, "documentary"),
            (.classic, "classic"),
            (.character, "character")
        ]

        for (pid, prefix) in g3Profiles {
            let params = G31ProfileParameters.frozen(pid)
            let coefs = params.splineCoefs

            var s1Y = [Float](repeating: 0, count: n)
            var s2Lab = [Float](repeating: 0, count: n * 3)
            var s3Tone = [Float](repeating: 0, count: n)
            var s3bSpline = [Float](repeating: 0, count: n * 3)
            var s4Pre = [Float](repeating: 0, count: n * 3)
            var s5Post = [Float](repeating: 0, count: n * 3)
            var s6SRGB = [Float](repeating: 0, count: n * 3)

            for i in 0..<n {
                let px = SIMD3<Float>(input[i * 3], input[i * 3 + 1], input[i * 3 + 2])
                let out = G31CPUEngine.developPixelG31(rec2020: px, profile: params, coefs: coefs)
                s1Y[i] = out.stage1YRec2020
                s2Lab[i * 3] = out.stage2OklabNorm.x
                s2Lab[i * 3 + 1] = out.stage2OklabNorm.y
                s2Lab[i * 3 + 2] = out.stage2OklabNorm.z
                s3Tone[i] = out.stage3ToneBase
                s3bSpline[i * 3] = out.stage3bBSpline.x
                s3bSpline[i * 3 + 1] = out.stage3bBSpline.y
                s3bSpline[i * 3 + 2] = out.stage3bBSpline.z
                s4Pre[i * 3] = out.stage4PreGamutLinearSRGB.x
                s4Pre[i * 3 + 1] = out.stage4PreGamutLinearSRGB.y
                s4Pre[i * 3 + 2] = out.stage4PreGamutLinearSRGB.z
                s5Post[i * 3] = out.stage5PostGamutLinearSRGB.x
                s5Post[i * 3 + 1] = out.stage5PostGamutLinearSRGB.y
                s5Post[i * 3 + 2] = out.stage5PostGamutLinearSRGB.z
                s6SRGB[i * 3] = out.stage6SRGBEncoded.x
                s6SRGB[i * 3 + 1] = out.stage6SRGBEncoded.y
                s6SRGB[i * 3 + 2] = out.stage6SRGBEncoded.z
            }

            XCTAssertLessThan(maxAbsDiff(s1Y, try loadFloat32("s1_\(prefix)_stage1_y_rec2020.bin")), Self.float32Tol)
            XCTAssertLessThan(maxAbsDiff(s2Lab, try loadFloat32("s1_\(prefix)_stage2_oklab_norm.bin")), Self.float32Tol)
            XCTAssertLessThan(maxAbsDiff(s3Tone, try loadFloat32("s1_\(prefix)_stage3_tone_base.bin")), Self.float32Tol)
            // stage3b channel 0 is in degrees (up to 10.5 deg); float32 atan2 near c~1e-4 varies by ~0.00026 deg (< 5e-4 deg)
            XCTAssertLessThan(maxAbsDiff(s3bSpline, try loadFloat32("s1_\(prefix)_stage3b_bspline_deg_chr_den.bin")), 5.0e-4)
            XCTAssertLessThan(maxAbsDiff(s4Pre, try loadFloat32("s1_\(prefix)_stage4_pre_gamut_linear_srgb.bin")), 1.0e-4)

            let expPost = try loadFloat32("s1_\(prefix)_stage5_post_gamut_linear_srgb.bin")
            let expSRGB = try loadFloat32("s1_\(prefix)_stage6_srgb_encoded.bin")
            let errPost = maxAbsDiff(s5Post, expPost)
            let errSRGB = maxAbsDiff(s6SRGB, expSRGB)
            print("[G31 CPU Suite 1] \(prefix): linear_max_err=\(errPost), srgb_max_err=\(errSRGB)")
            XCTAssertLessThan(errPost, Self.float32Tol, "\(prefix) stage5 linear max err")
            XCTAssertLessThan(errSRGB, Self.float32Tol, "\(prefix) stage6 sRGB max err")
            XCTAssertLessThanOrEqual(max8BitCodeDiff(s6SRGB, expSRGB), Self.max8BitCodeErr)
        }

        // V2 Neutral
        var nY = [Float](repeating: 0, count: n)
        var nPost = [Float](repeating: 0, count: n * 3)
        var nSRGB = [Float](repeating: 0, count: n * 3)
        for i in 0..<n {
            let px = SIMD3<Float>(input[i * 3], input[i * 3 + 1], input[i * 3 + 2])
            let res = G31CPUEngine.developPixelV2Neutral(rec2020: px)
            nY[i] = res.yRec2020
            nPost[i * 3] = res.linearSRGB.x; nPost[i * 3 + 1] = res.linearSRGB.y; nPost[i * 3 + 2] = res.linearSRGB.z
            nSRGB[i * 3] = res.srgb.x; nSRGB[i * 3 + 1] = res.srgb.y; nSRGB[i * 3 + 2] = res.srgb.z
        }
        XCTAssertLessThan(maxAbsDiff(nY, try loadFloat32("s1_neutral_stage1_y_rec2020.bin")), Self.float32Tol)
        XCTAssertLessThan(maxAbsDiff(nPost, try loadFloat32("s1_neutral_stage5_post_gamut_linear_srgb.bin")), Self.float32Tol)
        XCTAssertLessThan(maxAbsDiff(nSRGB, try loadFloat32("s1_neutral_stage6_srgb_encoded.bin")), Self.float32Tol)
    }

    // MARK: - Suite 2: Neutral Axis Ramp (512 samples)

    func testSuite2NeutralAxisPreservation() throws {
        let input = try loadFloat32("s2_neutral_ramp_512_in_rec2020.bin")
        let n = 512
        let cases: [(G31ProfileID, String, Float)] = [
            (.neutral, "neutral", 3.0e-6),
            (.documentary, "documentary", 3.0e-6),
            (.classic, "classic", 3.0e-6),
            (.character, "character", 0.06)
        ]

        for (pid, prefix, maxSpread) in cases {
            var lin = [Float](repeating: 0, count: n * 3)
            var srgb = [Float](repeating: 0, count: n * 3)
            var worstSpread: Float = 0

            let params = G31ProfileParameters.frozen(pid)
            let coefs = params.splineCoefs
            for i in 0..<n {
                let px = SIMD3<Float>(input[i * 3], input[i * 3 + 1], input[i * 3 + 2])
                let outLin: SIMD3<Float>
                let outSRGB: SIMD3<Float>
                if pid.isV2Neutral {
                    let r = G31CPUEngine.developPixelV2Neutral(rec2020: px)
                    outLin = r.linearSRGB; outSRGB = r.srgb
                } else {
                    let r = G31CPUEngine.developPixelG31(rec2020: px, profile: params, coefs: coefs)
                    outLin = r.stage5PostGamutLinearSRGB; outSRGB = r.stage6SRGBEncoded
                }
                let spread = max(outSRGB.x, max(outSRGB.y, outSRGB.z)) - min(outSRGB.x, min(outSRGB.y, outSRGB.z))
                if spread > worstSpread { worstSpread = spread }
                lin[i * 3] = outLin.x; lin[i * 3 + 1] = outLin.y; lin[i * 3 + 2] = outLin.z
                srgb[i * 3] = outSRGB.x; srgb[i * 3 + 1] = outSRGB.y; srgb[i * 3 + 2] = outSRGB.z
            }

            XCTAssertLessThan(worstSpread, maxSpread, "Neutral spread exceeded for \(prefix): \(worstSpread)")
            XCTAssertLessThan(maxAbsDiff(lin, try loadFloat32("s2_\(prefix)_linear_srgb.bin")), Self.float32Tol)
            XCTAssertLessThan(maxAbsDiff(srgb, try loadFloat32("s2_\(prefix)_srgb.bin")), Self.float32Tol)
        }
    }

    // MARK: - Suite 3: 96 Luminance Rays x 64 Steps Monotonicity

    func testSuite3LuminanceRays96Monotonicity() throws {
        let input = try loadFloat32("s3_luminance_rays_96x64_in_rec2020.bin")
        let rays = 96, steps = 64
        let cases: [(G31ProfileID, String)] = [
            (.neutral, "neutral"), (.documentary, "documentary"), (.classic, "classic"), (.character, "character")
        ]

        for (pid, prefix) in cases {
            let params = G31ProfileParameters.frozen(pid)
            let coefs = params.splineCoefs
            var lin = [Float](repeating: 0, count: rays * steps * 3)
            var srgb = [Float](repeating: 0, count: rays * steps * 3)

            for r in 0..<rays {
                var prevY: Float = -1.0
                for s in 0..<steps {
                    let idx = (r * steps + s) * 3
                    let px = SIMD3<Float>(input[idx], input[idx + 1], input[idx + 2])
                    let outLin: SIMD3<Float>
                    let outSRGB: SIMD3<Float>
                    if pid.isV2Neutral {
                        let res = G31CPUEngine.developPixelV2Neutral(rec2020: px)
                        outLin = res.linearSRGB; outSRGB = res.srgb
                    } else {
                        let res = G31CPUEngine.developPixelG31(rec2020: px, profile: params, coefs: coefs)
                        outLin = res.stage5PostGamutLinearSRGB; outSRGB = res.stage6SRGBEncoded
                    }
                    let y = simd_dot(outLin, G31ColorMatrices.srgbYWeights)
                    if s > 0 {
                        XCTAssertGreaterThanOrEqual(y - prevY, -1.0e-6, "Non-monotonic ray \(r) step \(s) for \(prefix)")
                    }
                    prevY = y
                    lin[idx] = outLin.x; lin[idx + 1] = outLin.y; lin[idx + 2] = outLin.z
                    srgb[idx] = outSRGB.x; srgb[idx + 1] = outSRGB.y; srgb[idx + 2] = outSRGB.z
                }
            }
            XCTAssertLessThan(maxAbsDiff(lin, try loadFloat32("s3_\(prefix)_linear_srgb.bin")), Self.float32Tol)
            XCTAssertLessThan(maxAbsDiff(srgb, try loadFloat32("s3_\(prefix)_srgb.bin")), Self.float32Tol)
        }
    }

    // MARK: - Suite 4: 720 Hue Boundary & Periodic Spline Continuity

    func testSuite4HueBoundarySplineContinuityAndMonotonicity() throws {
        let input = try loadFloat32("s4_hue_ring_720_in_rec2020.bin")
        let n = 720
        for (pid, prefix) in [(G31ProfileID.documentary, "documentary"), (.classic, "classic"), (.character, "character")] {
            let params = G31ProfileParameters.frozen(pid)
            let coefs = params.splineCoefs
            var bsp = [Float](repeating: 0, count: n * 3)
            var lin = [Float](repeating: 0, count: n * 3)
            var srgb = [Float](repeating: 0, count: n * 3)

            // Verify analytical hue monotonicity across 720 steps (0.5 deg)
            var minSlope: Float = .greatestFiniteMagnitude
            for i in 0..<n {
                let h0 = -180.0 + Float(i) * 0.5
                let h1 = h0 + 0.5
                let d0 = G31CPUEngine.bsplineField(h0, coefs: coefs).x
                let d1 = G31CPUEngine.bsplineField(h1, coefs: coefs).x
                let slope = ((h1 + d1) - (h0 + d0)) / 0.5
                if slope < minSlope { minSlope = slope }

                let px = SIMD3<Float>(input[i * 3], input[i * 3 + 1], input[i * 3 + 2])
                let r = G31CPUEngine.developPixelG31(rec2020: px, profile: params, coefs: coefs)
                bsp[i * 3] = r.stage3bBSpline.x; bsp[i * 3 + 1] = r.stage3bBSpline.y; bsp[i * 3 + 2] = r.stage3bBSpline.z
                lin[i * 3] = r.stage5PostGamutLinearSRGB.x; lin[i * 3 + 1] = r.stage5PostGamutLinearSRGB.y; lin[i * 3 + 2] = r.stage5PostGamutLinearSRGB.z
                srgb[i * 3] = r.stage6SRGBEncoded.x; srgb[i * 3 + 1] = r.stage6SRGBEncoded.y; srgb[i * 3 + 2] = r.stage6SRGBEncoded.z
            }
            XCTAssertGreaterThanOrEqual(minSlope, 0.30, "Hue slope folded for \(prefix): \(minSlope)")
            XCTAssertLessThan(maxAbsDiff(bsp, try loadFloat32("s4_\(prefix)_bspline_deg_chr_den.bin")), 5.0e-4)
            XCTAssertLessThan(maxAbsDiff(lin, try loadFloat32("s4_\(prefix)_linear_srgb.bin")), Self.float32Tol)
            XCTAssertLessThan(maxAbsDiff(srgb, try loadFloat32("s4_\(prefix)_srgb.bin")), Self.float32Tol)
        }

        // Also check V2 Neutral on Suite 4 hue ring
        var nLin = [Float](repeating: 0, count: n * 3)
        var nSRGB = [Float](repeating: 0, count: n * 3)
        for i in 0..<n {
            let px = SIMD3<Float>(input[i * 3], input[i * 3 + 1], input[i * 3 + 2])
            let r = G31CPUEngine.developPixelV2Neutral(rec2020: px)
            nLin[i * 3] = r.linearSRGB.x; nLin[i * 3 + 1] = r.linearSRGB.y; nLin[i * 3 + 2] = r.linearSRGB.z
            nSRGB[i * 3] = r.srgb.x; nSRGB[i * 3 + 1] = r.srgb.y; nSRGB[i * 3 + 2] = r.srgb.z
        }
        XCTAssertLessThan(maxAbsDiff(nLin, try loadFloat32("s4_neutral_linear_srgb.bin")), Self.float32Tol)
        XCTAssertLessThan(maxAbsDiff(nSRGB, try loadFloat32("s4_neutral_srgb.bin")), Self.float32Tol)
    }

    // MARK: - Suite 5: 256 Extreme Signed & +64 HDR Inputs

    func testSuite5ExtremeSignedAndHDRInputs() throws {
        let input = try loadFloat32("s5_extreme_signed_hdr_256_in_rec2020.bin")
        let n = 256
        for (pid, prefix) in [(G31ProfileID.neutral, "neutral"), (.documentary, "documentary"), (.classic, "classic"), (.character, "character")] {
            let params = G31ProfileParameters.frozen(pid)
            let coefs = params.splineCoefs
            var lin = [Float](repeating: 0, count: n * 3)
            var srgb = [Float](repeating: 0, count: n * 3)

            for i in 0..<n {
                let px = SIMD3<Float>(input[i * 3], input[i * 3 + 1], input[i * 3 + 2])
                let outLin: SIMD3<Float>
                let outSRGB: SIMD3<Float>
                if pid.isV2Neutral {
                    let r = G31CPUEngine.developPixelV2Neutral(rec2020: px)
                    outLin = r.linearSRGB; outSRGB = r.srgb
                } else {
                    let r = G31CPUEngine.developPixelG31(rec2020: px, profile: params, coefs: coefs)
                    outLin = r.stage5PostGamutLinearSRGB; outSRGB = r.stage6SRGBEncoded
                }
                XCTAssertTrue(outLin.x.isFinite && outLin.y.isFinite && outLin.z.isFinite)
                XCTAssertTrue(outSRGB.x.isFinite && outSRGB.y.isFinite && outSRGB.z.isFinite)
                XCTAssertGreaterThanOrEqual(min(outLin.x, min(outLin.y, outLin.z)), 0.0)
                XCTAssertLessThanOrEqual(max(outLin.x, max(outLin.y, outLin.z)), 1.0)
                lin[i * 3] = outLin.x; lin[i * 3 + 1] = outLin.y; lin[i * 3 + 2] = outLin.z
                srgb[i * 3] = outSRGB.x; srgb[i * 3 + 1] = outSRGB.y; srgb[i * 3 + 2] = outSRGB.z
            }
            XCTAssertLessThan(maxAbsDiff(lin, try loadFloat32("s5_\(prefix)_linear_srgb.bin")), Self.float32Tol)
            XCTAssertLessThan(maxAbsDiff(srgb, try loadFloat32("s5_\(prefix)_srgb.bin")), Self.float32Tol)
        }
    }

    // MARK: - Suite 6: Guided Filter Step Edge & Flat Noise Patches (128x128)

    func testSuite6GuidedFilterEdgeAndNoisePreservation() throws {
        let w = 128, h = 128
        let stepIn = try loadFloat32("s6_step_edge_128x128_in_y.bin")
        let stepExp = try loadFloat32("s6_step_edge_128x128_out_y.bin")
        let stepOut = G31CPUEngine.microLuminance(y: stepIn, width: w, height: h, amount: 0.22, longEdge: 4032, iso: 100.0, sigmaLo: 2.0, sigmaHi: 18.0)

        let minIn = stepIn.min() ?? 0
        let maxIn = stepIn.max() ?? 1
        let overshoot = max(Float(0.0), (stepOut.max() ?? 0) - maxIn)
        let undershoot = max(Float(0.0), minIn - (stepOut.min() ?? 0))
        XCTAssertLessThanOrEqual(overshoot, 0.01)
        XCTAssertLessThanOrEqual(undershoot, 0.01)
        XCTAssertLessThan(maxAbsDiff(stepOut, stepExp), Self.float32Tol)

        func stdDev(_ arr: [Float]) -> Float {
            let mean = arr.reduce(0, +) / Float(arr.count)
            let v = arr.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) } / Float(arr.count)
            return sqrtf(v)
        }

        let n50In = try loadFloat32("s6_noise_iso50_128x128_in_y.bin")
        let n50Exp = try loadFloat32("s6_noise_iso50_128x128_out_y.bin")
        let n50Out = G31CPUEngine.microLuminance(y: n50In, width: w, height: h, amount: 0.22, longEdge: 4032, iso: 50.0, sigmaLo: 2.0, sigmaHi: 18.0)
        XCTAssertLessThanOrEqual(stdDev(n50Out) / stdDev(n50In), 1.03)
        XCTAssertLessThan(maxAbsDiff(n50Out, n50Exp), Self.float32Tol)

        let n800In = try loadFloat32("s6_noise_iso800_128x128_in_y.bin")
        let n800Exp = try loadFloat32("s6_noise_iso800_128x128_out_y.bin")
        let n800Out = G31CPUEngine.microLuminance(y: n800In, width: w, height: h, amount: 0.22, longEdge: 4032, iso: 800.0, sigmaLo: 2.0, sigmaHi: 18.0)
        XCTAssertLessThanOrEqual(stdDev(n800Out) / stdDev(n800In), 1.02)
        XCTAssertLessThan(maxAbsDiff(n800Out, n800Exp), Self.float32Tol)
    }

    // MARK: - Suite 7: 320x96 2D Tile Boundary, Border & Repeat Determinism

    func testSuite7TileBoundaryBorderAndDeterminism() throws {
        let input = try loadFloat32("s7_tile_border_320x96_in_rec2020.bin")
        let height = 320, width = 96
        XCTAssertEqual(input.count, height * width * 3)

        for (pid, prefix) in [(G31ProfileID.neutral, "neutral"), (.documentary, "documentary"), (.classic, "classic"), (.character, "character")] {
            let tiled = G31CPUEngine.renderTiled2D(rec2020: input, width: width, height: height, profileID: pid, ev: 0.0, iso: 100.0, tileRows: 256)
            let full = G31CPUEngine.renderTiled2D(rec2020: input, width: width, height: height, profileID: pid, ev: 0.0, iso: 100.0, tileRows: height)
            let repeatRun = G31CPUEngine.renderTiled2D(rec2020: input, width: width, height: height, profileID: pid, ev: 0.0, iso: 100.0, tileRows: 256)

            // Determinism: repeat run bit-identical
            XCTAssertEqual(tiled.srgb, repeatRun.srgb, "Non-deterministic repeat run for \(prefix)")

            // Tile vs full-frame consistency
            let tileErr = maxAbsDiff(tiled.srgb, full.srgb)
            if pid.isV2Neutral {
                XCTAssertEqual(tileErr, 0.0, "Neutral tile vs full-frame must be exact 0.0")
            } else {
                XCTAssertLessThan(tileErr, 2.0e-4, "Tile seam error exceeded for \(prefix): \(tileErr)")
            }

            // Parity against frozen Python oracle
            let expLin = try loadFloat32("s7_\(prefix)_linear_srgb.bin")
            let expSRGB = try loadFloat32("s7_\(prefix)_srgb.bin")
            XCTAssertLessThan(maxAbsDiff(tiled.linearSRGB, expLin), Self.float32Tol, "Suite 7 linear parity failed for \(prefix)")
            XCTAssertLessThan(maxAbsDiff(tiled.srgb, expSRGB), Self.float32Tol, "Suite 7 sRGB parity failed for \(prefix)")
            XCTAssertLessThanOrEqual(max8BitCodeDiff(tiled.srgb, expSRGB), Self.max8BitCodeErr)
        }
    }

    // MARK: - Qualification & Explicit Fallback Policy

    func testG31QualificationRoutingAndExplicitFallback() {
        // Wide ISO <= 800 -> provisionally qualified -> Native G3.1
        let wideOK = G31QualificationPolicy.route(
            requestedMode: .g31NativeMetal,
            profile: .documentary,
            lensDeviceType: G31QualificationPolicy.wideDeviceType,
            iso: 400,
            allowUnqualifiedG31: false
        )
        XCTAssertTrue(wideOK.useNativeG31)
        XCTAssertEqual(wideOK.qualification, .provisionallyQualifiedWide)
        XCTAssertNil(wideOK.fallbackReason)

        // Ultra Wide -> unqualified -> explicit fallback to Legacy unless user opts in
        let uwFallback = G31QualificationPolicy.route(
            requestedMode: .g31NativeMetal,
            profile: .classic,
            lensDeviceType: G31QualificationPolicy.ultraWideDeviceType,
            iso: 100,
            allowUnqualifiedG31: false
        )
        XCTAssertFalse(uwFallback.useNativeG31)
        XCTAssertEqual(uwFallback.qualification, .unqualifiedUltraWide)
        XCTAssertNotNil(uwFallback.fallbackReason)

        // High ISO (> 800) on Wide -> unqualified -> explicit fallback unless opted in
        let hiISO = G31QualificationPolicy.route(
            requestedMode: .g31NativeMetal,
            profile: .character,
            lensDeviceType: G31QualificationPolicy.wideDeviceType,
            iso: 1600,
            allowUnqualifiedG31: false
        )
        XCTAssertFalse(hiISO.useNativeG31)
        XCTAssertEqual(hiISO.qualification, .unqualifiedHighISO)
        XCTAssertNotNil(hiISO.fallbackReason)

        // Opt-in override enables G3.1 on Telephoto while retaining honest qualification status
        let teleOptIn = G31QualificationPolicy.route(
            requestedMode: .g31NativeMetal,
            profile: .documentary,
            lensDeviceType: G31QualificationPolicy.telephotoDeviceType,
            iso: 200,
            allowUnqualifiedG31: true
        )
        XCTAssertTrue(teleOptIn.useNativeG31)
        XCTAssertEqual(teleOptIn.qualification, .unqualifiedTelephoto)

        // Legacy profiles always route to Engine 1.0 cleanly
        let legacyProf = G31QualificationPolicy.route(
            requestedMode: .g31NativeMetal,
            profile: .authentic,
            lensDeviceType: G31QualificationPolicy.wideDeviceType,
            iso: 100,
            allowUnqualifiedG31: true
        )
        XCTAssertFalse(legacyProf.useNativeG31)
        XCTAssertNotNil(legacyProf.fallbackReason)
    }

    // MARK: - Metal GPU Compute Pipeline Parity (Executes When Metal Device Is Present)

    #if canImport(Metal) && canImport(CoreImage)
    func testMetalGPUParityAndCIRenderDestinationOrientationWhenAvailable() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            // Headless virtualized macOS CI runners may lack a GPU device.
            // Never claim GPU execution when MTLCreateSystemDefaultDevice() returns nil.
            print("[G31ParityTests] Metal GPU device unavailable on this host; skipping live GPU compute dispatch (CPU 79-fixture suite verified above).")
            return
        }

        let renderer = try G31MetalRenderer(device: dev)
        print("[G31 Metal GPU] Device: \(dev.name)")

        // 1. Suite 1 (8192 x 1 pointwise) + Suite 5 (extreme signed/HDR) + Suite 7 (320 x 96 2D tiled with Guided Filter & vignette)
        let s1In = try loadFloat32("s1_random_hdr_8192_in_rec2020.bin")
        let s5In = try loadFloat32("s5_extreme_signed_hdr_256_in_rec2020.bin")
        let s7In = try loadFloat32("s7_tile_border_320x96_in_rec2020.bin")

        for (pid, prefix) in [(G31ProfileID.neutral, "neutral"), (.documentary, "documentary"), (.classic, "classic"), (.character, "character")] {
            let gpuS1 = try renderer.renderFloatArray(
                rec2020: s1In, width: 8192, height: 1, profileID: pid,
                apply2DEffects: false, outputEncodedSRGB: true
            )
            let errS1 = maxAbsDiff(gpuS1, try loadFloat32("s1_\(prefix)_stage6_srgb_encoded.bin"))
            XCTAssertLessThan(errS1, Self.float32Tol, "Metal Suite 1 failed for \(prefix)")

            let gpuS5 = try renderer.renderFloatArray(
                rec2020: s5In, width: 256, height: 1, profileID: pid,
                apply2DEffects: false, outputEncodedSRGB: true
            )
            let errS5 = maxAbsDiff(gpuS5, try loadFloat32("s5_\(prefix)_srgb.bin"))
            XCTAssertLessThan(errS5, Self.float32Tol, "Metal Suite 5 failed for \(prefix)")

            let gpuS7 = try renderer.renderFloatArray(
                rec2020: s7In, width: 96, height: 320, profileID: pid,
                ev: 0.0, iso: 100.0, tileRows: 256,
                apply2DEffects: true, outputEncodedSRGB: true
            )
            let expS7 = try loadFloat32("s7_\(prefix)_srgb.bin")
            let errS7 = maxAbsDiff(gpuS7, expS7)
            let codeS7 = max8BitCodeDiff(gpuS7, expS7)
            print("[G31 Metal GPU] \(prefix): S1_srgb_err=\(errS1), S5_srgb_err=\(errS5), S7_2D_srgb_err=\(errS7), max_8bit_code_err=\(codeS7)")
            XCTAssertLessThan(errS7, Self.float32Tol, "Metal Suite 7 2D tiled failed for \(prefix)")
            XCTAssertLessThanOrEqual(codeS7, Self.max8BitCodeErr)
        }

        // 2. Verify CIRenderDestination(isFlipped: true) + destOrigin=(0, inTex.height - stripH)
        // produces exact top-down rows across BOTH full tiles and short final tiles (zero vertical flip / seam jump).
        // Construct via CGImage (top-down row 0 = visual top, identical orientation convention to CIRAWFilter.outputImage).
        let w = 64, h = 300, tileH = 128
        let cs = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
        var srcPixels = [Float](repeating: 0, count: w * h * 4)
        for gy in 0..<h {
            for x in 0..<w {
                let idx = (gy * w + x) * 4
                srcPixels[idx] = Float(gy) / Float(h - 1)    // R encodes exact visual top-down row gy
                srcPixels[idx + 1] = Float(x) / Float(w - 1) // G encodes exact column
                srcPixels[idx + 2] = 0.25
                srcPixels[idx + 3] = 1.0
            }
        }
        let imgData = srcPixels.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: imgData as CFData))
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let cgImg = try XCTUnwrap(CGImage(
            width: w, height: h, bitsPerComponent: 32, bitsPerPixel: 128,
            bytesPerRow: w * 4 * MemoryLayout<Float>.stride, space: cs,
            bitmapInfo: bitmapInfo, provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
        let ciImg = CIImage(cgImage: cgImg)
        let ciCtx = CIContext(mtlDevice: dev, options: [.workingColorSpace: cs, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: tileH, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderRead, .shaderWrite]
        let stripTex = try XCTUnwrap(dev.makeTexture(descriptor: desc))
        let queue = try XCTUnwrap(dev.makeCommandQueue())

        var start = 0
        while start < h {
            let stop = min(h, start + tileH)
            let stripH = stop - start
            let srcRect = CGRect(x: 0, y: CGFloat(h - stop), width: CGFloat(w), height: CGFloat(stripH))
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            let dest = CIRenderDestination(mtlTexture: stripTex, commandBuffer: cmd)
            dest.isFlipped = true
            dest.colorSpace = cs
            dest.alphaMode = .none
            let destOrigin = CGPoint(x: 0, y: CGFloat(stripTex.height - stripH))
            let task = try ciCtx.startTask(toRender: ciImg, from: srcRect, to: dest, at: destOrigin)
            cmd.commit()
            try task.waitUntilCompleted()
            cmd.waitUntilCompleted()

            var got = [Float](repeating: -1, count: w * stripH * 4)
            stripTex.getBytes(&got, bytesPerRow: w * 4 * MemoryLayout<Float>.stride, from: MTLRegionMake2D(0, 0, w, stripH), mipmapLevel: 0)
            for sy in 0..<stripH {
                let gy = start + sy
                let expectedR = Float(gy) / Float(h - 1)
                let expectedG = Float(w - 1) / Float(w - 1)
                let rowLeft = sy * w * 4
                let rowRight = (sy * w + (w - 1)) * 4
                XCTAssertEqual(got[rowLeft], expectedR, accuracy: 1e-4, "Row mismatch at gy=\(gy) (stripH=\(stripH))")
                XCTAssertEqual(got[rowRight + 1], expectedG, accuracy: 1e-4, "Col mismatch at gy=\(gy)")
            }
            start = stop
        }

        renderer.tilePool.purge()
    }
    #endif
}
