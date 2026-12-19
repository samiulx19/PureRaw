import Foundation

/// Explicit decoding policy separating frozen G4 legacy decoding (no lens shading)
/// from experimental corrected CIRAWFilter lens correction (applied exactly once).
enum RawDecodingPolicy: String, CaseIterable, Identifiable, Codable {
    case g4Legacy = "g4_legacy_no_lens_correction"
    case correctedLensShading = "corrected_ciraw_lens_correction"

    var id: Self { self }

    var label: String {
        switch self {
        case .g4Legacy: return "G4 Legacy (Lens Corr. Off)"
        case .correctedLensShading: return "Corrected (Lens Corr. On)"
        }
    }

    var enablesCIRAWLensCorrection: Bool {
        self == .correctedLensShading
    }

    var lensShadingApplicationCount: Int {
        enablesCIRAWLensCorrection ? 1 : 0
    }
}

/// Geometry and crop-alignment telemetry from CIRAWFilter, especially important on Ultra Wide (13mm)
/// where `isLensCorrectionEnabled = true` applies OpcodeList3 WarpRectilinear2 + FixVignetteRadial.
struct DecoderGeometryTelemetry: Codable, Equatable {
    let decodingPolicy: String
    let lensCorrectionEnabled: Bool
    let lensShadingApplicationCount: Int
    let nativeSensorWidth: Double
    let nativeSensorHeight: Double
    let decodedExtentOriginX: Double
    let decodedExtentOriginY: Double
    let decodedWidth: Int
    let decodedHeight: Int
    let aspectRatioDelta: Double
}

/// Pre-texture (S1) vs post-texture (S2) and radial exposure diagnostics on linear Rec.2020 samples.
struct RadialExposureTelemetry: Codable, Equatable {
    let preTextureMeanLinearY: Double
    let postTextureMeanLinearY: Double?
    let preToPostTextureDeltaEV: Double?
    let negativeSignedFraction: Double
    let centerMeanLinearY: Double
    let midRingMeanLinearY: Double
    let cornerMeanLinearY: Double
    let cornerMinusCenterEV: Double?
}

/// Per-channel highlight clipping, near-244 plateau, and outer-corner noise diagnostics computed on final sRGB RGBA8.
struct OutputImageTelemetry: Codable, Equatable {
    let allChannelsClippedPercent: Double
    let anyChannelClippedPercent: Double
    let redClippedPercent: Double
    let greenClippedPercent: Double
    let blueClippedPercent: Double
    let highlightPlateau244Percent: Double
    let shadowClippedPercent: Double
    let cornerLumaNoiseSD: Double
    let cornerChromaNoiseSD: Double
}

enum ValidationDiagnostics {
    /// Compute radial center/mid/corner luminance and signed-negative fraction from an `ObservationGrid`
    /// of signed linear Rec.2020 floats (`S1` pre-texture) and optional `S2` post-texture floats.
    static func measureRadialLinear(
        preTextureRGB: [Float],
        postTextureRGB: [Float]? = nil,
        grid: ObservationGrid
    ) -> RadialExposureTelemetry? {
        let count = grid.columns * grid.rows
        guard count > 0, preTextureRGB.count == count * 3 else { return nil }

        let cx = Double(grid.width) * 0.5
        let cy = Double(grid.height) * 0.5
        let maxR = max(1.0, hypot(cx, cy))

        var sumAll = 0.0, nAll = 0
        var negCount = 0
        var sumCtr = 0.0, nCtr = 0
        var sumMid = 0.0, nMid = 0
        var sumOut = 0.0, nOut = 0

        for row in 0..<grid.rows {
            let py = Double(grid.y(row))
            for col in 0..<grid.columns {
                let px = Double(grid.x(col))
                let idx = (row * grid.columns + col) * 3
                let r = Double(preTextureRGB[idx])
                let g = Double(preTextureRGB[idx + 1])
                let b = Double(preTextureRGB[idx + 2])
                guard r.isFinite, g.isFinite, b.isFinite else { continue }
                if r < 0 || g < 0 || b < 0 { negCount += 1 }
                let y = 0.2627 * r + 0.6780 * g + 0.0593 * b
                sumAll += y; nAll += 1
                let normR = hypot(px - cx, py - cy) / maxR
                if normR <= 0.30 {
                    sumCtr += y; nCtr += 1
                } else if normR <= 0.70 {
                    sumMid += y; nMid += 1
                } else {
                    sumOut += y; nOut += 1
                }
            }
        }
        guard nAll > 0 else { return nil }
        let preMean = sumAll / Double(nAll)
        let ctrMean = nCtr > 0 ? sumCtr / Double(nCtr) : preMean
        let midMean = nMid > 0 ? sumMid / Double(nMid) : preMean
        let outMean = nOut > 0 ? sumOut / Double(nOut) : preMean
        let cornerEV: Double? = (ctrMean > 1e-6 && outMean > 1e-6) ? log2(outMean / ctrMean) : nil

        var postMean: Double? = nil
        var deltaEV: Double? = nil
        if let post = postTextureRGB, post.count == count * 3 {
            var pSum = 0.0, pN = 0
            for i in stride(from: 0, to: post.count, by: 3) {
                let r = Double(post[i]), g = Double(post[i + 1]), b = Double(post[i + 2])
                guard r.isFinite, g.isFinite, b.isFinite else { continue }
                pSum += 0.2627 * r + 0.6780 * g + 0.0593 * b
                pN += 1
            }
            if pN > 0 {
                let pm = pSum / Double(pN)
                postMean = pm
                if preMean > 1e-6 && pm > 1e-6 {
                    deltaEV = log2(pm / preMean)
                }
            }
        }

        return RadialExposureTelemetry(
            preTextureMeanLinearY: preMean,
            postTextureMeanLinearY: postMean,
            preToPostTextureDeltaEV: deltaEV,
            negativeSignedFraction: Double(negCount) / Double(nAll),
            centerMeanLinearY: ctrMean,
            midRingMeanLinearY: midMean,
            cornerMeanLinearY: outMean,
            cornerMinusCenterEV: cornerEV
        )
    }

    /// Measure true per-channel highlight clipping, near-244 plateau occupancy, shadow clipping,
    /// and outer-corner luma/chroma noise SD directly on encoded sRGB RGBA8 output bytes.
    static func measureOutputRGBA8(_ rgba: Data, width: Int, height: Int) -> OutputImageTelemetry? {
        guard width >= 8, height >= 8, rgba.count >= width * height * 4 else { return nil }
        return rgba.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }

            // Stride 4px for full-frame clipping & plateau stats (~760K samples at 12MP -> < 3 ms on A14)
            let step = max(1, min(4, min(width, height) / 64))
            var total = 0
            var allClip = 0, anyClip = 0, rClip = 0, gClip = 0, bClip = 0
            var plateau244 = 0, shadowClip = 0
            let clipCode: UInt8 = 253 // >= 0.99 * 255 = 252.45

            var y = 0
            while y < height {
                var x = 0
                let rowBase = y * width * 4
                while x < width {
                    let o = rowBase + x * 4
                    let r = ptr[o], g = ptr[o + 1], b = ptr[o + 2]
                    total += 1
                    let rc = r >= clipCode, gc = g >= clipCode, bc = b >= clipCode
                    if rc { rClip += 1 }
                    if gc { gClip += 1 }
                    if bc { bClip += 1 }
                    if rc || gc || bc { anyClip += 1 }
                    if rc && gc && bc { allClip += 1 }
                    if r >= 244 && g >= 244 && b >= 244 && max(r, max(g, b)) <= 245 {
                        plateau244 += 1
                    }
                    if r <= 4 && g <= 4 && b <= 4 { shadowClip += 1 }
                    x += step
                }
                y += step
            }

            // Corner noise SD via 2D Laplacian / local 3x3 high-pass in the 4 outer 10% corner patches
            let patchW = max(8, min(192, width / 10))
            let patchH = max(8, min(192, height / 10))
            let corners: [(Int, Int)] = [
                (2, 2),
                (max(2, width - patchW - 2), 2),
                (2, max(2, height - patchH - 2)),
                (max(2, width - patchW - 2), max(2, height - patchH - 2))
            ]
            var lumaVarSum = 0.0
            var chromaVarSum = 0.0
            var cornerCount = 0

            for (ox, oy) in corners {
                let xEnd = min(width - 2, ox + patchW)
                let yEnd = min(height - 2, oy + patchH)
                var py = oy + 1
                while py < yEnd {
                    var px = ox + 1
                    while px < xEnd {
                        // 4-neighbor high-pass residual: center - mean(left, right, up, down)
                        let cIdx = (py * width + px) * 4
                        let lIdx = (py * width + (px - 1)) * 4
                        let rIdx = (py * width + (px + 1)) * 4
                        let uIdx = ((py - 1) * width + px) * 4
                        let dIdx = ((py + 1) * width + px) * 4

                        let dr = Double(ptr[cIdx]) - 0.25 * Double(Int(ptr[lIdx]) + Int(ptr[rIdx]) + Int(ptr[uIdx]) + Int(ptr[dIdx]))
                        let dg = Double(ptr[cIdx + 1]) - 0.25 * Double(Int(ptr[lIdx + 1]) + Int(ptr[rIdx + 1]) + Int(ptr[uIdx + 1]) + Int(ptr[dIdx + 1]))
                        let db = Double(ptr[cIdx + 2]) - 0.25 * Double(Int(ptr[lIdx + 2]) + Int(ptr[rIdx + 2]) + Int(ptr[uIdx + 2]) + Int(ptr[dIdx + 2]))

                        // Rec.709 Y' and Cb/Cr opponent chroma residuals (normalized to [0, 1] scale)
                        let dY = (0.2126 * dr + 0.7152 * dg + 0.0722 * db) / 255.0
                        let dRG = (dr - dg) / 255.0
                        let dBG = (db - dg) / 255.0
                        lumaVarSum += dY * dY
                        chromaVarSum += 0.5 * (dRG * dRG + dBG * dBG)
                        cornerCount += 1
                        px += 2
                    }
                    py += 2
                }
            }

            let denom = max(1.0, Double(total))
            let cDenom = max(1.0, Double(cornerCount))
            // Scale by 1 / sqrt(1.25) so uncorrelated white noise SD matches true per-pixel sigma
            let normScale = 1.0 / sqrt(1.25)
            return OutputImageTelemetry(
                allChannelsClippedPercent: (Double(allClip) / denom) * 100.0,
                anyChannelClippedPercent: (Double(anyClip) / denom) * 100.0,
                redClippedPercent: (Double(rClip) / denom) * 100.0,
                greenClippedPercent: (Double(gClip) / denom) * 100.0,
                blueClippedPercent: (Double(bClip) / denom) * 100.0,
                highlightPlateau244Percent: (Double(plateau244) / denom) * 100.0,
                shadowClippedPercent: (Double(shadowClip) / denom) * 100.0,
                cornerLumaNoiseSD: sqrt(lumaVarSum / cDenom) * normScale,
                cornerChromaNoiseSD: sqrt(chromaVarSum / cDenom) * normScale
            )
        }
    }
}
