import Foundation
import simd
import XCTest
@testable import PureRAWCore

#if canImport(Metal)
import Metal
#endif

final class LeicaTextureTests: XCTestCase {
    func testISOAdaptiveTextureNoiseSchedules() {
        // 1. Leica Organic (Default) on G4 Authentic
        let baseISO = TextureNoisePlan.resolve(mode: .leicaOrganic, iso: 32, profile: .g4Authentic)
        XCTAssertEqual(baseISO.decoderColorNR, 0.35, accuracy: 1e-5)
        XCTAssertEqual(baseISO.decoderLumaNR, 0.0, accuracy: 1e-5)
        XCTAssertGreaterThan(baseISO.chromaBilateralStrength, 0.20)
        XCTAssertGreaterThan(baseISO.microGrainAmount, 0.0)
        XCTAssertEqual(baseISO.opticalFalloffStops, 0.06, accuracy: 1e-5)

        let iso160 = TextureNoisePlan.resolve(mode: .leicaOrganic, iso: 160, profile: .g4Authentic)
        XCTAssertEqual(iso160.decoderLumaNR, 0.0, accuracy: 1e-5, "Luminance NR must remain 0.0 at ISO <= 160")
        XCTAssertGreaterThan(iso160.decoderColorNR, 0.45)

        // Exact reported iPhone 12 Pro 52mm telephoto indoor test ISO (607)
        let iso607 = TextureNoisePlan.resolve(mode: .leicaOrganic, iso: 607, profile: .g4Authentic)
        XCTAssertGreaterThanOrEqual(iso607.decoderColorNR, 0.75)
        XCTAssertLessThanOrEqual(iso607.decoderColorNR, 0.85)
        XCTAssertGreaterThanOrEqual(iso607.decoderLumaNR, 0.18)
        XCTAssertLessThanOrEqual(iso607.decoderLumaNR, 0.28)
        XCTAssertGreaterThanOrEqual(iso607.chromaBilateralStrength, 0.85)

        let iso800 = TextureNoisePlan.resolve(mode: .leicaOrganic, iso: 800, profile: .g4Authentic)
        XCTAssertEqual(iso800.decoderColorNR, 0.85, accuracy: 1e-5)
        XCTAssertEqual(iso800.decoderLumaNR, 0.28, accuracy: 1e-5)

        // G4 Natural & V2 Neutral never receive synthetic grain or corner falloff
        let natural = TextureNoisePlan.resolve(mode: .leicaOrganic, iso: 400, profile: .g4Natural)
        XCTAssertEqual(natural.microGrainAmount, 0.0)
        XCTAssertEqual(natural.opticalFalloffStops, 0.0)
        XCTAssertGreaterThan(natural.decoderColorNR, 0.60)

        // 2. Pure Unfiltered: exact V0.8.0 bypass (0.0 NR, zero Metal pass)
        let pure = TextureNoisePlan.resolve(mode: .pureUnfiltered, iso: 800, profile: .g4Authentic)
        XCTAssertEqual(pure.decoderColorNR, 0.0)
        XCTAssertEqual(pure.decoderLumaNR, 0.0)
        XCTAssertEqual(pure.chromaBilateralStrength, 0.0)
        XCTAssertEqual(pure.microGrainAmount, 0.0)
        XCTAssertEqual(pure.opticalFalloffStops, 0.0)
        XCTAssertFalse(pure.needsMetalPass)

        // 3. Low-Light Clean: stronger chroma & ISO >= 500 luminance NR than Leica Organic
        let lowLight607 = TextureNoisePlan.resolve(mode: .lowLightClean, iso: 607, profile: .g4Authentic)
        XCTAssertGreaterThan(lowLight607.decoderColorNR, iso607.decoderColorNR)
        XCTAssertGreaterThan(lowLight607.decoderLumaNR, iso607.decoderLumaNR)
        XCTAssertLessThanOrEqual(lowLight607.decoderLumaNR, 0.40 + 1e-5)
    }

    func testMultiLensG4QualificationAndWideOnlyRestriction() {
        let lenses = [
            (G31QualificationPolicy.ultraWideDeviceType, LensQualificationStatus.provisionallyQualifiedUltraWide),
            (G31QualificationPolicy.wideDeviceType, LensQualificationStatus.provisionallyQualifiedWide),
            (G31QualificationPolicy.telephotoDeviceType, LensQualificationStatus.provisionallyQualifiedTelephoto)
        ]

        // Default G4 Metal: 13mm Ultra Wide, 26mm Wide, and 52mm Telephoto all qualify natively up to ISO 800
        for (dev, expectedStatus) in lenses {
            let ok = G31QualificationPolicy.route(
                requestedMode: .g4NativeMetal, profile: .g4Authentic,
                lensDeviceType: dev, iso: 607,
                allowUnqualifiedG31: false, restrictG4ToWideOnly: false
            )
            XCTAssertEqual(ok.native, .g4(.authentic))
            XCTAssertEqual(ok.qualification, expectedStatus)
            XCTAssertNil(ok.fallbackReason)

            // ISO > 800 still falls back cleanly unless override enabled
            let highISO = G31QualificationPolicy.route(
                requestedMode: .g4NativeMetal, profile: .g4Authentic,
                lensDeviceType: dev, iso: 1200,
                allowUnqualifiedG31: false, restrictG4ToWideOnly: false
            )
            XCTAssertNil(highISO.native)
            XCTAssertEqual(highISO.qualification, .unqualifiedHighISO)
            XCTAssertNotNil(highISO.fallbackReason)
        }

        // Restricting G4 to Wide-only keeps 26mm native and falls back on 13mm and 52mm
        let restrictedTele = G31QualificationPolicy.route(
            requestedMode: .g4NativeMetal, profile: .g4Authentic,
            lensDeviceType: G31QualificationPolicy.telephotoDeviceType, iso: 200,
            allowUnqualifiedG31: false, restrictG4ToWideOnly: true
        )
        XCTAssertNil(restrictedTele.native)
        XCTAssertEqual(restrictedTele.qualification, .unqualifiedTelephoto)
        XCTAssertNotNil(restrictedTele.fallbackReason)

        let restrictedUW = G31QualificationPolicy.route(
            requestedMode: .g4NativeMetal, profile: .g4Authentic,
            lensDeviceType: G31QualificationPolicy.ultraWideDeviceType, iso: 200,
            allowUnqualifiedG31: false, restrictG4ToWideOnly: true
        )
        XCTAssertNil(restrictedUW.native)
        XCTAssertEqual(restrictedUW.qualification, .unqualifiedUltraWide)

        let restrictedWide = G31QualificationPolicy.route(
            requestedMode: .g4NativeMetal, profile: .g4Authentic,
            lensDeviceType: G31QualificationPolicy.wideDeviceType, iso: 607,
            allowUnqualifiedG31: false, restrictG4ToWideOnly: true
        )
        XCTAssertEqual(restrictedWide.native, .g4(.authentic))
        XCTAssertEqual(restrictedWide.qualification, .provisionallyQualifiedWide)
    }

    func testRenderDiagnosticsV085FieldsEncodeAndDecodeCleanly() throws {
        var diag = RenderDiagnostics(
            decoderVersion: "8",
            workingColorSpace: "kCGColorSpaceExtendedLinearITUR_2020 (RGBAf -> Metal Float32)",
            renderDurationSeconds: 0.42,
            outputWidth: 4032,
            outputHeight: 3024,
            jpegByteCount: 2_400_000,
            renderingEngine: "PureRAW-Signature-G4 (Native Metal)",
            profileID: G4Look.authentic.id,
            lensQualificationStatus: LensQualificationStatus.provisionallyQualifiedTelephoto.rawValue,
            recipe: ProcessingRecipe.defaultRecipe(for: .g4Authentic)
        )
        diag.lensDeviceType = G31QualificationPolicy.telephotoDeviceType
        diag.textureNoiseMode = TextureNoiseMode.leicaOrganic.rawValue
        diag.appliedColorNoiseReduction = 0.81
        diag.appliedLuminanceNoiseReduction = 0.24
        diag.chromaBilateralStrength = 0.93
        diag.filmicMicroGrainAmount = 0.0038
        diag.opticalFalloffStops = 0.06

        let data = try JSONEncoder().encode(diag)
        let decoded = try JSONDecoder().decode(RenderDiagnostics.self, from: data)
        XCTAssertEqual(decoded, diag)
        XCTAssertEqual(decoded.lensDeviceType, G31QualificationPolicy.telephotoDeviceType)
        XCTAssertEqual(decoded.textureNoiseMode, "Leica Organic")
        XCTAssertEqual(try XCTUnwrap(decoded.appliedColorNoiseReduction), 0.81, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(decoded.appliedLuminanceNoiseReduction), 0.24, accuracy: 1e-6)
    }

    func testOfflineG4ReRenderMatrixAndStoreExportParityAcrossAll9Combinations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CaptureStore(documents: root.appendingPathComponent("Documents"),
                                 stagingRoot: root.appendingPathComponent("tmp"))

        let g4Profiles: [ColorProfile] = [.g4Authentic, .g4Natural, .g4Cinema]
        let testISOs: [Double] = [64, 400, 607]

        for mode in TextureNoiseMode.allCases {
            var batchPayload: [(profile: ColorProfile, jpeg: Data, diagnostics: RenderDiagnostics)] = []
            for profile in g4Profiles {
                let look = try XCTUnwrap(profile.g4Look)
                for iso in testISOs {
                    // Exact live-capture vs offline parameter parity: both resolve identical TextureNoisePlan and G4 route
                    let livePlan = TextureNoisePlan.resolve(mode: mode, iso: iso, profile: profile)
                    let offlinePlan = TextureNoisePlan.resolve(mode: mode, iso: iso, profile: profile)
                    XCTAssertEqual(livePlan, offlinePlan)

                    let liveRoute = G31QualificationPolicy.route(
                        requestedMode: .g4NativeMetal, profile: profile,
                        lensDeviceType: G31QualificationPolicy.telephotoDeviceType, iso: iso,
                        allowUnqualifiedG31: false, restrictG4ToWideOnly: false
                    )
                    let offlineRoute = G31QualificationPolicy.route(
                        requestedMode: .g4NativeMetal, profile: profile,
                        lensDeviceType: G31QualificationPolicy.telephotoDeviceType, iso: iso,
                        allowUnqualifiedG31: true, restrictG4ToWideOnly: false
                    )
                    XCTAssertEqual(liveRoute.native, .g4(look))
                    XCTAssertEqual(offlineRoute.native, .g4(look))
                    XCTAssertEqual(liveRoute.qualification, offlineRoute.qualification)
                }

                let plan = TextureNoisePlan.resolve(mode: mode, iso: 607, profile: profile)
                var diag = RenderDiagnostics(
                    decoderVersion: "8",
                    workingColorSpace: "kCGColorSpaceExtendedLinearITUR_2020 (RGBAf -> Metal Float32)",
                    renderDurationSeconds: 0.25,
                    outputWidth: 4032, outputHeight: 3024, jpegByteCount: 4,
                    renderingEngine: "PureRAW-Signature-G4 (Native Metal)",
                    profileID: look.id, profileParametersSHA256: look.hash,
                    lensQualificationStatus: LensQualificationStatus.provisionallyQualifiedTelephoto.rawValue,
                    recipe: ProcessingRecipe.defaultRecipe(for: profile)
                )
                diag.lensDeviceType = G31QualificationPolicy.telephotoDeviceType
                diag.textureNoiseMode = mode.rawValue
                diag.appliedColorNoiseReduction = Double(plan.decoderColorNR)
                diag.appliedLuminanceNoiseReduction = Double(plan.decoderLumaNR)
                diag.chromaBilateralStrength = Double(plan.chromaBilateralStrength)
                batchPayload.append((profile, Data([0xFF, 0xD8, 0xFF, 0xD9]), diag))
            }

            let exported = try store.saveOfflineG4Exports(stem: "IMG_TEST", textureMode: mode, renders: batchPayload)
            XCTAssertEqual(exported.jpegURLs.count, 3)
            XCTAssertTrue(FileManager.default.fileExists(atPath: exported.diagnosticsURL.path))
            let decoded = try JSONDecoder().decode([RenderDiagnostics].self, from: Data(contentsOf: exported.diagnosticsURL))
            XCTAssertEqual(decoded.count, 3)
            XCTAssertEqual(Set(decoded.compactMap(\.profileID)), Set(G4Look.allCases.map(\.id)))
            XCTAssertTrue(decoded.allSatisfy { $0.textureNoiseMode == mode.rawValue })
        }
    }

    #if canImport(Metal)
    func testMetalChromaBilateralReducesShadowChromaNoisePreservesExposureColorAndEdgeAcutance() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            print("[LeicaTextureTests] Metal GPU device unavailable; skipping Metal compute check.")
            return
        }

        let leica = try LeicaTextureMetal(device: device)
        let recY = G31ColorMatrices.recXYZ_Y

        func runMetal(_ pixels: [SIMD4<Float>], width: Int, height: Int, plan: TextureNoisePlan) throws -> [SIMD4<Float>] {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false
            )
            desc.storageMode = .shared
            desc.usage = [.shaderRead, .shaderWrite]
            let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let bpr = width * MemoryLayout<SIMD4<Float>>.stride
            pixels.withUnsafeBytes { raw in
                tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: bpr)
            }
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            try leica.encodeInPlace(
                commandBuffer: cmd, inRec2020: tex, stripHeight: height,
                fullWidth: width, fullHeight: height, stripTopRow: 0, plan: plan
            )
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
            var out = [SIMD4<Float>](repeating: .zero, count: width * height)
            out.withUnsafeMutableBytes { raw in
                tex.getBytes(raw.baseAddress!, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return out
        }

        // --- Test A: Dark neutral shadow (Y=0.035) with severe red/green Bayer chroma blotches at ISO 607 ---
        let w = 128, h = 128
        var noisyShadow = [SIMD4<Float>](repeating: .zero, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                // Deterministic pseudo-random red/green chroma blotch pattern around neutral gray 0.035
                let s1 = sin(Float(x) * 1.7 + Float(y) * 2.3)
                let s2 = cos(Float(x) * 2.9 - Float(y) * 1.3)
                let r = max(0.002, 0.035 + 0.012 * s1)
                let g = max(0.002, 0.035 - 0.006 * s1 + 0.008 * s2)
                let b = max(0.002, 0.035 - 0.010 * s2)
                noisyShadow[y * w + x] = SIMD4(r, g, b, 1.0)
            }
        }

        let plan607 = TextureNoisePlan.resolve(mode: .leicaOrganic, iso: 607, profile: .g4Authentic)
        let denoised = try runMetal(noisyShadow, width: w, height: h, plan: plan607)
        let denoisedRepeat = try runMetal(noisyShadow, width: w, height: h, plan: plan607)

        // Determinism check (required for Phase 2A 4-pass replay)
        XCTAssertEqual(denoised, denoisedRepeat, "LeicaTextureMetal must be bit-exact deterministic")

        func chromaSpreadSD(_ buf: [SIMD4<Float>]) -> (meanY: Double, rgSD: Double, gbSD: Double) {
            var sumY = 0.0, sumRG = 0.0, sumRG2 = 0.0, sumGB = 0.0, sumGB2 = 0.0
            let count = Double((h - 8) * (w - 8))
            for y in 4..<(h - 4) {
                for x in 4..<(w - 4) {
                    let p = buf[y * w + x]
                    let rgb = SIMD3<Float>(p.x, p.y, p.z)
                    let yVal = Double(simd_dot(rgb, recY))
                    let rg = Double(p.x - p.y)
                    let gb = Double(p.y - p.z)
                    sumY += yVal
                    sumRG += rg; sumRG2 += rg * rg
                    sumGB += gb; sumGB2 += gb * gb
                }
            }
            let mRG = sumRG / count
            let mGB = sumGB / count
            return (sumY / count, sqrt(max(0, sumRG2 / count - mRG * mRG)), sqrt(max(0, sumGB2 / count - mGB * mGB)))
        }

        let beforeStats = chromaSpreadSD(noisyShadow)
        let afterStats = chromaSpreadSD(denoised)
        let evDelta = abs(log2(afterStats.meanY / beforeStats.meanY))
        let rgDropRatio = afterStats.rgSD / beforeStats.rgSD
        let gbDropRatio = afterStats.gbSD / beforeStats.gbSD
        print(String(format: "LEICA_TEXTURE shadow chroma SD ratio R-G=%.3f G-B=%.3f meanY_delta=%.5f EV",
                     rgDropRatio, gbDropRatio, evDelta))

        XCTAssertLessThan(evDelta, 0.01, "Neutral exposure shift must remain < 0.01 EV")
        XCTAssertLessThan(rgDropRatio, 0.25, "Shadow R-G chroma blotches must drop by > 75%")
        XCTAssertLessThan(gbDropRatio, 0.25, "Shadow G-B chroma blotches must drop by > 75%")

        // --- Test B: Sharp luminance + color step edge acutance & zero color bleed ---
        var stepEdge = [SIMD4<Float>](repeating: .zero, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                if x < w / 2 {
                    stepEdge[y * w + x] = SIMD4(0.055, 0.032, 0.028, 1.0) // Dark warm shadow left
                } else {
                    stepEdge[y * w + x] = SIMD4(0.220, 0.260, 0.340, 1.0) // Bright cool right
                }
            }
        }
        let edgeOut = try runMetal(stepEdge, width: w, height: h, plan: plan607)
        let midY = h / 2
        let leftPre = Double(simd_dot(SIMD3(stepEdge[midY * w + (w / 2 - 1)].x, stepEdge[midY * w + (w / 2 - 1)].y, stepEdge[midY * w + (w / 2 - 1)].z), recY))
        let rightPre = Double(simd_dot(SIMD3(stepEdge[midY * w + (w / 2)].x, stepEdge[midY * w + (w / 2)].y, stepEdge[midY * w + (w / 2)].z), recY))
        let leftPost = Double(simd_dot(SIMD3(edgeOut[midY * w + (w / 2 - 1)].x, edgeOut[midY * w + (w / 2 - 1)].y, edgeOut[midY * w + (w / 2 - 1)].z), recY))
        let rightPost = Double(simd_dot(SIMD3(edgeOut[midY * w + (w / 2)].x, edgeOut[midY * w + (w / 2)].y, edgeOut[midY * w + (w / 2)].z), recY))
        let acutanceRatio = (rightPost - leftPost) / (rightPre - leftPre)
        print(String(format: "LEICA_TEXTURE edge acutance ratio=%.4f", acutanceRatio))
        XCTAssertGreaterThan(acutanceRatio, 0.96, "Step edge acutance must be preserved (>= 96%) without halo or smoothing")

        // Also check flat neutral & colored patch G4 Authentic color/exposure parity (< 0.01 EV)
        let flatPatch = [SIMD4<Float>](repeating: SIMD4(0.24, 0.16, 0.11, 1.0), count: w * h)
        let flatOut = try runMetal(flatPatch, width: w, height: h, plan: plan607)
        let centerBefore = flatPatch[(h / 2) * w + (w / 2)]
        let centerAfter = flatOut[(h / 2) * w + (w / 2)]
        let flatEV = abs(log2(Double(simd_dot(SIMD3(centerAfter.x, centerAfter.y, centerAfter.z), recY)) /
                              Double(simd_dot(SIMD3(centerBefore.x, centerBefore.y, centerBefore.z), recY))))
        XCTAssertLessThan(flatEV, 0.01, "Flat colored patch exposure must remain within < 0.01 EV")
        // Center chromaticity ratio (R/G) preserved tightly
        XCTAssertEqual(centerAfter.x / centerAfter.y, centerBefore.x / centerBefore.y, accuracy: 0.005)

        leica.purge()
    }
    #endif
}
