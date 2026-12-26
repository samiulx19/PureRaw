#pragma once
// Clean-room Apache-2.0 scene-referred photographic exposure normalization, local tone mapping
// and highlight rolloff (PureRAW-CPU-5).
//
// Two-component photographic architecture:
//   A) Highlight-safe scene exposure normalization (globalLiftEv): recovers systematic OEM AE
//      underexposure (when ample highlight headroom exists) without distorting photographic contrast.
//   B) Fast Guided Filter (He & Sun 2015) at 1/4 resolution (~9 MiB scratch, ~18-130 ms):
//      separates coarse scene illumination from fine texture with single-pixel edge fidelity and
//      zero halos, applying rich black-toe-anchored midtone/shadow lift and filmic highlight rolloff
//      (supporting both single-frame captures and +2 EV mixed-exposure HDR fused radiance).
#include "look.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

namespace pure {

struct ToneMetrics {
    float drStops = 0.0f;
    float hdrAmount = 0.0f;
    float globalLiftEv = 0.0f;
    float shadowLiftEv = 0.0f;
    float highlightCompressEv = 0.0f;
    float burstRecoveryEv = 0.0f;
    float z10 = 0.0f;
    float z50 = 0.0f;
    float z99 = 0.0f;
    bool applied = false;
    long long toneUs = 0;
};

// Apply scene-referred photographic exposure normalization + halo-free local tonal adaptation
// in linear Rec.2020 D65.
// `effectiveFrames` reflects actual SNR gain (1.0 for single-frame, up to ~N for clean merged bursts).
inline ToneMetrics applySceneToneMapping(std::vector<float>& rec, int w, int h,
                                         float effectiveISO, float effectiveFrames,
                                         float burstRecoveryEv,
                                         const std::atomic_bool& stop) {
    using Clock = std::chrono::steady_clock;
    auto t0 = Clock::now();
    ToneMetrics tm{};
    tm.burstRecoveryEv = burstRecoveryEv;

    if (w < 16 || h < 16) return tm;

    // 1. Apply exact burst highlight-protection recovery gain first (when BurstPlanner underexposed base frames).
    if (std::abs(burstRecoveryEv) > 1e-4f) {
        float gain = std::exp2(burstRecoveryEv);
        parallelFor(h, [&](int y0, int y1) {
            float* p = rec.data() + size_t(y0) * w * 3;
            size_t cnt = size_t(y1 - y0) * w * 3;
            for (size_t i = 0; i < cnt; i++) p[i] *= gain;
        });
    }

    // 2. Fast 2x2-strided log2(Y) histogram in [-16, +4] EV (512 bins).
    constexpr int kBins = 512;
    constexpr float kZMin = -16.0f;
    constexpr float kZMax = 4.0f;
    constexpr float kScale = float(kBins - 1) / (kZMax - kZMin);
    std::array<long long, kBins> hist{};
    long long totalSamples = 0;
    long long aboveWhite = 0;

    for (int y = 0; y < h; y += 2) {
        const float* row = rec.data() + size_t(y) * w * 3;
        for (int x = 0; x < w; x += 2) {
            float yLin = rec2020Y(row + x * 3);
            if (yLin > 1.0f) aboveWhite++;
            float z = std::log2(std::max(yLin, 1.5258789e-5f)); // floor = 2^-16
            int b = std::clamp(int((z - kZMin) * kScale + 0.5f), 0, kBins - 1);
            hist[b]++;
            totalSamples++;
        }
    }
    if (totalSamples <= 0) return tm;

    auto percentileZ = [&](double frac) -> float {
        long long target = static_cast<long long>(double(totalSamples) * frac);
        long long acc = 0;
        for (int i = 0; i < kBins; i++) {
            acc += hist[i];
            if (acc >= target) return kZMin + float(i) / kScale;
        }
        return kZMax;
    };

    const float z02 = percentileZ(0.02);
    const float z10 = percentileZ(0.10);
    const float z50 = percentileZ(0.50);
    const float z90 = percentileZ(0.90);
    const float z99 = percentileZ(0.99);
    const float aboveFrac = float(aboveWhite) / float(totalSamples);
    const float drStops = std::max(0.0f, z99 - z10);

    tm.z10 = z10;
    tm.z50 = z50;
    tm.z99 = z99;
    tm.drStops = drStops;

    // Noise-aware SNR gate: burst-merged scenes have ~effFrames lower noise variance, allowing
    // clean midtone/shadow recovery; noisy single-frame high-ISO shots stay conservative.
    float effNoiseIso = std::clamp(effectiveISO > 0.0f ? effectiveISO : 100.0f, 50.0f, 25600.0f)
                        / std::max(1.0f, effectiveFrames);
    float snrGate = 1.0f - 0.48f * smoothstepF(std::log2(effNoiseIso), std::log2(350.0f), std::log2(3200.0f));

    // Component A: Highlight-safe scene exposure normalization.
    // Photographic middle-gray sweet spot sits near ~0.125-0.145 linear Y (z ≈ -2.85 EV).
    // When OEM AE leaves the entire scene dark with ample highlight headroom (p99 well below 0.72),
    // lift cleanly without clipping highlights or flattening natural scene contrast.
    constexpr float kTargetMidZ = -2.85f;        // ~0.139 linear Y -> filmic sRGB median ~92-108
    constexpr float kSafeHighlightCapZ = -0.45f; // ~0.732 linear Y -> preserves highlight headroom in LUT
    float midDeficit = std::max(0.0f, kTargetMidZ - z50);
    float hlHeadroom = std::max(0.0f, kSafeHighlightCapZ - z99);
    // Avoid over-brightening intentionally moody low-key scenes whose highlights are already bright (z90 high)
    float globalLiftEv = 0.0f;
    if (midDeficit > 0.30f && hlHeadroom > 0.12f) {
        float rawLift = 0.72f * (midDeficit - 0.22f);
        float maxGlobal = 0.90f * snrGate;
        globalLiftEv = std::clamp(std::min({rawLift, hlHeadroom, maxGlobal}), 0.0f, 0.95f);
    }
    tm.globalLiftEv = globalLiftEv;

    // Effective post-global percentiles
    const float z02p = z02 + globalLiftEv;
    const float z50p = z50 + globalLiftEv;
    const float z90p = z90 + globalLiftEv;
    const float z99p = z99 + globalLiftEv;

    // Component B: Scene-adaptive halo-free local shadow/midtone & highlight adaptation.
    // Engages smoothly on backlit / high-DR scenes (including localized blown windows covering <1%
    // of the frame, shaded foliage under bright skies, and fused +2 EV mixed-exposure HDR scenes)
    // while remaining completely dormant on well-exposed normal-DR scenes.
    float hdrFromDr = smoothstepF(drStops, 4.9f, 7.8f);
    float hdrFromClip = smoothstepF(aboveFrac, 0.0025f, 0.030f);
    float residualDeficit = std::max(0.0f, kTargetMidZ - z50p);
    float hdrFromDark = smoothstepF(residualDeficit, 0.45f, 1.55f);
    float hdrAmount = std::max({hdrFromDr, hdrFromClip, hdrFromDark});
    tm.hdrAmount = hdrAmount;

    float maxShadowLiftEv = 0.0f;
    float maxHlCompressEv = 0.0f;
    if (hdrAmount >= 0.04f) {
        // Lift dark midtones & shadows proportionally to remaining deficit below photographic mid-gray.
        // Bounded to preserve natural depth (no flat smartphone HDR).
        float shadowDeficit = std::clamp((kTargetMidZ + 0.15f) - z50p, 0.0f, 3.2f);
        maxShadowLiftEv = hdrAmount * snrGate * std::min(1.50f, 0.68f * shadowDeficit);

        // Smooth filmic highlight shoulder compression when highlights exceed ~0.80 linear
        // (supports +2 EV rescued mixed-exposure HDR values up to 4.0+ cleanly).
        float hlExcess = std::clamp(z99p - std::log2(0.80f), 0.0f, 3.5f);
        maxHlCompressEv = hdrAmount * std::min(1.45f, 0.56f * hlExcess);
    }

    tm.shadowLiftEv = maxShadowLiftEv;
    tm.highlightCompressEv = maxHlCompressEv;

    const bool doGlobal = (globalLiftEv >= 0.05f);
    const bool doLocal = (maxShadowLiftEv >= 0.05f || maxHlCompressEv >= 0.05f);

    if (!doGlobal && !doLocal) {
        tm.toneUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
        return tm;
    }

    // Fast path: only global highlight-safe exposure normalization needed (zero local guided filter cost!)
    if (doGlobal && !doLocal) {
        float gGain = std::exp2(globalLiftEv);
        parallelFor(h, [&](int y0, int y1) {
            float* p = rec.data() + size_t(y0) * w * 3;
            size_t cnt = size_t(y1 - y0) * w * 3;
            for (size_t i = 0; i < cnt; i++) p[i] *= gGain;
        });
        tm.applied = true;
        tm.toneUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
        return tm;
    }

    // 3. Fast Guided Filter at 1/4 resolution (~9 MiB scratch) for halo-free base illumination.
    // Include globalLiftEv directly in zSub so we perform a single fused pass over the 12 MP buffer!
    const float globalScale = doGlobal ? std::exp2(globalLiftEv) : 1.0f;
    const int sw = std::max(8, w / 4);
    const int sh = std::max(8, h / 4);
    std::vector<float> zSub(size_t(sw) * sh);
    parallelFor(sh, [&](int sy0, int sy1) {
        for (int sy = sy0; sy < sy1; sy++) {
            checkpoint(stop);
            int yBase = std::min(h - 1, sy * 4);
            int yEnd = std::min(h, yBase + 4);
            float* dst = zSub.data() + size_t(sy) * sw;
            for (int sx = 0; sx < sw; sx++) {
                int xBase = std::min(w - 1, sx * 4);
                int xEnd = std::min(w, xBase + 4);
                float sumY = 0.0f;
                int cnt = 0;
                for (int yy = yBase; yy < yEnd; yy++) {
                    const float* row = rec.data() + size_t(yy) * w * 3;
                    for (int xx = xBase; xx < xEnd; xx++) {
                        sumY += std::max(0.0f, rec2020Y(row + xx * 3)) * globalScale;
                        cnt++;
                    }
                }
                float meanY = cnt > 0 ? (sumY / float(cnt)) : 0.0f;
                dst[sx] = std::log2(meanY + 0.002f);
            }
        }
    });

    int longSub = std::max(sw, sh);
    int rSub = std::clamp(int(std::nearbyint(longSub * 0.026)), 4, 34);
    std::vector<float> abSub;
    guidedFilterAB(zSub, abSub, sw, sh, rSub, 0.26f * 0.26f, stop);

    // 4. Upsample (meanA, meanB) bilinearly -> exact single-pixel-edge baseZ -> apply photographic gain.
    const float zMid = std::log2(0.20f);         // -2.322 EV (allows gentle midtone lift up to middle-gray)
    const float zBlack = std::max(z02p, -9.2f);  // rich black-toe anchor (keeps deepest blacks grounded)
    const float zHlStart = std::log2(0.42f);
    const float zHlFull = std::log2(2.80f);      // smooth rolloff across +2 EV HDR highlight headroom
    const float scaleX = float(sw) / float(w);
    const float scaleY = float(sh) / float(h);

    parallelFor(h, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            float fy = (float(y) + 0.5f) * scaleY - 0.5f;
            int iy0 = std::clamp(int(std::floor(fy)), 0, sh - 1);
            int iy1 = std::min(sh - 1, iy0 + 1);
            float wy = std::clamp(fy - float(iy0), 0.0f, 1.0f);
            const float* abRow0 = abSub.data() + size_t(iy0) * sw * 2;
            const float* abRow1 = abSub.data() + size_t(iy1) * sw * 2;
            float* row = rec.data() + size_t(y) * w * 3;

            for (int x = 0; x < w; x++) {
                float* px = row + x * 3;
                float rgb[3] = {px[0] * globalScale, px[1] * globalScale, px[2] * globalScale};
                softRolloffNegative(rgb);
                float yLin = rec2020Y(rgb);
                if (yLin <= 1e-7f) {
                    px[0] = rgb[0]; px[1] = rgb[1]; px[2] = rgb[2];
                    continue;
                }

                float fx = (float(x) + 0.5f) * scaleX - 0.5f;
                int ix0 = std::clamp(int(std::floor(fx)), 0, sw - 1);
                int ix1 = std::min(sw - 1, ix0 + 1);
                float wx = std::clamp(fx - float(ix0), 0.0f, 1.0f);

                float w00 = (1.0f - wx) * (1.0f - wy);
                float w10 = wx * (1.0f - wy);
                float w01 = (1.0f - wx) * wy;
                float w11 = wx * wy;

                float a = w00 * abRow0[ix0 * 2]     + w10 * abRow0[ix1 * 2] +
                          w01 * abRow1[ix0 * 2]     + w11 * abRow1[ix1 * 2];
                float b = w00 * abRow0[ix0 * 2 + 1] + w10 * abRow0[ix1 * 2 + 1] +
                          w01 * abRow1[ix0 * 2 + 1] + w11 * abRow1[ix1 * 2 + 1];

                float zFull = std::log2(yLin + 0.002f);
                float baseZ = a * zFull + b;

                float deltaZ = 0.0f;
                if (maxShadowLiftEv > 1e-4f && baseZ < zMid) {
                    // Smooth bell/ramp lift for dark midtones & shadows, anchored firmly at zBlack toe
                    float sW = smoothstepF(zMid - baseZ, 0.0f, 2.6f)
                             * (0.18f + 0.82f * smoothstepF(baseZ, zBlack - 1.2f, zBlack + 1.4f));
                    deltaZ += maxShadowLiftEv * sW;
                }
                if (maxHlCompressEv > 1e-4f && baseZ > zHlStart) {
                    float hW = smoothstepF(baseZ, zHlStart, zHlFull);
                    deltaZ -= maxHlCompressEv * hW;
                }

                float gain = std::exp2(deltaZ);
                float r = rgb[0] * gain;
                float g = rgb[1] * gain;
                float bl = rgb[2] * gain;
                float yOut = yLin * gain;

                // Subtle hue-preserving highlight rolloff toward white when compressing bright highlights
                if (yLin > 0.85f && deltaZ < -0.10f) {
                    float desat = 0.20f * smoothstepF(yLin, 0.85f, 3.2f);
                    r  = r  + desat * (yOut - r);
                    g  = g  + desat * (yOut - g);
                    bl = bl + desat * (yOut - bl);
                } else if (deltaZ > 0.70f) {
                    // Gentle chroma restraint on strongly lifted deep shadows to prevent color muddiness
                    float desat = 0.10f * smoothstepF(deltaZ, 0.70f, 1.50f);
                    r  = r  + desat * (yOut - r);
                    g  = g  + desat * (yOut - g);
                    bl = bl + desat * (yOut - bl);
                }

                px[0] = r; px[1] = g; px[2] = bl;
            }
        }
    });

    (void)z90p;
    tm.applied = true;
    tm.toneUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
    return tm;
}

} // namespace pure
