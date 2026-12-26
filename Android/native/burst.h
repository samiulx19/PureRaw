#pragma once
// Clean-room Apache-2.0 Bayer-domain multi-frame alignment & frequency-domain Wiener merge engine.
// Informed by Hasinoff et al. (SIGGRAPH Asia 2016, "Burst Photography for High Dynamic Range and
// Low-Light Imaging on Mobile Cameras") and Liba et al. (2019).
#include "look.h"
#include <cmath>
#include <complex>
#include <vector>
#ifdef __ARM_NEON
#include <arm_neon.h>
#endif
#ifdef __ANDROID__
#include <sys/mman.h>
#endif

namespace pure {

struct BurstAltFrame {
    const uint16_t* rawCodes = nullptr;
    int width = 0;
    int height = 0;
    int rowStrideBytes = 0; // 0 => tightly packed width * 2
    float relGain = 1.0f;   // (refExp * refIso) / (altExp * altIso)
    double black[4] = {0, 0, 0, 0};
    double white = 1023.0;
    float noiseS = 0.0f;    // DNG NoiseProfile shot-noise slope (0 => use fallback)
    float noiseO = 0.0f;    // DNG NoiseProfile read-noise offset
    int8_t role = -1;       // -1 = auto from relGain (> 1.45), 0 = explicit base, 1 = explicit short HDR bracket
};

inline bool isShortBracketAlt(const BurstAltFrame& alt) {
    if (alt.role == 1) return alt.relGain >= 1.30f;
    if (alt.role == 0) return alt.relGain >= 1.50f;
    return alt.relGain > 1.45f;
}

struct SpatialNoiseMap {
    int w = 0;
    int h = 0;
    std::vector<float> scale; // Normalized residual-noise std ratio vs global baseline [0.65..2.60]

    bool valid() const { return w > 0 && h > 0 && scale.size() == size_t(w) * size_t(h); }

    float sample(int px, int py, int imgW, int imgH) const {
        if (!valid() || imgW <= 0 || imgH <= 0) return 1.0f;
        float fx = (float(px) + 0.5f) * (float(w) / float(imgW)) - 0.5f;
        float fy = (float(py) + 0.5f) * (float(h) / float(imgH)) - 0.5f;
        int x0 = std::clamp(int(std::floor(fx)), 0, w - 1);
        int y0 = std::clamp(int(std::floor(fy)), 0, h - 1);
        int x1 = std::min(w - 1, x0 + 1);
        int y1 = std::min(h - 1, y0 + 1);
        float wx = std::clamp(fx - float(x0), 0.0f, 1.0f);
        float wy = std::clamp(fy - float(y0), 0.0f, 1.0f);
        float v00 = scale[size_t(y0) * w + x0];
        float v10 = scale[size_t(y0) * w + x1];
        float v01 = scale[size_t(y1) * w + x0];
        float v11 = scale[size_t(y1) * w + x1];
        return (1.0f - wy) * ((1.0f - wx) * v00 + wx * v10)
             + wy          * ((1.0f - wx) * v01 + wx * v11);
    }
};

inline SpatialNoiseMap orientSpatialMap(const SpatialNoiseMap& src, int orientation) {
    if (!src.valid()) return {};
    if (orientation <= 1) return src;
    SpatialNoiseMap dst{};
    const int sw = src.w, sh = src.h;
    if (orientation >= 5) {
        dst.w = sh; dst.h = sw;
    } else {
        dst.w = sw; dst.h = sh;
    }
    dst.scale.resize(size_t(dst.w) * size_t(dst.h), 1.0f);
    for (int j = 0; j < sh; j++) {
        for (int i = 0; i < sw; i++) {
            int ox = i, oy = j;
            switch (orientation) {
                case 2: ox = sw - 1 - i; oy = j; break;
                case 3: ox = sw - 1 - i; oy = sh - 1 - j; break;
                case 4: ox = i; oy = sh - 1 - j; break;
                case 5: ox = j; oy = i; break;
                case 6: ox = sh - 1 - j; oy = i; break;
                case 7: ox = sh - 1 - j; oy = sw - 1 - i; break;
                case 8: ox = j; oy = sw - 1 - i; break;
                default: break;
            }
            dst.scale[size_t(oy) * dst.w + ox] = src.scale[size_t(j) * sw + i];
        }
    }
    return dst;
}

struct BurstMetrics {
    int inputFrames = 1;
    int mergedFrames = 1;       // Base-exposure frames merged for SNR (ref + equal-exposure alts)
    int shortBracketFrames = 0; // Short-exposure HDR highlight-rescue frames fused
    int totalTiles = 0;
    int alignedTiles = 0;
    int rejectedTiles = 0;
    int coherenceClampedTiles = 0;
    int highlightRescuedPixels = 0;
    float meanShiftPx = 0.0f;
    float maxShiftPx = 0.0f;
    float meanWienerKeep = 0.0f;
    float noiseSUsed = 0.0f;
    float noiseOUsed = 0.0f;
    float minTileEffFrames = 1.0f;
    float p10TileEffFrames = 1.0f;
    float medianTileEffFrames = 1.0f;
    float maxTileGain = 1.0f;
    SpatialNoiseMap spatialNoise;
    bool usedFallback = false;
    std::string fallbackReason;
    long long alignUs = 0;
    long long mergeUs = 0;
};

// Shared CPU/Vulkan helper: build lightweight per-tile spatial residual-noise map from
// accumulated per-tile Wiener keep sums (already divided by 4 CFA planes) and GainMaps.
inline void finalizeBurstSpatialMap(
    BurstMetrics& bm,
    const std::vector<float>& tileKeepPerCfaSum,
    int cols, int rows, int w0, int h0, int aw, int ah,
    const std::vector<GainMap>& gainMaps,
    int validBaseAlts) {
    if (cols <= 0 || rows <= 0 || tileKeepPerCfaSum.size() != size_t(cols) * size_t(rows)) return;
    const size_t nTiles = size_t(cols) * size_t(rows);
    std::vector<float> effList(nTiles);
    std::vector<float> gainList(nTiles, 1.0f);
    float minEff = 1e9f, maxG = 1.0f;

    for (int ty = 0; ty < rows; ty++) {
        int by0 = std::min(ty * 8, std::max(0, h0 - 16));
        int cyBase = std::min(ah - 2, (by0 + 8) * 2);
        for (int tx = 0; tx < cols; tx++) {
            int bx0 = std::min(tx * 8, std::max(0, w0 - 16));
            int cxBase = std::min(aw - 2, (bx0 + 8) * 2);
            size_t tIdx = size_t(ty) * cols + tx;
            float eff = std::clamp(1.0f + tileKeepPerCfaSum[tIdx], 1.0f, float(1 + std::max(0, validBaseAlts)));
            effList[tIdx] = eff;
            if (eff < minEff) minEff = eff;

            float gSum = 0.0f;
            if (!gainMaps.empty()) {
                for (int ch = 0; ch < 4; ch++) {
                    int gy = std::min(ah - 1, cyBase + (ch >> 1));
                    int gx = std::min(aw - 1, cxBase + (ch & 1));
                    float gp = 1.0f;
                    for (const auto& gm : gainMaps) gp *= gm.at(gy, gx);
                    gSum += std::max(1.0f, gp);
                }
                gSum *= 0.25f;
            } else {
                gSum = 1.0f;
            }
            gainList[tIdx] = gSum;
            if (gSum > maxG) maxG = gSum;
        }
    }

    std::vector<float> sortedEff = effList;
    std::sort(sortedEff.begin(), sortedEff.end());
    bm.minTileEffFrames = (minEff < 1e8f) ? minEff : 1.0f;
    bm.p10TileEffFrames = sortedEff[std::min(nTiles - 1, nTiles / 10)];
    bm.medianTileEffFrames = sortedEff[nTiles / 2];
    bm.maxTileGain = maxG;

    // Global baseline effective frames matching engine.cpp scalar model
    float globalEff = (validBaseAlts >= 1)
        ? (1.0f + float(validBaseAlts) * std::clamp(bm.meanWienerKeep, 0.25f, 1.0f))
        : 1.0f;
    bm.spatialNoise.w = cols;
    bm.spatialNoise.h = rows;
    bm.spatialNoise.scale.resize(nTiles);
    for (size_t i = 0; i < nTiles; i++) {
        // Variance scales by gTile / tileEffFrames (vs global center baseline 1.0 / globalEff):
        // std-dev ratio = sqrt(gTile * globalEff / tileEffFrames)
        float stdRatio = std::sqrt((gainList[i] * globalEff) / std::max(1.0f, effList[i]));
        bm.spatialNoise.scale[i] = std::clamp(stdRatio, 0.65f, 2.60f);
    }
}

namespace burst_detail {

constexpr float kPi = 3.14159265358979323846f;
constexpr int kTile = 16;   // 16x16 per CFA channel = 32x32 Bayer pixels
constexpr int kStep = 8;    // 50% overlap

struct Cpx {
    float r, i;
    Cpx() : r(0), i(0) {}
    Cpx(float re, float im) : r(re), i(im) {}
    Cpx operator+(const Cpx& o) const { return {r + o.r, i + o.i}; }
    Cpx operator-(const Cpx& o) const { return {r - o.r, i - o.i}; }
    Cpx operator*(const Cpx& o) const { return {r * o.r - i * o.i, r * o.i + i * o.r}; }
    float mag2() const { return r * r + i * i; }
};

// Precomputed 16-point modified raised-cosine window (sum of 2 half-overlapping copies == 1.0).
inline const std::array<float, kTile>& window1D() {
    static const std::array<float, kTile> w = [] {
        std::array<float, kTile> a{};
        for (int i = 0; i < kTile; i++) {
            a[i] = 0.5f - 0.5f * std::cos(2.0f * kPi * (float(i) + 0.5f) / float(kTile));
        }
        return a;
    }();
    return w;
}

// Fast exact 16-point radix-2 FFT (in-place, zero heap allocation, precomputed twiddles).
inline void fft16(Cpx x[16], bool inverse) {
    // Bit-reversal permutation for N=16
    static constexpr int br[16] = {0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15};
    // Precomputed twiddle factors W_16^k = cos(2*pi*k/16) +- i*sin(2*pi*k/16) for k=0..7
    static constexpr float kCos16[8] = {
        1.0f, 0.92387953f, 0.70710678f, 0.38268343f,
        0.0f, -0.38268343f, -0.70710678f, -0.92387953f
    };
    static constexpr float kSin16[8] = {
        0.0f, 0.38268343f, 0.70710678f, 0.92387953f,
        1.0f, 0.92387953f, 0.70710678f, 0.38268343f
    };
    Cpx tmp[16];
    for (int i = 0; i < 16; i++) tmp[i] = x[br[i]];
    for (int i = 0; i < 16; i++) x[i] = tmp[i];

    const float sgn = inverse ? 1.0f : -1.0f;
    // Stage 1: len = 2 (twiddle = 1)
    for (int i = 0; i < 16; i += 2) {
        Cpx u = x[i], v = x[i + 1];
        x[i] = u + v;
        x[i + 1] = u - v;
    }
    // Stage 2: len = 4 (twiddles k = 0, 4 -> 1, +-i)
    for (int i = 0; i < 16; i += 4) {
        Cpx u0 = x[i],     v0 = x[i + 2];
        Cpx u1 = x[i + 1], v1 = Cpx(-sgn * x[i + 3].i, sgn * x[i + 3].r);
        x[i]     = u0 + v0; x[i + 2] = u0 - v0;
        x[i + 1] = u1 + v1; x[i + 3] = u1 - v1;
    }
    // Stage 3: len = 8 (twiddles k = 0, 2, 4, 6)
    for (int i = 0; i < 16; i += 8) {
        for (int j = 0; j < 4; j++) {
            int k = j * 2;
            Cpx w(kCos16[k], sgn * kSin16[k]);
            Cpx u = x[i + j];
            Cpx v = x[i + j + 4] * w;
            x[i + j] = u + v;
            x[i + j + 4] = u - v;
        }
    }
    // Stage 4: len = 16 (twiddles k = 0..7)
    for (int j = 0; j < 8; j++) {
        Cpx w(kCos16[j], sgn * kSin16[j]);
        Cpx u = x[j];
        Cpx v = x[j + 8] * w;
        x[j] = u + v;
        x[j + 8] = u - v;
    }
    if (inverse) {
        for (int i = 0; i < 16; i++) { x[i].r *= (1.0f / 16.0f); x[i].i *= (1.0f / 16.0f); }
    }
}

inline void fft2d16(Cpx grid[16][16], bool inverse) {
    for (int y = 0; y < 16; y++) fft16(grid[y], inverse);
    Cpx col[16];
    for (int x = 0; x < 16; x++) {
        for (int y = 0; y < 16; y++) col[y] = grid[y][x];
        fft16(col, inverse);
        for (int y = 0; y < 16; y++) grid[y][x] = col[y];
    }
}

struct GrayLevel {
    int w = 0, h = 0;
    std::vector<float> data;
};

struct Pyramid {
    static constexpr int kLevels = 4;
    GrayLevel lvl[kLevels];
};

// Build 4-level Gaussian pyramid starting from 2x2 Bayer superpixel grayscale (CFA-invariant).
inline Pyramid buildBayerPyramid(const float* linear, int fullW, int ax0, int ay0, int aw, int ah,
                                 const std::atomic_bool& cancel) {
    Pyramid pyr;
    const int w0 = aw / 2, h0 = ah / 2;
    pyr.lvl[0].w = w0;
    pyr.lvl[0].h = h0;
    pyr.lvl[0].data.resize(size_t(w0) * h0);
    parallelFor(h0, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            checkpoint(cancel);
            const float* r0 = linear + size_t(ay0 + y * 2) * fullW + ax0;
            const float* r1 = linear + size_t(ay0 + y * 2 + 1) * fullW + ax0;
            float* dst = pyr.lvl[0].data.data() + size_t(y) * w0;
            for (int x = 0; x < w0; x++) {
                dst[x] = 0.25f * (r0[x * 2] + r0[x * 2 + 1] + r1[x * 2] + r1[x * 2 + 1]);
            }
        }
    });

    for (int l = 1; l < Pyramid::kLevels; l++) {
        const auto& prev = pyr.lvl[l - 1];
        auto& cur = pyr.lvl[l];
        cur.w = std::max(1, prev.w / 2);
        cur.h = std::max(1, prev.h / 2);
        cur.data.resize(size_t(cur.w) * cur.h);
        parallelFor(cur.h, [&](int y0, int y1) {
            for (int y = y0; y < y1; y++) {
                int sy0 = std::min(y * 2, prev.h - 1);
                int sy1 = std::min(y * 2 + 1, prev.h - 1);
                const float* p0 = prev.data.data() + size_t(sy0) * prev.w;
                const float* p1 = prev.data.data() + size_t(sy1) * prev.w;
                float* dst = cur.data.data() + size_t(y) * cur.w;
                for (int x = 0; x < cur.w; x++) {
                    int sx0 = std::min(x * 2, prev.w - 1);
                    int sx1 = std::min(x * 2 + 1, prev.w - 1);
                    dst[x] = 0.25f * (p0[sx0] + p0[sx1] + p1[sx0] + p1[sx1]);
                }
            }
        });
    }
    return pyr;
}

// Fast block distance (L1 or L2) over an N x N tile with NEON acceleration on arm64-v8a.
// Clamps scaled alt values at 1.0 when altScale > 1.01 so unclipped short-exposure highlights
// match clipped reference highlights instead of drifting away during multi-exposure alignment.
inline float tileCost(const GrayLevel& ref, const GrayLevel& alt,
                      int rx, int ry, int ax, int ay, int sz, bool useL1, float altScale) {
    if (ax < 0 || ay < 0 || ax + sz > alt.w || ay + sz > alt.h) return 1e30f;
    const bool clampHi = (altScale > 1.01f);
    float sum = 0.0f;
#ifdef __ARM_NEON
    if (sz == 16 || sz == 8) {
        float32x4_t acc = vdupq_n_f32(0.0f);
        float32x4_t vScale = vdupq_n_f32(altScale);
        float32x4_t vOne = vdupq_n_f32(1.0f);
        for (int j = 0; j < sz; j++) {
            const float* pr = ref.data.data() + size_t(ry + j) * ref.w + rx;
            const float* pa = alt.data.data() + size_t(ay + j) * alt.w + ax;
            for (int i = 0; i < sz; i += 4) {
                float32x4_t vr = vld1q_f32(pr + i);
                float32x4_t va = vmulq_f32(vld1q_f32(pa + i), vScale);
                if (clampHi) { vr = vminq_f32(vr, vOne); va = vminq_f32(va, vOne); }
                if (useL1) {
                    acc = vaddq_f32(acc, vabdq_f32(vr, va));
                } else {
                    float32x4_t d = vsubq_f32(vr, va);
                    acc = vmlaq_f32(acc, d, d);
                }
            }
        }
        return vaddvq_f32(acc);
    }
#endif
    for (int j = 0; j < sz; j++) {
        const float* pr = ref.data.data() + size_t(ry + j) * ref.w + rx;
        const float* pa = alt.data.data() + size_t(ay + j) * alt.w + ax;
        for (int i = 0; i < sz; i++) {
            float vr = pr[i];
            float va = pa[i] * altScale;
            if (clampHi) {
                if (vr > 1.0f) vr = 1.0f;
                if (va > 1.0f) va = 1.0f;
            }
            float d = vr - va;
            sum += useL1 ? std::abs(d) : (d * d);
        }
    }
    return sum;
}

struct Shift {
    int dx = 0;
    int dy = 0;
    float subDx = 0.0f;
    float subDy = 0.0f;
};

struct AlignmentGrid {
    int cols = 0;
    int rows = 0;
    std::vector<Shift> shifts;
};

// 4-level coarse-to-fine block alignment returning per-tile shifts in Bayer 2x2 superpixel units.
inline AlignmentGrid alignPyramid(const Pyramid& refP, const Pyramid& altP, float altScale,
                                  const std::atomic_bool& cancel) {
    const int w0 = refP.lvl[0].w, h0 = refP.lvl[0].h;
    const int cols0 = std::max(1, (w0 - kTile) / kStep + 1);
    const int rows0 = std::max(1, (h0 - kTile) / kStep + 1);

    // Coarse-to-fine grid dimensions match level 0 tile grid at finest level; coarser levels use coarser grids.
    struct LvlSpec { int tileSz; int step; int searchRad; bool useL1; };
    static constexpr LvlSpec specs[Pyramid::kLevels] = {
        {16, 8, 2, true},   // Level 0 (1/2 res): L1 SAD, +-2 superpx = +-4 full px refinement
        {16, 8, 2, false},  // Level 1 (1/4 res): L2 SSE, +-2
        {8,  4, 3, false},  // Level 2 (1/8 res): L2 SSE, +-3
        {8,  4, 6, false}   // Level 3 (1/16 res): L2 SSE, +-6 -> +-96 superpx = +-192 full px range!
    };

    AlignmentGrid prevGrid;
    for (int l = Pyramid::kLevels - 1; l >= 0; l--) {
        const auto& rL = refP.lvl[l];
        const auto& aL = altP.lvl[l];
        const auto& sp = specs[l];
        int tSz = std::min(sp.tileSz, std::min(rL.w, rL.h));
        int tStep = std::max(1, std::min(sp.step, tSz));
        int cols = (l == 0) ? cols0 : std::max(1, (rL.w - tSz) / tStep + 1);
        int rows = (l == 0) ? rows0 : std::max(1, (rL.h - tSz) / tStep + 1);
        AlignmentGrid cur;
        cur.cols = cols;
        cur.rows = rows;
        cur.shifts.resize(size_t(cols) * rows);

        // Compute previous level's global median shift so textureless regions stay anchored to camera motion
        int medDx = 0, medDy = 0;
        if (!prevGrid.shifts.empty()) {
            std::vector<int> dxs, dys;
            dxs.reserve(prevGrid.shifts.size());
            dys.reserve(prevGrid.shifts.size());
            for (const auto& s : prevGrid.shifts) { dxs.push_back(s.dx); dys.push_back(s.dy); }
            size_t mid = dxs.size() / 2;
            std::nth_element(dxs.begin(), dxs.begin() + mid, dxs.end());
            std::nth_element(dys.begin(), dys.begin() + mid, dys.end());
            medDx = dxs[mid];
            medDy = dys[mid];
        }

        parallelFor(rows, [&](int ty0, int ty1) {
            for (int ty = ty0; ty < ty1; ty++) {
                checkpoint(cancel);
                int ry = std::min(ty * tStep, std::max(0, rL.h - tSz));
                for (int tx = 0; tx < cols; tx++) {
                    int rx = std::min(tx * tStep, std::max(0, rL.w - tSz));

                    // Gather up to 4 candidate initial shifts: parent, global median, and 2 coarse neighbors
                    std::pair<int, int> cands[4];
                    int nCand = 0;
                    if (l == Pyramid::kLevels - 1 || prevGrid.shifts.empty()) {
                        cands[nCand++] = {0, 0};
                    } else {
                        int px = std::clamp((tx * prevGrid.cols) / std::max(1, cols), 0, prevGrid.cols - 1);
                        int py = std::clamp((ty * prevGrid.rows) / std::max(1, rows), 0, prevGrid.rows - 1);
                        auto pushUnique = [&](int dx2, int dy2) {
                            std::pair<int, int> c = {dx2, dy2};
                            for (int k = 0; k < nCand; k++) if (cands[k] == c) return;
                            if (nCand < 4) cands[nCand++] = c;
                        };
                        auto addCand = [&](int cx, int cy) {
                            cx = std::clamp(cx, 0, prevGrid.cols - 1);
                            cy = std::clamp(cy, 0, prevGrid.rows - 1);
                            const auto& ps = prevGrid.shifts[size_t(cy) * prevGrid.cols + cx];
                            pushUnique(ps.dx * 2, ps.dy * 2);
                        };
                        pushUnique(medDx * 2, medDy * 2);
                        addCand(px, py);
                        addCand(px + ((tx & 1) ? 1 : -1), py);
                        addCand(px, py + ((ty & 1) ? 1 : -1));
                    }

                    int bestDx = cands[0].first, bestDy = cands[0].second;
                    float bestCost = 1e30f;
                    int r = std::min(sp.searchRad, std::max(1, std::min(rL.w, rL.h) / 4));
                    const float anchorDx = (l == Pyramid::kLevels - 1) ? 0.0f : float(medDx * 2);
                    const float anchorDy = (l == Pyramid::kLevels - 1) ? 0.0f : float(medDy * 2);
                    const float regWeight = sp.useL1 ? 2e-4f : 5e-5f;
                    for (int ci = 0; ci < nCand; ci++) {
                        int baseDx = cands[ci].first, baseDy = cands[ci].second;
                        for (int oy = -r; oy <= r; oy++) {
                            for (int ox = -r; ox <= r; ox++) {
                                int dx = baseDx + ox, dy = baseDy + oy;
                                float c = tileCost(rL, aL, rx, ry, rx + dx, ry + dy, tSz, sp.useL1, altScale);
                                // Gentle regularization toward global median shift prevents random drift on flat walls/skies
                                float rdx = float(dx) - anchorDx, rdy = float(dy) - anchorDy;
                                c += regWeight * (rdx * rdx + rdy * rdy);
                                if (c < bestCost) {
                                    bestCost = c;
                                    bestDx = dx;
                                    bestDy = dy;
                                }
                            }
                        }
                    }

                    Shift s{bestDx, bestDy, float(bestDx), float(bestDy)};
                    // Quadratic subpixel refinement at finest level for alignment diagnostics
                    if (l == 0 && bestCost < 1e20f) {
                        float cL = tileCost(rL, aL, rx, ry, rx + bestDx - 1, ry + bestDy, tSz, false, altScale);
                        float c0 = tileCost(rL, aL, rx, ry, rx + bestDx,     ry + bestDy, tSz, false, altScale);
                        float cR = tileCost(rL, aL, rx, ry, rx + bestDx + 1, ry + bestDy, tSz, false, altScale);
                        float cU = tileCost(rL, aL, rx, ry, rx + bestDx, ry + bestDy - 1, tSz, false, altScale);
                        float cD = tileCost(rL, aL, rx, ry, rx + bestDx, ry + bestDy + 1, tSz, false, altScale);
                        float denomX = cL - 2.0f * c0 + cR;
                        float denomY = cU - 2.0f * c0 + cD;
                        if (denomX > 1e-7f && cL < 1e20f && cR < 1e20f) {
                            s.subDx = float(bestDx) + std::clamp(0.5f * (cL - cR) / denomX, -0.5f, 0.5f);
                        }
                        if (denomY > 1e-7f && cU < 1e20f && cD < 1e20f) {
                            s.subDy = float(bestDy) + std::clamp(0.5f * (cU - cD) / denomY, -0.5f, 0.5f);
                        }
                    }
                    cur.shifts[size_t(ty) * cols + tx] = s;
                }
            }
        });
        prevGrid = std::move(cur);
    }

    // Global-coherence outlier clamp at finest level:
    // Handheld camera tremor over a 33-250ms burst forms a smooth field around the global median shift.
    // Tiles jumping far beyond the global motion envelope (e.g. boiling water / waving foliage) are
    // hallucinated matches; clamping them back to global motion lets the Wiener/spatial motion detector
    // cleanly reject the local motion and preserve crisp reference texture.
    if (prevGrid.shifts.size() >= 16) {
        std::vector<int> dxs, dys;
        dxs.reserve(prevGrid.shifts.size());
        dys.reserve(prevGrid.shifts.size());
        for (const auto& s : prevGrid.shifts) { dxs.push_back(s.dx); dys.push_back(s.dy); }
        size_t mid = dxs.size() / 2;
        std::nth_element(dxs.begin(), dxs.begin() + mid, dxs.end());
        std::nth_element(dys.begin(), dys.begin() + mid, dys.end());
        int gMedDx = dxs[mid], gMedDy = dys[mid];

        std::vector<int> devs;
        devs.reserve(prevGrid.shifts.size());
        for (const auto& s : prevGrid.shifts) {
            devs.push_back(std::max(std::abs(s.dx - gMedDx), std::abs(s.dy - gMedDy)));
        }
        std::nth_element(devs.begin(), devs.begin() + mid, devs.end());
        int mad = devs[mid];
        int maxDev = std::max(12, mad * 4 + 6); // >= 24 full px coherence radius around global motion

        for (auto& s : prevGrid.shifts) {
            if (std::abs(s.dx - gMedDx) > maxDev || std::abs(s.dy - gMedDy) > maxDev) {
                s.dx = gMedDx;
                s.dy = gMedDy;
                s.subDx = float(gMedDx);
                s.subDy = float(gMedDy);
            }
        }
    }
    return prevGrid;
}

} // namespace burst_detail

// Estimate sharpness of a packed 16-bit Bayer frame in the central ROI (for lucky reference selection).
inline double estimateRawSharpness(const uint16_t* raw, int w, int h, int rowStrideBytes = 0) {
    if (!raw || w < 32 || h < 32) return 0.0;
    const int strideU16 = rowStrideBytes > 0 ? (rowStrideBytes / 2) : w;
    const int x0 = (w / 5) & ~1, x1 = (w * 4 / 5) & ~1;
    const int y0 = (h / 5) & ~1, y1 = (h * 4 / 5) & ~1;
    double energy = 0.0;
    long long count = 0;
    for (int y = y0; y < y1 - 2; y += 4) {
        const uint16_t* r0 = raw + size_t(y) * strideU16;
        const uint16_t* r2 = raw + size_t(y + 2) * strideU16;
        for (int x = x0; x < x1 - 2; x += 4) {
            double gx = double(r0[x + 2]) - double(r0[x]);
            double gy = double(r2[x]) - double(r0[x]);
            energy += gx * gx + gy * gy;
            count++;
        }
    }
    return count > 0 ? (energy / double(count)) : 0.0;
}

// Streaming Bayer-domain multi-frame alignment & 2D-FFT Wiener shrinkage merge.
// Merges `alts` directly into `f.linear` in-place while preserving CFA geometry, GainMaps,
// signed shadow values, and O(1) peak memory in burst length N.
inline BurstMetrics mergeBurstBayer(Frame& f, const std::vector<GainMap>& gainMaps,
                                    const std::vector<BurstAltFrame>& alts,
                                    float refEffectiveISO, float refNoiseS, float refNoiseO,
                                    const std::atomic_bool& cancel) {
    using Clock = std::chrono::steady_clock;
    using namespace burst_detail;

    BurstMetrics bm;
    bm.inputFrames = 1 + int(alts.size());
    if (alts.empty()) return bm;

    const int ax0 = f.active[0], ay0 = f.active[1];
    const int aw = f.active[2] - ax0 + 1;
    const int ah = f.active[3] - ay0 + 1;
    if (aw < 64 || ah < 64) {
        bm.usedFallback = true;
        bm.fallbackReason = "Active area too small for burst merge";
        return bm;
    }

    // Sensor noise profile: use valid DNG NoiseProfile (S, O) when provided; fallback to ISO model.
    float isoClamped = std::clamp(refEffectiveISO > 0.0f ? refEffectiveISO : 100.0f, 50.0f, 25600.0f);
    bool hasCustomNoise = std::isfinite(refNoiseS) && std::isfinite(refNoiseO) &&
                          refNoiseS >= 0.0f && refNoiseO >= 0.0f &&
                          (refNoiseS > 1e-8f || refNoiseO > 1e-10f);
    float noiseS = hasCustomNoise ? refNoiseS : (2.2e-5f * (isoClamped / 100.0f));
    float noiseO = hasCustomNoise ? refNoiseO : (2.5e-7f * (isoClamped / 100.0f) * (isoClamped / 100.0f));
    bm.noiseSUsed = noiseS;
    bm.noiseOUsed = noiseO;

    auto tAlign0 = Clock::now();
    Pyramid refPyr = buildBayerPyramid(f.linear.data(), f.w, ax0, ay0, aw, ah, cancel);
    bm.alignUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tAlign0).count();

    const size_t fullN = size_t(f.w) * f.h;
    std::vector<float> altLinear(fullN);
    std::vector<float> mergedAcc(fullN, 0.0f);
    std::vector<float> weightAcc(fullN, 0.0f);
    bool hasShortBracket = false;
    for (const auto& alt : alts) if (isShortBracketAlt(alt)) { hasShortBracket = true; break; }
    std::vector<float> hlAcc;
    std::vector<float> hlWeight;
    if (hasShortBracket) {
        hlAcc.assign(fullN, 0.0f);
        hlWeight.assign(fullN, 0.0f);
    }

    // Seed accumulator with reference frame (weight = 1.0 everywhere inside active area)
    // Wait: we accumulate per-tile raised-cosine windowed contributions for ref + every alt frame
    // so the exact same overlap-add windowing applies uniformly and cleanly!
    const int w0 = aw / 2, h0 = ah / 2;
    const int cols = std::max(1, (w0 - kTile) / kStep + 1);
    const int rows = std::max(1, (h0 - kTile) / kStep + 1);
    const auto& win1 = window1D();
    float win2[kTile][kTile];
    for (int y = 0; y < kTile; y++)
        for (int x = 0; x < kTile; x++)
            win2[y][x] = win1[y] * win1[x];

    // Precompute reference contribution once (so border weights and ref weighting are exact)
    // Using 4-pass checkerboard for lock-free parallel overlap-add.
    auto addRefTile = [&](int ty, int tx) {
        int by0 = std::min(ty * kStep, std::max(0, h0 - kTile));
        int bx0 = std::min(tx * kStep, std::max(0, w0 - kTile));
        for (int ch = 0; ch < 4; ch++) {
            int cy = ch >> 1, cx = ch & 1;
            for (int j = 0; j < kTile; j++) {
                int fy = ay0 + (by0 + j) * 2 + cy;
                size_t rowOff = size_t(fy) * f.w;
                for (int i = 0; i < kTile; i++) {
                    int fx = ax0 + (bx0 + i) * 2 + cx;
                    float w = win2[j][i];
                    mergedAcc[rowOff + fx] += w * f.linear[rowOff + fx];
                    weightAcc[rowOff + fx] += w;
                }
            }
        }
    };
    for (int passY = 0; passY < 2; passY++) {
        for (int passX = 0; passX < 2; passX++) {
            int rCnt = (rows - passY + 1) / 2;
            parallelFor(rCnt, [&](int r0, int r1) {
                for (int r = r0; r < r1; r++) {
                    int ty = r * 2 + passY;
                    for (int tx = passX; tx < cols; tx += 2) addRefTile(ty, tx);
                }
            });
        }
    }

    int validBaseAlts = 0;
    int validShortAlts = 0;
    double shiftSum = 0.0;
    long long shiftCount = 0;
    double wienerKeepSum = 0.0;
    long long wienerCount = 0;

    std::vector<float> hlAlphaSum;
    if (hasShortBracket) {
        hlAlphaSum.assign(fullN, 0.0f);
    }
    std::vector<float> tileKeepAcc(size_t(cols) * size_t(rows), 0.0f);

    for (const auto& alt : alts) {
        checkpoint(cancel);
        if (!alt.rawCodes || alt.width != f.w || alt.height != f.h) continue;
        const bool isShortBracket = isShortBracketAlt(alt);

        // Normalize alternate raw frame into reused altLinear buffer (exact black/white + GainMap LSC).
        auto tPrep0 = Clock::now();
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
#ifdef __ANDROID__
        // Advise kernel that clean file-backed mmap pages for this consumed alt frame can be dropped from RSS immediately.
        {
            size_t totalBytes = size_t(strideU16) * 2 * size_t(alt.height);
            uintptr_t pAddr = reinterpret_cast<uintptr_t>(alt.rawCodes);
            uintptr_t pageSz = 4096;
            uintptr_t aligned = (pAddr + pageSz - 1) & ~(pageSz - 1);
            if (aligned < pAddr + totalBytes) {
                size_t advLen = (pAddr + totalBytes - aligned) & ~(pageSz - 1);
                if (advLen >= pageSz) madvise(reinterpret_cast<void*>(aligned), advLen, MADV_DONTNEED);
            }
        }
#endif

        // Build alt pyramid & run coarse-to-fine block alignment
        Pyramid altPyr = buildBayerPyramid(altLinear.data(), f.w, ax0, ay0, aw, ah, cancel);
        AlignmentGrid grid = alignPyramid(refPyr, altPyr, alt.relGain, cancel);
        bm.alignUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tPrep0).count();

        // Frequency-domain pairwise Wiener shrinkage merge (4-pass checkerboard for lock-free parallelism).
        auto tM0 = Clock::now();
        std::atomic<int> frameAligned{0};
        std::atomic<int> frameRejected{0};
        std::atomic<int> frameHlRescued{0};
        std::mutex statMu;

        // Wiener shrinkage tuning constant c (Hasinoff 2016) & Parseval factor for 2D raised-cosine window.
        constexpr float kWienerC = 8.0f;
        constexpr float kWindowParseval = 36.0f; // (16 * 3/8)^2
        const float relGain = alt.relGain;
        const float gainNoiseScale = 0.5f * (1.0f + relGain * relGain);

        for (int passY = 0; passY < 2; passY++) {
            for (int passX = 0; passX < 2; passX++) {
                int rCnt = (rows - passY + 1) / 2;
                parallelFor(rCnt, [&](int r0, int r1) {
                    int localAligned = 0, localRejected = 0, localHl = 0;
                    double localShiftSum = 0.0, localKeepSum = 0.0;
                    float localMaxShift = 0.0f;
                    long long localShiftCnt = 0, localKeepCnt = 0;

                    Cpx fRef[kTile][kTile], fAlt[kTile][kTile], fOut[kTile][kTile];
                    float refPatch[kTile][kTile], altPatch[kTile][kTile], hlPatch[kTile][kTile], hlAlphaPatch[kTile][kTile];

                    for (int r = r0; r < r1; r++) {
                        checkpoint(cancel);
                        int ty = r * 2 + passY;
                        int by0 = std::min(ty * kStep, std::max(0, h0 - kTile));
                        for (int tx = passX; tx < cols; tx += 2) {
                            int bx0 = std::min(tx * kStep, std::max(0, w0 - kTile));
                            const Shift& sh = grid.shifts[size_t(ty) * cols + tx];
                            // Same-CFA soft-clamped 4x4 Catmull-Rom bicubic subpixel weights:
                            // preserves fine Nyquist foliage/concrete detail vs 2x2 bilinear blur
                            float fAx0 = float(bx0) + sh.subDx;
                            float fAy0 = float(by0) + sh.subDy;
                            int ix0 = int(std::floor(fAx0));
                            int iy0 = int(std::floor(fAy0));
                            float fx = fAx0 - float(ix0);
                            float fy = fAy0 - float(iy0);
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

                            float mag = std::hypot(sh.subDx * 2.0f, sh.subDy * 2.0f);
                            localShiftSum += mag;
                            localShiftCnt++;
                            if (mag > localMaxShift) localMaxShift = mag;

                            bool inBounds = (ix0 >= 0 && iy0 >= 0 && ix0 + kTile < w0 && iy0 + kTile < h0);

                            for (int ch = 0; ch < 4; ch++) {
                                int cy = ch >> 1, cx = ch & 1;

                                // Evaluate exact per-channel GainMap shading factor gTile at tile center:
                                // since f.linear = g * x_sensor, Var(y) = g^2*(S*x + O) = (g*S)*y + (g^2*O),
                                // and sensor saturation thresholds live at y / gTile!
                                float gTile = 1.0f;
                                if (!gainMaps.empty()) {
                                    int gmY = std::min(ah - 1, (by0 + 8) * 2 + cy);
                                    int gmX = std::min(aw - 1, (bx0 + 8) * 2 + cx);
                                    for (const auto& gm : gainMaps) gTile *= gm.at(gmY, gmX);
                                    gTile = std::max(1.0f, gTile);
                                }
                                const float invGTile = 1.0f / gTile;

                                // Load reference patch and compute local gradient energy for subpixel edge tolerance
                                float meanRef = 0.0f;
                                float gradSq = 0.0f;
                                for (int j = 0; j < kTile; j++) {
                                    int fyPx = ay0 + (by0 + j) * 2 + cy;
                                    const float* rRow = f.linear.data() + size_t(fyPx) * f.w;
                                    for (int i = 0; i < kTile; i++) {
                                        float v = rRow[ax0 + (bx0 + i) * 2 + cx];
                                        refPatch[j][i] = v;
                                        meanRef += v;
                                        if (i > 0) {
                                            float dxv = v - refPatch[j][i - 1];
                                            gradSq += dxv * dxv;
                                        }
                                        if (j > 0) {
                                            float dyv = v - refPatch[j - 1][i];
                                            gradSq += dyv * dyv;
                                        }
                                    }
                                }
                                meanRef *= (1.0f / 256.0f);
                                float tileGradSq = gradSq * (1.0f / 480.0f);

                                if (!inBounds) {
                                    localRejected++;
                                    if (!isShortBracket) {
                                        for (int j = 0; j < kTile; j++) {
                                            int fyPx = ay0 + (by0 + j) * 2 + cy;
                                            size_t rowOff = size_t(fyPx) * f.w;
                                            for (int i = 0; i < kTile; i++) {
                                                int fxPx = ax0 + (bx0 + i) * 2 + cx;
                                                float w = win2[j][i];
                                                mergedAcc[rowOff + fxPx] += w * refPatch[j][i];
                                                weightAcc[rowOff + fxPx] += w;
                                            }
                                        }
                                    }
                                    continue;
                                }

                                // Load subpixel-aligned alternate patch via soft-clamped same-CFA 4x4 Catmull-Rom cubic
                                // (strictly same CFA phase ch -> zero color cross-talk, crisp high-frequency preservation)
                                float msd = 0.0f;
                                int msdCount = 0;
                                bool tileHasHl = false;
                                for (int j = 0; j < kTile; j++) {
                                    int byBase = iy0 + j;
                                    int yQ[4] = {
                                        std::clamp(byBase - 1, 0, h0 - 1),
                                        std::clamp(byBase,     0, h0 - 1),
                                        std::clamp(byBase + 1, 0, h0 - 1),
                                        std::clamp(byBase + 2, 0, h0 - 1)
                                    };
                                    const float* aRows[4] = {
                                        altLinear.data() + size_t(ay0 + yQ[0] * 2 + cy) * f.w,
                                        altLinear.data() + size_t(ay0 + yQ[1] * 2 + cy) * f.w,
                                        altLinear.data() + size_t(ay0 + yQ[2] * 2 + cy) * f.w,
                                        altLinear.data() + size_t(ay0 + yQ[3] * 2 + cy) * f.w
                                    };
                                    for (int i = 0; i < kTile; i++) {
                                        int bxBase = ix0 + i;
                                        int xPx[4] = {
                                            ax0 + std::clamp(bxBase - 1, 0, w0 - 1) * 2 + cx,
                                            ax0 + std::clamp(bxBase,     0, w0 - 1) * 2 + cx,
                                            ax0 + std::clamp(bxBase + 1, 0, w0 - 1) * 2 + cx,
                                            ax0 + std::clamp(bxBase + 2, 0, w0 - 1) * 2 + cx
                                        };
                                        float s00 = aRows[1][xPx[1]], s10 = aRows[1][xPx[2]];
                                        float s01 = aRows[2][xPx[1]], s11 = aRows[2][xPx[2]];
                                        float lo2 = std::min({s00, s10, s01, s11});
                                        float hi2 = std::max({s00, s10, s01, s11});
                                        float pad = 0.04f * (hi2 - lo2);
                                        float acc = 0.0f;
                                        for (int rIdx = 0; rIdx < 4; rIdx++) {
                                            float rVal = wx[0] * aRows[rIdx][xPx[0]] + wx[1] * aRows[rIdx][xPx[1]]
                                                       + wx[2] * aRows[rIdx][xPx[2]] + wx[3] * aRows[rIdx][xPx[3]];
                                            acc += wy[rIdx] * rVal;
                                        }
                                        float rawAlt = std::clamp(acc, lo2 - pad, hi2 + pad);
                                        float scaledAlt = rawAlt * relGain;
                                        float rv = refPatch[j][i];
                                        float rvSens = rv * invGTile;
                                        float altSens = rawAlt * invGTile;
                                        hlAlphaPatch[j][i] = 0.0f;
                                        if (isShortBracket) {
                                            // Short HDR bracket: check saturation in true sensor-normalized space
                                            // (rv / gTile >= 0.85, rawAlt / gTile < 0.96) so high-gain vignette
                                            // corners never falsely blend noisy short frames into unclipped pixels.
                                            if (rvSens >= 0.85f && altSens < 0.96f) {
                                                float aHl = smoothstepF(rvSens, 0.85f, 0.96f);
                                                hlPatch[j][i] = scaledAlt;
                                                hlAlphaPatch[j][i] = aHl;
                                                tileHasHl = true;
                                            }
                                            if (rvSens < 0.94f && altSens < 0.95f) {
                                                float d = rv - scaledAlt;
                                                msd += d * d;
                                                msdCount++;
                                            }
                                        } else if (altSens >= 0.985f && rvSens < 0.95f) {
                                            altPatch[j][i] = rv;
                                        } else {
                                            altPatch[j][i] = scaledAlt;
                                            float d = rv - scaledAlt;
                                            msd += d * d;
                                            msdCount++;
                                        }
                                    }
                                }

                                // GainMap-exact variance propagation: Var(g * x) = (g * S) * (g * x) + (g^2 * O)
                                float varPx = std::max(1e-7f, (gTile * noiseS) * std::max(meanRef, 0.0f) + (gTile * gTile * noiseO));
                                // Include subpixel gradient residual tolerance so crisp ISO-100 stationary edges
                                // (e.g. UW iron bars against sky) aren't falsely rejected as scene motion.
                                float expectedMsd = varPx * (1.0f + relGain * relGain) + 0.045f * tileGradSq;
                                float meanSqDiff = msdCount > 0 ? (msd / float(msdCount)) : 0.0f;

                                // Spatial outlier / local-motion rejection gate (> 4.5 sigma -> reject tile, zero ghosting)
                                if (meanSqDiff > 20.25f * expectedMsd) {
                                    localRejected++;
                                    if (!isShortBracket) {
                                        for (int j = 0; j < kTile; j++) {
                                            int fyPx = ay0 + (by0 + j) * 2 + cy;
                                            size_t rowOff = size_t(fyPx) * f.w;
                                            for (int i = 0; i < kTile; i++) {
                                                int fxPx = ax0 + (bx0 + i) * 2 + cx;
                                                float w = win2[j][i];
                                                mergedAcc[rowOff + fxPx] += w * refPatch[j][i];
                                                weightAcc[rowOff + fxPx] += w;
                                            }
                                        }
                                    }
                                    continue;
                                }

                                localAligned++;

                                // Short HDR bracket frames contribute purely to feathered highlight rescue
                                // (preserving base-burst shadow SNR with zero noise penalty).
                                if (isShortBracket) {
                                    if (tileHasHl) {
                                        for (int j = 0; j < kTile; j++) {
                                            int fyPx = ay0 + (by0 + j) * 2 + cy;
                                            size_t rowOff = size_t(fyPx) * f.w;
                                            for (int i = 0; i < kTile; i++) {
                                                float aHl = hlAlphaPatch[j][i];
                                                if (aHl > 1e-4f) {
                                                    int fxPx = ax0 + (bx0 + i) * 2 + cx;
                                                    float w = win2[j][i];
                                                    hlAcc[rowOff + fxPx] += w * aHl * hlPatch[j][i];
                                                    hlWeight[rowOff + fxPx] += w * aHl;
                                                    hlAlphaSum[rowOff + fxPx] = std::max(hlAlphaSum[rowOff + fxPx], aHl);
                                                    localHl++;
                                                }
                                            }
                                        }
                                    }
                                    continue;
                                }

                                // Apply 2D raised-cosine window & transform to frequency domain
                                for (int j = 0; j < kTile; j++) {
                                    for (int i = 0; i < kTile; i++) {
                                        float w = win2[j][i];
                                        fRef[j][i] = Cpx(refPatch[j][i] * w, 0.0f);
                                        fAlt[j][i] = Cpx(altPatch[j][i] * w, 0.0f);
                                    }
                                }
                                fft2d16(fRef, false);
                                fft2d16(fAlt, false);

                                // E[|D(u,v)|^2] = 2 * varPx * gainNoiseScale * kWindowParseval (Hasinoff 2016 Eq. 7)
                                // Frequency-aware shrinkage: at high SNR (low ISO), gently bias ultra-high
                                // Nyquist frequencies toward the un-resampled reference frame so foliage and
                                // concrete retain optical crispness while low/mid frequencies get full SNR gain.
                                float cSigma2Base = 2.0f * kWienerC * varPx * gainNoiseScale * kWindowParseval;
                                float lowIsoBias = 1.0f - smoothstepF(varPx, 2.0e-5f, 1.5e-4f);
                                double tileKeep = 0.0;
                                for (int v = 0; v < kTile; v++) {
                                    int fv = (v <= 8) ? v : (16 - v);
                                    for (int u = 0; u < kTile; u++) {
                                        int fu = (u <= 8) ? u : (16 - u);
                                        float r2Norm = float(fu * fu + fv * fv) * (1.0f / 128.0f);
                                        float cSigma2 = cSigma2Base * (1.0f - 0.72f * lowIsoBias * r2Norm);
                                        Cpx diff = fRef[v][u] - fAlt[v][u];
                                        float d2 = diff.mag2();
                                        // Wiener shrinkage: A -> 0 when diff is noise (accept alt), A -> 1 when motion (keep ref)
                                        float A = d2 / (d2 + cSigma2 + 1e-12f);
                                        fOut[v][u] = Cpx(
                                            fAlt[v][u].r + A * diff.r,
                                            fAlt[v][u].i + A * diff.i
                                        );
                                        tileKeep += double(1.0f - A);
                                    }
                                }
                                float meanTileKeep = float(tileKeep / 256.0);
                                localKeepSum += double(meanTileKeep);
                                localKeepCnt++;
                                // Disjoint checkerboard (tx, ty) tiles: race-free accumulation across 4 CFA planes
                                tileKeepAcc[size_t(ty) * cols + tx] += meanTileKeep * 0.25f;

                                fft2d16(fOut, true);
                                for (int j = 0; j < kTile; j++) {
                                    int fyPx = ay0 + (by0 + j) * 2 + cy;
                                    size_t rowOff = size_t(fyPx) * f.w;
                                    for (int i = 0; i < kTile; i++) {
                                        int fxPx = ax0 + (bx0 + i) * 2 + cx;
                                        float w = win2[j][i];
                                        mergedAcc[rowOff + fxPx] += fOut[j][i].r;
                                        weightAcc[rowOff + fxPx] += w;
                                    }
                                }
                            }
                        }
                    }

                    frameAligned.fetch_add(localAligned, std::memory_order_relaxed);
                    frameRejected.fetch_add(localRejected, std::memory_order_relaxed);
                    frameHlRescued.fetch_add(localHl, std::memory_order_relaxed);
                    std::lock_guard<std::mutex> lock(statMu);
                    shiftSum += localShiftSum;
                    shiftCount += localShiftCnt;
                    wienerKeepSum += localKeepSum;
                    wienerCount += localKeepCnt;
                    if (localMaxShift > bm.maxShiftPx) bm.maxShiftPx = localMaxShift;
                });
            }
        }
        bm.mergeUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tM0).count();
        bm.alignedTiles += frameAligned.load();
        bm.rejectedTiles += frameRejected.load();
        bm.totalTiles += frameAligned.load() + frameRejected.load();
        bm.highlightRescuedPixels += frameHlRescued.load();
        if (isShortBracket) validShortAlts++;
        else validBaseAlts++;
    }

    bm.meanShiftPx = shiftCount > 0 ? float(shiftSum / double(shiftCount)) : 0.0f;
    bm.meanWienerKeep = wienerCount > 0 ? float(wienerKeepSum / double(wienerCount)) : 0.0f;

    // Safety fallback: if zero alt frames were usable or > 85% of tiles were rejected due to extreme motion,
    // keep the clean single reference frame untouched.
    if ((validBaseAlts == 0 && validShortAlts == 0) ||
        (bm.totalTiles > 0 && float(bm.rejectedTiles) / float(bm.totalTiles) > 0.85f)) {
        bm.usedFallback = true;
        bm.mergedFrames = 1;
        bm.shortBracketFrames = 0;
        bm.fallbackReason = (validBaseAlts == 0 && validShortAlts == 0)
            ? "No compatible alternate frames" : "Excessive scene motion (>85% tiles rejected)";
        return bm;
    }

    // Finalize merged linear Bayer plane in-place with seamless feathered HDR highlight fusion.
    auto tFin0 = Clock::now();
    const bool applyHl = hasShortBracket && bm.highlightRescuedPixels > 0;
    parallelFor(ah, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            size_t rowOff = size_t(ay0 + y) * f.w + ax0;
            for (int x = 0; x < aw; x++) {
                size_t idx = rowOff + x;
                float baseVal = f.linear[idx];
                float w = weightAcc[idx];
                if (w > 1e-5f) baseVal = mergedAcc[idx] / w;

                if (applyHl && hlWeight[idx] > 1e-5f) {
                    float rescuedVal = hlAcc[idx] / hlWeight[idx];
                    float aHl = std::clamp(hlAlphaSum[idx], 0.0f, 1.0f);
                    f.linear[idx] = baseVal + aHl * (rescuedVal - baseVal);
                    if (idx < f.rawLevel.size() && aHl > 0.25f) {
                        uint8_t lowered = uint8_t(std::clamp(float(f.rawLevel[idx]) * (1.0f - aHl) + 170.0f * aHl, 0.0f, 255.0f));
                        if (lowered < f.rawLevel[idx]) f.rawLevel[idx] = lowered;
                    }
                } else {
                    f.linear[idx] = baseVal;
                }
            }
        }
    });
    bm.mergeUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tFin0).count();
    bm.mergedFrames = 1 + validBaseAlts;
    bm.shortBracketFrames = validShortAlts;
    finalizeBurstSpatialMap(bm, tileKeepAcc, cols, rows, w0, h0, aw, ah, gainMaps, validBaseAlts);
    return bm;
}

} // namespace pure
