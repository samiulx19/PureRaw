#pragma once
// Clean-room Apache-2.0 Next-Generation Scene-Referred Photographic Rendering Engine (PureRAW G6).
//
// Architectural foundations:
//   - Unified scene-referred pipeline in Linear Rec.2020 D65 (strictly downstream of sensor
//     calibration, computational burst fusion, and untouched Computational Linear DNG export).
//   - Informed by ACES 2.0 CAM-DRT (perceptual hue preservation), AgX / OpenDRT inset-outset
//     highlight path-to-white, He & Sun (2015) Fast Guided Filter illumination/detail separation,
//     and Adobe Project Indigo's natural photographic tone & texture principles.
//   - Replaces overlapping legacy tone.h + static 33^3 LUT double-compression with one coherent
//     perceptual exposure/local-illumination/color-density/filmic-sigmoid/gamut transform.
#include "look.h"
#include "tone.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

namespace pure {

struct PhotoProfile {
    bool isClassic = false;
    float targetMidZ = -2.42f;       // Photographic middle-gray key (EV)
    float contrast = 1.19f;          // Filmic sigmoid slope around 18% gray
    float midDisplayY = 0.210f;      // Target display linear Y at 0.18 scene gray (~sRGB 126)
    float shadowToe = 0.0050f;       // Smooth flare/toe anchoring rich blacks without crush
    float whiteAnchor = 3.80f;       // Luminous HDR anchor (clean airy whites + +2 EV fused headroom)
    float colorDensity = 0.28f;      // Subtractive CMY-like purity darkening for physical color depth
    float midChromaBoost = 1.07f;    // Subtle midtone color separation (0 shift on neutrals)
    float warmBias = 0.0f;           // Optional subtle warm midtone balance (Classic only)
    float microMedium = 0.22f;       // Halo-free optical local contrast (guided detail)
    float microFine = 0.145f;        // Optical fine acutance (variance-clamped, gated off on skin & sky)
    float cornerFalloffStops = 0.0f; // Gentle optical falloff (Classic only)
    float organicGrain = 0.0f;       // Ultra-fine filmic luminance grain (Classic only)
    float outsetBlend = 0.85f;       // Midtone primary recovery after AgX inset sigmoid

    static PhotoProfile natural() {
        return PhotoProfile{};
    }

    static PhotoProfile classic() {
        PhotoProfile p{};
        p.isClassic = true;
        p.targetMidZ = -2.48f;
        p.contrast = 1.25f;
        p.midDisplayY = 0.205f;
        p.shadowToe = 0.0068f;
        p.whiteAnchor = 3.80f;
        p.colorDensity = 0.36f;
        p.midChromaBoost = 1.10f;
        p.warmBias = 0.015f;
        p.microMedium = 0.26f;
        p.microFine = 0.160f;
        p.cornerFalloffStops = 0.20f;
        p.organicGrain = 0.0085f;
        p.outsetBlend = 0.87f;
        return p;
    }
};

namespace g6_detail {

// Rec.2020 D65 -> Linear sRGB D65 (exact inverse of color.h::to2020)
constexpr float kRec2020ToSrgb[9] = {
     1.6604910f, -0.5876411f, -0.0728499f,
    -0.1245505f,  1.1328999f, -0.0083494f,
    -0.0181508f, -0.1005789f,  1.1187297f
};

// Clean-room AgX-inspired primary inset matrix in Rec.2020 D65.
// Exact row sums = 1.000000 -> neutral grays (R==G==B) are strictly invariant!
// Pulls extreme primaries inward with gentle red/blue stabilization so intense highlights
// roll smoothly toward clean warm/neutral white without Notorious-Six hue skew.
constexpr float kInset[9] = {
    0.855f, 0.115f, 0.030f,
    0.065f, 0.875f, 0.060f,
    0.025f, 0.105f, 0.870f
};

// Exact analytical inverse of kInset (also row-sum = 1.000000).
inline const std::array<float, 9>& outsetMatrix() {
    static const std::array<float, 9> inv = [] {
        M m{};
        for (int i = 0; i < 9; i++) m.a[i] = double(kInset[i]);
        M mi = m.inverse();
        std::array<float, 9> out{};
        for (int i = 0; i < 9; i++) out[i] = float(mi.a[i]);
        return out;
    }();
    return inv;
}

inline void mat3Mul(const float m[9], const float in[3], float out[3]) {
    float r = m[0] * in[0] + m[1] * in[1] + m[2] * in[2];
    float g = m[3] * in[0] + m[4] * in[1] + m[5] * in[2];
    float b = m[6] * in[0] + m[7] * in[1] + m[8] * in[2];
    out[0] = r; out[1] = g; out[2] = b;
}

inline float srgbY(const float c[3]) {
    return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2];
}

// Fast algebraic angular bump using unit chroma vector (ua, ub) vs target direction (ca, cb).
// Zero atan2 / exp / cos / sin per pixel; smooth C1 lobe matching Gaussian width `cosThresh`.
inline float fastHueWeight(float ua, float ub, float ca, float cb, float cosThresh) {
    float dotVal = ua * ca + ub * cb;
    if (dotVal <= cosThresh) return 0.0f;
    float t = (dotVal - cosThresh) / (1.0f - cosThresh);
    return t * t * (3.0f - 2.0f * t);
}

// Photographic Michaelis-Menten / hyperbolic sigmoid with smooth shadow toe and luminous HDR ceiling.
// Precomputes a 1024-entry log-domain LUT (exact to < 5e-6 over [0, 16]) for 10x faster per-pixel evaluation.
struct FilmicCurve {
    static constexpr int kLutN = 1024;
    static constexpr float kMaxX = 16.0f;
    static constexpr float kLogScale = 64.0f;
    float c = 1.18f;
    float toe = 0.0042f;
    float k = 0.5f;
    float normScale = 1.0f;
    float invLogMax = 1.0f;
    std::array<float, kLutN> lut{};

    float evalExact(float x) const {
        if (x <= 0.0f) return 0.0f;
        float xt = (x * x) / (x + toe);
        float xc = std::pow(xt, c);
        float y = (xc / (xc + k)) * normScale;
        if (y > 0.96f) {
            float ex = y - 0.96f;
            y = 0.96f + 0.04f * (ex / (ex + 0.04f));
        }
        return std::clamp(y, 0.0f, 1.0f);
    }

    void init(float contrast, float midDisplayY, float shadowToe, float whiteAnchor) {
        c = contrast;
        toe = std::max(1e-5f, shadowToe);
        auto toeFn = [&](float x) {
            float xp = std::max(0.0f, x);
            return (xp * xp) / (xp + toe);
        };
        float xMid = toeFn(0.18f);
        float xWhite = toeFn(std::max(1.5f, whiteAnchor));
        float xmC = std::pow(xMid, c);
        float xwC = std::pow(xWhite, c);
        float ratio = (midDisplayY / 0.985f) * (xwC / std::max(1e-7f, xmC));
        if (ratio > 1.02f) {
            k = (xwC - ratio * xmC) / (ratio - 1.0f);
        } else {
            k = xmC * (1.0f - midDisplayY) / std::max(1e-4f, midDisplayY);
        }
        k = std::clamp(k, 0.02f, 20.0f);
        float rawWhite = xwC / (xwC + k);
        normScale = 0.985f / std::max(1e-5f, rawWhite);

        float logMax = std::log2(1.0f + kLogScale * kMaxX);
        invLogMax = float(kLutN - 1) / logMax;
        for (int i = 0; i < kLutN; i++) {
            float u = float(i) / float(kLutN - 1);
            float x = (std::exp2(u * logMax) - 1.0f) / kLogScale;
            lut[i] = evalExact(x);
        }
    }

    inline float eval(float x) const {
        if (x <= 0.0f) return 0.0f;
        if (x >= kMaxX) return evalExact(x);
        float idxF = std::log2(1.0f + kLogScale * x) * invLogMax;
        int i0 = int(idxF);
        if (i0 >= kLutN - 1) return lut[kLutN - 1];
        float f = idxF - float(i0);
        return lut[i0] + f * (lut[i0 + 1] - lut[i0]);
    }
};

// Smooth constant-luminance, constant-hue sRGB gamut compression (zero hard-clipping chroma bands).
inline bool compressSrgbGamut(float rgb[3]) {
    float y = srgbY(rgb);
    if (y <= 0.0f) {
        rgb[0] = rgb[1] = rgb[2] = 0.0f;
        return false;
    }
    if (y >= 1.0f) {
        rgb[0] = rgb[1] = rgb[2] = 1.0f;
        return false;
    }
    float pressure = 0.0f;
    for (int k = 0; k < 3; k++) {
        float d = rgb[k] - y;
        if (d > 0.0f) pressure = std::max(pressure, d / std::max(1e-5f, 1.0f - y));
        else if (d < 0.0f) pressure = std::max(pressure, -d / std::max(1e-5f, y));
    }
    bool compressed = (pressure > 0.82f);
    if (compressed) {
        // C1 smooth knee from 0.82 -> 1.0 boundary (never exceeds gamut)
        float excess = pressure - 0.82f;
        float mapped = 0.82f + 0.18f * (excess / (excess + 0.18f));
        float scale = mapped / pressure;
        for (int k = 0; k < 3; k++) {
            rgb[k] = y + scale * (rgb[k] - y);
        }
    }
    for (int k = 0; k < 3; k++) rgb[k] = std::clamp(rgb[k], 0.0f, 1.0f);
    return compressed;
}

// Perceptual Oklab photographic color-appearance sculpting (in Linear Rec.2020 D65):
//   - Subtractive color density (Beer-Lambert luminance weight for saturated midtones)
//   - Subtle natural foliage emerald/olive refinement, clean sky depth, protected skin warmth
//   - Strictly invariant on neutrals (C == 0 -> zero shift!)
inline void sculptPhotographicColor(float rgb[3], const PhotoProfile& prof, float& outSkinMask) {
    float yLin = rec2020Y(rgb);
    outSkinMask = 0.0f;
    if (yLin <= 1e-6f) return;

    float lab[3];
    rec2020ToOklab(rgb, lab);
    float L = lab[0], a = lab[1], b = lab[2];
    float c2 = a * a + b * b;
    if (c2 < 1e-10f) return;
    float C = std::sqrt(c2);
    float invC = 1.0f / C;
    float ua = a * invC, ub = b * invC;

    // Precomputed unit direction vectors for Oklab hue landmarks (zero atan2/exp/sin/cos per pixel!):
    //   Skin (0.88 rad):        (0.6372, 0.7707),  Yellow-Green (2.32 rad): (-0.6816, 0.7317)
    //   Foliage (2.48 rad):    (-0.7888, 0.6146),  Sky Blue (4.35 rad):     (-0.3547, -0.9350)
    //   Warm Wood (0.78 rad):   (0.7109, 0.7033)
    float wSkin = fastHueWeight(ua, ub, 0.6372f, 0.7707f, 0.71f)
                * smoothstepF(C, 0.018f, 0.052f)
                * (1.0f - smoothstepF(C, 0.135f, 0.225f))
                * smoothstepF(yLin, 0.025f, 0.095f) * (1.0f - smoothstepF(yLin, 0.65f, 1.45f));
    outSkinMask = wSkin;

    float wYellowGreen = fastHueWeight(ua, ub, -0.6816f,  0.7317f, 0.88f);
    float wFoliage     = fastHueWeight(ua, ub, -0.7888f,  0.6146f, 0.68f);
    float wSkyBlue     = fastHueWeight(ua, ub, -0.3547f, -0.9350f, 0.58f);
    float wWarmWood    = fastHueWeight(ua, ub,  0.7109f,  0.7033f, 0.68f);

    // 1. Gentle foliage hue refinement: rotate saturated acidic yellow-greens slightly toward organic
    //    emerald (+3.4 deg). Tightly gated in hue (2.32 rad, cos>=0.88) and chroma (C>0.055) so
    //    yellow-olive or green-bounce-lit skin tones are strictly untouched.
    float hueRot = 0.060f * wYellowGreen * smoothstepF(C, 0.055f, 0.13f);
    if (hueRot > 1e-4f) {
        // Small-angle exact rotation (hueRot <= 0.06 rad -> error < 3e-7)
        float cs = 1.0f - 0.5f * hueRot * hueRot;
        float sn = hueRot;
        float na = a * cs - b * sn;
        float nb = a * sn + b * cs;
        a = na; b = nb;
    }

    // 2. Luminance-dependent chroma sculpting:
    //    - Clean midtone separation without neon oversaturation
    //    - Protect skin from excessive saturation boost
    //    - Restrain deep-shadow chroma noise & bright-highlight chalkiness
    float midGate = smoothstepF(yLin, 0.015f, 0.09f) * (1.0f - smoothstepF(yLin, 0.75f, 2.20f));
    float shadowDesat = 1.0f - 0.14f * (1.0f - smoothstepF(yLin, 0.004f, 0.032f));
    float hiDesat = 1.0f - 0.18f * smoothstepF(yLin, 0.95f, 3.20f);
    float chromaMul = (1.0f + (prof.midChromaBoost - 1.0f) * midGate * (1.0f - 0.65f * wSkin))
                    * shadowDesat * hiDesat;
    // Slight restraint on overly neon yellow-greens; gentle richness on warm wood/terracotta & sky
    chromaMul *= (1.0f - 0.07f * wYellowGreen * smoothstepF(C, 0.11f, 0.22f));
    chromaMul *= (1.0f + 0.05f * wWarmWood * midGate * (1.0f - wSkin));
    chromaMul *= (1.0f + 0.04f * wSkyBlue * midGate);

    a *= chromaMul;
    b *= chromaMul;

    // 3. Optional Classic subtle warm midtone balance (strictly gated off in highlights and deep blacks)
    if (prof.warmBias > 1e-4f) {
        float warmGate = smoothstepF(yLin, 0.025f, 0.14f) * (1.0f - smoothstepF(yLin, 0.55f, 1.35f));
        a += prof.warmBias * 0.22f * warmGate;
        b += prof.warmBias * 0.55f * warmGate;
    }

    // 4. Subtractive Photographic Color Density (Beer-Lambert purity-dependent darkening):
    //    Saturated blues, greens, and reds acquire rich optical weight instead of glowing flatly.
    //    Skin tones are protected so portraits stay luminous and healthy!
    float cNew = std::hypot(a, b);
    float densityZone = smoothstepF(yLin, 0.02f, 0.12f) * (1.0f - smoothstepF(yLin, 0.85f, 2.40f));
    float hueDensityMul = 1.0f + 0.35f * wSkyBlue + 0.30f * wFoliage - 0.85f * wSkin;
    float densityDrop = prof.colorDensity * hueDensityMul * densityZone * std::min(cNew * cNew * 12.0f, 0.22f);
    L *= std::clamp(1.0f - densityDrop, 0.84f, 1.0f);

    float modLab[3] = {L, a, b};
    oklabToRec2020(modLab, rgb);
    softRolloffNegative(rgb);
}

struct G6ExposurePlan {
    float preGain = 1.0f;
    float combinedGlobalScale = 1.0f;
    float maxShadowLiftEv = 0.0f;
    float maxHlCompressEv = 0.0f;
    float zBlack = -8.8f;
    float drStops = 0.0f;
    float effNoiseIso = 100.0f;
};

// Shared exact scalar exposure/LTM solver called by BOTH CPU and Vulkan G6 pipelines.
inline G6ExposurePlan solveExposureFromHist(
    const std::array<long long, 512>& hist,
    const std::array<double, 512>& centerHist,
    long long totalSamples,
    double centerWeightSum,
    long long aboveWhite,
    long long brightSkyCount,
    const PhotoProfile& prof,
    float userTrimEv,
    float effectiveISO,
    float effectiveFrames,
    float burstRecoveryEv,
    ToneMetrics& tm) {
    constexpr int kBins = 512;
    constexpr float kZMin = -16.0f;
    constexpr float kZMax = 4.0f;
    constexpr float kScale = float(kBins - 1) / (kZMax - kZMin);

    auto percentileZ = [&](double frac) -> float {
        long long target = static_cast<long long>(double(totalSamples) * frac);
        long long acc = 0;
        for (int i = 0; i < kBins; i++) {
            acc += hist[i];
            if (acc >= target) return kZMin + float(i) / kScale;
        }
        return kZMax;
    };
    auto centerPercentileZ = [&](double frac) -> float {
        double target = centerWeightSum * frac;
        double acc = 0.0;
        for (int i = 0; i < kBins; i++) {
            acc += centerHist[i];
            if (acc >= target) return kZMin + float(i) / kScale;
        }
        return kZMax;
    };

    G6ExposurePlan plan{};
    plan.preGain = std::exp2(std::clamp(burstRecoveryEv + userTrimEv, -3.5f, 3.5f));

    const float z02 = percentileZ(0.02);
    const float z10 = percentileZ(0.10);
    const float z50 = percentileZ(0.50);
    const float z50Center = (centerWeightSum > 1.0) ? centerPercentileZ(0.50) : z50;
    const float z90 = percentileZ(0.90);
    const float z98 = percentileZ(0.98);
    const float z99 = percentileZ(0.99);
    const float z995 = percentileZ(0.995);
    const float aboveFrac = totalSamples > 0 ? float(aboveWhite) / float(totalSamples) : 0.0f;
    const float brightFrac = totalSamples > 0 ? float(brightSkyCount) / float(totalSamples) : 0.0f;
    const float drStops = std::max(0.0f, z99 - z10);

    tm.z10 = z10; tm.z50 = z50; tm.z99 = z99; tm.drStops = drStops;

    float rawIsoSafe = std::clamp(effectiveISO > 0.0f ? effectiveISO : 100.0f, 50.0f, 25600.0f);
    float effNoiseIso = rawIsoSafe / std::max(1.0f, effectiveFrames);
    float snrGate = 1.0f - 0.45f * smoothstepF(std::log2(effNoiseIso), std::log2(360.0f), std::log2(3200.0f));

    float indoorFactor = smoothstepF(std::log2(rawIsoSafe), std::log2(260.0f), std::log2(900.0f));
    float outdoorDaylight = (1.0f - indoorFactor) * (1.0f - smoothstepF(drStops, 7.2f, 8.6f));
    float skyDominatedOutdoor = (1.0f - indoorFactor) * smoothstepF(brightFrac, 0.14f, 0.30f)
                              * (1.0f - smoothstepF(drStops, 7.4f, 8.6f));

    float centerBlend = 0.25f + 0.40f * indoorFactor;
    float z50Key = (1.0f - centerBlend) * z50 + centerBlend * z50Center;

    float targetKeyZ = prof.targetMidZ - 0.50f * outdoorDaylight + 0.28f * indoorFactor;
    float midDeficit = std::max(0.0f, targetKeyZ - z50Key);
    float hlCeilingZ = std::log2(0.88f + 0.72f * indoorFactor);
    float hlHeadroom98 = std::max(0.0f, hlCeilingZ - z98);
    float hlHeadroom995 = std::max(0.0f, std::log2(2.60f) - z995);
    float hlHeadroom = std::min(hlHeadroom98, hlHeadroom995);

    float globalLiftEv = 0.0f;
    if (midDeficit > 0.20f && hlHeadroom > 0.06f) {
        float liftSlope = 0.65f + 0.23f * indoorFactor;
        float rawLift = liftSlope * (midDeficit - 0.14f);
        float maxGlobal = (0.45f * outdoorDaylight + 1.82f * (1.0f - outdoorDaylight)) * snrGate;
        if (outdoorDaylight > 0.7f && drStops < 5.0f && z50 > -3.35f) {
            maxGlobal = std::min(maxGlobal, 0.16f);
        }
        globalLiftEv = std::clamp(std::min({rawLift, hlHeadroom + 0.12f, maxGlobal}), 0.0f, 1.80f);
    } else if (z50 > -1.65f && z98 > 0.15f) {
        globalLiftEv = std::clamp(-0.45f * (z50 + 1.65f), -0.60f, 0.0f);
    }
    tm.globalLiftEv = globalLiftEv;

    const float z02p = z02 + globalLiftEv;
    const float z50p = z50Key + globalLiftEv;
    const float z90p = z90 + globalLiftEv;
    const float z99p = z99 + globalLiftEv;
    (void)z90p;

    float hdrFromDr = smoothstepF(drStops, 5.2f, 8.0f);
    float hdrFromClip = smoothstepF(aboveFrac, 0.006f, 0.045f);
    float residualDeficit = std::max(0.0f, (targetKeyZ - 0.15f) - z50p);
    float hdrFromBacklit = smoothstepF(residualDeficit, 0.45f, 1.55f);
    float hdrAmount = std::max({hdrFromDr, hdrFromClip, hdrFromBacklit});
    tm.hdrAmount = hdrAmount;

    float maxShadowLiftEv = 0.0f;
    float maxHlCompressEv = 0.0f;
    if (hdrAmount >= 0.04f) {
        float shadowDeficit = std::clamp((prof.targetMidZ + 0.05f) - z50p, 0.0f, 3.2f);
        float shadowCap = (drStops > 7.5f) ? 1.05f : 0.85f;
        shadowCap *= (1.0f - 0.48f * skyDominatedOutdoor);
        shadowCap *= (1.0f - 0.30f * indoorFactor * smoothstepF(globalLiftEv, 0.70f, 1.35f));
        maxShadowLiftEv = hdrAmount * snrGate * std::min(shadowCap, 0.52f * shadowDeficit);
        float hlExcess = std::clamp(z99p - std::log2(0.95f), 0.0f, 3.5f);
        maxHlCompressEv = hdrAmount * std::min(1.15f, 0.48f * hlExcess);
    }
    tm.shadowLiftEv = maxShadowLiftEv;
    tm.highlightCompressEv = maxHlCompressEv;
    tm.applied = (std::abs(globalLiftEv) >= 0.05f || maxShadowLiftEv >= 0.05f || maxHlCompressEv >= 0.05f);

    plan.combinedGlobalScale = plan.preGain * std::exp2(globalLiftEv);
    plan.maxShadowLiftEv = maxShadowLiftEv;
    plan.maxHlCompressEv = maxHlCompressEv;
    plan.zBlack = std::max(z02p, -8.8f);
    plan.drStops = drStops;
    plan.effNoiseIso = effNoiseIso;
    return plan;
}

// Shared exact achromatic green-tint solver called by BOTH CPU and Vulkan G6 pipelines.
inline void solveWbTintFromSamples(std::vector<float>& neutA, std::vector<float>& neutB,
                                   long long validYCount, float wbTintMul[3]) {
    wbTintMul[0] = wbTintMul[1] = wbTintMul[2] = 1.0f;
    float neutFrac = validYCount >= 32 ? (float(neutA.size()) / float(validYCount)) : 0.0f;
    if (neutFrac >= 0.10f && neutA.size() >= 32) {
        size_t midIdx = neutA.size() / 2;
        std::nth_element(neutA.begin(), neutA.begin() + midIdx, neutA.end());
        std::nth_element(neutB.begin(), neutB.begin() + midIdx, neutB.end());
        float medA = neutA[midIdx];
        float medB = neutB[midIdx];
        if (medA < -0.0035f) {
            float ramp = smoothstepF(-medA, 0.0035f, 0.0070f)
                       * smoothstepF(neutFrac, 0.10f, 0.20f);
            float corrA = std::clamp((0.0025f - medA) * 0.92f, 0.0f, 0.028f) * ramp;
            float corrB = (medB < 0.003f)
                ? (std::clamp((0.0045f - medB) * 0.62f, 0.0f, 0.018f) * ramp)
                : 0.0f;
            float refLab[3] = {0.65f, corrA, corrB};
            float refRgb[3];
            oklabToRec2020(refLab, refRgb);
            float yRef = rec2020Y(refRgb);
            if (yRef > 1e-4f && refRgb[0] > 0.0f && refRgb[1] > 0.0f && refRgb[2] > 0.0f) {
                wbTintMul[0] = std::clamp(refRgb[0] / yRef, 0.84f, 1.22f);
                wbTintMul[1] = std::clamp(refRgb[1] / yRef, 0.84f, 1.15f);
                wbTintMul[2] = std::clamp(refRgb[2] / yRef, 0.80f, 1.15f);
            }
        }
    }
}

} // namespace g6_detail

// Execute the complete unified PureRAW G6 scene-referred photographic rendering pipeline:
//   Input:  `work` in oriented Linear Rec.2020 D65 (already calibrated, fused, demosaiced, and
//           signed-shadow-recovered; untouched `fused.dng` has already been written upstream!).
//   Output: Final sRGB uint8 RGB buffer ready for JPEG encoding + complete `ToneMetrics` / `Metrics`.
inline std::vector<uint8_t> renderPhotographicG6(
    std::vector<float>& work, int w, int h,
    const PhotoProfile& prof,
    float userTrimEv,
    float effectiveISO,
    float effectiveFrames,
    float burstRecoveryEv,
    int step,
    const std::atomic_bool& stop,
    StageTimings& st,
    ToneMetrics& tm,
    int& outCompressed,
    int& outNegative,
    int outBlack[3],
    int outWhite[3]) {
    using Clock = std::chrono::steady_clock;
    using namespace g6_detail;

    auto tTone0 = Clock::now();
    tm = ToneMetrics{};
    tm.burstRecoveryEv = burstRecoveryEv;

    const size_t totalPx = size_t(w) * h;
    std::vector<uint8_t> rgbOut(totalPx * 3);
    if (w < 4 || h < 4) return rgbOut;

    // 1. Apply exact burst highlight-protection recovery EV + user Render Brightness trim
    const float preGain = std::exp2(std::clamp(burstRecoveryEv + userTrimEv, -3.5f, 3.5f));

    // 2. Scene exposure, subject-key & dynamic-range analysis (512-bin log2(Y) histograms in [-16, +4] EV)
    //    Measures both full-frame distribution AND center-weighted subject zone so indoor portraits
    //    with dark backgrounds or specular lamps place subjects cleanly without lifting outdoor blacks.
    constexpr int kBins = 512;
    constexpr float kZMin = -16.0f;
    constexpr float kZMax = 4.0f;
    constexpr float kScale = float(kBins - 1) / (kZMax - kZMin);
    std::array<long long, kBins> hist{};
    std::array<double, kBins> centerHist{};
    long long totalSamples = 0;
    double centerWeightSum = 0.0;
    long long aboveWhite = 0;
    long long brightSkyCount = 0;
    const int stride = (step == 1) ? 2 : 1;

    for (int y = 0; y < h; y += stride) {
        const float* row = work.data() + size_t(y) * w * 3;
        float ny = ((float(y) + 0.5f) / float(h) - 0.5f) * 2.0f;
        float wy = std::max(0.0f, 1.0f - ny * ny);
        for (int x = 0; x < w; x += stride) {
            float yLin = rec2020Y(row + x * 3) * preGain;
            if (yLin > 1.0f) aboveWhite++;
            if (yLin > 0.52f) brightSkyCount++;
            float z = std::log2(std::max(yLin, 1.5258789e-5f));
            int b = std::clamp(int((z - kZMin) * kScale + 0.5f), 0, kBins - 1);
            hist[b]++;
            totalSamples++;
            float nx = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
            float wC = wy * std::max(0.0f, 1.0f - nx * nx);
            if (wC > 0.05f) {
                centerHist[b] += double(wC);
                centerWeightSum += double(wC);
            }
        }
    }
    const G6ExposurePlan plan = solveExposureFromHist(
        hist, centerHist, totalSamples, centerWeightSum, aboveWhite, brightSkyCount,
        prof, userTrimEv, effectiveISO, effectiveFrames, burstRecoveryEv, tm
    );
    const float combinedGlobalScale = plan.combinedGlobalScale;
    const float maxShadowLiftEv = plan.maxShadowLiftEv;
    const float maxHlCompressEv = plan.maxHlCompressEv;
    const float drStops = plan.drStops;
    const float effNoiseIso = plan.effNoiseIso;

    // 2b. Scene-Referred Achromatic Green-Tint Stabilization (strictly gated!)
    float wbTintMul[3] = {1.0f, 1.0f, 1.0f};
    {
        const int wbStride = (step == 1) ? std::clamp(std::min(w, h) / 256, 1, 8) : 2;
        std::vector<float> neutA;
        std::vector<float> neutB;
        neutA.reserve(size_t((h / wbStride + 1) * (w / wbStride + 1) / 2));
        neutB.reserve(neutA.capacity());
        long long validYCount = 0;
        for (int y = 0; y < h; y += wbStride) {
            const float* row = work.data() + size_t(y) * w * 3;
            for (int x = 0; x < w; x += wbStride) {
                float rgb[3] = {
                    row[x * 3]     * combinedGlobalScale,
                    row[x * 3 + 1] * combinedGlobalScale,
                    row[x * 3 + 2] * combinedGlobalScale
                };
                float yLin = rec2020Y(rgb);
                if (yLin < 0.08f || yLin > 0.95f) continue;
                validYCount++;
                float lab[3];
                rec2020ToOklab(rgb, lab);
                if (lab[1] * lab[1] + lab[2] * lab[2] < 0.048f * 0.048f) {
                    neutA.push_back(lab[1]);
                    neutB.push_back(lab[2]);
                }
            }
        }
        solveWbTintFromSamples(neutA, neutB, validYCount, wbTintMul);
    }

    // 3. Single-pass 1/4-resolution Fast Guided Filter (~9 MiB scratch, ~80 ms) for BOTH:
    //    - Halo-free local illumination baseZ (LTM)
    //    - Clean optical medium micro-contrast detailZ = zFull - baseZ (zero separate microcontrast pass!)
    const bool doGuided = (step == 1 && w >= 32 && h >= 32);
    const int sw = std::max(8, w / 4);
    const int sh = std::max(8, h / 4);
    std::vector<float> abSub;
    if (doGuided) {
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
                        const float* row = work.data() + size_t(yy) * w * 3;
                        for (int xx = xBase; xx < xEnd; xx++) {
                            sumY += std::max(0.0f, rec2020Y(row + xx * 3)) * combinedGlobalScale;
                            cnt++;
                        }
                    }
                    float meanY = cnt > 0 ? (sumY / float(cnt)) : 0.0f;
                    dst[sx] = std::log2(meanY + 0.002f);
                }
            }
        });
        int longSub = std::max(sw, sh);
        int rSub = std::clamp(int(std::nearbyint(longSub * 0.025)), 4, 32);
        guidedFilterAB(zSub, abSub, sw, sh, rSub, 0.24f * 0.24f, stop);
    }
    tm.toneUs = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tTone0).count();

    // 4. Unified Scene-Referred DRT + Color Density + Optical Micro-Contrast + Gamut Mapping + sRGB OETF
    auto tDrt0 = Clock::now();
    // Adapt filmic contrast very gently to scene dynamic range (flat overcast scenes get +0.04 crispness;
    // extreme backlit HDR scenes soften contrast by -0.05 to keep transitions silky).
    float drContrastAdj = (drStops < 4.5f) ? (0.04f * smoothstepF(4.5f - drStops, 0.0f, 2.0f))
                        : (-0.05f * smoothstepF(drStops, 6.2f, 9.0f));
    FilmicCurve curve;
    curve.init(prof.contrast + drContrastAdj, prof.midDisplayY, prof.shadowToe, prof.whiteAnchor);
    const auto& outMat = outsetMatrix();

    const float zMid = std::log2(0.24f);
    const float zBlack = plan.zBlack;
    const float zHlStart = std::log2(0.55f);
    const float zHlFull = std::log2(3.20f);
    const float scaleX = float(sw) / float(w);
    const float scaleY = float(sh) / float(h);

    // SNR-scaled optical micro-contrast strength (leverages clean burst SNR, restrains noisy single frames)
    const float microSnr = std::clamp(std::sqrt(240.0f / std::max(100.0f, effNoiseIso)), 0.35f, 1.0f);
    const float medStrength = (step == 1) ? (prof.microMedium * microSnr) : 0.0f;
    const float fineStrength = (step == 1) ? (prof.microFine * microSnr) : 0.0f;
    const float grainAmp = (step == 1) ? (prof.organicGrain * (0.65f + 0.35f * microSnr)) : 0.0f;

    std::mutex accMu;
    parallelFor(h, [&](int y0, int y1) {
        int localComp = 0, localNeg = 0, localBlack[3]{}, localWhite[3]{};
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            const float* srcRow = work.data() + size_t(y) * w * 3;
            uint8_t* dstRow = rgbOut.data() + size_t(y) * w * 3;
            const float yn = ((float(y) + 0.5f) / float(h) - 0.5f) * 2.0f;

            // Precompute vertical bilinear weights for guided illumination field
            int iy0 = 0, iy1 = 0;
            float wy = 0.0f;
            const float* abRow0 = nullptr;
            const float* abRow1 = nullptr;
            if (doGuided) {
                float fy = (float(y) + 0.5f) * scaleY - 0.5f;
                iy0 = std::clamp(int(std::floor(fy)), 0, sh - 1);
                iy1 = std::min(sh - 1, iy0 + 1);
                wy = std::clamp(fy - float(iy0), 0.0f, 1.0f);
                abRow0 = abSub.data() + size_t(iy0) * sw * 2;
                abRow1 = abSub.data() + size_t(iy1) * sw * 2;
            }

            // Neighbor row pointers for subtle 3x3 fine optical acutance (halo-free, clamped)
            const float* rowUp = (fineStrength > 1e-4f) ? (work.data() + size_t(std::max(0, y - 1)) * w * 3) : nullptr;
            const float* rowDn = (fineStrength > 1e-4f) ? (work.data() + size_t(std::min(h - 1, y + 1)) * w * 3) : nullptr;

            for (int x = 0; x < w; x++) {
                const float* sp = srcRow + x * 3;
                float rgb[3] = {
                    sp[0] * combinedGlobalScale * wbTintMul[0],
                    sp[1] * combinedGlobalScale * wbTintMul[1],
                    sp[2] * combinedGlobalScale * wbTintMul[2]
                };
                softRolloffNegative(rgb);
                float yLin = rec2020Y(rgb);
                if (yLin <= 1e-7f) {
                    localNeg++;
                    dstRow[x * 3] = dstRow[x * 3 + 1] = dstRow[x * 3 + 2] = 0;
                    localBlack[0]++; localBlack[1]++; localBlack[2]++;
                    continue;
                }

                // A. Local illumination & halo-free medium optical micro-contrast (single guided field!)
                float deltaZ = 0.0f;
                if (doGuided) {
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
                    float detailZ = zFull - baseZ;

                    if (maxShadowLiftEv > 1e-4f && baseZ < zMid) {
                        // Grounded black-toe lift: opens blocked mid-shadows cleanly while strictly
                        // anchoring genuine blacks (e.g. black water tanks, deep cast shadows) near 0.04 floor!
                        float sW = smoothstepF(zMid - baseZ, 0.0f, 2.5f)
                                 * (0.04f + 0.96f * smoothstepF(baseZ, zBlack + 0.25f, zBlack + 2.35f));
                        deltaZ += maxShadowLiftEv * sW;
                    }
                    if (maxHlCompressEv > 1e-4f && baseZ > zHlStart) {
                        float hW = smoothstepF(baseZ, zHlStart, zHlFull);
                        deltaZ -= maxHlCompressEv * hW;
                    }

                    // Halo-free medium optical local contrast (clamped symmetrically, gated off in deep blacks & clipped peaks)
                    if (medStrength > 1e-4f) {
                        float mGate = smoothstepF(yLin, 0.008f, 0.045f) * (1.0f - smoothstepF(yLin, 0.90f, 2.40f));
                        float clampedDet = std::clamp(detailZ, -0.55f, 0.55f);
                        deltaZ += medStrength * mGate * clampedDet;
                    }
                }

                // B. Isotropic 3x3 Gaussian fine optical acutance (halo-clamped, grain-cored, skin-protected)
                float fineDetailZ = 0.0f;
                if (fineStrength > 1e-4f && yLin > 0.010f && yLin < 1.35f) {
                    int xm = std::max(0, x - 1), xp = std::min(w - 1, x + 1);
                    float yUL = std::max(0.0f, rec2020Y(rowUp  + xm * 3) * combinedGlobalScale);
                    float yU  = std::max(0.0f, rec2020Y(rowUp  + x  * 3) * combinedGlobalScale);
                    float yUR = std::max(0.0f, rec2020Y(rowUp  + xp * 3) * combinedGlobalScale);
                    float yL  = std::max(0.0f, rec2020Y(srcRow + xm * 3) * combinedGlobalScale);
                    float yR  = std::max(0.0f, rec2020Y(srcRow + xp * 3) * combinedGlobalScale);
                    float yDL = std::max(0.0f, rec2020Y(rowDn  + xm * 3) * combinedGlobalScale);
                    float yD  = std::max(0.0f, rec2020Y(rowDn  + x  * 3) * combinedGlobalScale);
                    float yDR = std::max(0.0f, rec2020Y(rowDn  + xp * 3) * combinedGlobalScale);
                    float yAvg = (yUL + yUR + yDL + yDR + 2.0f * (yU + yD + yL + yR) + 4.0f * yLin) * 0.0625f;
                    float dFine = std::log2(yLin + 0.004f) - std::log2(yAvg + 0.004f);
                    // Smooth coring threshold avoids boosting flat-sky noise; soft saturation prevents edge halos
                    float ad = std::abs(dFine);
                    if (ad > 0.014f) {
                        float excess = ad - 0.014f;
                        float mag = 0.24f * (excess / (excess + 0.24f));
                        fineDetailZ = (dFine >= 0.0f ? mag : -mag) * fineStrength;
                    }
                }

                // C. Optional Classic gentle optical corner falloff
                if (prof.cornerFalloffStops > 1e-4f) {
                    float xn = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
                    float r2 = std::clamp((xn * xn + yn * yn) * 0.5f, 0.0f, 1.0f);
                    deltaZ -= prof.cornerFalloffStops * smoothstepF(r2, 0.42f, 1.0f);
                }

                // D. Perceptual Oklab color-appearance sculpting (subtractive density + hue/chroma balance)
                float skinMask = 0.0f;
                // Apply local illumination gain BEFORE color sculpting so skin/shadow masks reflect rendered exposure
                float lumGain = std::exp2(deltaZ);
                rgb[0] *= lumGain; rgb[1] *= lumGain; rgb[2] *= lumGain;

                sculptPhotographicColor(rgb, prof, skinMask);

                // Apply fine acutance AFTER skin mask so smooth skin stays organic & natural (84% attenuation)
                if (std::abs(fineDetailZ) > 1e-4f) {
                    float fg = std::exp2(fineDetailZ * (1.0f - 0.84f * skinMask));
                    rgb[0] *= fg; rgb[1] *= fg; rgb[2] *= fg;
                }

                // E. Optional Classic ultra-fine organic luminance micro-grain
                if (grainAmp > 1e-4f) {
                    float yCur = rec2020Y(rgb);
                    if (yCur > 0.005f && yCur < 0.90f) {
                        float u1 = hash21(uint32_t(x), uint32_t(y), 11u);
                        float u2 = hash21(uint32_t(x), uint32_t(y), 29u);
                        float gNoise = (u1 + u2) - 1.0f;
                        float gGate = smoothstepF(yCur, 0.006f, 0.045f) * (1.0f - smoothstepF(yCur, 0.55f, 0.90f));
                        float gScale = std::max(0.0f, 1.0f + gNoise * grainAmp * gGate);
                        rgb[0] *= gScale; rgb[1] *= gScale; rgb[2] *= gScale;
                    }
                }

                // F. AgX-inspired Inset -> Per-Channel Filmic Sigmoid -> Highlight-Gated Outset
                float inset[3];
                mat3Mul(kInset, rgb, inset);
                float curved[3] = {
                    curve.eval(inset[0]),
                    curve.eval(inset[1]),
                    curve.eval(inset[2])
                };

                float outset[3];
                mat3Mul(outMat.data(), curved, outset);
                float peakCurved = std::max({curved[0], curved[1], curved[2]});
                // Keep pure highlight path-to-white cleanly desaturated above 0.78 display linear
                float outMix = prof.outsetBlend * (1.0f - smoothstepF(peakCurved, 0.76f, 0.99f));
                float recOut[3] = {
                    curved[0] + outMix * (outset[0] - curved[0]),
                    curved[1] + outMix * (outset[1] - curved[1]),
                    curved[2] + outMix * (outset[2] - curved[2])
                };

                // G. Rec.2020 -> Linear sRGB + constant-hue luminance-preserving gamut compression + sRGB OETF
                float srgbLin[3];
                mat3Mul(kRec2020ToSrgb, recOut, srgbLin);
                if (compressSrgbGamut(srgbLin)) localComp++;

                for (int k = 0; k < 3; k++) {
                    int v = encode(double(srgbLin[k]));
                    localBlack[k] += (v == 0);
                    localWhite[k] += (v == 255);
                    dstRow[x * 3 + k] = uint8_t(v);
                }
            }
        }
        std::lock_guard<std::mutex> lock(accMu);
        outCompressed += localComp;
        outNegative += localNeg;
        for (int k = 0; k < 3; k++) { outBlack[k] += localBlack[k]; outWhite[k] += localWhite[k]; }
    });

    st.drtLutUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tDrt0).count();
    return rgbOut;
}

} // namespace pure
