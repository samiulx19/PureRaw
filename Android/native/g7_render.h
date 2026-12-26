#pragma once
// Clean-room Apache-2.0 PureRAW G7 Adaptive Photographic Foundation (Experimental).
//
// Strictly separated 5-stage scene-referred architecture in Linear Rec.2020 D65:
//   Stage 1: Sensor calibration & computational RAW fusion (upstream; fused.dng untouched)
//   Stage 2: Scene & subject analysis (log-luminance distribution, sky/subject confidence priors,
//            calibrated NoiseProfile shadow SNR, dual Gray-Pixel + 1st-order Grey-Edge illuminant)
//   Stage 3: Adaptive photographic correction (subject- & highlight-aware exposure placement,
//            single-pass 1/4-res Fast Guided Filter illumination/detail, SNR-gated local contrast)
//   Stage 4: Parameterized creative style layer (G7StyleParams: Natural priority; Classic/Street/Mono ready)
//   Stage 5: Single display-referred output transform (AgX inset/sigmoid/outset + constant-hue
//            sRGB gamut compression + sRGB OETF + ISO 21496-1 SDR/HDR gain-map headroom telemetry)
//
// Preserves G6 (photo_render.h) completely unchanged as comparison baseline.
#include "photo_render.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

namespace pure {

// Stage 4: Shared parameterized creative style layer operating on the G7 photographic foundation
// strictly BEFORE the final display-referred output transform.
struct G7StyleParams {
    int styleId = 0;                 // 0 = Natural, 1 = Classic, 2 = Street, 3 = Monochrome
    float contrast = 1.195f;         // Grounded filmic Michaelis-Menten slope preserving shadow-midtone separation
    float midDisplayY = 0.198f;      // Natural display linear Y at 18% gray (~sRGB 123)
    float shadowToe = 0.0070f;       // Clean optical black flare/toe keeping true blacks grounded while opening shadow midtones
    float whiteAnchor = 4.50f;       // Spacious +2.17 EV HDR highlight latitude
    float colorDensity = 0.22f;      // Restrained Beer-Lambert optical color weight (skin-protected)
    float chromaBalance = 1.05f;     // Subtle midtone optical color separation (skin-protected)
    float warmShift = 0.0f;          // Subtle midtone warmth (0 for Natural)
    float mediumMicro = 0.14f;       // Restrained halo-free optical local contrast
    float fineAcutance = 0.115f;     // Restrained fine detail (skin/sky/spatial-noise gated, zero halos)
    float cornerFalloffStops = 0.0f; // Gentle optical falloff (0 for Natural)
    float filmGrain = 0.0f;          // Fine organic luminance grain (0 for Natural)
    float monochromeMix = 0.0f;      // 0 = full color, 1 = photographic monochrome
    float monoWeights[3] = {0.29f, 0.59f, 0.12f}; // Yellow-filtered B&W channel response
    float outsetBlend = 0.72f;       // Highlight-only purity rolloff strength (OpenDRT-style path-to-white)

    static G7StyleParams natural() {
        return G7StyleParams{};
    }

    // Foundation preset stubs (deferred for physical tuning until G7 Natural is validated)
    static G7StyleParams classic() {
        G7StyleParams p{};
        p.styleId = 1;
        p.contrast = 1.20f;
        p.midDisplayY = 0.200f;
        p.shadowToe = 0.0058f;
        p.colorDensity = 0.30f;
        p.chromaBalance = 1.05f;
        p.warmShift = 0.010f;
        p.mediumMicro = 0.20f;
        p.fineAcutance = 0.130f;
        p.cornerFalloffStops = 0.16f;
        p.filmGrain = 0.0070f;
        return p;
    }

    static G7StyleParams street() {
        G7StyleParams p{};
        p.styleId = 2;
        p.contrast = 1.26f;
        p.midDisplayY = 0.194f;
        p.shadowToe = 0.0072f;
        p.colorDensity = 0.34f;
        p.chromaBalance = 0.98f;
        p.mediumMicro = 0.23f;
        p.fineAcutance = 0.140f;
        p.cornerFalloffStops = 0.22f;
        p.filmGrain = 0.0085f;
        return p;
    }

    static G7StyleParams monochrome() {
        G7StyleParams p{};
        p.styleId = 3;
        p.contrast = 1.24f;
        p.midDisplayY = 0.198f;
        p.shadowToe = 0.0064f;
        p.colorDensity = 0.0f;
        p.chromaBalance = 1.0f;
        p.mediumMicro = 0.22f;
        p.fineAcutance = 0.135f;
        p.cornerFalloffStops = 0.18f;
        p.filmGrain = 0.0095f;
        p.monochromeMix = 1.0f;
        return p;
    }
};

// Stage 2: Inspectable scene, subject, noise, and dual-estimator illuminant telemetry.
struct G7SceneAnalysis {
    float z02 = -8.0f, z05 = -6.5f, z10 = -5.0f, z50 = -2.5f, z50Center = -2.5f, z90 = -0.3f, z98 = 0.0f, z99 = 0.2f, z995 = 0.4f;
    float drStops = 0.0f;
    float aboveWhiteFrac = 0.0f;
    float brightFrac = 0.0f;

    // Region-aware confidence priors (Camera2 face boxes when present, tightened conservative fallback otherwise)
    float skyFraction = 0.0f;
    float skyConfidence = 0.0f;
    float skyMeanZ = 0.0f;
    float subjectFraction = 0.0f;
    float subjectConfidence = 0.0f;
    float subjectMeanZ = -2.5f;
    bool faceMetadataUsed = false;
    int faceCount = 0;

    // Calibrated sensor SNR assessment
    bool calibratedNoiseUsed = false;
    float shadowSnrDb = 24.0f;
    float shadowSnrGate = 1.0f;

    // Dual-estimator Planckian-constrained illuminant / Duv tint diagnostics
    float grayPixelA = 0.0f, grayPixelB = 0.0f;
    float neutralFrac = 0.0f;
    float greyEdgeA = 0.0f, greyEdgeB = 0.0f;
    float illuminantAgreement = 0.0f;
    float illuminantConfidence = 0.0f;
    float wbTintMul[3] = {1.0f, 1.0f, 1.0f};
    bool manualWbBypass = false;

    // Future ISO 21496-1 / Ultra HDR gain-map headroom telemetry (SDR emitted in V0.12)
    float hdrHeadroomStops = 0.0f;
    bool gainMapReady = true;
    bool gainMapEmitted = false;
};

struct G7AdaptivePlan {
    float preGain = 1.0f;
    float globalLiftEv = 0.0f;
    float combinedGlobalScale = 1.0f;
    float hdrAmount = 0.0f;
    float maxShadowLiftEv = 0.0f;
    float maxHlCompressEv = 0.0f;
    float zBlack = -8.8f;
    float drContrastAdj = 0.0f;
    float medStrength = 0.0f;
    float fineStrength = 0.0f;
    float grainAmp = 0.0f;
    float effNoiseIso = 100.0f;
};

namespace g7_detail {

// Shared exact Stage 2 + Stage 3 exposure, region-confidence, and noise-SNR solver
// called identically by BOTH CPU and Vulkan GPU-resident G7 pipelines.
inline G7AdaptivePlan solveG7SceneAndExposure(
    const std::array<long long, 512>& hist,
    const std::array<double, 512>& centerHist,
    long long totalSamples,
    double centerWeightSum,
    long long aboveWhite,
    long long brightCount,
    double skyWeightSum,
    double skyZSum,
    double subjWeightSum,
    double subjZSum,
    long long upperSamples,
    const G7StyleParams& style,
    float userTrimEv,
    float effectiveISO,
    float effectiveFrames,
    float burstRecoveryEv,
    bool hasCalibratedNoise,
    float sensorNoiseS,
    float sensorNoiseO,
    G7SceneAnalysis& sa,
    ToneMetrics& tm,
    int faceCount = 0) {
    constexpr int kBins = 512;
    constexpr float kZMin = -16.0f;
    constexpr float kZMax = 4.0f;
    constexpr float kScale = float(kBins - 1) / (kZMax - kZMin);

    auto pct = [&](double frac) -> float {
        long long target = static_cast<long long>(double(totalSamples) * frac);
        long long acc = 0;
        for (int i = 0; i < kBins; i++) {
            acc += hist[i];
            if (acc >= target) return kZMin + float(i) / kScale;
        }
        return kZMax;
    };
    auto centerPct = [&](double frac) -> float {
        double target = centerWeightSum * frac;
        double acc = 0.0;
        for (int i = 0; i < kBins; i++) {
            acc += centerHist[i];
            if (acc >= target) return kZMin + float(i) / kScale;
        }
        return kZMax;
    };

    G7AdaptivePlan plan{};
    plan.preGain = std::exp2(std::clamp(burstRecoveryEv + userTrimEv, -3.5f, 3.5f));

    sa.z02 = pct(0.02);
    sa.z05 = pct(0.05);
    sa.z10 = pct(0.10);
    sa.z50 = pct(0.50);
    sa.z50Center = (centerWeightSum > 1.0) ? centerPct(0.50) : sa.z50;
    sa.z90 = pct(0.90);
    sa.z98 = pct(0.98);
    sa.z99 = pct(0.99);
    sa.z995 = pct(0.995);
    sa.drStops = std::max(0.0f, sa.z99 - sa.z10);
    sa.aboveWhiteFrac = totalSamples > 0 ? float(aboveWhite) / float(totalSamples) : 0.0f;
    sa.brightFrac = totalSamples > 0 ? float(brightCount) / float(totalSamples) : 0.0f;

    // 1. Region-aware confidence priors with Camera2 face boxes when available, conservative fallback otherwise
    sa.skyFraction = upperSamples > 0 ? float(skyWeightSum / double(upperSamples)) : 0.0f;
    sa.skyMeanZ = (skyWeightSum > 8.0) ? float(skyZSum / skyWeightSum) : sa.z90;
    sa.skyConfidence = smoothstepF(sa.skyFraction, 0.10f, 0.30f)
                     * smoothstepF(sa.skyMeanZ, -1.65f, -0.75f);

    sa.faceCount = std::clamp(faceCount, 0, 4);
    sa.faceMetadataUsed = (sa.faceCount > 0 && subjWeightSum > 4.0);
    sa.subjectFraction = (centerWeightSum > 1.0) ? float(subjWeightSum / centerWeightSum) : 0.0f;
    sa.subjectMeanZ = (subjWeightSum > 4.0) ? float(subjZSum / subjWeightSum) : sa.z50Center;
    float subjLumPlausible = smoothstepF(sa.subjectMeanZ, -6.5f, -4.8f)
                           * (1.0f - smoothstepF(sa.subjectMeanZ, -0.6f, 0.2f));
    if (sa.faceMetadataUsed) {
        // Real Camera2 detected face region: high confidence without yellow-building false positives
        float faceAreaConf = smoothstepF(float(subjWeightSum / std::max(1.0, double(totalSamples))), 0.002f, 0.015f);
        sa.subjectConfidence = std::clamp(0.45f + 0.55f * faceAreaConf, 0.0f, 1.0f) * subjLumPlausible;
    } else {
        // Conservative color-only fallback (tightened skin cone, capped at 0.55 so non-face objects cannot dominate)
        float subjPresence = smoothstepF(sa.subjectFraction, 0.020f, 0.080f)
                           * (1.0f - smoothstepF(sa.subjectFraction, 0.32f, 0.50f));
        sa.subjectConfidence = std::min(0.55f, subjPresence * subjLumPlausible);
    }

    // 2. Calibrated shadow SNR gate (prefers DNG NoiseProfile divided by effective merged frames)
    const float rawIsoSafe = std::clamp(effectiveISO > 0.0f ? effectiveISO : 100.0f, 50.0f, 25600.0f);
    const float safeEffFrames = std::max(1.0f, effectiveFrames);
    plan.effNoiseIso = rawIsoSafe / safeEffFrames;
    const bool validNoise = hasCalibratedNoise && std::isfinite(sensorNoiseS) && std::isfinite(sensorNoiseO) &&
                            sensorNoiseS > 1e-8f && sensorNoiseS < 1.0f && sensorNoiseO >= 0.0f && sensorNoiseO < 1.0f;
    sa.calibratedNoiseUsed = validNoise;
    if (validNoise) {
        // Evaluate physical signal-to-noise ratio at 10th-percentile shadow luminance
        float yShadow = std::max(0.008f, std::exp2(sa.z10) / std::max(0.25f, plan.preGain));
        float varShadow = (sensorNoiseS * yShadow + sensorNoiseO) / safeEffFrames;
        float snrLin = yShadow / std::sqrt(std::max(1e-12f, varShadow));
        sa.shadowSnrDb = 20.0f * std::log10(std::max(1e-3f, snrLin));
        // Clean shadows (>= 26 dB -> gate 1.0); noisy shadows (10 dB -> gate 0.52)
        sa.shadowSnrGate = 0.50f + 0.50f * smoothstepF(sa.shadowSnrDb, 10.0f, 26.0f);
    } else {
        sa.shadowSnrDb = std::clamp(32.0f - 3.3f * std::log2(std::max(50.0f, plan.effNoiseIso) / 50.0f), 6.0f, 34.0f);
        sa.shadowSnrGate = 1.0f - 0.45f * smoothstepF(std::log2(plan.effNoiseIso), std::log2(360.0f), std::log2(3200.0f));
    }

    // 3. Restrained, believable scene-referred exposure placement
    //    - Uses physical skyConfidence + subjectConfidence rather than rigid scene buckets.
    //    - Preserves natural outdoor overcast/daylight mood instead of brightening dark albedos.
    //    - Places underexposed portrait subjects cleanly within AgX highlight headroom.
    const float lowLightPrior = smoothstepF(std::log2(rawIsoSafe), std::log2(280.0f), std::log2(950.0f))
                              * (1.0f - 0.70f * sa.skyConfidence);
    const float outdoorPrior = (1.0f - lowLightPrior) * (0.45f + 0.55f * sa.skyConfidence);

    // Weighted key anchor: blends full-frame median, center median, and high-confidence subject key
    const float centerW = 0.24f + 0.28f * lowLightPrior;
    float baseKeyZ = (1.0f - centerW) * sa.z50 + centerW * sa.z50Center;
    const float subjPull = 0.48f * sa.subjectConfidence;
    // Ideal skin reflectance (~24-28% linear -> -2.0 EV) sits ~0.40 EV above 18% middle gray (-2.40 EV)
    const float subjEquivKeyZ = sa.subjectMeanZ - 0.38f;
    const float sceneKeyZ = (1.0f - subjPull) * baseKeyZ + subjPull * subjEquivKeyZ;

    // Natural photographic key target (~ -2.40 EV neutral; slightly grounded outdoors; gentle indoor openness)
    const float targetKeyZ = -2.40f - 0.36f * outdoorPrior + 0.22f * lowLightPrior + 0.14f * sa.subjectConfidence;
    const float midDeficit = std::max(0.0f, targetKeyZ - sceneKeyZ);

    // Highlight headroom relative to G7's spacious whiteAnchor (4.20 -> +2.07 EV)
    const float hlCeiling98 = std::log2(0.90f + 0.65f * lowLightPrior);
    const float hlHeadroom = std::min(
        std::max(0.0f, hlCeiling98 - sa.z98),
        std::max(0.0f, std::log2(2.80f) - sa.z995)
    );

    float globalLiftEv = 0.0f;
    if (midDeficit > 0.22f && hlHeadroom > 0.06f) {
        float slope = 0.62f + 0.22f * lowLightPrior + 0.08f * sa.subjectConfidence;
        float rawLift = slope * (midDeficit - 0.16f);
        float maxGlobal = (0.38f * outdoorPrior + 1.68f * (1.0f - outdoorPrior)) * sa.shadowSnrGate;
        // Faithful daylight metering on clean low-DR overcast/architectural scenes
        if (outdoorPrior > 0.60f && sa.drStops < 5.2f && sa.z50 > -3.40f && sa.subjectConfidence < 0.25f) {
            maxGlobal = std::min(maxGlobal, 0.14f);
        }
        globalLiftEv = std::clamp(std::min({rawLift, hlHeadroom + 0.10f, maxGlobal}), 0.0f, 1.65f);
    } else if (sa.z50 > -1.60f && sa.z98 > 0.20f) {
        globalLiftEv = std::clamp(-0.42f * (sa.z50 + 1.60f), -0.55f, 0.0f);
    }

    // Detect optical veiling flare / compressed lower-shadow pedestal (e.g. direct backlit
    // telephoto portrait where bright backlight lifts z05 within <2 stops of z50 and pushes
    // post-lift z05p above -5.9 EV). On such flare-veiled low-DR scenes, gently restrain
    // globalLiftEv so optical veiling haze is not amplified into milky blacks.
    const float shadowSpan = std::max(0.0f, sa.z50 - sa.z05);
    const float flareVeil = (1.0f - smoothstepF(shadowSpan, 1.50f, 2.40f))
                          * smoothstepF(sa.z05 + globalLiftEv, -6.20f, -5.50f);
    if (flareVeil > 0.05f && globalLiftEv > 0.50f && sa.drStops < 6.0f) {
        globalLiftEv *= (1.0f - 0.24f * flareVeil);
    }

    const float z05p = sa.z05 + globalLiftEv;
    const float z50p = sceneKeyZ + globalLiftEv;
    const float z99p = sa.z99 + globalLiftEv;

    // 4. Restrained black-anchored local illumination adjustment:
    //    - Strictly DORMANT on normal-DR unimodal scenes so authentic lighting direction,
    //      facial shading, and grounded blacks stay untouched.
    //    - Separates shadow-lift gating (hdrShadowAmount) from highlight-compression gating
    //      (hdrHlAmount) so bright backlit rims on low-DR flare-veiled scenes compress highlights
    //      without spuriously lifting already-elevated shadows.
    //    - Anchors deep blacks to z05p + 0.48 EV, allowing zBlack to follow ultra-dark backlit
    //      scenes (z50p < -5.2 EV) down to -9.8 EV instead of clamping above the scene median.
    float hdrFromDr = smoothstepF(sa.drStops, 5.5f, 8.2f);
    float hdrFromClip = smoothstepF(sa.aboveWhiteFrac, 0.008f, 0.050f);
    float residualDeficit = std::max(0.0f, (targetKeyZ - 0.18f) - z50p);
    bool hlLimited = (hlHeadroom + 0.15f < midDeficit);
    float hdrFromBacklit = (sa.drStops > 5.8f && hlLimited)
                         ? smoothstepF(residualDeficit, 0.65f, 1.75f) : 0.0f;
    float bimodalGap = std::max(0.0f, sa.z90 - sa.z50);
    float hdrFromBimodal = smoothstepF(bimodalGap, 1.65f, 2.85f)
                         * smoothstepF(sa.drStops, 4.9f, 6.2f) * 0.68f;
    float hdrShadowAmount = std::max({hdrFromDr, hdrFromBacklit, hdrFromBimodal}) * (1.0f - flareVeil);
    float hdrHlAmount = std::max({hdrShadowAmount, hdrFromClip});
    float hdrAmount = std::max(hdrShadowAmount, hdrHlAmount);

    float maxShadowLiftEv = 0.0f;
    float maxHlCompressEv = 0.0f;
    if (hdrShadowAmount >= 0.05f) {
        float shadowDeficit = std::clamp((-2.35f) - z50p, 0.0f, 5.5f);
        // On extreme-DR highlight-pinned scenes (e.g. >9-stop backlit interior where gLift=0 and
        // z50p < -5.5 EV, with clean fused shadow SNR), expand shadowCap smoothly above 0.96 EV
        // without changing normal or moderate-DR scenes (drStops <= 8.2 or z50p >= -5.2).
        float extremeDrBoost = smoothstepF(sa.drStops, 8.2f, 10.2f)
                             * smoothstepF(-z50p, 5.2f, 7.2f)
                             * (1.0f - smoothstepF(globalLiftEv, 0.10f, 0.55f))
                             * (1.0f - sa.skyConfidence);
        float shadowCap = ((sa.drStops > 7.5f) ? 0.96f : 0.78f) + 0.80f * extremeDrBoost;
        // Keep bright-sky outdoor foreground blacks deep & believable (strictly prevents gray HDR look)
        shadowCap *= (1.0f - 0.45f * sa.skyConfidence);
        // Once indoor portraits are properly exposed via globalLiftEv, avoid flattening shadow contour
        shadowCap *= (1.0f - 0.42f * lowLightPrior * smoothstepF(globalLiftEv, 0.60f, 1.25f));
        maxShadowLiftEv = hdrShadowAmount * sa.shadowSnrGate * std::min(shadowCap, 0.52f * shadowDeficit);
    }
    if (hdrHlAmount >= 0.05f) {
        float hlExcess = std::clamp(z99p - std::log2(1.00f), 0.0f, 3.5f);
        maxHlCompressEv = hdrHlAmount * std::min(1.05f, 0.45f * hlExcess);
    }

    // Track future ISO 21496-1 SDR/HDR gain-map headroom above display white (1.0 linear)
    sa.hdrHeadroomStops = std::clamp(sa.z995 + globalLiftEv - maxHlCompressEv * 0.5f, 0.0f, 3.5f);

    plan.globalLiftEv = globalLiftEv;
    plan.combinedGlobalScale = plan.preGain * std::exp2(globalLiftEv);
    plan.hdrAmount = hdrAmount;
    plan.maxShadowLiftEv = maxShadowLiftEv;
    plan.maxHlCompressEv = maxHlCompressEv;
    // Anchor deep shadows at 5th percentile (+0.48 EV margin), keeping -6.7 EV floor on normal scenes
    // while allowing ultra-dark backlit scenes (z50p < -4.7 EV) to track their true black floor down to -9.8 EV.
    float dynamicBlackFloor = std::max(-9.8f, std::min(-6.7f, z50p - 2.0f));
    plan.zBlack = std::max(z05p + 0.48f, dynamicBlackFloor);
    plan.drContrastAdj = (sa.drStops < 4.5f) ? (0.030f * smoothstepF(4.5f - sa.drStops, 0.0f, 2.0f))
                       : (-0.045f * smoothstepF(sa.drStops, 6.4f, 9.2f));

    // SNR-scaled restrained optical local contrast & fine acutance
    const float microSnr = std::clamp(0.35f + 0.65f * sa.shadowSnrGate, 0.35f, 1.0f);
    plan.medStrength = style.mediumMicro * microSnr;
    plan.fineStrength = style.fineAcutance * microSnr;
    plan.grainAmp = style.filmGrain * (0.65f + 0.35f * microSnr);

    // Populate shared ToneMetrics for consistent telemetry reporting
    tm.z10 = sa.z10;
    tm.z50 = sa.z50;
    tm.z99 = sa.z99;
    tm.drStops = sa.drStops;
    tm.hdrAmount = hdrAmount;
    tm.globalLiftEv = globalLiftEv;
    tm.shadowLiftEv = maxShadowLiftEv;
    tm.highlightCompressEv = maxHlCompressEv;
    tm.burstRecoveryEv = burstRecoveryEv;
    tm.applied = (std::abs(globalLiftEv) >= 0.05f || maxShadowLiftEv >= 0.05f || maxHlCompressEv >= 0.05f);
    return plan;
}

// Shared Stage 2 Dual-Estimator Planckian-Constrained Illuminant & Duv Tint Solver.
// Combines:
//   1. Weighted Gray-Pixel neutral cluster median (C < 0.045, Y in [0.07, 0.90])
//   2. 1st-Order Chromatic Grey-Edge transition estimate (discounts uniform painted walls!)
// Applies a strictly bounded, luminance-preserving von Kries tint adjustment ONLY when
// off-Planckian Duv drift is corroborated with high confidence — never a global magenta filter
// and never erasing intentional warm/cool natural illumination.
inline void solveG7Illuminant(
    std::vector<float>& neutA,
    std::vector<float>& neutB,
    long long validYCount,
    double edgeSumA,
    double edgeSumB,
    double edgeWeightSum,
    G7SceneAnalysis& sa,
    float effectiveISO = 100.0f) {
    sa.wbTintMul[0] = sa.wbTintMul[1] = sa.wbTintMul[2] = 1.0f;
    sa.neutralFrac = validYCount >= 32 ? (float(neutA.size()) / float(validYCount)) : 0.0f;
    sa.grayPixelA = sa.grayPixelB = 0.0f;
    sa.greyEdgeA = (edgeWeightSum >= 8.0) ? float(edgeSumA / edgeWeightSum) : 0.0f;
    sa.greyEdgeB = (edgeWeightSum >= 8.0) ? float(edgeSumB / edgeWeightSum) : 0.0f;
    sa.illuminantAgreement = 0.0f;
    sa.illuminantConfidence = 0.0f;

    // Relax neutralFrac ramp strictly under indoor high-ISO conditions (ISO >= 800, no sky)
    // so tight indoor portraits with colored clothing/walls keep reliable tint estimation while
    // outdoor low-ISO portraits in front of green foliage remain strictly protected.
    const float indoorW = smoothstepF(effectiveISO, 600.0f, 1200.0f)
                        * (1.0f - smoothstepF(sa.skyConfidence, 0.05f, 0.25f));
    const float nMin = 0.08f - 0.035f * indoorW;
    const float nHi  = 0.20f - 0.080f * indoorW;
    if (sa.neutralFrac < nMin || neutA.size() < 32) return;

    size_t midIdx = neutA.size() / 2;
    std::nth_element(neutA.begin(), neutA.begin() + midIdx, neutA.end());
    std::nth_element(neutB.begin(), neutB.begin() + midIdx, neutB.end());
    const float gpA = neutA[midIdx];
    const float gpB = neutB[midIdx];
    sa.grayPixelA = gpA;
    sa.grayPixelB = gpB;

    // Cross-validate Gray-Pixel against coherent-sign box-smoothed Grey-Edge using a
    // continuous C1 ramp across geA = 0 (eliminating any step discontinuity near zero):
    // - Same-sign corroboration (s > 0): smoothly ramps from 0.62 at s=0 up to 1.00.
    // - Opposing edge sign (s < 0, e.g. outdoor daylight): smoothly declines from 0.62 down to 0.12.
    float agreement = 0.55f;
    float estA = gpA;
    if (edgeWeightSum >= 16.0 && std::abs(gpA) > 1e-5f) {
        const float geA = sa.greyEdgeA;
        const float sgn = (gpA > 0.0f) ? 1.0f : -1.0f;
        const float s = geA * sgn;
        if (s >= 0.0f) {
            float ref = std::max(0.0025f, 0.35f * std::abs(gpA));
            float u = std::clamp(s / ref, 0.0f, 1.0f);
            agreement = 0.62f + 0.38f * u * (2.0f - u);
            estA = 0.88f * gpA + 0.12f * geA;
        } else {
            float opp = -s;
            agreement = 0.62f - 0.50f * smoothstepF(opp, 0.0f, 0.0038f);
            float wGe = 0.12f + 0.08f * smoothstepF(opp, 0.0015f, 0.0040f);
            estA = (1.0f - wGe) * gpA + wGe * geA;
        }
    }
    sa.illuminantAgreement = agreement;

    // Evaluate off-Planckian Duv deviation (Oklab `a` axis, independent of CCT).
    // Threshold at -0.0052 keeps daylight/foggy outdoor scenes completely untouched ([1, 1, 1]).
    const float nfConf = smoothstepF(sa.neutralFrac, nMin, nHi);
    float corrA = 0.0f;
    float corrB = 0.0f;
    if (estA < -0.0052f) {
        float conf = smoothstepF(-estA, 0.0052f, 0.0095f) * nfConf * agreement;
        sa.illuminantConfidence = conf;
        // Restrained 72% pull toward neutral (+0.0005), leaving green walls recognizably green
        corrA = std::clamp((0.0005f - estA) * 0.72f, 0.0f, 0.021f) * conf;
        if (gpB < 0.0020f) {
            corrB = std::clamp((0.0030f - gpB) * 0.40f, 0.0f, 0.009f) * conf;
        }
    } else if (estA > 0.0085f) {
        float conf = smoothstepF(estA, 0.0085f, 0.0145f)
                   * smoothstepF(sa.neutralFrac, 0.12f, 0.24f)
                   * agreement;
        sa.illuminantConfidence = conf;
        corrA = -std::clamp((estA - 0.0020f) * 0.55f, 0.0f, 0.012f) * conf;
    }

    // Gentle bounded b-axis partial adaptation strictly when BOTH Gray-Pixel and Grey-Edge
    // strongly agree on excess indoor yellow-warm drift (> +0.016 Oklab b), leaving warm room
    // ambiance (+0.008) intact and never triggering outdoors or on already-neutral indoor shots.
    if (indoorW > 0.10f && gpB > 0.016f && sa.greyEdgeB > 0.016f && edgeWeightSum >= 16.0) {
        float bMin = std::min(gpB, sa.greyEdgeB);
        float bConf = smoothstepF(bMin, 0.016f, 0.028f) * nfConf * indoorW;
        corrB -= std::clamp((bMin - 0.008f) * 0.38f, 0.0f, 0.011f) * bConf;
    }

    if (std::abs(corrA) > 1e-4f || std::abs(corrB) > 1e-4f) {
        float refLab[3] = {0.65f, corrA, corrB};
        float refRgb[3];
        oklabToRec2020(refLab, refRgb);
        float yRef = rec2020Y(refRgb);
        if (yRef > 1e-4f && refRgb[0] > 0.0f && refRgb[1] > 0.0f && refRgb[2] > 0.0f) {
            sa.wbTintMul[0] = std::clamp(refRgb[0] / yRef, 0.86f, 1.18f);
            sa.wbTintMul[1] = std::clamp(refRgb[1] / yRef, 0.86f, 1.14f);
            sa.wbTintMul[2] = std::clamp(refRgb[2] / yRef, 0.84f, 1.18f);
        }
    }
}

// Stage 4: Clean, restrained perceptual color appearance in Oklab (Linear Rec.2020 D65).
// Strictly invariant on neutrals (C == 0 -> zero shift), zero arbitrary foliage/wood hue hacks
// in G7 Natural, pure Beer-Lambert optical color density with skin protection, and monochrome mixer.
inline void applyG7CreativeColor(float rgb[3], const G7StyleParams& style, float& outSkinMask) {
    float yLin = rec2020Y(rgb);
    outSkinMask = 0.0f;
    if (yLin <= 1e-6f) return;

    // Optional photographic monochrome channel mixer (G7 Monochrome style)
    if (style.monochromeMix > 1e-4f) {
        float mono = std::max(0.0f, style.monoWeights[0] * rgb[0] +
                                    style.monoWeights[1] * rgb[1] +
                                    style.monoWeights[2] * rgb[2]);
        float m = std::clamp(style.monochromeMix, 0.0f, 1.0f);
        rgb[0] = rgb[0] + m * (mono - rgb[0]);
        rgb[1] = rgb[1] + m * (mono - rgb[1]);
        rgb[2] = rgb[2] + m * (mono - rgb[2]);
        if (m >= 0.999f) return;
    }

    float lab[3];
    rec2020ToOklab(rgb, lab);
    float L = lab[0], a = lab[1], b = lab[2];
    float c2 = a * a + b * b;
    if (c2 < 1e-10f) return;
    float C = std::sqrt(c2);
    float invC = 1.0f / C;
    float ua = a * invC, ub = b * invC;

    // Skin protection mask (Oklab warm-peach cone, mid-luminance, moderate chroma)
    float wSkin = g6_detail::fastHueWeight(ua, ub, 0.6372f, 0.7707f, 0.71f)
                * smoothstepF(C, 0.018f, 0.052f)
                * (1.0f - smoothstepF(C, 0.135f, 0.225f))
                * smoothstepF(yLin, 0.020f, 0.085f) * (1.0f - smoothstepF(yLin, 0.68f, 1.50f));
    outSkinMask = wSkin;

    // Clean luminance-dependent chroma stability (restrains noisy deep blacks & chalky bright peaks)
    float midGate = smoothstepF(yLin, 0.016f, 0.095f) * (1.0f - smoothstepF(yLin, 0.80f, 2.40f));
    float shadowDesat = 1.0f - 0.16f * (1.0f - smoothstepF(yLin, 0.004f, 0.030f));
    float hiDesat = 1.0f - 0.20f * smoothstepF(yLin, 1.00f, 3.50f);
    float chromaMul = (1.0f + (style.chromaBalance - 1.0f) * midGate * (1.0f - 0.70f * wSkin))
                    * shadowDesat * hiDesat;
    a *= chromaMul;
    b *= chromaMul;

    // Optional style warmth (0.0 for G7 Natural)
    if (std::abs(style.warmShift) > 1e-4f) {
        float warmGate = smoothstepF(yLin, 0.025f, 0.14f) * (1.0f - smoothstepF(yLin, 0.55f, 1.35f));
        a += style.warmShift * 0.20f * warmGate;
        b += style.warmShift * 0.52f * warmGate;
    }

    // Restrained Beer-Lambert optical color density (protects skin luminosity cleanly)
    if (style.colorDensity > 1e-4f) {
        float cNew = std::hypot(a, b);
        float densityZone = smoothstepF(yLin, 0.022f, 0.12f) * (1.0f - smoothstepF(yLin, 0.85f, 2.50f));
        float skinProtect = 1.0f - 0.85f * wSkin;
        float densityDrop = style.colorDensity * skinProtect * densityZone * std::min(cNew * cNew * 11.0f, 0.18f);
        L *= std::clamp(1.0f - densityDrop, 0.86f, 1.0f);
    }

    float modLab[3] = {L, a, b};
    oklabToRec2020(modLab, rgb);
    softRolloffNegative(rgb);
}

} // namespace g7_detail

// CPU Reference implementation of PureRAW G7 Adaptive Photographic Foundation (Stages 2–5).
inline std::vector<uint8_t> renderPhotographicG7(
    std::vector<float>& work, int w, int h,
    const G7StyleParams& style,
    float userTrimEv,
    float effectiveISO,
    float effectiveFrames,
    float burstRecoveryEv,
    bool hasCalibratedNoise,
    float sensorNoiseS,
    float sensorNoiseO,
    int step,
    const std::atomic_bool& stop,
    StageTimings& st,
    ToneMetrics& tm,
    G7SceneAnalysis& sa,
    int& outCompressed,
    int& outNegative,
    int outBlack[3],
    int outWhite[3],
    const float* spatialScale = nullptr, int spW = 0, int spH = 0,
    int faceCount = 0, const std::array<std::array<float, 4>, 4>* faceBoxes = nullptr,
    bool manualWb = false) {
    using Clock = std::chrono::steady_clock;
    using namespace g6_detail;
    using namespace g7_detail;

    auto tTone0 = Clock::now();
    tm = ToneMetrics{};
    sa = G7SceneAnalysis{};

    const size_t totalPx = size_t(w) * h;
    std::vector<uint8_t> rgbOut(totalPx * 3);
    if (w < 4 || h < 4) return rgbOut;

    const float preGain = std::exp2(std::clamp(burstRecoveryEv + userTrimEv, -3.5f, 3.5f));

    // --- Stage 2A: Global, Center-Weighted & Region-Confidence (Sky + Subject) Analysis ---
    constexpr int kBins = 512;
    constexpr float kZMin = -16.0f;
    constexpr float kZMax = 4.0f;
    constexpr float kScale = float(kBins - 1) / (kZMax - kZMin);
    std::array<long long, kBins> hist{};
    std::array<double, kBins> centerHist{};
    long long totalSamples = 0, aboveWhite = 0, brightCount = 0, upperSamples = 0;
    double centerWeightSum = 0.0, skyWeightSum = 0.0, skyZSum = 0.0, subjWeightSum = 0.0, subjZSum = 0.0;
    const int stride = (step == 1) ? 2 : 1;

    for (int y = 0; y < h; y += stride) {
        const float* row = work.data() + size_t(y) * w * 3;
        const float yFrac = (float(y) + 0.5f) / float(h);
        const float ny = (yFrac - 0.5f) * 2.0f;
        const float wy = std::max(0.0f, 1.0f - ny * ny);
        const bool inUpper = (yFrac < 0.48f);

        for (int x = 0; x < w; x += stride) {
            const float* sp = row + x * 3;
            float rgb[3] = {sp[0] * preGain, sp[1] * preGain, sp[2] * preGain};
            float yLin = rec2020Y(rgb);
            if (yLin > 1.0f) aboveWhite++;
            if (yLin > 0.52f) brightCount++;
            float z = std::log2(std::max(yLin, 1.5258789e-5f));
            int b = std::clamp(int((z - kZMin) * kScale + 0.5f), 0, kBins - 1);
            hist[b]++;
            totalSamples++;

            const float nx = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
            const float wC = wy * std::max(0.0f, 1.0f - nx * nx);
            if (wC > 0.05f) {
                centerHist[b] += double(wC);
                centerWeightSum += double(wC);
            }

            if (inUpper) {
                upperSamples++;
                // Sky prior: upper-half bright neutral-to-cool-blue smooth gradient pixels
                if (yLin > 0.30f) {
                    float lab[3];
                    rec2020ToOklab(rgb, lab);
                    float C = std::hypot(lab[1], lab[2]);
                    // Overcast neutral/foggy sky (C < 0.038) OR blue-cyan sky (b < 0.01 && a < 0.025)
                    float skyLike = (C < 0.038f) ? 1.0f
                                  : ((lab[2] < 0.010f && lab[1] < 0.025f && C < 0.16f) ? 1.0f : 0.0f);
                    if (skyLike > 0.5f) {
                        float wSky = smoothstepF(yLin, 0.30f, 0.55f);
                        skyWeightSum += double(wSky);
                        skyZSum += double(wSky * z);
                    }
                }
            }

            // Subject prior: use Camera2 detected face boxes when present, else tightened conservative skin cone
            if (faceCount > 0 && faceBoxes != nullptr) {
                if (yLin > 0.010f && yLin < 1.20f) {
                    const float xFrac = (float(x) + 0.5f) / float(w);
                    float bestFw = 0.0f;
                    int nF = std::min(faceCount, 4);
                    for (int fi = 0; fi < nF; fi++) {
                        const auto& fb = (*faceBoxes)[fi];
                        if (xFrac >= fb[0] && xFrac <= fb[2] && yFrac >= fb[1] && yFrac <= fb[3]) {
                            float cx = 0.5f * (fb[0] + fb[2]);
                            float cy = 0.5f * (fb[1] + fb[3]);
                            float rx = std::max(1e-4f, 0.5f * (fb[2] - fb[0]));
                            float ry = std::max(1e-4f, 0.5f * (fb[3] - fb[1]));
                            float dxn = (xFrac - cx) / rx;
                            float dyn = (yFrac - cy) / ry;
                            float fw = std::clamp(1.15f - 0.55f * (dxn * dxn + dyn * dyn), 0.25f, 1.0f);
                            if (fw > bestFw) bestFw = fw;
                        }
                    }
                    if (bestFw > 0.05f) {
                        subjWeightSum += double(bestFw);
                        subjZSum += double(bestFw * z);
                    }
                }
            } else if (wC > 0.24f && yLin > 0.015f && yLin < 0.85f) {
                float lab[3];
                rec2020ToOklab(rgb, lab);
                float C = std::hypot(lab[1], lab[2]);
                if (C > 0.022f && C < 0.145f) {
                    float invC = 1.0f / C;
                    // Tightened human skin hue cone (~48 deg +-24 deg) rejects yellow buildings (~85 deg)
                    float wSkin = fastHueWeight(lab[1] * invC, lab[2] * invC, 0.6691f, 0.7431f, 0.91f)
                                * smoothstepF(C, 0.022f, 0.048f)
                                * (1.0f - smoothstepF(C, 0.105f, 0.145f));
                    if (wSkin > 0.05f) {
                        float ws = wC * wSkin;
                        subjWeightSum += double(ws);
                        subjZSum += double(ws * z);
                    }
                }
            }
        }
    }

    const G7AdaptivePlan plan = solveG7SceneAndExposure(
        hist, centerHist, totalSamples, centerWeightSum, aboveWhite, brightCount,
        skyWeightSum, skyZSum, subjWeightSum, subjZSum, upperSamples,
        style, userTrimEv, effectiveISO, effectiveFrames, burstRecoveryEv,
        hasCalibratedNoise, sensorNoiseS, sensorNoiseO, sa, tm,
        (faceCount > 0 && faceBoxes != nullptr) ? faceCount : 0
    );

    // --- Stage 2B: Dual-Estimator Planckian-Constrained Illuminant Analysis (Gray-Pixel + Noise-Free Coherent Grey-Edge) ---
    // Bypassed when explicit Manual White Balance (or non-Auto WB preset) is active so automatic
    // illuminant/tint adaptation never overrides the user's selected illuminant.
    if (manualWb) {
        sa.manualWbBypass = true;
        sa.illuminantAgreement = 0.0f;
        sa.illuminantConfidence = 0.0f;
        sa.wbTintMul[0] = 1.0f;
        sa.wbTintMul[1] = 1.0f;
        sa.wbTintMul[2] = 1.0f;
    } else {
        const int wbStride = (step == 1) ? std::clamp(std::min(w, h) / 256, 1, 8) : 2;
        std::vector<float> neutA, neutB;
        neutA.reserve(size_t((h / wbStride + 1) * (w / wbStride + 1) / 2));
        neutB.reserve(neutA.capacity());
        long long validYCount = 0;
        double edgeSumA = 0.0, edgeSumB = 0.0, edgeWeightSum = 0.0;

        auto box2x2 = [&](int bx, int by, float outRgb[3]) {
            int bx1 = std::min(w - 1, bx + 1);
            int by1 = std::min(h - 1, by + 1);
            const float* r0 = work.data() + size_t(by) * w * 3;
            const float* r1 = work.data() + size_t(by1) * w * 3;
            const float s = 0.25f * plan.combinedGlobalScale;
            for (int c = 0; c < 3; c++) {
                outRgb[c] = (r0[bx * 3 + c] + r0[bx1 * 3 + c] + r1[bx * 3 + c] + r1[bx1 * 3 + c]) * s;
            }
        };
        auto accumCoherentEdge = [&](const float aRgb[3], const float bRgb[3], float yRef) {
            float d[3] = {bRgb[0] - aRgb[0], bRgb[1] - aRgb[1], bRgb[2] - aRgb[2]};
            float dY = rec2020Y(d);
            float adY = std::abs(dY);
            float relEdge = adY / std::max(0.05f, yRef);
            if (adY < 0.014f || adY > 0.65f || relEdge < 0.06f) return;
            float sgn = (dY >= 0.0f) ? 1.0f : -1.0f;
            float ds[3] = {d[0] * sgn, d[1] * sgn, d[2] * sgn};
            // Coherent luminance step: all 3 channels rise together -> rejects noise rectification & colored borders!
            if (ds[0] <= 0.004f || ds[1] <= 0.004f || ds[2] <= 0.004f) return;
            float inv = 0.25f / adY;
            float eRgb[3] = {ds[0] * inv, ds[1] * inv, ds[2] * inv};
            float eLab[3];
            rec2020ToOklab(eRgb, eLab);
            if (eLab[1] * eLab[1] + eLab[2] * eLab[2] < 0.075f * 0.075f) {
                float ew = smoothstepF(relEdge, 0.06f, 0.26f);
                edgeSumA += double(ew * eLab[1]);
                edgeSumB += double(ew * eLab[2]);
                edgeWeightSum += double(ew);
            }
        };

        for (int y = 0; y < h; y += wbStride) {
            for (int x = 0; x < w; x += wbStride) {
                float rgb[3];
                box2x2(x, y, rgb);
                float yLin = rec2020Y(rgb);
                if (yLin >= 0.07f && yLin <= 0.90f) {
                    validYCount++;
                    float lab[3];
                    rec2020ToOklab(rgb, lab);
                    if (lab[1] * lab[1] + lab[2] * lab[2] < 0.045f * 0.045f) {
                        neutA.push_back(lab[1]);
                        neutB.push_back(lab[2]);
                    }
                }
                if (yLin >= 0.04f && yLin <= 0.92f) {
                    if (x + wbStride < w) {
                        float rgbR[3];
                        box2x2(x + wbStride, y, rgbR);
                        float yR = rec2020Y(rgbR);
                        if (yR >= 0.04f && yR <= 0.92f) accumCoherentEdge(rgb, rgbR, 0.5f * (yLin + yR));
                    }
                    if (y + wbStride < h) {
                        float rgbD[3];
                        box2x2(x, y + wbStride, rgbD);
                        float yD = rec2020Y(rgbD);
                        if (yD >= 0.04f && yD <= 0.92f) accumCoherentEdge(rgb, rgbD, 0.5f * (yLin + yD));
                    }
                }
            }
        }
        solveG7Illuminant(neutA, neutB, validYCount, edgeSumA, edgeSumB, edgeWeightSum, sa, effectiveISO);
    }

    // --- Stage 3A: Single-Pass 1/4-Res Fast Guided Filter Illumination/Detail Decomposition ---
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
                            sumY += std::max(0.0f, rec2020Y(row + xx * 3)) * plan.combinedGlobalScale;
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

    // --- Stages 3B + 4 + 5: Local Illumination, Creative Style, Single Display Output Transform ---
    auto tDrt0 = Clock::now();
    FilmicCurve curve;
    curve.init(style.contrast + plan.drContrastAdj, style.midDisplayY, style.shadowToe, style.whiteAnchor);

    const float zMid = std::log2(0.32f);
    const float zHlStart = std::log2(0.65f);
    const float zHlFull = std::log2(3.60f);
    const float scaleX = float(sw) / float(w);
    const float scaleY = float(sh) / float(h);
    const float medStrength = (step == 1) ? plan.medStrength : 0.0f;
    const float fineStrength = (step == 1) ? plan.fineStrength : 0.0f;
    const float grainAmp = (step == 1) ? plan.grainAmp : 0.0f;

    std::mutex accMu;
    parallelFor(h, [&](int y0, int y1) {
        int localComp = 0, localNeg = 0, localBlack[3]{}, localWhite[3]{};
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            const float* srcRow = work.data() + size_t(y) * w * 3;
            uint8_t* dstRow = rgbOut.data() + size_t(y) * w * 3;
            const float yn = ((float(y) + 0.5f) / float(h) - 0.5f) * 2.0f;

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
            const float* rowUp = (fineStrength > 1e-4f) ? (work.data() + size_t(std::max(0, y - 1)) * w * 3) : nullptr;
            const float* rowDn = (fineStrength > 1e-4f) ? (work.data() + size_t(std::min(h - 1, y + 1)) * w * 3) : nullptr;

            for (int x = 0; x < w; x++) {
                const float* sp = srcRow + x * 3;
                float rgb[3] = {
                    sp[0] * plan.combinedGlobalScale * sa.wbTintMul[0],
                    sp[1] * plan.combinedGlobalScale * sa.wbTintMul[1],
                    sp[2] * plan.combinedGlobalScale * sa.wbTintMul[2]
                };
                softRolloffNegative(rgb);
                float yLin = rec2020Y(rgb);
                if (yLin <= 1e-7f) {
                    localNeg++;
                    dstRow[x * 3] = dstRow[x * 3 + 1] = dstRow[x * 3 + 2] = 0;
                    localBlack[0]++; localBlack[1]++; localBlack[2]++;
                    continue;
                }

                // Stage 3B: Guided local illumination + restrained medium optical contrast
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

                    if (plan.maxShadowLiftEv > 1e-4f && baseZ < zMid) {
                        // Grounded black-floor shadow-midtone opening (0.00 lift at or below 5th-percentile blacks)
                        float sW = smoothstepF(zMid - baseZ, 0.0f, 1.90f)
                                 * smoothstepF(baseZ, plan.zBlack, plan.zBlack + 1.90f);
                        deltaZ += plan.maxShadowLiftEv * sW;
                    }
                    if (plan.maxHlCompressEv > 1e-4f && baseZ > zHlStart) {
                        float hW = smoothstepF(baseZ, zHlStart, zHlFull);
                        deltaZ -= plan.maxHlCompressEv * hW;
                    }
                    if (medStrength > 1e-4f) {
                        float mGate = smoothstepF(yLin, 0.010f, 0.050f) * (1.0f - smoothstepF(yLin, 0.95f, 2.50f));
                        deltaZ += medStrength * mGate * std::clamp(detailZ, -0.45f, 0.45f);
                    }
                }

                // Restrained 3x3 isotropic fine optical acutance (higher noise coring = zero halo/crunch)
                float fineDetailZ = 0.0f;
                if (fineStrength > 1e-4f && yLin > 0.012f && yLin < 1.35f) {
                    int xm = std::max(0, x - 1), xp = std::min(w - 1, x + 1);
                    float yUL = std::max(0.0f, rec2020Y(rowUp  + xm * 3) * plan.combinedGlobalScale);
                    float yU  = std::max(0.0f, rec2020Y(rowUp  + x  * 3) * plan.combinedGlobalScale);
                    float yUR = std::max(0.0f, rec2020Y(rowUp  + xp * 3) * plan.combinedGlobalScale);
                    float yL  = std::max(0.0f, rec2020Y(srcRow + xm * 3) * plan.combinedGlobalScale);
                    float yR  = std::max(0.0f, rec2020Y(srcRow + xp * 3) * plan.combinedGlobalScale);
                    float yDL = std::max(0.0f, rec2020Y(rowDn  + xm * 3) * plan.combinedGlobalScale);
                    float yD  = std::max(0.0f, rec2020Y(rowDn  + x  * 3) * plan.combinedGlobalScale);
                    float yDR = std::max(0.0f, rec2020Y(rowDn  + xp * 3) * plan.combinedGlobalScale);
                    float yAvg = (yUL + yUR + yDL + yDR + 2.0f * (yU + yD + yL + yR) + 4.0f * yLin) * 0.0625f;
                    float dFine = std::log2(yLin + 0.004f) - std::log2(yAvg + 0.004f);
                    float ad = std::abs(dFine);
                    if (ad > 0.016f) {
                        float excess = ad - 0.016f;
                        float mag = 0.20f * (excess / (excess + 0.20f));
                        fineDetailZ = (dFine >= 0.0f ? mag : -mag) * fineStrength;
                    }
                }

                // Stage 4: Optional creative corner falloff
                if (style.cornerFalloffStops > 1e-4f) {
                    float xn = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
                    float r2 = std::clamp((xn * xn + yn * yn) * 0.5f, 0.0f, 1.0f);
                    deltaZ -= style.cornerFalloffStops * smoothstepF(r2, 0.42f, 1.0f);
                }

                float lumGain = std::exp2(deltaZ);
                rgb[0] *= lumGain; rgb[1] *= lumGain; rgb[2] *= lumGain;

                // Stage 4: Parameterized creative color appearance
                float skinMask = 0.0f;
                applyG7CreativeColor(rgb, style, skinMask);

                // Skin-, bright-sky-, & spatial-noise-protected fine optical acutance
                if (std::abs(fineDetailZ) > 1e-4f) {
                    float spAtten = 1.0f;
                    if (spatialScale && spW > 0 && spH > 0) {
                        float sfx = (float(x) + 0.5f) * (float(spW) / float(w)) - 0.5f;
                        float sfy = (float(y) + 0.5f) * (float(spH) / float(h)) - 0.5f;
                        int sx0 = std::clamp(int(std::floor(sfx)), 0, spW - 1);
                        int sy0 = std::clamp(int(std::floor(sfy)), 0, spH - 1);
                        int sx1 = std::min(spW - 1, sx0 + 1);
                        int sy1 = std::min(spH - 1, sy0 + 1);
                        float swx = std::clamp(sfx - float(sx0), 0.0f, 1.0f);
                        float swy = std::clamp(sfy - float(sy0), 0.0f, 1.0f);
                        float spN = (1.0f - swy) * ((1.0f - swx) * spatialScale[size_t(sy0) * spW + sx0] + swx * spatialScale[size_t(sy0) * spW + sx1])
                                  + swy          * ((1.0f - swx) * spatialScale[size_t(sy1) * spW + sx0] + swx * spatialScale[size_t(sy1) * spW + sx1]);
                        spAtten = 1.0f / std::clamp(spN, 1.0f, 2.2f);
                    }
                    float skySmoothAtten = smoothstepF(yLin, 0.50f, 1.10f) * 0.55f;
                    float atten = (1.0f - 0.88f * skinMask) * (1.0f - skySmoothAtten) * spAtten;
                    float fg = std::exp2(fineDetailZ * atten);
                    rgb[0] *= fg; rgb[1] *= fg; rgb[2] *= fg;
                }

                // Stage 4: Optional fine luminance grain (0 for G7 Natural)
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

                // Stage 5: Single Display-Referred Output Transform (Clean-Room OpenDRT-Inspired):
                // Achromatic weighted norm -> Michaelis-Menten curve with black flare/toe ->
                // highlight-only purity path-to-white -> hue-preserving smooth sRGB gamut compression.
                float srgbLin[3];
                if (style.monochromeMix >= 0.999f) {
                    float mOut = curve.eval(rgb[0]);
                    srgbLin[0] = srgbLin[1] = srgbLin[2] = mOut;
                } else {
                    float yScene = rec2020Y(rgb);
                    float maxScene = std::max({rgb[0], rgb[1], rgb[2]});
                    float norm = 0.78f * yScene + 0.22f * maxScene;
                    float mappedScale = (norm > 1e-6f) ? (curve.eval(norm) / norm) : 0.0f;
                    float mapped[3] = {
                        rgb[0] * mappedScale,
                        rgb[1] * mappedScale,
                        rgb[2] * mappedScale
                    };
                    // Highlight-only purity rolloff preserves full midtone/shadow optical separation
                    // while delivering smooth filmic path-to-white in bright highlights.
                    float yDisp = rec2020Y(mapped);
                    float hiPurity = 1.0f - style.outsetBlend * smoothstepF(yDisp, 0.38f, 1.02f);
                    float recOut[3] = {
                        yDisp + hiPurity * (mapped[0] - yDisp),
                        yDisp + hiPurity * (mapped[1] - yDisp),
                        yDisp + hiPurity * (mapped[2] - yDisp)
                    };

                    mat3Mul(kRec2020ToSrgb, recOut, srgbLin);
                    if (compressSrgbGamut(srgbLin)) localComp++;
                }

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
