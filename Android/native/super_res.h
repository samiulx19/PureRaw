#pragma once
// Clean-room Apache-2.0 Multi-Frame RAW Super-Resolution & Computational Zoom Engine (PureRAW SR-1).
//
// Algorithmic foundations (clean-room implementation):
//   - Wronski et al. (SIGGRAPH 2019 / Google Research), "Handheld Multi-Frame Super-Resolution":
//     simultaneous CFA-aware multi-frame demosaicing & super-resolution via structure-tensor
//     anisotropic Gaussian kernel regression, Lucas-Kanade subpixel flow refinement, and
//     noise-calibrated local motion/occlusion robustness with spatial erosion.
//   - Hasinoff et al. (SIGGRAPH Asia 2016) / Liba et al. (2019): 4-level coarse-to-fine
//     Bayer pyramid alignment and calibrated sensor NoiseProfile variance modeling.
//   - Adobe Project Indigo principles: digital-crop computational zoom directly from multi-frame
//     independent RAW observations into scene-linear RGB (no generative hallucination, no post-JPEG
//     upscaling), with confidence- and coverage-gated fallback to conventional reconstruction.
#include "burst.h"
#include "color.h"
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <mutex>
#include <string>
#include <vector>

namespace pure {

struct SuperResMetrics {
    bool requested = false;
    bool active = false;             // True iff genuine multi-frame RAW SR reconstruction ran
    float requestedScale = 1.0f;     // Requested linear scale (e.g. 2.0 for 2x crop-SR)
    float effectiveScale = 1.0f;     // Actual resolved scale (requestedScale when active, 1.0 on fallback)
    int inputFrames = 1;
    int acceptedFrames = 1;          // Reference + accepted base-exposure frames contributing to SR
    int shortBracketFrames = 0;      // Short-exposure HDR frames contributing to highlight rescue
    int outWidth = 0;
    int outHeight = 0;
    int roiWidth = 0;
    int roiHeight = 0;
    float subpixelCoverage = 0.0f;   // [0, 1] 2x2 subpixel phase-quadrant & fractional diversity score
    float alignConfidence = 0.0f;    // [0, 1] fraction of ROI tiles passing noise-calibrated alignment gate
    float localFallbackRate = 0.0f;  // [0, 1] fraction of output pixels falling back locally to ref demosaic
    float meanShiftPx = 0.0f;
    float maxShiftPx = 0.0f;
    int highlightRescuedPixels = 0;
    bool fallbackTriggered = false;
    std::string fallbackReason;
    std::string backendUsed = "cpu";
    long long alignUs = 0;
    long long kernelUs = 0;
    long long reconUs = 0;
};

namespace sr_detail {

using namespace burst_detail;

inline float sampleBilinear(const GrayLevel& img, float x, float y) {
    float cx = std::clamp(x, 0.0f, float(img.w - 1));
    float cy = std::clamp(y, 0.0f, float(img.h - 1));
    int x0 = int(std::floor(cx));
    int y0 = int(std::floor(cy));
    int x1 = std::min(img.w - 1, x0 + 1);
    int y1 = std::min(img.h - 1, y0 + 1);
    float fx = cx - float(x0);
    float fy = cy - float(y0);
    const float* r0 = img.data.data() + size_t(y0) * img.w;
    const float* r1 = img.data.data() + size_t(y1) * img.w;
    float v0 = r0[x0] * (1.0f - fx) + r0[x1] * fx;
    float v1 = r1[x0] * (1.0f - fx) + r1[x1] * fx;
    return v0 * (1.0f - fy) + v1 * fy;
}

// 3x3 spatial tile-median regularization with locked-tile awareness:
// Unlocked (flat/low-texture or border) tiles inherit the exact subpixel shift of locked textured tiles
// instead of staying stuck at coarse integer superpixel shifts (prevents boundary shift ramps!).
inline void regularizeShiftGrid(AlignmentGrid& grid, const std::vector<uint8_t>* locked = nullptr,
                                int roiTxMin = 0, int roiTxMax = -1, int roiTyMin = 0, int roiTyMax = -1) {
    const int cols = grid.cols, rows = grid.rows;
    if (cols < 2 || rows < 2) return;
    if (roiTxMax < 0) roiTxMax = cols - 1;
    if (roiTyMax < 0) roiTyMax = rows - 1;

    // Compute global subpixel median across all locked ROI tiles
    std::vector<float> lockX, lockY;
    lockX.reserve(grid.shifts.size());
    lockY.reserve(grid.shifts.size());
    for (int ty = roiTyMin; ty <= roiTyMax; ty++) {
        for (int tx = roiTxMin; tx <= roiTxMax; tx++) {
            size_t idx = size_t(ty) * cols + tx;
            if (!locked || (*locked)[idx]) {
                lockX.push_back(grid.shifts[idx].subDx);
                lockY.push_back(grid.shifts[idx].subDy);
            }
        }
    }
    bool hasLocked = !lockX.empty();
    float globX = 0.0f, globY = 0.0f;
    if (hasLocked) {
        size_t m = lockX.size() / 2;
        std::nth_element(lockX.begin(), lockX.begin() + m, lockX.end());
        std::nth_element(lockY.begin(), lockY.begin() + m, lockY.end());
        globX = lockX[m];
        globY = lockY[m];
    }

    std::vector<Shift> out = grid.shifts;
    for (int ty = 0; ty < rows; ty++) {
        for (int tx = 0; tx < cols; tx++) {
            size_t idx = size_t(ty) * cols + tx;
            bool isLocked = (!locked || (*locked)[idx]);
            float dxs[9], dys[9];
            int n = 0;
            for (int oy = -1; oy <= 1; oy++) {
                int ny = std::clamp(ty + oy, 0, rows - 1);
                for (int ox = -1; ox <= 1; ox++) {
                    int nx = std::clamp(tx + ox, 0, cols - 1);
                    size_t nIdx = size_t(ny) * cols + nx;
                    if (locked && !(*locked)[nIdx]) continue;
                    const Shift& nb = grid.shifts[nIdx];
                    dxs[n] = nb.subDx;
                    dys[n] = nb.subDy;
                    n++;
                }
            }
            float medX = globX, medY = globY;
            if (n > 0) {
                std::sort(dxs, dxs + n);
                std::sort(dys, dys + n);
                medX = dxs[n / 2];
                medY = dys[n / 2];
            } else if (!hasLocked) {
                continue;
            }
            Shift& cur = out[idx];
            // Snap unlocked/flat/out-of-ROI tiles to neighbor/global locked subpixel shift,
            // and clean up isolated periodic-texture jumps (> 0.60 superpx = 1.2 full px)
            if (!isLocked || std::abs(cur.subDx - medX) > 0.60f || std::abs(cur.subDy - medY) > 0.60f) {
                cur.subDx = medX;
                cur.subDy = medY;
                cur.dx = int(std::lround(medX));
                cur.dy = int(std::lround(medY));
            }
        }
    }
    grid.shifts.swap(out);
}

// Full-resolution Bayer Green-site monotonic Gauss-Newton Lucas-Kanade alignment refinement.
// Operates directly on the 1x reference Green plane vs alternate raw Green CFA sites (~512 samples/tile),
// completely eliminating 2x2 superpixel backwards aliasing on high-frequency patterns (0.25-0.48 cyc/px)
// while achieving < 0.03 full-pixel subpixel accuracy for Wronski et al. (2019) kernel regression.
inline void refineAlignmentGreenLK(const Frame& f, const std::vector<float>& roiGreen,
                                   int roiX0, int roiY0, int roiW, int roiH,
                                   const std::vector<float>& altLinear,
                                   int w0, int h0, AlignmentGrid& grid, float altScale,
                                   const std::atomic_bool& cancel) {
    const int cols = grid.cols, rows = grid.rows;
    if (cols <= 0 || rows <= 0) return;
    const int ax0 = f.active[0], ay0 = f.active[1], ax1 = f.active[2], ay1 = f.active[3];
    const bool clampHi = (altScale > 1.01f);

    // Compute whole-frame coarse integer median shift (matches Vulkan align_median.comp bMedian_)
    std::vector<int> allDx, allDy;
    allDx.reserve(grid.shifts.size());
    allDy.reserve(grid.shifts.size());
    for (const auto& s : grid.shifts) { allDx.push_back(s.dx); allDy.push_back(s.dy); }
    size_t mid = allDx.size() / 2;
    std::nth_element(allDx.begin(), allDx.begin() + mid, allDx.end());
    std::nth_element(allDy.begin(), allDy.begin() + mid, allDy.end());
    const float medDxPx = float(allDx[mid]) * 2.0f;
    const float medDyPx = float(allDy[mid]) * 2.0f;
    std::vector<uint8_t> locked(size_t(cols) * rows, 0);

    parallelFor(rows, [&](int ty0, int ty1) {
        for (int ty = ty0; ty < ty1; ty++) {
            checkpoint(cancel);
            int ry = std::min(ty * kStep, std::max(0, h0 - kTile));
            int tileY = ay0 + ry * 2;
            if (tileY + 32 <= roiY0 + 2 || tileY >= roiY0 + roiH - 2) continue;

            for (int tx = 0; tx < cols; tx++) {
                int rx = std::min(tx * kStep, std::max(0, w0 - kTile));
                int tileX = ax0 + rx * 2;
                if (tileX + 32 <= roiX0 + 2 || tileX >= roiX0 + roiW - 2) continue;

                Shift& sh = grid.shifts[size_t(ty) * cols + tx];

                auto evalGreenMse = [&](float dxPx, float dyPx, int baseAx, int baseAy, int stepY) -> double {
                    double sse = 0.0;
                    int cnt = 0;
                    int colStep = (stepY >= 4) ? 4 : 2;
                    for (int j = 0; j < 32; j += stepY) {
                        int ay = baseAy + j;
                        if (ay < ay0 || ay > ay1) continue;
                        float ly = float(ay) - dyPx - float(roiY0);
                        if (ly < 1.0f || ly >= float(roiH - 2)) continue;
                        int iy = int(std::floor(ly));
                        float fy = ly - float(iy);
                        const float* gR0 = roiGreen.data() + size_t(iy) * roiW;
                        const float* gR1 = roiGreen.data() + size_t(iy + 1) * roiW;
                        const float* aRow = altLinear.data() + size_t(ay) * f.w;
                        int startI = (f.channel(ay, baseAx) == 1) ? 0 : 1;
                        for (int i = startI; i < 32; i += colStep) {
                            int ax = baseAx + i;
                            if (ax < ax0 || ax > ax1) continue;
                            float lx = float(ax) - dxPx - float(roiX0);
                            if (lx < 1.0f || lx >= float(roiW - 2)) continue;
                            int ix = int(std::floor(lx));
                            float fx = lx - float(ix);
                            float rVal = (1.0f - fy) * ((1.0f - fx) * gR0[ix] + fx * gR0[ix + 1])
                                       + fy          * ((1.0f - fx) * gR1[ix] + fx * gR1[ix + 1]);
                            float aVal = aRow[ax] * altScale;
                            if (clampHi) { if (rVal > 1.0f) rVal = 1.0f; if (aVal > 1.0f) aVal = 1.0f; }
                            double d = double(rVal) - double(aVal);
                            sse += d * d;
                            cnt++;
                        }
                    }
                    int minCnt = (stepY >= 4) ? 20 : 48;
                    return (cnt >= minCnt) ? (sse / double(cnt)) : 1e30;
                };

                // Multi-start coarse check: own lvl0 shift vs 3x3 +-1px neighborhood around global median
                // Guarantees starting inside the <= 0.5px basin of attraction even on periodic near-Nyquist patterns!
                float startDx = sh.subDx * 2.0f;
                float startDy = sh.subDy * 2.0f;
                double bestCoarse = evalGreenMse(startDx, startDy,
                                                 tileX + int(std::lround(startDx)),
                                                 tileY + int(std::lround(startDy)), 4);
                for (int oy = -1; oy <= 1; oy++) {
                    for (int ox = -1; ox <= 1; ox++) {
                        float cdx = medDxPx + float(ox);
                        float cdy = medDyPx + float(oy);
                        double m = evalGreenMse(cdx, cdy,
                                                tileX + int(std::lround(cdx)),
                                                tileY + int(std::lround(cdy)), 4);
                        if (m < bestCoarse) {
                            bestCoarse = m;
                            startDx = cdx;
                            startDy = cdy;
                        }
                    }
                }
                if (bestCoarse >= 1e29) continue;

                const int baseAx = tileX + int(std::lround(startDx));
                const int baseAy = tileY + int(std::lround(startDy));
                float dx = startDx, dy = startDy;
                double bestMse = evalGreenMse(dx, dy, baseAx, baseAy, 2);
                if (bestMse >= 1e29) continue;

                // 3-iteration monotonic Gauss-Newton with exact analytical bilinear derivatives on stride-2 Green sites
                bool tileLocked = false;
                for (int iter = 0; iter < 3; iter++) {
                    double h00 = 0.0, h01 = 0.0, h11 = 0.0;
                    double b0 = 0.0, b1 = 0.0;
                    int cnt = 0;
                    for (int j = 0; j < 32; j += 2) {
                        int ay = baseAy + j;
                        if (ay < ay0 || ay > ay1) continue;
                        float ly = float(ay) - dy - float(roiY0);
                        if (ly < 1.0f || ly >= float(roiH - 2)) continue;
                        int iy = int(std::floor(ly));
                        float fy = ly - float(iy);
                        const float* gR0 = roiGreen.data() + size_t(iy) * roiW;
                        const float* gR1 = roiGreen.data() + size_t(iy + 1) * roiW;
                        const float* aRow = altLinear.data() + size_t(ay) * f.w;
                        int startI = (f.channel(ay, baseAx) == 1) ? 0 : 1;
                        for (int i = startI; i < 32; i += 2) {
                            int ax = baseAx + i;
                            if (ax < ax0 || ax > ax1) continue;
                            float lx = float(ax) - dx - float(roiX0);
                            if (lx < 1.0f || lx >= float(roiW - 2)) continue;
                            int ix = int(std::floor(lx));
                            float fx = lx - float(ix);
                            float v00 = gR0[ix], v10 = gR0[ix + 1];
                            float v01 = gR1[ix], v11 = gR1[ix + 1];
                            float rVal = (1.0f - fy) * ((1.0f - fx) * v00 + fx * v10)
                                       + fy          * ((1.0f - fx) * v01 + fx * v11);
                            float aVal = aRow[ax] * altScale;
                            if (clampHi) {
                                if (rVal > 1.0f) rVal = 1.0f;
                                if (aVal > 1.0f) aVal = 1.0f;
                            }
                            double gX = double((1.0f - fy) * (v10 - v00) + fy * (v11 - v01));
                            double gY = double((1.0f - fx) * (v01 - v00) + fx * (v11 - v10));
                            double err = double(rVal) - double(aVal);
                            h00 += gX * gX;
                            h01 += gX * gY;
                            h11 += gY * gY;
                            b0 += err * gX;
                            b1 += err * gY;
                            cnt++;
                        }
                    }
                    double trace = h00 + h11;
                    if (cnt < 48 || (trace / double(cnt)) < 2.5e-4) break;
                    // 4% isotropic damping prevents 1D aperture drift along parallel edges/stripes
                    double reg = std::max(1e-5, trace * 0.04);
                    double a00 = h00 + reg, a11 = h11 + reg;
                    double det = a00 * a11 - h01 * h01;
                    if (det <= 1e-12) break;
                    // Require genuine 2D corner/texture structure (lambda2/lambda1 > ~0.12) to lock tile shift
                    double rawDet = std::max(0.0, h00 * h11 - h01 * h01);
                    if (rawDet > 0.08 * trace * trace && (trace / double(cnt)) > 8e-4) tileLocked = true;

                    double sxStep = std::clamp((a11 * b0 - h01 * b1) / det, -0.55, 0.55);
                    double syStep = std::clamp((-h01 * b0 + a00 * b1) / det, -0.55, 0.55);
                    if (!std::isfinite(sxStep) || !std::isfinite(syStep)) break;

                    float candDx = std::clamp(dx + float(sxStep), startDx - 1.5f, startDx + 1.5f);
                    float candDy = std::clamp(dy + float(syStep), startDy - 1.5f, startDy + 1.5f);
                    double candMse = evalGreenMse(candDx, candDy, baseAx, baseAy, 2);
                    if (candMse < bestMse) {
                        dx = candDx; dy = candDy; bestMse = candMse;
                        if (std::abs(sxStep) < 0.008 && std::abs(syStep) < 0.008) break;
                    } else {
                        // One damped half-step fallback
                        candDx = std::clamp(dx + float(0.5 * sxStep), startDx - 1.5f, startDx + 1.5f);
                        candDy = std::clamp(dy + float(0.5 * syStep), startDy - 1.5f, startDy + 1.5f);
                        candMse = evalGreenMse(candDx, candDy, baseAx, baseAy, 2);
                        if (candMse < bestMse) {
                            dx = candDx; dy = candDy; bestMse = candMse;
                        } else {
                            break;
                        }
                    }
                }
                sh.subDx = dx * 0.5f;
                sh.subDy = dy * 0.5f;
                sh.dx = int(std::lround(sh.subDx));
                sh.dy = int(std::lround(sh.subDy));
                if (tileLocked) locked[size_t(ty) * cols + tx] = 1;
            }
        }
    });
    int roiTxMin = std::clamp((roiX0 - ax0) / (2 * kStep), 0, cols - 1);
    int roiTxMax = std::clamp((roiX0 + roiW - ax0 - 1) / (2 * kStep), roiTxMin, cols - 1);
    int roiTyMin = std::clamp((roiY0 - ay0) / (2 * kStep), 0, rows - 1);
    int roiTyMax = std::clamp((roiY0 + roiH - ay0 - 1) / (2 * kStep), roiTyMin, rows - 1);
    regularizeShiftGrid(grid, &locked, roiTxMin, roiTxMax, roiTyMin, roiTyMax);
}

// Evaluate alignment confidence and median full-pixel ROI shift for one alternate frame.
struct FrameAlignEval {
    bool accepted = false;
    float confidence = 0.0f;
    float medDxPx = 0.0f;
    float medDyPx = 0.0f;
    float meanShiftPx = 0.0f;
    float maxShiftPx = 0.0f;
};

inline FrameAlignEval evaluateRoiAlignment(const GrayLevel& refL0, const GrayLevel& altL0,
                                           const AlignmentGrid& grid,
                                           int roiQx0, int roiQy0, int roiQw, int roiQh,
                                           float altScale, float noiseS, float noiseO) {
    FrameAlignEval ev{};
    const int txMin = std::clamp(roiQx0 / kStep, 0, grid.cols - 1);
    const int txMax = std::clamp((roiQx0 + roiQw - 1) / kStep, txMin, grid.cols - 1);
    const int tyMin = std::clamp(roiQy0 / kStep, 0, grid.rows - 1);
    const int tyMax = std::clamp((roiQy0 + roiQh - 1) / kStep, tyMin, grid.rows - 1);
    const bool clampHi = (altScale > 1.01f);

    std::vector<float> okDx, okDy;
    okDx.reserve(size_t((txMax - txMin + 1) * (tyMax - tyMin + 1)));
    okDy.reserve(okDx.capacity());
    int totalTiles = 0, goodTiles = 0;
    double shiftSum = 0.0;

    for (int ty = tyMin; ty <= tyMax; ty++) {
        int ry = std::min(ty * kStep, std::max(0, refL0.h - kTile));
        for (int tx = txMin; tx <= txMax; tx++) {
            int rx = std::min(tx * kStep, std::max(0, refL0.w - kTile));
            const Shift& sh = grid.shifts[size_t(ty) * grid.cols + tx];
            totalTiles++;

            float ax0 = float(rx) + sh.subDx;
            float ay0 = float(ry) + sh.subDy;
            if (ax0 < 0.0f || ay0 < 0.0f || ax0 + float(kTile) >= float(altL0.w) || ay0 + float(kTile) >= float(altL0.h)) {
                continue;
            }
            float msd = 0.0f, meanRef = 0.0f, gradSq = 0.0f;
            int cnt = 0;
            for (int j = 0; j < kTile; j++) {
                const float* rr = refL0.data.data() + size_t(ry + j) * refL0.w + rx;
                for (int i = 0; i < kTile; i++) {
                    float vr = rr[i];
                    float va = sampleBilinear(altL0, ax0 + float(i), ay0 + float(j)) * altScale;
                    if (clampHi) {
                        if (vr > 1.0f) vr = 1.0f;
                        if (va > 1.0f) va = 1.0f;
                    }
                    float d = vr - va;
                    msd += d * d;
                    meanRef += vr;
                    if (i > 0) { float g = vr - rr[i - 1]; gradSq += g * g; }
                    if (j > 0) {
                        float g = vr - refL0.data[size_t(ry + j - 1) * refL0.w + rx + i];
                        gradSq += g * g;
                    }
                    cnt++;
                }
            }
            if (cnt <= 0) continue;
            meanRef /= float(cnt);
            msd /= float(cnt);
            gradSq /= float(std::max(1, 2 * cnt));
            // Level-0 averages 4 Bayer samples -> variance is 0.25 * varPx
            float varL0 = std::max(1e-7f, 0.25f * (noiseS * std::max(0.0f, meanRef) + noiseO));
            float expMsd = varL0 * (1.0f + altScale * altScale) + 0.045f * gradSq;
            if (msd <= 16.0f * expMsd) {
                goodTiles++;
                float dxPx = sh.subDx * 2.0f;
                float dyPx = sh.subDy * 2.0f;
                okDx.push_back(dxPx);
                okDy.push_back(dyPx);
                float mag = std::hypot(dxPx, dyPx);
                shiftSum += mag;
                if (mag > ev.maxShiftPx) ev.maxShiftPx = mag;
            }
        }
    }

    ev.confidence = totalTiles > 0 ? float(goodTiles) / float(totalTiles) : 0.0f;
    ev.accepted = (goodTiles > 0 && ev.confidence >= 0.25f);
    if (!okDx.empty()) {
        size_t mid = okDx.size() / 2;
        std::nth_element(okDx.begin(), okDx.begin() + mid, okDx.end());
        std::nth_element(okDy.begin(), okDy.begin() + mid, okDy.end());
        ev.medDxPx = okDx[mid];
        ev.medDyPx = okDy[mid];
        ev.meanShiftPx = float(shiftSum / double(okDx.size()));
    }
    return ev;
}

// Compute 2x2 subpixel phase coverage & continuous fractional diversity across accepted base frames.
// Rejects repeated identical frames, pure integer-pixel shifts, and insufficient subpixel jitter.
inline float computeSubpixelCoverage(const std::vector<std::pair<float, float>>& shiftsPx) {
    if (shiftsPx.size() < 2) return 0.125f;
    bool quadHit[2][2] = {{false, false}, {false, false}};
    std::vector<std::pair<float, float>> distinct;
    distinct.reserve(shiftsPx.size());

    auto frac01 = [](float v) {
        float f = v - std::floor(v);
        if (f < 0.0f) f += 1.0f;
        if (f >= 1.0f) f -= 1.0f;
        return f;
    };
    auto torusDist = [](float a, float b) {
        float d = std::abs(a - b);
        return std::min(d, 1.0f - d);
    };

    for (const auto& s : shiftsPx) {
        float fx = frac01(s.first);
        float fy = frac01(s.second);
        // Center quadrant 0 on (0,0) +-0.25px so tiny +-0.02px jitter around integer shifts never wraps
        // across quadrant boundaries; quadrants 1/2/3 correspond to genuine half-pixel phases (0.5, 0), (0, 0.5), (0.5, 0.5).
        int qx = (fx >= 0.25f && fx < 0.75f) ? 1 : 0;
        int qy = (fy >= 0.25f && fy < 0.75f) ? 1 : 0;
        quadHit[qy][qx] = true;

        bool isNew = true;
        for (const auto& u : distinct) {
            float d = std::hypot(torusDist(fx, u.first), torusDist(fy, u.second));
            if (d < 0.14f) {
                isNew = false;
                break;
            }
        }
        if (isNew) distinct.push_back({fx, fy});
    }

    int bins = (quadHit[0][0] ? 1 : 0) + (quadHit[0][1] ? 1 : 0) +
               (quadHit[1][0] ? 1 : 0) + (quadHit[1][1] ? 1 : 0);
    float binScore = float(bins) * 0.25f;
    float spreadScore = std::min(1.0f, float(std::max(0, int(distinct.size()) - 1)) / 3.0f);
    return std::sqrt(binScore * spreadScore);
}

// Fast edge-directed Green luminance reconstruction over ROI (for structure tensor & reference fallback).
inline void buildRoiGreenAndDemosaic(const Frame& f, int roiX0, int roiY0, int roiW, int roiH,
                                     std::vector<float>& greenOut, std::vector<float>& refRgbOut,
                                     const std::atomic_bool& cancel) {
    const int ax0 = f.active[0], ay0 = f.active[1], ax1 = f.active[2], ay1 = f.active[3];
    const int W = f.w;
    // Pad green strip by 1 pixel around ROI for color-difference pass
    const int gx0 = std::max(ax0, roiX0 - 1), gy0 = std::max(ay0, roiY0 - 1);
    const int gx1 = std::min(ax1, roiX0 + roiW), gy1 = std::min(ay1, roiY0 + roiH);
    const int gw = gx1 - gx0 + 1, gh = gy1 - gy0 + 1;
    std::vector<float> gPad(size_t(gw) * gh);

    parallelFor(gh, [&](int ry0, int ry1) {
        for (int ry = ry0; ry < ry1; ry++) {
            checkpoint(cancel);
            int y = gy0 + ry;
            const float* srcRow = f.linear.data() + size_t(y) * W;
            float* dstRow = gPad.data() + size_t(ry) * gw;
            for (int rx = 0; rx < gw; rx++) {
                int x = gx0 + rx;
                int k = f.channel(y, x);
                if (k == 1) {
                    dstRow[rx] = srcRow[x];
                } else {
                    int l = (x == ax0) ? 1 : -1, r = (x == ax1) ? -1 : 1;
                    int u = (y == ay0) ? W : -W, d = (y == ay1) ? -W : W;
                    const float* p = srcRow + x;
                    float gL = p[l], gR = p[r], gU = p[u], gD = p[d];
                    if (x >= ax0 + 2 && x <= ax1 - 2 && y >= ay0 + 2 && y <= ay1 - 2) {
                        float c0 = p[0];
                        float curvH = 2.0f * c0 - p[-2] - p[2];
                        float curvV = 2.0f * c0 - p[-2 * W] - p[2 * W];
                        float gH = 0.5f * (gL + gR) + 0.25f * curvH;
                        float gV = 0.5f * (gU + gD) + 0.25f * curvV;
                        float dH = 0.0004f + std::abs(gL - gR) + std::abs(curvH);
                        float dV = 0.0004f + std::abs(gU - gD) + std::abs(curvV);
                        float wH = 1.0f / (dH * dH), wV = 1.0f / (dV * dV);
                        float gEst = (gH * wH + gV * wV) / (wH + wV);
                        dstRow[rx] = std::clamp(gEst, std::min({gL, gR, gU, gD}), std::max({gL, gR, gU, gD}));
                    } else {
                        dstRow[rx] = 0.25f * (gL + gR + gU + gD);
                    }
                }
            }
        }
    });

    greenOut.resize(size_t(roiW) * roiH);
    refRgbOut.resize(size_t(roiW) * roiH * 3);
    parallelFor(roiH, [&](int j0, int j1) {
        for (int j = j0; j < j1; j++) {
            checkpoint(cancel);
            int y = roiY0 + j;
            int gRowIdx = y - gy0;
            float* gDst = greenOut.data() + size_t(j) * roiW;
            float* rgbDst = refRgbOut.data() + size_t(j) * roiW * 3;
            for (int i = 0; i < roiW; i++) {
                int x = roiX0 + i;
                int gColIdx = x - gx0;
                int l = (x == ax0) ? 1 : -1, r = (x == ax1) ? -1 : 1;
                int u = (y == ay0) ? 1 : -1, d = (y == ay1) ? -1 : 1;
                const float* p = f.linear.data() + size_t(y) * W + x;
                auto gAt = [&](int dx, int dy) {
                    return gPad[size_t(gRowIdx + dy) * gw + (gColIdx + dx)];
                };
                float g0 = gAt(0, 0);
                gDst[i] = g0;
                float c[3]{0.0f, g0, 0.0f};
                int k = f.channel(y, x);
                if (k == 1) {
                    int hCh = f.channel(y, x + l);
                    float cdH = 0.5f * ((p[l] - gAt(l, 0)) + (p[r] - gAt(r, 0)));
                    float cdV = 0.5f * ((p[u * W] - gAt(0, u)) + (p[d * W] - gAt(0, d)));
                    c[hCh] = g0 + cdH;
                    c[2 - hCh] = g0 + cdV;
                } else {
                    c[k] = p[0];
                    float cdLU = p[l + u * W] - gAt(l, u);
                    float cdRD = p[r + d * W] - gAt(r, d);
                    float cdRU = p[r + u * W] - gAt(r, u);
                    float cdLD = p[l + d * W] - gAt(l, d);
                    float gD1 = 0.0005f + std::abs(p[l + u * W] - p[r + d * W]) + std::abs(gAt(l, u) - gAt(r, d));
                    float gD2 = 0.0005f + std::abs(p[r + u * W] - p[l + d * W]) + std::abs(gAt(r, u) - gAt(l, d));
                    float w1 = 1.0f / (gD1 * gD1), w2 = 1.0f / (gD2 * gD2);
                    c[2 - k] = g0 + (0.5f * (cdLU + cdRD) * w1 + 0.5f * (cdRU + cdLD) * w2) / (w1 + w2);
                }
                rgbDst[i * 3] = c[0];
                rgbDst[i * 3 + 1] = c[1];
                rgbDst[i * 3 + 2] = c[2];
            }
        }
    });
}

// Compute Wronski et al. (2019) Gradient Structure Tensor & Anisotropic Inverse Covariance Omega^-1.
// Stores packed 4 floats per ROI pixel: (invA, invB, invC, detailStrength).
inline void computeAnisotropicKernels(const std::vector<float>& roiGreen, int roiW, int roiH,
                                      float noiseS, float noiseO, float scale,
                                      std::vector<float>& invCovOut,
                                      const std::atomic_bool& cancel) {
    // 1. Per-pixel Scharr gradients -> raw outer products (Jxx, Jxy, Jyy)
    std::vector<float> jRaw(size_t(roiW) * roiH * 3);
    parallelFor(roiH, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            checkpoint(cancel);
            int ym = std::max(0, y - 1), yp = std::min(roiH - 1, y + 1);
            const float* rU = roiGreen.data() + size_t(ym) * roiW;
            const float* rC = roiGreen.data() + size_t(y) * roiW;
            const float* rD = roiGreen.data() + size_t(yp) * roiW;
            float* dst = jRaw.data() + size_t(y) * roiW * 3;
            for (int x = 0; x < roiW; x++) {
                int xm = std::max(0, x - 1), xp = std::min(roiW - 1, x + 1);
                float gx = (3.0f * (rU[xp] - rU[xm]) + 10.0f * (rC[xp] - rC[xm]) + 3.0f * (rD[xp] - rD[xm])) * (1.0f / 32.0f);
                float gy = (3.0f * (rD[xm] - rU[xm]) + 10.0f * (rD[x]  - rU[x])  + 3.0f * (rD[xp] - rU[xp])) * (1.0f / 32.0f);
                dst[x * 3]     = gx * gx;
                dst[x * 3 + 1] = gx * gy;
                dst[x * 3 + 2] = gy * gy;
            }
        }
    });

    // 2. 3x3 Gaussian smooth of J + analytical eigen-decomposition -> Omega^-1
    invCovOut.resize(size_t(roiW) * roiH * 4);
    // Detail kernel tightens for 2x SR (Wronski 2019: kDetail ~ 0.21-0.25 sensor px for sharp MTF > 0.90)
    const float kDetail = (scale >= 1.5f) ? 0.21f : 0.32f;
    const float kDenoise = 0.62f;

    parallelFor(roiH, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            checkpoint(cancel);
            int ym = std::max(0, y - 1), yp = std::min(roiH - 1, y + 1);
            const float* jU = jRaw.data() + size_t(ym) * roiW * 3;
            const float* jC = jRaw.data() + size_t(y) * roiW * 3;
            const float* jD = jRaw.data() + size_t(yp) * roiW * 3;
            const float* gC = roiGreen.data() + size_t(y) * roiW;
            float* out = invCovOut.data() + size_t(y) * roiW * 4;
            for (int x = 0; x < roiW; x++) {
                int xm = std::max(0, x - 1), xp = std::min(roiW - 1, x + 1);
                auto sm = [&](int k) {
                    return (jU[xm * 3 + k] + jU[xp * 3 + k] + jD[xm * 3 + k] + jD[xp * 3 + k]
                            + 2.0f * (jU[x * 3 + k] + jD[x * 3 + k] + jC[xm * 3 + k] + jC[xp * 3 + k])
                            + 4.0f * jC[x * 3 + k]) * 0.0625f;
                };
                float jxx = sm(0), jxy = sm(1), jyy = sm(2);
                float tr = jxx + jyy;
                float diff = jxx - jyy;
                float disc = std::sqrt(std::max(0.0f, diff * diff + 4.0f * jxy * jxy));
                float lam1 = 0.5f * (tr + disc);
                float lam2 = std::max(0.0f, 0.5f * (tr - disc));

                // Unit eigenvectors: e1 along gradient (across edge), e2 tangent (along edge)
                float e1x = 1.0f, e1y = 0.0f;
                if (disc > 1e-12f) {
                    float vx = lam1 - jyy, vy = jxy;
                    float n1 = vx * vx + vy * vy;
                    float wx = jxy, wy = lam1 - jxx;
                    float n2 = wx * wx + wy * wy;
                    if (n1 >= n2 && n1 > 1e-16f) {
                        float inv = 1.0f / std::sqrt(n1);
                        e1x = vx * inv; e1y = vy * inv;
                    } else if (n2 > 1e-16f) {
                        float inv = 1.0f / std::sqrt(n2);
                        e1x = wx * inv; e1y = wy * inv;
                    }
                }
                float e2x = -e1y, e2y = e1x;

                float sig = std::sqrt(std::max(1e-7f, noiseS * std::max(0.0f, gC[x]) + noiseO));
                float gradMag = std::sqrt(std::max(0.0f, lam1));
                float D = smoothstepF(gradMag, 2.0f * sig, 7.0f * sig);
                float A = (lam1 - lam2) / (lam1 + lam2 + 1e-8f);

                float k1 = kDenoise + D * (kDetail - kDenoise);
                float stretch = 1.0f + 1.55f * A * D;
                float k2 = std::min(0.86f, k1 * stretch);
                float inv1 = 1.0f / (k1 * k1);
                float inv2 = 1.0f / (k2 * k2);

                out[x * 4]     = inv1 * e1x * e1x + inv2 * e2x * e2x;
                out[x * 4 + 1] = inv1 * e1x * e1y + inv2 * e2x * e2y;
                out[x * 4 + 2] = inv1 * e1y * e1y + inv2 * e2y * e2y;
                out[x * 4 + 3] = D;
            }
        }
    });
}

// Compute per-quad (1/2 res) color-aware local motion & occlusion robustness R_n in [0, 1]
// with 3x3 minimum spatial erosion (Wronski 2019 Sec. 4.3).
inline void computeRobustnessMap(const Frame& f, const std::vector<float>& altLinear,
                                 const AlignmentGrid& grid,
                                 int roiX0, int roiY0, int roiW, int roiH,
                                 float relGain, float noiseS, float noiseO,
                                 std::vector<float>& robOut,
                                 const std::atomic_bool& cancel) {
    const int ax0 = f.active[0], ay0 = f.active[1];
    const int aw = f.active[2] - ax0 + 1, ah = f.active[3] - ay0 + 1;
    const int w0 = aw / 2, h0 = ah / 2;
    const int rqX0 = (roiX0 - ax0) / 2, rqY0 = (roiY0 - ay0) / 2;
    const int rqW = roiW / 2, rqH = roiH / 2;
    const bool clampHi = (relGain > 1.01f);

    // Map Bayer quad site indices to R, G0, G1, B channels using f.channel()
    int siteCh[4] = {
        f.channel(ay0, ax0), f.channel(ay0, ax0 + 1),
        f.channel(ay0 + 1, ax0), f.channel(ay0 + 1, ax0 + 1)
    };

    // Helper: sample reference or alt quad 3-channel (R, G, B) mean and optional intra-quad Green split variance
    auto readQuadRgb = [&](const float* plane, int qx, int qy, float outRgb[3], float* outGVar = nullptr) {
        qx = std::clamp(qx, 0, w0 - 1);
        qy = std::clamp(qy, 0, h0 - 1);
        int py = ay0 + qy * 2, px = ax0 + qx * 2;
        float s[4] = {
            plane[size_t(py) * f.w + px],
            plane[size_t(py) * f.w + px + 1],
            plane[size_t(py + 1) * f.w + px],
            plane[size_t(py + 1) * f.w + px + 1]
        };
        float acc[3]{0, 0, 0};
        int cnt[3]{0, 0, 0};
        float g0 = 0.0f, g1 = 0.0f;
        int gSeen = 0;
        for (int k = 0; k < 4; k++) {
            int c = siteCh[k];
            acc[c] += s[k];
            cnt[c]++;
            if (c == 1) { if (gSeen == 0) g0 = s[k]; else g1 = s[k]; gSeen++; }
        }
        for (int c = 0; c < 3; c++) outRgb[c] = cnt[c] > 0 ? acc[c] / float(cnt[c]) : 0.0f;
        if (outGVar) { float dg = g0 - g1; *outGVar = dg * dg; }
    };

    auto sampleAltQuadRgb = [&](float fqX, float fqY, float outRgb[3]) -> bool {
        if (fqX < 0.0f || fqY < 0.0f || fqX >= float(w0 - 1) || fqY >= float(h0 - 1)) return false;
        int ix = int(std::floor(fqX)), iy = int(std::floor(fqY));
        float fx = fqX - float(ix), fy = fqY - float(iy);
        float c00[3], c10[3], c01[3], c11[3];
        readQuadRgb(altLinear.data(), ix, iy, c00);
        readQuadRgb(altLinear.data(), ix + 1, iy, c10);
        readQuadRgb(altLinear.data(), ix, iy + 1, c01);
        readQuadRgb(altLinear.data(), ix + 1, iy + 1, c11);
        float w00 = (1.0f - fx) * (1.0f - fy), w10 = fx * (1.0f - fy);
        float w01 = (1.0f - fx) * fy,          w11 = fx * fy;
        for (int c = 0; c < 3; c++) {
            outRgb[c] = (w00 * c00[c] + w10 * c10[c] + w01 * c01[c] + w11 * c11[c]) * relGain;
        }
        return true;
    };

    std::vector<float> robRaw(size_t(rqW) * rqH, 0.0f);
    parallelFor(rqH, [&](int j0, int j1) {
        for (int j = j0; j < j1; j++) {
            checkpoint(cancel);
            int qy = rqY0 + j;
            float* dst = robRaw.data() + size_t(j) * rqW;
            for (int i = 0; i < rqW; i++) {
                int qx = rqX0 + i;
                // Bilinear shift interpolation from alignment grid
                float gtx = std::clamp((float(qx) - 7.5f) / float(kStep), 0.0f, float(std::max(0, grid.cols - 1)));
                float gty = std::clamp((float(qy) - 7.5f) / float(kStep), 0.0f, float(std::max(0, grid.rows - 1)));
                int tx0 = int(std::floor(gtx)), ty0 = int(std::floor(gty));
                int tx1 = std::min(grid.cols - 1, tx0 + 1), ty1 = std::min(grid.rows - 1, ty0 + 1);
                float wx = gtx - float(tx0), wy = gty - float(ty0);
                const Shift& s00 = grid.shifts[size_t(ty0) * grid.cols + tx0];
                const Shift& s10 = grid.shifts[size_t(ty0) * grid.cols + tx1];
                const Shift& s01 = grid.shifts[size_t(ty1) * grid.cols + tx0];
                const Shift& s11 = grid.shifts[size_t(ty1) * grid.cols + tx1];
                float sdx = (1.0f - wy) * ((1.0f - wx) * s00.subDx + wx * s10.subDx)
                          + wy          * ((1.0f - wx) * s01.subDx + wx * s11.subDx);
                float sdy = (1.0f - wy) * ((1.0f - wx) * s00.subDy + wx * s10.subDy)
                          + wy          * ((1.0f - wx) * s01.subDy + wx * s11.subDy);

                // 3x3 quad neighborhood mean & variance on reference vs shifted alt
                float refMean[3]{0, 0, 0}, refSq[3]{0, 0, 0}, altMean[3]{0, 0, 0};
                float intraGVarSum = 0.0f;
                int valid = 0;
                for (int dy = -1; dy <= 1; dy++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        float rRgb[3], aRgb[3], gVar = 0.0f;
                        readQuadRgb(f.linear.data(), qx + dx, qy + dy, rRgb, &gVar);
                        if (!sampleAltQuadRgb(float(qx + dx) + sdx, float(qy + dy) + sdy, aRgb)) continue;
                        for (int c = 0; c < 3; c++) {
                            if (clampHi) {
                                rRgb[c] = std::min(rRgb[c], 1.0f);
                                aRgb[c] = std::min(aRgb[c], 1.0f);
                            }
                            refMean[c] += rRgb[c];
                            refSq[c] += rRgb[c] * rRgb[c];
                            altMean[c] += aRgb[c];
                        }
                        intraGVarSum += gVar;
                        valid++;
                    }
                }
                if (valid < 5) { dst[i] = 0.0f; continue; }
                float invV = 1.0f / float(valid);
                float dCh[3]{0, 0, 0}, localVar = 0.0f, meanY = 0.0f;
                for (int c = 0; c < 3; c++) {
                    float rm = refMean[c] * invV;
                    float am = altMean[c] * invV;
                    float d = rm - am;
                    dCh[c] = d * d;
                    localVar += std::max(0.0f, refSq[c] * invV - rm * rm);
                    meanY += rm;
                }
                localVar *= (1.0f / 3.0f);
                meanY *= (1.0f / 3.0f);
                float intraGVar = intraGVarSum * invV;

                float varPx = std::max(1e-7f, noiseS * std::max(0.0f, meanY) + noiseO);
                // Green stays strictly motion-sensitive; R/B include sub-quad aliasing tolerance (intraGVar)
                // so static near-Nyquist textures (0.35-0.48 cyc/px) are not falsely rejected as motion!
                float expVarG  = 0.35f * varPx * (1.0f + relGain * relGain) + 0.075f * localVar + 2e-6f;
                float expVarRB = expVarG + 0.35f * intraGVar;
                float normErr  = (dCh[0] / expVarRB + dCh[1] / expVarG + dCh[2] / expVarRB) * (1.0f / 3.0f);
                float rScore = 1.18f * std::exp(-normErr / 4.2f) - 0.18f;
                dst[i] = std::clamp(rScore, 0.0f, 1.0f);
            }
        }
    });

    // 3x3 minimum spatial erosion prevents ghosting fringes around moving object boundaries
    robOut.resize(size_t(rqW) * rqH);
    parallelFor(rqH, [&](int j0, int j1) {
        for (int j = j0; j < j1; j++) {
            int jm = std::max(0, j - 1), jp = std::min(rqH - 1, j + 1);
            const float* rU = robRaw.data() + size_t(jm) * rqW;
            const float* rC = robRaw.data() + size_t(j) * rqW;
            const float* rD = robRaw.data() + size_t(jp) * rqW;
            float* dst = robOut.data() + size_t(j) * rqW;
            for (int i = 0; i < rqW; i++) {
                int im = std::max(0, i - 1), ip = std::min(rqW - 1, i + 1);
                float mn = std::min({rU[im], rU[i], rU[ip], rC[im], rC[i], rC[ip], rD[im], rD[i], rD[ip]});
                dst[i] = mn;
            }
        }
    });
}

// Soft-clamped Catmull-Rom 4x4 bicubic sample of 3-channel ROI reference demosaic (for fallback / local motion blend).
inline void sampleRefRgbBicubic(const std::vector<float>& refRgb, int roiW, int roiH,
                                float sxLocal, float syLocal, float out[3]) {
    float cx = std::clamp(sxLocal, 0.0f, float(roiW - 1));
    float cy = std::clamp(syLocal, 0.0f, float(roiH - 1));
    int ix = int(std::floor(cx)), iy = int(std::floor(cy));
    float fx = cx - float(ix), fy = cy - float(iy);
    float fx2 = fx * fx, fx3 = fx2 * fx;
    float fy2 = fy * fy, fy3 = fy2 * fy;
    float wx[4] = {
        -0.5f * fx3 + fx2 - 0.5f * fx,
         1.5f * fx3 - 2.5f * fx2 + 1.0f,
        -1.5f * fx3 + 2.0f * fx2 + 0.5f * fx,
         0.5f * fx3 - 0.5f * fx2
    };
    float wy[4] = {
        -0.5f * fy3 + fy2 - 0.5f * fy,
         1.5f * fy3 - 2.5f * fy2 + 1.0f,
        -1.5f * fy3 + 2.0f * fy2 + 0.5f * fy,
         0.5f * fy3 - 0.5f * fy2
    };
    int xs[4] = {
        std::clamp(ix - 1, 0, roiW - 1), std::clamp(ix, 0, roiW - 1),
        std::clamp(ix + 1, 0, roiW - 1), std::clamp(ix + 2, 0, roiW - 1)
    };
    int ys[4] = {
        std::clamp(iy - 1, 0, roiH - 1), std::clamp(iy, 0, roiH - 1),
        std::clamp(iy + 1, 0, roiH - 1), std::clamp(iy + 2, 0, roiH - 1)
    };
    for (int c = 0; c < 3; c++) {
        float s00 = refRgb[(size_t(ys[1]) * roiW + xs[1]) * 3 + c];
        float s10 = refRgb[(size_t(ys[1]) * roiW + xs[2]) * 3 + c];
        float s01 = refRgb[(size_t(ys[2]) * roiW + xs[1]) * 3 + c];
        float s11 = refRgb[(size_t(ys[2]) * roiW + xs[2]) * 3 + c];
        float lo = std::min({s00, s10, s01, s11});
        float hi = std::max({s00, s10, s01, s11});
        float pad = 0.04f * (hi - lo);
        float acc = 0.0f;
        for (int r = 0; r < 4; r++) {
            const float* row = refRgb.data() + size_t(ys[r]) * roiW * 3;
            float rv = wx[0] * row[xs[0] * 3 + c] + wx[1] * row[xs[1] * 3 + c]
                     + wx[2] * row[xs[2] * 3 + c] + wx[3] * row[xs[3] * 3 + c];
            acc += wy[r] * rv;
        }
        out[c] = std::clamp(acc, lo - pad, hi + pad);
    }
}

// Helper: bilinearly interpolate per-tile full-pixel shift at reference sensor coordinate (sx, sy).
inline void interpShiftPx(const AlignmentGrid& grid, int ax0, int ay0, float sx, float sy,
                          float& outDxPx, float& outDyPx) {
    float qx = (sx - float(ax0)) * 0.5f;
    float qy = (sy - float(ay0)) * 0.5f;
    float gtx = std::clamp((qx - 7.5f) / float(kStep), 0.0f, float(std::max(0, grid.cols - 1)));
    float gty = std::clamp((qy - 7.5f) / float(kStep), 0.0f, float(std::max(0, grid.rows - 1)));
    int tx0 = int(std::floor(gtx)), ty0 = int(std::floor(gty));
    int tx1 = std::min(grid.cols - 1, tx0 + 1), ty1 = std::min(grid.rows - 1, ty0 + 1);
    float wx = gtx - float(tx0), wy = gty - float(ty0);
    const Shift& s00 = grid.shifts[size_t(ty0) * grid.cols + tx0];
    const Shift& s10 = grid.shifts[size_t(ty0) * grid.cols + tx1];
    const Shift& s01 = grid.shifts[size_t(ty1) * grid.cols + tx0];
    const Shift& s11 = grid.shifts[size_t(ty1) * grid.cols + tx1];
    float sdx = (1.0f - wy) * ((1.0f - wx) * s00.subDx + wx * s10.subDx)
              + wy          * ((1.0f - wx) * s01.subDx + wx * s11.subDx);
    float sdy = (1.0f - wy) * ((1.0f - wx) * s00.subDy + wx * s10.subDy)
              + wy          * ((1.0f - wx) * s01.subDy + wx * s11.subDy);
    outDxPx = sdx * 2.0f;
    outDyPx = sdy * 2.0f;
}

// Compute crop ROI (aligned to even Bayer quads) and target output dimensions for computational zoom.
inline void computeSrGeometry(const Frame& f, float scale,
                              int& roiX0, int& roiY0, int& roiW, int& roiH,
                              int& outW, int& outH) {
    const int ax0 = f.active[0], ay0 = f.active[1];
    const int aw = f.active[2] - ax0 + 1, ah = f.active[3] - ay0 + 1;
    // Target output matches native cropped sensor dimensions (~12.47 MP on Find X8 Pro)
    outW = f.cw & ~1;
    outH = f.ch & ~1;
    float s = std::clamp(scale, 1.0f, 3.0f);
    roiW = std::max(32, int(std::floor(float(outW) / s)) & ~1);
    roiH = std::max(32, int(std::floor(float(outH) / s)) & ~1);
    roiW = std::min(roiW, aw & ~1);
    roiH = std::min(roiH, ah & ~1);
    int cropCx = f.left + f.cw / 2;
    int cropCy = f.top + f.ch / 2;
    roiX0 = std::clamp((cropCx - roiW / 2) & ~1, ax0, ax0 + aw - roiW);
    roiY0 = std::clamp((cropCy - roiH / 2) & ~1, ay0, ay0 + ah - roiH);
    // Keep Bayer phase aligned to active area parity
    if (((roiX0 - ax0) & 1) != 0 && roiX0 > ax0) roiX0--;
    if (((roiY0 - ay0) & 1) != 0 && roiY0 > ay0) roiY0--;
}

} // namespace sr_detail

// Complete CPU reference implementation of Wronski et al. (2019) Multi-Frame RAW Super-Resolution.
// Reconstructs `f.linearRgb` directly in un-white-balanced Camera Native RGB at target resolution
// `outW x outH` and sets `f.isLinearRaw = true` so downstream Linear DNG export and G6/LUT rendering
// operate seamlessly without altering G6 tone/color curves.
inline SuperResMetrics reconstructSuperResCpu(
    Frame& f,
    const std::vector<GainMap>& gainMaps,
    const std::vector<BurstAltFrame>& alts,
    const V& camNeutral,
    const V& camInvNeutral,
    float requestedScale,
    float refEffectiveISO,
    float refNoiseS,
    float refNoiseO,
    const std::atomic_bool& cancel,
    BurstMetrics& outBurstMetrics) {
    using Clock = std::chrono::steady_clock;
    using namespace sr_detail;

    SuperResMetrics srm{};
    srm.requested = true;
    srm.requestedScale = std::clamp(requestedScale, 1.0f, 3.0f);
    srm.effectiveScale = 1.0f;
    srm.inputFrames = 1 + int(alts.size());
    srm.backendUsed = "cpu";

    int roiX0 = 0, roiY0 = 0, roiW = 0, roiH = 0, outW = 0, outH = 0;
    computeSrGeometry(f, srm.requestedScale, roiX0, roiY0, roiW, roiH, outW, outH);
    srm.roiWidth = roiW;
    srm.roiHeight = roiH;
    srm.outWidth = outW;
    srm.outHeight = outH;

    const int ax0 = f.active[0], ay0 = f.active[1];
    const int aw = f.active[2] - ax0 + 1, ah = f.active[3] - ay0 + 1;
    const int ax1 = ax0 + aw - 1, ay1 = ay0 + ah - 1;

    float isoClamped = std::clamp(refEffectiveISO > 0.0f ? refEffectiveISO : 100.0f, 50.0f, 25600.0f);
    bool hasCustomNoise = std::isfinite(refNoiseS) && std::isfinite(refNoiseO) &&
                          refNoiseS >= 0.0f && refNoiseO >= 0.0f &&
                          (refNoiseS > 1e-8f || refNoiseO > 1e-10f);
    float noiseS = hasCustomNoise ? refNoiseS : (2.2e-5f * (isoClamped / 100.0f));
    float noiseO = hasCustomNoise ? refNoiseO : (2.5e-7f * (isoClamped / 100.0f) * (isoClamped / 100.0f));

    // Helper: clean conventional fallback (merge burst at native res if frames available,
    // demosaic ROI with Hamilton-Adams, and soft-clamped bicubic crop to outW x outH).
    auto runConventionalFallback = [&](const std::string& reason, bool runStandardMerge) {
        srm.active = false;
        srm.fallbackTriggered = true;
        srm.fallbackReason = reason;
        srm.effectiveScale = 1.0f;
        if (runStandardMerge && !alts.empty()) {
            outBurstMetrics = mergeBurstBayer(f, gainMaps, alts, refEffectiveISO, refNoiseS, refNoiseO, cancel);
            srm.acceptedFrames = outBurstMetrics.mergedFrames;
            srm.shortBracketFrames = outBurstMetrics.shortBracketFrames;
        }
        auto tFb0 = Clock::now();
        std::vector<float> roiGreen, refRgb;
        buildRoiGreenAndDemosaic(f, roiX0, roiY0, roiW, roiH, roiGreen, refRgb, cancel);

        f.linearRgb.resize(size_t(outW) * outH * 3);
        const float invScaleX = float(roiW) / float(outW);
        const float invScaleY = float(roiH) / float(outH);
        parallelFor(outH, [&](int y0, int y1) {
            for (int oy = y0; oy < y1; oy++) {
                checkpoint(cancel);
                float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
                float* dst = f.linearRgb.data() + size_t(oy) * outW * 3;
                for (int ox = 0; ox < outW; ox++) {
                    float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                    float rgb[3];
                    sampleRefRgbBicubic(refRgb, roiW, roiH, sxLocal, syLocal, rgb);
                    dst[ox * 3] = rgb[0];
                    dst[ox * 3 + 1] = rgb[1];
                    dst[ox * 3 + 2] = rgb[2];
                }
            }
        });
        f.w = outW; f.h = outH;
        f.left = 0; f.top = 0; f.cw = outW; f.ch = outH;
        f.active = {0, 0, outW - 1, outH - 1};
        f.isLinearRaw = true;
        srm.localFallbackRate = 1.0f;
        srm.reconUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tFb0).count();
    };

    if (alts.size() < 2 || roiW < 32 || roiH < 32) {
        runConventionalFallback(alts.size() < 2 ? "Need >= 3 frames for multi-frame SR" : "ROI too small", true);
        return srm;
    }

    // 1. Check reference ROI signal quality (decline SR under extreme dark read-noise floor)
    std::vector<float> roiSamples;
    roiSamples.reserve(4096);
    int stepProbe = std::max(1, std::min(roiW, roiH) / 64);
    for (int j = 0; j < roiH; j += stepProbe) {
        const float* row = f.linear.data() + size_t(roiY0 + j) * f.w + roiX0;
        for (int i = 0; i < roiW; i += stepProbe) roiSamples.push_back(std::max(0.0f, row[i]));
    }
    float medianY = 0.0f;
    if (!roiSamples.empty()) {
        size_t mid = roiSamples.size() / 2;
        std::nth_element(roiSamples.begin(), roiSamples.begin() + mid, roiSamples.end());
        medianY = roiSamples[mid];
    }
    float snrRoi = medianY / std::sqrt(std::max(1e-8f, noiseS * medianY + noiseO));
    if (snrRoi < 2.2f) {
        runConventionalFallback("Severe noise (ROI SNR below SR threshold)", true);
        return srm;
    }

    // 2. Compute Reference ROI Green + Demosaic (used for full-res Green-site LK alignment, kernels, and fallback)
    auto tKern0 = Clock::now();
    std::vector<float> roiGreen, refRgb;
    buildRoiGreenAndDemosaic(f, roiX0, roiY0, roiW, roiH, roiGreen, refRgb, cancel);
    srm.kernelUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tKern0).count();

    // 3. Build reference Bayer pyramid & align every alt frame with full-res Green-site LK refinement
    auto tAlign0 = Clock::now();
    Pyramid refPyr = buildBayerPyramid(f.linear.data(), f.w, ax0, ay0, aw, ah, cancel);

    struct AlignedAlt {
        int altIndex = -1;
        bool isShort = false;
        float relGain = 1.0f;
        AlignmentGrid grid;
        FrameAlignEval eval;
    };
    std::vector<AlignedAlt> alignedAlts;
    alignedAlts.reserve(alts.size());
    std::vector<float> altLinear(size_t(f.w) * f.h);

    const int roiQx0 = (roiX0 - ax0) / 2;
    const int roiQy0 = (roiY0 - ay0) / 2;
    const int roiQw = roiW / 2;
    const int roiQh = roiH / 2;

    std::vector<std::pair<float, float>> baseShiftsPx;
    baseShiftsPx.push_back({0.0f, 0.0f}); // Reference frame 0
    double confSum = 0.0, shiftSum = 0.0;
    int baseEvalCount = 0;

    auto normalizeAlt = [&](const BurstAltFrame& alt) {
        const int strideU16 = alt.rowStrideBytes > 0 ? (alt.rowStrideBytes / 2) : alt.width;
        const double invDenom[4] = {
            1.0 / std::max(1.0, alt.white - alt.black[0]),
            1.0 / std::max(1.0, alt.white - alt.black[1]),
            1.0 / std::max(1.0, alt.white - alt.black[2]),
            1.0 / std::max(1.0, alt.white - alt.black[3])
        };
        parallelFor(ah, [&](int y0, int y1) {
            for (int y = y0; y < y1; y++) {
                checkpoint(cancel);
                const uint16_t* src = alt.rawCodes + size_t(ay0 + y) * strideU16 + ax0;
                float* dst = altLinear.data() + size_t(ay0 + y) * f.w + ax0;
                int siteRow = (y & 1) * 2;
                for (int x = 0; x < aw; x++) {
                    int site = siteRow + (x & 1);
                    double s = (double(src[x]) - alt.black[site]) * invDenom[site];
                    for (const auto& gm : gainMaps) s *= gm.at(y, x);
                    dst[x] = float(s);
                }
            }
        });
    };

    for (size_t idx = 0; idx < alts.size(); idx++) {
        const auto& alt = alts[idx];
        if (!alt.rawCodes || alt.width != f.w || alt.height != f.h) continue;
        checkpoint(cancel);
        normalizeAlt(alt);
        Pyramid altPyr = buildBayerPyramid(altLinear.data(), f.w, ax0, ay0, aw, ah, cancel);
        AlignmentGrid grid = alignPyramid(refPyr, altPyr, alt.relGain, cancel);
        refineAlignmentGreenLK(f, roiGreen, roiX0, roiY0, roiW, roiH, altLinear,
                               refPyr.lvl[0].w, refPyr.lvl[0].h, grid, alt.relGain, cancel);

        FrameAlignEval ev = evaluateRoiAlignment(
            refPyr.lvl[0], altPyr.lvl[0], grid, roiQx0, roiQy0, roiQw, roiQh, alt.relGain, noiseS, noiseO
        );
        const bool isShort = isShortBracketAlt(alt);
        if (!isShort) {
            confSum += ev.confidence;
            baseEvalCount++;
        }
        if (ev.accepted) {
            if (!isShort) {
                baseShiftsPx.push_back({ev.medDxPx, ev.medDyPx});
                shiftSum += ev.meanShiftPx;
                if (ev.maxShiftPx > srm.maxShiftPx) srm.maxShiftPx = ev.maxShiftPx;
            }
            alignedAlts.push_back({int(idx), isShort, alt.relGain, std::move(grid), ev});
        }
    }
    srm.alignUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tAlign0).count();

    int acceptedBase = int(baseShiftsPx.size()); // includes ref
    srm.acceptedFrames = acceptedBase;
    srm.alignConfidence = baseEvalCount > 0 ? float(confSum / double(baseEvalCount)) : 0.0f;
    srm.meanShiftPx = (acceptedBase > 1) ? float(shiftSum / double(acceptedBase - 1)) : 0.0f;
    srm.subpixelCoverage = computeSubpixelCoverage(baseShiftsPx);

    // 3. Scientific SR Eligibility Gate: decline cleanly when subpixel info or alignment is insufficient!
    if (acceptedBase < 3) {
        runConventionalFallback("Insufficient accepted frames (< 3) for SR", true);
        return srm;
    }
    if (srm.alignConfidence < 0.35f) {
        runConventionalFallback("Alignment confidence too low for SR", true);
        return srm;
    }
    if (srm.requestedScale > 1.05f && srm.subpixelCoverage < 0.42f) {
        runConventionalFallback("Insufficient subpixel phase diversity for SR", true);
        return srm;
    }

    // 4. Compute Wronski Anisotropic Kernel Covariance Omega^-1 from roiGreen
    auto tKern1 = Clock::now();
    std::vector<float> invCov;
    computeAnisotropicKernels(roiGreen, roiW, roiH, noiseS, noiseO, srm.requestedScale, invCov, cancel);
    srm.kernelUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tKern1).count();

    // 5. Two-Stage Chroma-Guided Anisotropic Kernel Regression on Target Grid (Zero Atomics!)
    //    Stage 5A: Reconstruct high-density super-resolved Green plane G_sr from all frames' raw Green sites
    //              (plus short-bracket HDR RGB highlight rescue).
    //    Stage 5B: Reconstruct super-resolved color differences dR = R - G_sr and dB = B - G_sr from all
    //              frames' raw R/B sites using the exact same anisotropic edge kernel Omega^-1.
    //    Eliminates sparse-channel centroid bias (color aliasing / zippering) on 8-14 frame bursts while
    //    preserving true multi-frame super-resolution on both neutral and colored edges!
    auto tRec0 = Clock::now();
    const size_t outN = size_t(outW) * outH;
    std::vector<float> numAcc(outN * 3, 0.0f);
    std::vector<float> denAcc(outN * 3, 0.0f);
    std::vector<float> refMinDen(outN, 0.0f);
    std::vector<float> gSrPlane(outN, 0.0f);

    bool hasShort = false;
    for (const auto& aa : alignedAlts) if (aa.isShort) { hasShort = true; break; }
    std::vector<float> hlNumAcc, hlDenAcc, hlAlphaMax;
    if (hasShort) {
        hlNumAcc.assign(outN * 3, 0.0f);
        hlDenAcc.assign(outN * 3, 0.0f);
        hlAlphaMax.assign(outN, 0.0f);
    }

    const float invScaleX = float(roiW) / float(outW);
    const float invScaleY = float(roiH) / float(outH);
    const float scaleX = float(outW) / float(roiW);
    const float scaleY = float(outH) / float(roiH);

    // Cache per-frame robustness maps across Stage 5A (Green) and Stage 5B (Chroma R-G, B-G)
    const int rqW = roiW / 2, rqH = roiH / 2;
    std::vector<std::vector<float>> robMaps(alignedAlts.size());
    int shortUsed = 0;
    std::atomic<int> hlRescued{0};

    // 5A.1 Accumulate Reference Frame Green (frame 0, shift = 0, robustness = 1.0)
    parallelFor(outH, [&](int y0, int y1) {
        for (int oy = y0; oy < y1; oy++) {
            checkpoint(cancel);
            float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
            float sy = float(roiY0) + syLocal;
            int iyK = std::clamp(int(std::floor(syLocal + 0.5f)), 0, roiH - 1);
            int ry0 = int(std::floor(sy)) - 1;
            const float* covRow = invCov.data() + size_t(iyK) * roiW * 4;
            float* nRow = numAcc.data() + size_t(oy) * outW * 3;
            float* dRow = denAcc.data() + size_t(oy) * outW * 3;
            float* rMinRow = refMinDen.data() + size_t(oy) * outW;

            for (int ox = 0; ox < outW; ox++) {
                float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                float sx = float(roiX0) + sxLocal;
                int ixK = std::clamp(int(std::floor(sxLocal + 0.5f)), 0, roiW - 1);
                const float* kc = covRow + ixK * 4;
                float kA = kc[0], kB = kc[1], kC = kc[2];

                int rx0 = int(std::floor(sx)) - 1;
                float numG = 0.0f, denG = 0.0f;
                for (int dy = 0; dy < 4; dy++) {
                    int ry = std::clamp(ry0 + dy, ay0, ay1);
                    float ddy = float(ry) - sy;
                    const float* fRow = f.linear.data() + size_t(ry) * f.w;
                    for (int dx = 0; dx < 4; dx++) {
                        int rx = std::clamp(rx0 + dx, ax0, ax1);
                        if (f.channel(ry, rx) != 1) continue;
                        float ddx = float(rx) - sx;
                        float q = kA * ddx * ddx + 2.0f * kB * ddx * ddy + kC * ddy * ddy;
                        float w = std::exp(-0.5f * std::min(q, 24.0f));
                        numG += w * fRow[rx];
                        denG += w;
                    }
                }
                nRow[ox * 3 + 1] = numG;
                dRow[ox * 3 + 1] = denG;
                rMinRow[ox] = denG;
            }
        }
    });

    // 5A.2 Stream Each Accepted Alt Frame for Super-Resolved Green (+ Short-Bracket HDR Highlight Rescue)
    for (size_t aIdx = 0; aIdx < alignedAlts.size(); aIdx++) {
        checkpoint(cancel);
        const auto& aa = alignedAlts[aIdx];
        const auto& alt = alts[size_t(aa.altIndex)];
        normalizeAlt(alt);
        computeRobustnessMap(f, altLinear, aa.grid, roiX0, roiY0, roiW, roiH,
                             aa.relGain, noiseS, noiseO, robMaps[aIdx], cancel);
        const auto& robMap = robMaps[aIdx];
        if (aa.isShort) shortUsed++;

        parallelFor(outH, [&](int y0, int y1) {
            int localHl = 0;
            for (int oy = y0; oy < y1; oy++) {
                checkpoint(cancel);
                float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
                float sy = float(roiY0) + syLocal;
                int iyK = std::clamp(int(std::floor(syLocal + 0.5f)), 0, roiH - 1);
                float rqfY = std::clamp(syLocal * 0.5f - 0.25f, 0.0f, float(std::max(0, rqH - 1)));
                int rqy0 = int(std::floor(rqfY)), rqy1 = std::min(rqH - 1, rqy0 + 1);
                float rwy = rqfY - float(rqy0);

                const float* covRow = invCov.data() + size_t(iyK) * roiW * 4;
                const float* robR0 = robMap.data() + size_t(rqy0) * rqW;
                const float* robR1 = robMap.data() + size_t(rqy1) * rqW;
                float* nRow = numAcc.data() + size_t(oy) * outW * 3;
                float* dRow = denAcc.data() + size_t(oy) * outW * 3;

                for (int ox = 0; ox < outW; ox++) {
                    float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                    float sx = float(roiX0) + sxLocal;
                    float rqfX = std::clamp(sxLocal * 0.5f - 0.25f, 0.0f, float(std::max(0, rqW - 1)));
                    int rqx0 = int(std::floor(rqfX)), rqx1 = std::min(rqW - 1, rqx0 + 1);
                    float rwx = rqfX - float(rqx0);
                    float rob = (1.0f - rwy) * ((1.0f - rwx) * robR0[rqx0] + rwx * robR0[rqx1])
                              + rwy          * ((1.0f - rwx) * robR1[rqx0] + rwx * robR1[rqx1]);
                    if (rob < 0.02f) continue;

                    float dxPx = 0.0f, dyPx = 0.0f;
                    interpShiftPx(aa.grid, ax0, ay0, sx, sy, dxPx, dyPx);
                    float ax = sx + dxPx;
                    float ay = sy + dyPx;
                    int rx0 = int(std::floor(ax)) - 1;
                    int ry0 = int(std::floor(ay)) - 1;
                    if (rx0 < ax0 || ry0 < ay0 || rx0 + 3 > ax1 || ry0 + 3 > ay1) continue;

                    int ixK = std::clamp(int(std::floor(sxLocal + 0.5f)), 0, roiW - 1);
                    const float* kc = covRow + ixK * 4;
                    float kA = kc[0], kB = kc[1], kC = kc[2];
                    float refYEst = roiGreen[size_t(iyK) * roiW + ixK];

                    if (aa.isShort) {
                        if (refYEst < 0.85f) continue;
                        float aHl = smoothstepF(refYEst, 0.85f, 0.96f);
                        float hNum[3]{0, 0, 0}, hDen[3]{0, 0, 0};
                        bool any = false;
                        for (int dy = 0; dy < 4; dy++) {
                            int ry = ry0 + dy;
                            float ddy = float(ry) - ay;
                            const float* aRow = altLinear.data() + size_t(ry) * f.w;
                            for (int dx = 0; dx < 4; dx++) {
                                int rx = rx0 + dx;
                                float rawVal = aRow[rx];
                                if (rawVal >= 0.96f) continue;
                                float ddx = float(rx) - ax;
                                int ch = f.channel(ry, rx);
                                float chScale = (ch == 1) ? 1.0f : 0.65f;
                                float q = chScale * (kA * ddx * ddx + 2.0f * kB * ddx * ddy + kC * ddy * ddy);
                                float w = rob * aHl * std::exp(-0.5f * std::min(q, 24.0f));
                                hNum[ch] += w * (rawVal * aa.relGain);
                                hDen[ch] += w;
                                any = true;
                            }
                        }
                        if (any) {
                            size_t oIdx = size_t(oy) * outW + ox;
                            hlNumAcc[oIdx * 3]     += hNum[0]; hlDenAcc[oIdx * 3]     += hDen[0];
                            hlNumAcc[oIdx * 3 + 1] += hNum[1]; hlDenAcc[oIdx * 3 + 1] += hDen[1];
                            hlNumAcc[oIdx * 3 + 2] += hNum[2]; hlDenAcc[oIdx * 3 + 2] += hDen[2];
                            hlAlphaMax[oIdx] = std::max(hlAlphaMax[oIdx], aHl);
                            localHl++;
                        }
                        continue;
                    }

                    // Equal-exposure base frame: accumulate unclipped Green CFA observations
                    float numG = 0.0f, denG = 0.0f;
                    for (int dy = 0; dy < 4; dy++) {
                        int ry = ry0 + dy;
                        float ddy = float(ry) - ay;
                        const float* aRow = altLinear.data() + size_t(ry) * f.w;
                        for (int dx = 0; dx < 4; dx++) {
                            int rx = rx0 + dx;
                            if (f.channel(ry, rx) != 1) continue;
                            float rawVal = aRow[rx];
                            if (rawVal >= 0.985f && refYEst < 0.95f) continue;
                            float ddx = float(rx) - ax;
                            float q = kA * ddx * ddx + 2.0f * kB * ddx * ddy + kC * ddy * ddy;
                            float w = rob * std::exp(-0.5f * std::min(q, 24.0f));
                            numG += w * (rawVal * aa.relGain);
                            denG += w;
                        }
                    }
                    nRow[ox * 3 + 1] += numG;
                    dRow[ox * 3 + 1] += denG;
                }
            }
            if (localHl > 0) hlRescued.fetch_add(localHl, std::memory_order_relaxed);
        });
    }

    // Resolve super-resolved Green plane G_sr (with local fallback blend where alt frames were motion-rejected)
    parallelFor(outH, [&](int y0, int y1) {
        for (int oy = y0; oy < y1; oy++) {
            float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
            const float* nRow = numAcc.data() + size_t(oy) * outW * 3;
            const float* dRow = denAcc.data() + size_t(oy) * outW * 3;
            const float* rMinRow = refMinDen.data() + size_t(oy) * outW;
            float* gRow = gSrPlane.data() + size_t(oy) * outW;
            for (int ox = 0; ox < outW; ox++) {
                float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                float dG = dRow[ox * 3 + 1];
                float refD = std::max(1e-5f, rMinRow[ox]);
                float altRatio = std::max(0.0f, (dG / refD) - 1.0f);
                float srW = smoothstepF(altRatio, 0.18f, 1.15f);
                float srG = dG > 1e-6f ? (nRow[ox * 3 + 1] / dG) : 0.0f;
                if (srW < 0.999f || dG <= 1e-6f) {
                    float fbRgb[3];
                    sampleRefRgbBicubic(refRgb, roiW, roiH, sxLocal, syLocal, fbRgb);
                    gRow[ox] = fbRgb[1] + srW * (srG - fbRgb[1]);
                } else {
                    gRow[ox] = srG;
                }
            }
        }
    });

    auto sampleGSr = [&](float sxScene, float syScene) -> float {
        float oxF = (sxScene - float(roiX0) + 0.5f) * scaleX - 0.5f;
        float oyF = (syScene - float(roiY0) + 0.5f) * scaleY - 0.5f;
        float cx = std::clamp(oxF, 0.0f, float(outW - 1));
        float cy = std::clamp(oyF, 0.0f, float(outH - 1));
        int x0 = int(std::floor(cx)), y0 = int(std::floor(cy));
        int x1 = std::min(outW - 1, x0 + 1), y1 = std::min(outH - 1, y0 + 1);
        float fx = cx - float(x0), fy = cy - float(y0);
        const float* r0 = gSrPlane.data() + size_t(y0) * outW;
        const float* r1 = gSrPlane.data() + size_t(y1) * outW;
        return (1.0f - fy) * ((1.0f - fx) * r0[x0] + fx * r0[x1])
             + fy          * ((1.0f - fx) * r1[x0] + fx * r1[x1]);
    };

    // 5B.1 Accumulate Reference Frame Color Differences (dR = R - G_sr, dB = B - G_sr)
    parallelFor(outH, [&](int y0, int y1) {
        for (int oy = y0; oy < y1; oy++) {
            checkpoint(cancel);
            float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
            float sy = float(roiY0) + syLocal;
            int iyK = std::clamp(int(std::floor(syLocal + 0.5f)), 0, roiH - 1);
            int ry0 = int(std::floor(sy)) - 1;
            const float* covRow = invCov.data() + size_t(iyK) * roiW * 4;
            float* nRow = numAcc.data() + size_t(oy) * outW * 3;
            float* dRow = denAcc.data() + size_t(oy) * outW * 3;

            for (int ox = 0; ox < outW; ox++) {
                float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                float sx = float(roiX0) + sxLocal;
                int ixK = std::clamp(int(std::floor(sxLocal + 0.5f)), 0, roiW - 1);
                const float* kc = covRow + ixK * 4;
                float kA = kc[0], kB = kc[1], kC = kc[2];

                int rx0 = int(std::floor(sx)) - 1;
                float numR = 0.0f, denR = 0.0f, numB = 0.0f, denB = 0.0f;
                for (int dy = 0; dy < 4; dy++) {
                    int ry = std::clamp(ry0 + dy, ay0, ay1);
                    float ddy = float(ry) - sy;
                    const float* fRow = f.linear.data() + size_t(ry) * f.w;
                    for (int dx = 0; dx < 4; dx++) {
                        int rx = std::clamp(rx0 + dx, ax0, ax1);
                        int ch = f.channel(ry, rx);
                        if (ch == 1) continue;
                        float ddx = float(rx) - sx;
                        float q = 0.22f * (kA * ddx * ddx + 2.0f * kB * ddx * ddy + kC * ddy * ddy);
                        float w = std::exp(-0.5f * std::min(q, 24.0f));
                        float diff = fRow[rx] - sampleGSr(float(rx), float(ry));
                        if (ch == 0) { numR += w * diff; denR += w; }
                        else         { numB += w * diff; denB += w; }
                    }
                }
                nRow[ox * 3] = numR; dRow[ox * 3] = denR;
                nRow[ox * 3 + 2] = numB; dRow[ox * 3 + 2] = denB;
            }
        }
    });

    // 5B.2 Stream Accepted Base Alt Frames for Super-Resolved Color Differences (dR, dB)
    for (size_t aIdx = 0; aIdx < alignedAlts.size(); aIdx++) {
        checkpoint(cancel);
        const auto& aa = alignedAlts[aIdx];
        if (aa.isShort) continue;
        const auto& alt = alts[size_t(aa.altIndex)];
        normalizeAlt(alt);
        const auto& robMap = robMaps[aIdx];

        parallelFor(outH, [&](int y0, int y1) {
            for (int oy = y0; oy < y1; oy++) {
                checkpoint(cancel);
                float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
                float sy = float(roiY0) + syLocal;
                int iyK = std::clamp(int(std::floor(syLocal + 0.5f)), 0, roiH - 1);
                float rqfY = std::clamp(syLocal * 0.5f - 0.25f, 0.0f, float(std::max(0, rqH - 1)));
                int rqy0 = int(std::floor(rqfY)), rqy1 = std::min(rqH - 1, rqy0 + 1);
                float rwy = rqfY - float(rqy0);

                const float* covRow = invCov.data() + size_t(iyK) * roiW * 4;
                const float* robR0 = robMap.data() + size_t(rqy0) * rqW;
                const float* robR1 = robMap.data() + size_t(rqy1) * rqW;
                float* nRow = numAcc.data() + size_t(oy) * outW * 3;
                float* dRow = denAcc.data() + size_t(oy) * outW * 3;

                for (int ox = 0; ox < outW; ox++) {
                    float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                    float sx = float(roiX0) + sxLocal;
                    float rqfX = std::clamp(sxLocal * 0.5f - 0.25f, 0.0f, float(std::max(0, rqW - 1)));
                    int rqx0 = int(std::floor(rqfX)), rqx1 = std::min(rqW - 1, rqx0 + 1);
                    float rwx = rqfX - float(rqx0);
                    float rob = (1.0f - rwy) * ((1.0f - rwx) * robR0[rqx0] + rwx * robR0[rqx1])
                              + rwy          * ((1.0f - rwx) * robR1[rqx0] + rwx * robR1[rqx1]);
                    if (rob < 0.02f) continue;

                    float dxPx = 0.0f, dyPx = 0.0f;
                    interpShiftPx(aa.grid, ax0, ay0, sx, sy, dxPx, dyPx);
                    float ax = sx + dxPx;
                    float ay = sy + dyPx;
                    int rx0 = int(std::floor(ax)) - 1;
                    int ry0 = int(std::floor(ay)) - 1;
                    if (rx0 < ax0 || ry0 < ay0 || rx0 + 3 > ax1 || ry0 + 3 > ay1) continue;

                    int ixK = std::clamp(int(std::floor(sxLocal + 0.5f)), 0, roiW - 1);
                    const float* kc = covRow + ixK * 4;
                    float kA = kc[0], kB = kc[1], kC = kc[2];
                    float refYEst = roiGreen[size_t(iyK) * roiW + ixK];

                    float numR = 0.0f, denR = 0.0f, numB = 0.0f, denB = 0.0f;
                    for (int dy = 0; dy < 4; dy++) {
                        int ry = ry0 + dy;
                        float ddy = float(ry) - ay;
                        const float* aRow = altLinear.data() + size_t(ry) * f.w;
                        for (int dx = 0; dx < 4; dx++) {
                            int rx = rx0 + dx;
                            int ch = f.channel(ry, rx);
                            if (ch == 1) continue;
                            float rawVal = aRow[rx];
                            if (rawVal >= 0.985f && refYEst < 0.95f) continue;
                            float ddx = float(rx) - ax;
                            float q = 0.22f * (kA * ddx * ddx + 2.0f * kB * ddx * ddy + kC * ddy * ddy);
                            float w = rob * std::exp(-0.5f * std::min(q, 24.0f));
                            float diff = (rawVal * aa.relGain) - sampleGSr(float(rx) - dxPx, float(ry) - dyPx);
                            if (ch == 0) { numR += w * diff; denR += w; }
                            else         { numB += w * diff; denB += w; }
                        }
                    }
                    nRow[ox * 3]     += numR; dRow[ox * 3]     += denR;
                    nRow[ox * 3 + 2] += numB; dRow[ox * 3 + 2] += denB;
                }
            }
        });
    }

    // 6. Finalize Camera Native RGB (G_sr + dR_sr, G_sr, G_sr + dB_sr) + Local Fallback + Highlight Recon
    f.linearRgb.resize(outN * 3);
    std::atomic<long long> localFbCount{0};
    const bool applyHl = hasShort && hlRescued.load() > 0;

    parallelFor(outH, [&](int y0, int y1) {
        long long myFb = 0;
        for (int oy = y0; oy < y1; oy++) {
            checkpoint(cancel);
            float syLocal = (float(oy) + 0.5f) * invScaleY - 0.5f;
            const float* nRow = numAcc.data() + size_t(oy) * outW * 3;
            const float* dRow = denAcc.data() + size_t(oy) * outW * 3;
            const float* rMinRow = refMinDen.data() + size_t(oy) * outW;
            const float* gRow = gSrPlane.data() + size_t(oy) * outW;
            float* dst = f.linearRgb.data() + size_t(oy) * outW * 3;

            for (int ox = 0; ox < outW; ox++) {
                float sxLocal = (float(ox) + 0.5f) * invScaleX - 0.5f;
                float d0 = dRow[ox * 3], d1 = dRow[ox * 3 + 1], d2 = dRow[ox * 3 + 2];
                float refD = std::max(1e-5f, rMinRow[ox]);
                float altRatio = std::max(0.0f, (d1 / refD) - 1.0f);

                // Smooth confidence blend: when local motion rejected alt frames (altRatio -> 0),
                // gracefully fall back to clean reference Hamilton-Adams demosaic with zero ghosting!
                float srW = smoothstepF(altRatio, 0.18f, 1.15f);
                if (srW < 0.5f) myFb++;

                float gVal = gRow[ox];
                float srRgb[3] = {
                    gVal + (d0 > 1e-6f ? (nRow[ox * 3] / d0) : 0.0f),
                    gVal,
                    gVal + (d2 > 1e-6f ? (nRow[ox * 3 + 2] / d2) : 0.0f)
                };
                float outRgb[3];
                if (srW < 0.999f || d0 <= 1e-6f || d2 <= 1e-6f) {
                    float fbRgb[3];
                    sampleRefRgbBicubic(refRgb, roiW, roiH, sxLocal, syLocal, fbRgb);
                    for (int c = 0; c < 3; c++) outRgb[c] = fbRgb[c] + srW * (srRgb[c] - fbRgb[c]);
                } else {
                    outRgb[0] = srRgb[0]; outRgb[1] = srRgb[1]; outRgb[2] = srRgb[2];
                }

                // Seamless short-bracket HDR highlight rescue
                if (applyHl) {
                    size_t oIdx = size_t(oy) * outW + ox;
                    float aHl = hlAlphaMax[oIdx];
                    if (aHl > 1e-4f) {
                        for (int c = 0; c < 3; c++) {
                            float hd = hlDenAcc[oIdx * 3 + c];
                            if (hd > 1e-6f) {
                                float rescued = hlNumAcc[oIdx * 3 + c] / hd;
                                outRgb[c] = outRgb[c] + aHl * (rescued - outRgb[c]);
                            }
                        }
                    }
                }

                // Camera-space highlight reconstruction on any remaining partially clipped pixel
                if (outRgb[0] > 0.94f || outRgb[1] > 0.94f || outRgb[2] > 0.94f) {
                    float clipAmt[3] = {
                        smoothstepF(outRgb[0], 0.94f, 0.97f),
                        smoothstepF(outRgb[1], 0.94f, 0.97f),
                        smoothstepF(outRgb[2], 0.94f, 0.97f)
                    };
                    V wb = {
                        double(outRgb[0]) * camInvNeutral[0],
                        double(outRgb[1]) * camInvNeutral[1],
                        double(outRgb[2]) * camInvNeutral[2]
                    };
                    if (reconstructHighlights(wb, clipAmt)) {
                        outRgb[0] = float(wb[0] * camNeutral[0]);
                        outRgb[1] = float(wb[1] * camNeutral[1]);
                        outRgb[2] = float(wb[2] * camNeutral[2]);
                    }
                }

                dst[ox * 3] = outRgb[0];
                dst[ox * 3 + 1] = outRgb[1];
                dst[ox * 3 + 2] = outRgb[2];
            }
        }
        localFbCount.fetch_add(myFb, std::memory_order_relaxed);
    });

    f.w = outW; f.h = outH;
    f.left = 0; f.top = 0; f.cw = outW; f.ch = outH;
    f.active = {0, 0, outW - 1, outH - 1};
    f.isLinearRaw = true;

    srm.active = true;
    srm.effectiveScale = srm.requestedScale;
    srm.shortBracketFrames = shortUsed;
    srm.highlightRescuedPixels = hlRescued.load();
    srm.localFallbackRate = float(double(localFbCount.load()) / double(std::max<size_t>(1, outN)));
    srm.reconUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tRec0).count();

    outBurstMetrics = BurstMetrics{};
    outBurstMetrics.inputFrames = srm.inputFrames;
    outBurstMetrics.mergedFrames = srm.acceptedFrames;
    outBurstMetrics.shortBracketFrames = srm.shortBracketFrames;
    outBurstMetrics.highlightRescuedPixels = srm.highlightRescuedPixels;
    outBurstMetrics.meanShiftPx = srm.meanShiftPx;
    outBurstMetrics.maxShiftPx = srm.maxShiftPx;
    outBurstMetrics.meanWienerKeep = std::clamp(1.0f - srm.localFallbackRate, 0.25f, 1.0f);
    outBurstMetrics.noiseSUsed = noiseS;
    outBurstMetrics.noiseOUsed = noiseO;
    outBurstMetrics.alignUs = srm.alignUs;
    outBurstMetrics.mergeUs = srm.kernelUs + srm.reconUs;
    return srm;
}

} // namespace pure
