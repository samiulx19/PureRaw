#pragma once
#include "dng.h"
namespace pure {
using V = std::array<double, 3>;
struct M {
    double a[9]{};
    V operator*(V v) const {
        V r{};
        for (int i = 0; i < 9; i++) r[i / 3] += a[i] * v[i % 3];
        return r;
    }
    M operator*(const M& b) const {
        M r;
        for (int i = 0; i < 9; i++) for (int k = 0; k < 3; k++) r.a[i] += a[i / 3 * 3 + k] * b.a[k * 3 + i % 3];
        return r;
    }
    M inverse() const {
        M m;
        for (int i = 0; i < 9; i++) {
            int x = (i / 3 + 1) % 3, y = (i % 3 + 1) % 3;
            int u = (x + 1) % 3, v = (y + 1) % 3;
            m.a[i] = a[y * 3 + x] * a[v * 3 + u] - a[y * 3 + u] * a[v * 3 + x];
        }
        double det = a[0] * m.a[0] + a[1] * m.a[3] + a[2] * m.a[6];
        check(std::isfinite(det) && std::abs(det) > 1e-10, "Singular calibration");
        for (double& d : m.a) d /= det;
        return m;
    }
};

inline M diag(V v) { return {v[0], 0, 0, 0, v[1], 0, 0, 0, v[2]}; }
inline V ratio(V a, V b) {
    for (int i = 0; i < 3; i++) {
        check(b[i] > 0 && a[i] > 0, "Invalid reference neutral");
        a[i] /= b[i];
    }
    return a;
}

constexpr V ones = {1, 1, 1}, d65 = {0.95047, 1, 1.08883}, d50 = {0.96422, 1, 0.82521};
constexpr M xyzToRGB = {3.2404542, -1.5371385, -0.4985314,
                        -0.9692660, 1.8760108, 0.0415560,
                        0.0556434, -0.2040259, 1.0572252};
constexpr M to2020 = {.627403896, .329283038, .043313066,
                      .069097289, .919540395, .011362316,
                      .016391439, .088013308, .895595253};

inline M adaptTo(V src, V dst) {
    M b = {.8951, .2664, -.1614, -.7502, 1.7135, .0367, .0389, -.0685, 1.0296};
    return b.inverse() * diag(ratio(b * dst, b * src)) * b;
}

inline M adapt(V src) { return adaptTo(src, d65); }

inline bool illuminantWhiteXYZ(int code, V& outWp) {
    switch (code) {
        case 17: outWp = {1.09850, 1.0, 0.35585}; return true; // Standard A
        case 18: outWp = {0.99072, 1.0, 0.85223}; return true; // Standard B
        case 19: outWp = {0.98074, 1.0, 1.18232}; return true; // Standard C
        case 20: outWp = {0.95682, 1.0, 0.92149}; return true; // D55
        case 21: outWp = {0.95047, 1.0, 1.08883}; return true; // D65
        case 22: outWp = {0.94972, 1.0, 1.22638}; return true; // D75
        case 23: outWp = {0.96422, 1.0, 0.82521}; return true; // D50
        default: return false;
    }
}

inline double forwardMatrixConsistencyDelta(const M& fmActual, const M& calMat, const M& cmMat, V refWp) {
    M combined = calMat * cmMat;
    V camW = combined * refWp;
    if (camW[0] <= 1e-6 || camW[1] <= 1e-6 || camW[2] <= 1e-6) return 0.0;
    M fmExpected = adaptTo(refWp, d50) * combined.inverse() * diag(camW);
    double maxDiff = 0.0;
    for (int i = 0; i < 9; i++) {
        maxDiff = std::max(maxDiff, std::abs(fmActual.a[i] - fmExpected.a[i]));
    }
    return maxDiff;
}

inline double temp(int code) {
    switch (code) {
        case 17: case 3: return 2856;  // Standard A / Tungsten
        case 24: return 3200;          // ISO Studio Tungsten
        case 15: return 3450;          // White Fluorescent (WW 3200-3700K)
        case 14: return 4200;          // Cool White Fluorescent
        case 18: return 4874;          // Standard B
        case 23: return 5003;          // D50
        case 13: return 5100;          // Day White Fluorescent
        case 1: case 4: case 9: return 5500; // Daylight / Flash / Fine weather
        case 20: return 5503;          // D55
        case 2: case 12: return 6200;  // Fluorescent / Daylight Fluorescent
        case 21: case 10: return 6504; // D65 / Cloudy
        case 19: return 6774;          // Standard C
        case 22: case 11: return 7504; // D75 / Shade
        default: return 5500;          // Safe D55 fallback for vendor/other codes (e.g. 0, 255)
    }
}

struct Color {
    M matrix;       // Raw camera RGB -> linear sRGB D65
    M wbMatrix;     // White-balanced camera RGB -> linear sRGB D65 (used after highlight reconstruction)
    M wbToRec2020;  // White-balanced camera RGB -> linear Rec.2020 D65
    V neutral;      // AsShotNeutral in camera space
    V invNeutral;   // 1 / neutral (per-channel WB gain in camera space)
    double weight = 1, ev = 0, solvedCctK = 5500.0;
    double fmCmMaxDelta = 0.0;
    bool forward, baseline, dual, colorMatrixForced = false, forwardMatrixInconsistent = false;
    bool neutralOverridden = false;
    std::string colorMatrixSource = "colorMatrixOnly";

    explicit Color(const Directory& d, bool forceColorMatrix = false, bool forceForwardMatrix = false,
                   const V* overrideNeutral = nullptr) {
        auto vector3 = [&](int tag, Values fallback = Values{}) {
            auto v = d.get(tag, 3, fallback);
            return V{v[0], v[1], v[2]};
        };
        if (overrideNeutral != nullptr &&
            std::isfinite((*overrideNeutral)[0]) && std::isfinite((*overrideNeutral)[1]) && std::isfinite((*overrideNeutral)[2]) &&
            (*overrideNeutral)[0] > 1e-6 && (*overrideNeutral)[1] > 1e-6 && (*overrideNeutral)[2] > 1e-6) {
            neutral = *overrideNeutral;
            neutralOverridden = true;
        } else {
            neutral = vector3(50728);
            neutralOverridden = false;
        }
        invNeutral = ratio(ones, neutral);
        baseline = d.has(50730);
        ev = d.get(50730, 1, {0})[0];
        if (d.has(51109)) {
            ev += d.get(51109, 1, {0})[0];
        }
        check(std::isfinite(ev) && std::abs(ev) <= 10, "Unsupported exposure offset");
        dual = d.has(50722);
        bool hasForward = d.has(50964);
        check(!dual || hasForward == d.has(50965), "Unpaired forward matrices");
        colorMatrixForced = forceColorMatrix && hasForward;

        // Adobe DNG Spec Section 6 self-consistency audit:
        // Verify ForwardMatrix1/2 against this sensor's own ColorMatrix1/2 (+ CalibrationTransform + AnalogBalance).
        // Detects HAL calibration bugs (such as copying one camera's ForwardMatrix onto distinct rear sensors or
        // building FM2 against the wrong reference illuminant) without hardcoding any device model or camera ID.
        auto loadM = [&](int tag, bool optional = false) {
            Values identity = {1, 0, 0, 0, 1, 0, 0, 0, 1};
            auto v = d.get(tag, 9, optional ? identity : Values{});
            M m;
            for (int i = 0; i < 9; i++) m.a[i] = v[i];
            return m;
        };
        M analog = diag(vector3(50727, {1, 1, 1}));
        if (hasForward) {
            double d1 = 0.0, d2 = 0.0;
            bool chk1 = false, chk2 = false;
            V wp1{};
            if (d.has(50778) && illuminantWhiteXYZ(int(d.num(50778)), wp1)) {
                try {
                    d1 = forwardMatrixConsistencyDelta(loadM(50964), analog * loadM(50723, true), loadM(50721), wp1);
                    chk1 = true;
                } catch (...) {}
            }
            V wp2{};
            if (dual && d.has(50779) && illuminantWhiteXYZ(int(d.num(50779)), wp2)) {
                try {
                    d2 = forwardMatrixConsistencyDelta(loadM(50965), analog * loadM(50724, true), loadM(50722), wp2);
                    chk2 = true;
                } catch (...) {}
            }
            fmCmMaxDelta = std::max(d1, d2);
            if (chk1 && chk2) {
                forwardMatrixInconsistent = (d1 > 0.12 && d2 > 0.12) || (d1 > 0.35) || (d2 > 0.35);
            } else if (chk1) {
                forwardMatrixInconsistent = (d1 > 0.25);
            }
        }

        if (!hasForward) {
            forward = false;
            colorMatrixSource = "colorMatrixOnly";
        } else if (forceColorMatrix) {
            forward = false;
            colorMatrixSource = "colorMatrixForced";
        } else if (forwardMatrixInconsistent && !forceForwardMatrix) {
            forward = false;
            colorMatrixSource = "colorMatrixFallbackInconsistentFM";
        } else {
            forward = true;
            colorMatrixSource = forceForwardMatrix ? "forwardMatrixForced" : "forwardMatrix";
        }

        auto pair = [&](int tag, bool optional = false) {
            Values identity = {1, 0, 0, 0, 1, 0, 0, 0, 1};
            auto a = d.get(tag, 9, optional ? identity : Values{});
            auto b = dual ? d.get(tag + 1, 9, optional ? identity : Values{}) : a;
            M m;
            for (int i = 0; i < 9; i++) m.a[i] = a[i] * weight + b[i] * (1 - weight);
            return m;
        };
        M cal, inv;
        V white;
        // Iterative neutral -> xy with McCamy CCT estimate and reciprocal-temperature interpolation.
        for (int k = 0;; k++) {
            cal = analog * pair(50723, true);
            inv = (cal * pair(50721)).inverse();
            white = inv * neutral;
            check(white[1] > 0, "Invalid neutral Y");
            double y = white[1];
            for (auto& c : white) c /= y;
            double sum = white[0] + 1 + white[2];
            double n = (white[0] / sum - .3320) / (.1858 - 1 / sum);
            double t = ((449 * n + 3525) * n + 6823.3) * n + 5520.33;
            if (std::isfinite(t) && t > 0) solvedCctK = t;
            if (!dual || k == 12) break;
            double a = temp(d.num(50778)), b = temp(d.num(50779));
            if (a == b) { weight = 0.5; break; }
            check(std::isfinite(t) && t > 0, "Unstable CCT");
            weight = std::clamp((1 / t - 1 / b) / (1 / a - 1 / b), 0., 1.);
        }
        if (forward) {
            M f = pair(50964);
            V fw = f * ones;
            for (int i = 0; i < 3; i++) check(std::abs(fw[i] - d50[i]) < .05, "Invalid ForwardMatrix white");
            M ref = cal.inverse();
            matrix = xyzToRGB * adapt(d50) * diag(ratio(d50, fw)) * f * diag(ratio(ones, ref * neutral)) * ref;
        } else {
            // Map the as-shot neutral to unit Y, adapting its chromaticity exactly once.
            V scale = ones;
            for (double& c : scale) c /= (inv * neutral)[1];
            matrix = xyzToRGB * adapt(white) * diag(scale) * inv;
        }
        auto wb = matrix * neutral;
        for (auto v : wb) check(std::abs(v - 1) < .0001, "Neutral transform failed");

        // Factor out per-channel camera white balance so highlight reconstruction operates cleanly in
        // white-balanced camera space (where neutral highlights satisfy R == G == B).
        wbMatrix = matrix * diag(neutral);
        wbToRec2020 = to2020 * wbMatrix;
    }
};

/**
 * Smooth camera-space highlight reconstruction eliminating pink/magenta clipped highlights
 * while preserving unclipped pixels bit-identically and keeping true saturated single-channel
 * colors (e.g. vivid red signs) intact.
 */
inline bool reconstructHighlights(V& wb, const float clipAmt[3]) {
    float maxClip = std::max({clipAmt[0], clipAmt[1], clipAmt[2]});
    if (maxClip <= 0.0f) return false;

    float minClip = std::min({clipAmt[0], clipAmt[1], clipAmt[2]});
    int clippedCount = (clipAmt[0] > 0.05f ? 1 : 0) + (clipAmt[1] > 0.05f ? 1 : 0) + (clipAmt[2] > 0.05f ? 1 : 0);
    double peak = std::max({wb[0], wb[1], wb[2]});

    // Case 1: Only 1 or 2 channels clipped (most commonly Green in bright skies/highlights).
    // Raise clipped channels up toward the unclipped channels' neutral estimate so a clipped green
    // cannot create a magenta valley below rising red/blue channels.
    if (clippedCount < 3) {
        double unclippedSum = 0.0;
        double unclippedWeight = 0.0;
        for (int k = 0; k < 3; k++) {
            double w = 1.0 - double(clipAmt[k]);
            if (w > 0.0) {
                unclippedSum += w * wb[k];
                unclippedWeight += w;
            }
        }
        double est = unclippedWeight > 1e-4 ? (unclippedSum / unclippedWeight) : peak;
        for (int k = 0; k < 3; k++) {
            if (clipAmt[k] > 0.0f && wb[k] < est) {
                wb[k] += double(clipAmt[k]) * (est - wb[k]);
            }
        }
    }

    // Case 2: Multiple channels clipped (2 or 3). Smoothly roll false residual chroma into
    // clean neutral highlight luminance `peak` so blown bulbs and speculars stay pure white.
    if (clippedCount >= 2) {
        double secondClip = clipAmt[0] + clipAmt[1] + clipAmt[2] - maxClip - minClip;
        double blend = std::clamp(0.55 * secondClip + 0.45 * minClip, 0.0, 1.0);
        // Smooth C1 Hermite curve
        blend = blend * blend * (3.0 - 2.0 * blend);
        for (int k = 0; k < 3; k++) {
            wb[k] += blend * (peak - wb[k]);
        }
    }
    return true;
}

inline double luminance(V c) { return .2126 * c[0] + .7152 * c[1] + .0722 * c[2]; }
inline double tone(double y) {
    // Identity through middle grey. C1 shoulder asymptotic to display white.
    return y <= .5 ? std::max(y, 0.) : 1 - .25 / y;
}
inline V display(V c, bool& compressed) {
    double y = luminance(c);
    if (y <= 0) return {};
    double target = tone(y), k = target / y, pressure = 0;
    for (double& v : c) {
        v -= y;
        if (v > 0) pressure = std::max(pressure, v * k / (1 - target));
        if (v < 0) pressure = std::max(pressure, -v / y);
    }
    // Smoothly compress the last 20% along a constant-luminance chroma ray.
    compressed = pressure > .8;
    if (compressed) k *= (1 - .04 / (pressure - .6)) / pressure;
    for (double& v : c) v = std::clamp(target + k * v, 0., 1.);
    return c;
}
inline int encode(double v) {
    double c = std::clamp(v, 0.0, 1.0);
    return int(255.0 * (c <= .0031308 ? 12.92 * c : 1.055 * pow(c, 1.0 / 2.4) - .055) + .5);
}
}
