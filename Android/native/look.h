#pragma once
#include "color.h"
#include <chrono>
#include <cstring>
#include <deque>
#include <exception>
#include <mutex>
#include <thread>

namespace pure {

struct StageTimings {
    long long decodeUs = 0;
    long long lscBlackWhiteUs = 0;
    long long demosaicUs = 0;
    long long highlightReconUs = 0;
    long long chromaDenoiseUs = 0;
    long long lumaMicrocontrastUs = 0;
    long long drtLutUs = 0;
    long long grainUs = 0;
    long long jpegEncodeUs = 0;
};

constexpr size_t tableLength = 33 * 33 * 33 * 3;

inline int workerCount(int workItems) {
    if (workItems < 64) return 1;
    unsigned hw = std::thread::hardware_concurrency();
    int n = hw ? int(hw) : 4;
    return std::clamp(n, 1, 8);
}

template <typename Fn>
inline void parallelFor(int count, Fn&& fn) {
    int threads = workerCount(count);
    if (threads <= 1 || count <= 1) {
        fn(0, count);
        return;
    }
    std::vector<std::thread> pool;
    pool.reserve(size_t(threads - 1));
    std::mutex errMu;
    std::exception_ptr err;
    auto runChunk = [&](int start, int end) {
        try {
            fn(start, end);
        } catch (...) {
            std::lock_guard<std::mutex> lock(errMu);
            if (!err) err = std::current_exception();
        }
    };
    int chunk = (count + threads - 1) / threads;
    for (int t = 1; t < threads; t++) {
        int s = t * chunk;
        int e = std::min(count, s + chunk);
        if (s < e) pool.emplace_back(runChunk, s, e);
    }
    runChunk(0, std::min(count, chunk));
    for (auto& th : pool) th.join();
    if (err) std::rethrow_exception(err);
}

// Stable 6-simplex tetrahedral LUT lookup. R slowest, B fastest. Log Rec.2020 input -> linear sRGB output.
// Signature preserved for checks.cpp compatibility.
inline V lookup(V c, const float* table) {
    double peak = std::max({4., c[0], c[1], c[2]});
    int s[3] = {1089, 33, 1}, start = 0;
    double f[3];
    for (int k = 0; k < 3; k++) {
        double u = std::log2(1 + 256 * std::max(0., c[k]) / peak) * (32 / std::log2(257.));
        int cell = std::min(31, int(u));
        start += cell * s[k];
        f[k] = u - cell;
    }
    for (int i : {0, 1, 0}) if (f[i] < f[i + 1]) {
        std::swap(f[i], f[i + 1]);
        std::swap(s[i], s[i + 1]);
    }
    V v{};
    for (int k = 0; k < 3; k++) {
        auto p = table + start * 3 + k;
        v[k] = (1 - f[0]) * p[0] + (f[0] - f[1]) * p[s[0] * 3] +
               (f[1] - f[2]) * p[(1123 - s[2]) * 3] + f[2] * p[1123 * 3];
    }
    return v;
}

inline std::array<float, 3> lookupF32(const float c[3], const float* table) {
    float peak = std::max({4.0f, c[0], c[1], c[2]});
    float invPeak = 256.0f / peak;
    constexpr float kScale = 32.0f / 8.005624549193879f; // 32 / log2(257)
    int s[3] = {1089, 33, 1}, start = 0;
    float f[3];
    for (int k = 0; k < 3; k++) {
        float u = std::log2(1.0f + std::max(0.0f, c[k]) * invPeak) * kScale;
        int cell = std::min(31, int(u));
        start += cell * s[k];
        f[k] = u - float(cell);
    }
    if (f[0] < f[1]) { std::swap(f[0], f[1]); std::swap(s[0], s[1]); }
    if (f[1] < f[2]) { std::swap(f[1], f[2]); std::swap(s[1], s[2]); }
    if (f[0] < f[1]) { std::swap(f[0], f[1]); std::swap(s[0], s[1]); }
    const float* p0 = table + start * 3;
    const float* p1 = table + (start + s[0]) * 3;
    const float* p2 = table + (start + 1123 - s[2]) * 3;
    const float* p3 = table + (start + 1123) * 3;
    float w0 = 1.0f - f[0], w1 = f[0] - f[1], w2 = f[1] - f[2], w3 = f[2];
    return {
        w0 * p0[0] + w1 * p1[0] + w2 * p2[0] + w3 * p3[0],
        w0 * p0[1] + w1 * p1[1] + w2 * p2[1] + w3 * p3[1],
        w0 * p0[2] + w1 * p1[2] + w2 * p2[2] + w3 * p3[2]
    };
}

inline float smoothstepF(float x, float a, float b) {
    float t = std::clamp((x - a) / (b - a), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

inline int reflect101(int i, int n) {
    if (n <= 1) return 0;
    while (i < 0 || i >= n) {
        if (i < 0) i = -i;
        if (i >= n) i = 2 * n - 2 - i;
    }
    return i;
}

// O(1)-per-pixel vertical BORDER_REFLECT_101 box filter in-place on 2 interleaved float channels.
// Each thread copies its 64-column strip into a compact L2-resident scratch buffer (no full-frame tmp!).
inline void verticalBox2ChInPlace(std::vector<float>& buf, int w, int h, int radius, const std::atomic_bool& stop) {
    const double invK = 1.0 / double(2 * radius + 1);
    const int stripW = 64;
    const int numStrips = (w + stripW - 1) / stripW;
    parallelFor(numStrips, [&](int st0, int st1) {
        std::vector<double> s0(stripW), s1(stripW);
        std::vector<float> stripCopy(size_t(h) * stripW * 2);
        for (int st = st0; st < st1; st++) {
            checkpoint(stop);
            int x0 = st * stripW;
            int x1 = std::min(w, x0 + stripW);
            int len = x1 - x0;
            for (int y = 0; y < h; y++) {
                std::memcpy(stripCopy.data() + size_t(y) * len * 2,
                            buf.data() + (size_t(y) * w + x0) * 2,
                            size_t(len) * 2 * sizeof(float));
            }
            std::fill(s0.begin(), s0.begin() + len, 0.0);
            std::fill(s1.begin(), s1.begin() + len, 0.0);
            for (int dy = -radius; dy <= radius; dy++) {
                int sy = reflect101(dy, h);
                const float* row = stripCopy.data() + size_t(sy) * len * 2;
                for (int k = 0; k < len; k++) {
                    s0[k] += row[k * 2];
                    s1[k] += row[k * 2 + 1];
                }
            }
            float* out0 = buf.data() + (size_t(0) * w + x0) * 2;
            for (int k = 0; k < len; k++) {
                out0[k * 2] = float(s0[k] * invK);
                out0[k * 2 + 1] = float(s1[k] * invK);
            }
            for (int y = 1; y < h; y++) {
                int yAdd = reflect101(y + radius, h);
                int ySub = reflect101(y - 1 - radius, h);
                const float* rAdd = stripCopy.data() + size_t(yAdd) * len * 2;
                const float* rSub = stripCopy.data() + size_t(ySub) * len * 2;
                float* out = buf.data() + (size_t(y) * w + x0) * 2;
                for (int k = 0; k < len; k++) {
                    s0[k] += double(rAdd[k * 2]) - double(rSub[k * 2]);
                    s1[k] += double(rAdd[k * 2 + 1]) - double(rSub[k * 2 + 1]);
                    out[k * 2] = float(s0[k] * invK);
                    out[k * 2 + 1] = float(s1[k] * invK);
                }
            }
        }
    });
}

// Compute separable box mean of (z, z^2) from 1-channel z directly into 2-channel dst (zero full-frame tmp).
inline void boxFilterZTo2Ch(const std::vector<float>& z, std::vector<float>& dst,
                            int w, int h, int radius, const std::atomic_bool& stop) {
    const double invK = 1.0 / double(2 * radius + 1);
    dst.resize(size_t(w) * h * 2);
    parallelFor(h, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            const float* row = z.data() + size_t(y) * w;
            float* out = dst.data() + size_t(y) * w * 2;
            double s0 = 0.0, s1 = 0.0;
            for (int dx = -radius; dx <= radius; dx++) {
                double v = double(row[reflect101(dx, w)]);
                s0 += v;
                s1 += v * v;
            }
            out[0] = float(s0 * invK);
            out[1] = float(s1 * invK);
            for (int x = 1; x < w; x++) {
                double vAdd = double(row[reflect101(x + radius, w)]);
                double vSub = double(row[reflect101(x - 1 - radius, w)]);
                s0 += vAdd - vSub;
                s1 += vAdd * vAdd - vSub * vSub;
                out[x * 2] = float(s0 * invK);
                out[x * 2 + 1] = float(s1 * invK);
            }
        }
    });
    verticalBox2ChInPlace(dst, w, h, radius, stop);
}

// Separable 2-channel box filter in-place (uses 1-row thread-local copy for H-pass + 64-col strip for V-pass).
inline void boxFilter2ChInPlace(std::vector<float>& buf, int w, int h, int radius, const std::atomic_bool& stop) {
    const double invK = 1.0 / double(2 * radius + 1);
    parallelFor(h, [&](int y0, int y1) {
        std::vector<float> rowCopy(size_t(w) * 2);
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            float* out = buf.data() + size_t(y) * w * 2;
            std::memcpy(rowCopy.data(), out, size_t(w) * 2 * sizeof(float));
            double s0 = 0.0, s1 = 0.0;
            for (int dx = -radius; dx <= radius; dx++) {
                int sx = reflect101(dx, w);
                s0 += rowCopy[sx * 2];
                s1 += rowCopy[sx * 2 + 1];
            }
            out[0] = float(s0 * invK);
            out[1] = float(s1 * invK);
            for (int x = 1; x < w; x++) {
                int xAdd = reflect101(x + radius, w);
                int xSub = reflect101(x - 1 - radius, w);
                s0 += double(rowCopy[xAdd * 2]) - double(rowCopy[xSub * 2]);
                s1 += double(rowCopy[xAdd * 2 + 1]) - double(rowCopy[xSub * 2 + 1]);
                out[x * 2] = float(s0 * invK);
                out[x * 2 + 1] = float(s1 * invK);
            }
        }
    });
    verticalBox2ChInPlace(buf, w, h, radius, stop);
}

// Fast O(1)-per-pixel Guided Filter (He, Sun & Tang 2010), leaving (meanA, meanB) in abBuf.
inline void guidedFilterAB(const std::vector<float>& z, std::vector<float>& abBuf,
                           int w, int h, int radius, float eps, const std::atomic_bool& stop) {
    boxFilterZTo2Ch(z, abBuf, w, h, radius, stop);
    parallelFor(h, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            float* p = abBuf.data() + size_t(y) * w * 2;
            for (int x = 0; x < w; x++) {
                float meanI = p[x * 2];
                float meanII = p[x * 2 + 1];
                float varI = std::max(0.0f, meanII - meanI * meanI);
                float a = varI / (varI + eps);
                p[x * 2] = a;
                p[x * 2 + 1] = meanI - a * meanI;
            }
        }
    });
    boxFilter2ChInPlace(abBuf, w, h, radius, stop);
}

inline void guidedFilter(const std::vector<float>& z, std::vector<float>& abBuf, std::vector<float>& out,
                         int w, int h, int radius, float eps, const std::atomic_bool& stop) {
    guidedFilterAB(z, abBuf, w, h, radius, eps, stop);
    out.resize(size_t(w) * h);
    parallelFor(h, [&](int y0, int y1) {
        for (int y = y0; y < y1; y++) {
            const float* zp = z.data() + size_t(y) * w;
            const float* ab = abBuf.data() + size_t(y) * w * 2;
            float* dst = out.data() + size_t(y) * w;
            for (int x = 0; x < w; x++) {
                dst[x] = ab[x * 2] * zp[x] + ab[x * 2 + 1];
            }
        }
    });
}

// O(1)-per-pixel separable sliding-window min/max on 1-channel z (for G3.1 rHi anti-halo range clamp).
inline void minMaxFilter2D(const std::vector<float>& z, std::vector<float>& outMin,
                           std::vector<float>& outMax, int w, int h, int radius, const std::atomic_bool& stop) {
    size_t n = size_t(w) * h;
    std::vector<float> tmpMin(n), tmpMax(n);
    outMin.resize(n);
    outMax.resize(n);

    // Horizontal pass
    parallelFor(h, [&](int y0, int y1) {
        std::deque<int> qMin, qMax;
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            const float* zr = z.data() + size_t(y) * w;
            float* mLo = tmpMin.data() + size_t(y) * w;
            float* mHi = tmpMax.data() + size_t(y) * w;
            qMin.clear();
            qMax.clear();
            auto sample = [&](int ix) { return zr[reflect101(ix, w)]; };
            for (int ix = -radius; ix < w + radius; ix++) {
                float v = sample(ix);
                while (!qMin.empty() && sample(qMin.back()) >= v) qMin.pop_back();
                qMin.push_back(ix);
                while (!qMax.empty() && sample(qMax.back()) <= v) qMax.pop_back();
                qMax.push_back(ix);
                int outX = ix - radius;
                if (outX >= 0) {
                    int winStart = outX - radius;
                    if (qMin.front() < winStart) qMin.pop_front();
                    if (qMax.front() < winStart) qMax.pop_front();
                    mLo[outX] = sample(qMin.front());
                    mHi[outX] = sample(qMax.front());
                }
            }
        }
    });

    // Vertical pass
    parallelFor(w, [&](int x0, int x1) {
        std::deque<int> qMin, qMax;
        for (int x = x0; x < x1; x++) {
            checkpoint(stop);
            qMin.clear();
            qMax.clear();
            auto sLo = [&](int iy) { return tmpMin[size_t(reflect101(iy, h)) * w + x]; };
            auto sHi = [&](int iy) { return tmpMax[size_t(reflect101(iy, h)) * w + x]; };
            for (int iy = -radius; iy < h + radius; iy++) {
                float vLo = sLo(iy), vHi = sHi(iy);
                while (!qMin.empty() && sLo(qMin.back()) >= vLo) qMin.pop_back();
                qMin.push_back(iy);
                while (!qMax.empty() && sHi(qMax.back()) <= vHi) qMax.pop_back();
                qMax.push_back(iy);
                int outY = iy - radius;
                if (outY >= 0) {
                    int winStart = outY - radius;
                    if (qMin.front() < winStart) qMin.pop_front();
                    if (qMax.front() < winStart) qMax.pop_front();
                    outMin[size_t(outY) * w + x] = sLo(qMin.front());
                    outMax[size_t(outY) * w + x] = sHi(qMax.front());
                }
            }
        }
    });
}

// Deterministic coordinate-seeded hash in [0, 1) matching Core/LeicaTextureMetal.swift.
inline float hash21(uint32_t x, uint32_t y, uint32_t salt) {
    uint32_t h = x * 374761393u + y * 668265263u + salt * 2246822519u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h = h ^ (h >> 16);
    return float(h & 0x00FFFFFFu) / 16777216.0f;
}

// Rec.2020 <-> Oklab exact matrices from Core/LeicaTextureMetal.swift
constexpr float kRecY[3] = {0.2627002120112671f, 0.6779980715188708f, 0.05930171646986196f};
inline float rec2020Y(const float rgb[3]) {
    return kRecY[0] * rgb[0] + kRecY[1] * rgb[1] + kRecY[2] * rgb[2];
}

// Luminance-preserving soft rolloff for negative linear Rec.2020 excursions.
// Positive in-gamut pixels (min >= 0) are untouched; negative channels (e.g. Red noise
// excursions after camera-to-Rec.2020 matrices) are pulled smoothly along the constant-luminance
// ray toward neutral (Y, Y, Y) instead of hard-clamping individual channels to 0.
inline void softRolloffNegative(float rgb[3]) {
    float minC = std::min({rgb[0], rgb[1], rgb[2]});
    if (minC >= 0.0f) return;
    float y = rec2020Y(rgb);
    if (y <= 0.0f) {
        rgb[0] = 0.0f; rgb[1] = 0.0f; rgb[2] = 0.0f;
        return;
    }
    float deficit = -minC;
    float targetMin = y * (deficit / (deficit + y)) * 0.18f;
    float s = (y - targetMin) / (y + deficit);
    rgb[0] = std::max(0.0f, y + s * (rgb[0] - y));
    rgb[1] = std::max(0.0f, y + s * (rgb[1] - y));
    rgb[2] = std::max(0.0f, y + s * (rgb[2] - y));
}

inline void rec2020ToOklab(const float rgb[3], float lab[3]) {
    float pos[3] = {rgb[0], rgb[1], rgb[2]};
    softRolloffNegative(pos);
    float r = pos[0], g = pos[1], b = pos[2];
    float l = std::cbrtf(0.616755787f * r + 0.360198399f * g + 0.023045813f * b);
    float m = std::cbrtf(0.265133064f * r + 0.635839364f * g + 0.099027572f * b);
    float s = std::cbrtf(0.100102634f * r + 0.203906519f * g + 0.695990846f * b);
    lab[0] = 0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s;
    lab[1] = 1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s;
    lab[2] = 0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s;
}

inline void oklabToRec2020(const float lab[3], float rgb[3]) {
    float c0 = 0.999999998f * lab[0] + 0.396337792f * lab[1] + 0.215803758f * lab[2];
    float c1 = 1.000000009f * lab[0] - 0.105561342f * lab[1] - 0.063854175f * lab[2];
    float c2 = 1.000000055f * lab[0] - 0.089484182f * lab[1] - 1.291485538f * lab[2];
    float l = c0 * c0 * c0, m = c1 * c1 * c1, s = c2 * c2 * c2;
    rgb[0] =  2.139906736f * l - 1.246389509f * m + 0.106482773f * s;
    rgb[1] = -0.884735862f * l + 2.163230982f * m - 0.278495119f * s;
    rgb[2] = -0.048573758f * l - 0.454503143f * m + 1.503076901f * s;
}

struct TexturePlan {
    float chromaStrength = 0.0f;
    float sigmaC = 0.036f;
    float sigmaL = 0.045f;
    float shadowLumaNR = 0.0f;
    float microGrain = 0.0f;
    float cornerFalloffStops = 0.0f;
    int maxRadius = 3;

    bool active() const {
        return chromaStrength > 1e-4f || shadowLumaNR > 1e-4f || microGrain > 1e-4f || cornerFalloffStops > 1e-4f;
    }

    static TexturePlan resolve(int mode, float iso, bool allowFilmicPolish, bool allowSubtleGrain,
                               int mergedFrames = 1, float rawSensorIso = 0.0f) {
        TexturePlan plan;
        // mode: 0 = Pure Unfiltered, 1 = Leica Organic, 2 = Low-Light Clean
        if (mode == 0) return plan;
        float clampedISO = std::clamp(std::isfinite(iso) && iso > 0.0f ? iso : 100.0f, 16.0f, 25600.0f);
        float rawISO = std::clamp((std::isfinite(rawSensorIso) && rawSensorIso > 0.0f) ? rawSensorIso : clampedISO,
                                  16.0f, 25600.0f);
        float logISO = std::log2(clampedISO);
        if (mode == 1) {
            // Leica Organic: strong shadow chroma cleanup, restrained high-ISO shadow luma cleanup,
            // subtle organic monochrome micro-grain & subtle optical corner falloff on filmic looks.
            float tBilat = smoothstepF(logISO, std::log2(100.0f), std::log2(640.0f));
            plan.chromaStrength = 0.30f + 0.65f * tBilat;
            plan.sigmaC = 0.036f + 0.032f * smoothstepF(logISO, std::log2(100.0f), std::log2(800.0f));
            plan.sigmaL = 0.045f;
            plan.shadowLumaNR = 0.24f * smoothstepF(logISO, std::log2(250.0f), std::log2(1200.0f));
            float grainAtten = 1.0f - 0.55f * smoothstepF(logISO, std::log2(200.0f), std::log2(800.0f));
            plan.microGrain = (allowFilmicPolish || allowSubtleGrain) ? (0.007f * grainAtten) : 0.0f;
            plan.cornerFalloffStops = allowFilmicPolish ? 0.06f : 0.0f;
        } else {
            // Low-Light Clean: stronger chroma and elevated-ISO shadow luma cleanup without plastic smoothing.
            float tBilat = smoothstepF(logISO, std::log2(100.0f), std::log2(500.0f));
            plan.chromaStrength = 0.50f + 0.50f * tBilat;
            plan.sigmaC = 0.045f + 0.030f * smoothstepF(logISO, std::log2(100.0f), std::log2(800.0f));
            plan.sigmaL = 0.050f;
            plan.shadowLumaNR = 0.42f * smoothstepF(logISO, std::log2(140.0f), std::log2(800.0f));
            float grainAtten = 1.0f - 0.65f * smoothstepF(logISO, std::log2(200.0f), std::log2(800.0f));
            plan.microGrain = (allowFilmicPolish || allowSubtleGrain) ? (0.004f * grainAtten) : 0.0f;
            plan.cornerFalloffStops = allowFilmicPolish ? 0.06f : 0.0f;
        }
        // When multi-frame Bayer burst fusion already suppressed noise cleanly:
        //   - Low-ISO daylight bursts skip spatial bilateral completely for crisp optical detail.
        //   - High-ISO bursts (>= 1200 raw sensor ISO, e.g. 73mm ISO 3200 portrait) retain strong
        //     7x7 chroma-only cleanup against residual chromatic blotches while keeping shadow luma NR
        //     very restrained so skin pores and fine hair never turn waxy.
        if (mergedFrames >= 2) {
            if (mode == 1 && rawISO <= 320.0f && clampedISO <= 125.0f) {
                plan.maxRadius = 2;
                plan.chromaStrength = 0.0f;
                plan.shadowLumaNR = 0.0f;
            } else {
                float tHiRaw = smoothstepF(std::log2(rawISO), std::log2(640.0f), std::log2(3200.0f));
                plan.maxRadius = (rawISO >= 1400.0f) ? 3 : 2;
                plan.chromaStrength = std::clamp(plan.chromaStrength * (0.58f + 0.36f * tHiRaw), 0.0f, 0.90f);
                plan.sigmaC *= (1.0f + 0.28f * tHiRaw);
                plan.shadowLumaNR *= 0.28f;
            }
        }
        return plan;
    }
};

inline void srgbToOklab(const float rgb[3], float lab[3]) {
    float r = std::max(rgb[0], 0.0f), g = std::max(rgb[1], 0.0f), b = std::max(rgb[2], 0.0f);
    float l = std::cbrtf(0.4122214708f * r + 0.5363325363f * g + 0.0514459929f * b);
    float m = std::cbrtf(0.2119034982f * r + 0.6806995451f * g + 0.1073969566f * b);
    float s = std::cbrtf(0.0883024619f * r + 0.2817188376f * g + 0.6299787005f * b);
    lab[0] = 0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s;
    lab[1] = 1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s;
    lab[2] = 0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s;
}

inline void oklabToSrgb(const float lab[3], float rgb[3]) {
    float c0 = lab[0] + 0.3963377774f * lab[1] + 0.2158037573f * lab[2];
    float c1 = lab[0] - 0.1055613458f * lab[1] - 0.0638541728f * lab[2];
    float c2 = lab[0] - 0.0894841775f * lab[1] - 1.2914855480f * lab[2];
    float l = c0 * c0 * c0, m = c1 * c1 * c1, s = c2 * c2 * c2;
    rgb[0] =  4.0767416621f * l - 3.3077115913f * m + 0.2309699292f * s;
    rgb[1] = -1.2684380046f * l + 2.6097574011f * m - 0.3413193965f * s;
    rgb[2] = -0.0041960863f * l - 0.7034186147f * m + 1.7076147010f * s;
}

// Bounded Street positive-baseline trim matching Core/NativeLinearPipeline.swift:StreetExposure.trimEV.
// Phase 1: kept unchanged to isolate variables; scheduled for removal / re-homing into explicit
// exposure strategy once the Phase 2 scene-referred DRT lands.
inline double streetExposureTrimEV(double baselineEV, double meanLinearY) {
    if (!std::isfinite(baselineEV) || !std::isfinite(meanLinearY) || baselineEV <= 0.20 || meanLinearY <= 0.24) {
        return 0.0;
    }
    return -std::min({1.10, baselineEV - 0.20, 0.76 * std::log2(meanLinearY / 0.24)});
}

struct Recipe {
    std::vector<float> table;
    // Indices 0..14 preserve original Android JNI layout; 15..17 extend cleanly for full iOS V0.9.2 parity:
    //  0: userTrimEV, 1: textureMode (0=Unfiltered,1=Organic,2=LowLight), 2: ISO,
    //  3: g31VignetteStops, 4: mediumDetail, 5: legacyFlag,
    //  6..13: legacy recipe (contrast, sat, warmth, shadows, highlights, sharp, denoise, grain),
    //  14: sampleStride (1 or 5),
    //  15: fineDetail,
    //  16: flags bitmask (1=authenticWindow, 2=filmicPolish, 4=subtleGrain, 8=isStreet, 16=isG31Micro,
    //      32=forceColorMatrix, 64=useG6Engine, 128=g6ClassicStyle),
    //  17: burstRecoveryEv,
    //  18: superResScale (0 or 1 = off/native, 2.0 = 2x computational crop super-resolution).
    std::array<float, 19> p{};

    bool styled() const { return !table.empty() || p[5] != 0.0f || useG6Engine() || useG7Engine(); }
    int flags() const { return int(p[16] + 0.5f); }
    bool authenticWindow() const { return (flags() & 1) != 0; }
    bool allowFilmicPolish() const { return (flags() & 2) != 0; }
    bool allowSubtleGrain() const { return (flags() & 4) != 0; }
    bool isStreet() const { return (flags() & 8) != 0; }
    bool isG31Micro() const { return (flags() & 16) != 0; }
    bool forceColorMatrix() const { return (flags() & 32) != 0; }
    bool forceForwardMatrix() const { return (flags() & 2048) != 0; }
    bool manualWb() const { return (flags() & 4096) != 0; }
    bool useG6Engine() const { return (flags() & 64) != 0; }
    bool g6ClassicStyle() const { return (flags() & 128) != 0; }
    bool useG7Engine() const { return (flags() & 256) != 0; }
    int g7StyleId() const { return (flags() >> 9) & 3; }
    float superResScale() const {
        return (std::isfinite(p[18]) && p[18] > 1.05f) ? std::clamp(p[18], 1.0f, 3.0f) : 1.0f;
    }

    // Optional Camera2 detected face bounding boxes (normalized [x0, y0, x1, y1] in sensor active-array space)
    int faceCount = 0;
    std::array<std::array<float, 4>, 4> faceBoxes{};

    // Optional explicit camera-space AsShotNeutral override (used only when DNG tag 50728 could not be
    // patched in place or during offline CLI Kelvin sweep / round-trip validation).
    bool hasOverrideNeutral = false;
    V overrideNeutral{};

    // Decoupled signed-float 3x3 edge-preserving deep-shadow recovery.
    // Runs independently of Oklab chroma denoising so bypassing chroma NR after clean multi-frame
    // burst fusion never reintroduces asymmetric Red-channel zeroing in deep shadows.
    // Clean positive tiles (minC >= 0.002 && Y >= 0.012) fast-skip with zero tile copy.
    void applyDeepShadowRecovery(std::vector<float>& rec, int w, int h,
                                 const std::atomic_bool& stop) const {
        if (w < 4 || h < 4) return;
        constexpr int sRad = 1;
        constexpr int tileH = 256;
        constexpr float sw3[3][3] = {{0.45f, 0.65f, 0.45f}, {0.65f, 1.0f, 0.65f}, {0.45f, 0.65f, 0.45f}};
        const float inv2SigY2 = 0.5f / (0.008f * 0.008f);
        const int maxBufRows = std::min(h, tileH + 2 * sRad);
        std::vector<float> shadowTile;

        for (int y0 = 0; y0 < h; y0 += tileH) {
            checkpoint(stop);
            const int y1 = std::min(h, y0 + tileH);
            // Fast scan: skip entire tile if no deep-shadow or negative pixels exist
            bool tileNeedsFix = false;
            for (int y = y0; y < y1 && !tileNeedsFix; y++) {
                const float* row = rec.data() + size_t(y) * w * 3;
                for (int x = 0; x < w; x++) {
                    const float* c = row + x * 3;
                    if (c[0] < 0.002f || c[1] < 0.002f || c[2] < 0.002f || rec2020Y(c) < 0.012f) {
                        tileNeedsFix = true;
                        break;
                    }
                }
            }
            if (!tileNeedsFix) continue;

            const int hy0 = std::max(0, y0 - sRad);
            const int hy1 = std::min(h, y1 + sRad);
            if (shadowTile.empty()) shadowTile.resize(size_t(maxBufRows) * w * 3);
            std::memcpy(shadowTile.data(),
                        rec.data() + size_t(hy0) * w * 3,
                        size_t(hy1 - hy0) * w * 3 * sizeof(float));

            parallelFor(y1 - y0, [&](int r0, int r1) {
                auto fastExpNeg = [](float u) -> float {
                    if (u > 10.0f) return 0.0f;
                    float d = 1.0f + u * (1.0f + u * (0.5f + u * (0.1666667f + u * 0.0416667f)));
                    return 1.0f / d;
                };
                for (int r = r0; r < r1; r++) {
                    checkpoint(stop);
                    int y = y0 + r;
                    const float* cRow = shadowTile.data() + size_t(y - hy0) * w * 3;
                    float* outRow = rec.data() + size_t(y) * w * 3;
                    for (int x = 0; x < w; x++) {
                        const float* c = cRow + x * 3;
                        float minC = std::min({c[0], c[1], c[2]});
                        float yS = rec2020Y(c);
                        if (minC >= 0.002f && yS >= 0.012f) continue;

                        float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f, wSum = 0.0f;
                        for (int dy = -1; dy <= 1; dy++) {
                            int sy = std::clamp(y + dy, 0, h - 1);
                            const float* nRow = shadowTile.data() + size_t(sy - hy0) * w * 3;
                            for (int dx = -1; dx <= 1; dx++) {
                                int sx = std::clamp(x + dx, 0, w - 1);
                                const float* n = nRow + sx * 3;
                                float dY = rec2020Y(n) - yS;
                                float wgt = sw3[dy + 1][dx + 1] * fastExpNeg(dY * dY * inv2SigY2);
                                s0 += wgt * n[0];
                                s1 += wgt * n[1];
                                s2 += wgt * n[2];
                                wSum += wgt;
                            }
                        }
                        float out[3] = {c[0], c[1], c[2]};
                        if (wSum > 1e-7f) {
                            float blend = 1.0f - smoothstepF(std::min(minC, yS), -0.002f, 0.004f);
                            out[0] = c[0] + blend * (s0 / wSum - c[0]);
                            out[1] = c[1] + blend * (s1 / wSum - c[1]);
                            out[2] = c[2] + blend * (s2 / wSum - c[2]);
                        }
                        softRolloffNegative(out);
                        float* dst = outRow + x * 3;
                        dst[0] = out[0]; dst[1] = out[1]; dst[2] = out[2];
                    }
                }
            });
        }
    }

    // Apply pre-LUT linear Rec.2020 Oklab chroma bilateral + restrained shadow luma NR +
    // subtle corner falloff + deterministic filmic micro-grain (tiled, ~12.2 MiB scratch).
    // Optional compact `spatialScale` (spW x spH) modulates NR by local burst residual noise
    // (1-frame moving regions & high-gain lens corners vs clean N-frame static regions).
    void applyLinearTexture(std::vector<float>& rec, int w, int h, float effectiveISO,
                            const TexturePlan& plan, const std::atomic_bool& stop,
                            StageTimings& st,
                            const float* spatialScale = nullptr, int spW = 0, int spH = 0) const {
        (void)effectiveISO;
        if (!plan.active() || w < 4 || h < 4) return;
        using Clock = std::chrono::steady_clock;

        const bool hasSpatial = (spatialScale != nullptr && spW > 0 && spH > 0);
        auto sampleSpatial = [&](int px, int py) -> float {
            if (!hasSpatial) return 1.0f;
            float fx = (float(px) + 0.5f) * (float(spW) / float(w)) - 0.5f;
            float fy = (float(py) + 0.5f) * (float(spH) / float(h)) - 0.5f;
            int x0 = std::clamp(int(std::floor(fx)), 0, spW - 1);
            int y0 = std::clamp(int(std::floor(fy)), 0, spH - 1);
            int x1 = std::min(spW - 1, x0 + 1);
            int y1 = std::min(spH - 1, y0 + 1);
            float wx = std::clamp(fx - float(x0), 0.0f, 1.0f);
            float wy = std::clamp(fy - float(y0), 0.0f, 1.0f);
            float v00 = spatialScale[size_t(y0) * spW + x0];
            float v10 = spatialScale[size_t(y0) * spW + x1];
            float v01 = spatialScale[size_t(y1) * spW + x0];
            float v11 = spatialScale[size_t(y1) * spW + x1];
            return (1.0f - wy) * ((1.0f - wx) * v00 + wx * v10)
                 + wy          * ((1.0f - wx) * v01 + wx * v11);
        };

        const bool doDenoise = (plan.chromaStrength > 1e-4f || plan.shadowLumaNR > 1e-4f);
        const bool doGrainOrCorner = (plan.cornerFalloffStops > 1e-4f || plan.microGrain > 1e-4f);

        if (doDenoise) {
            auto t0 = Clock::now();
            constexpr int maxRad = 3;
            constexpr int tileH = 256;
            const int maxBufRows = std::min(h, tileH + 2 * maxRad);
            std::vector<float> labTile(size_t(maxBufRows) * w * 3);

            // Pre-LUT Oklab chroma bilateral (7x7 single-frame / 5x5 burst-merged) + 3x3 shadow luma NR.
            float spatialW[7][7];
            const float inv2SigS2 = 0.5f / (2.4f * 2.4f);
            for (int dy = -3; dy <= 3; dy++) {
                for (int dx = -3; dx <= 3; dx++) {
                    spatialW[dy + 3][dx + 3] = std::exp(-float(dx * dx + dy * dy) * inv2SigS2);
                }
            }
            const float inv2SigL2 = 0.5f / (plan.sigmaL * plan.sigmaL);
            const float inv2SigLShadow2 = 0.5f / (0.032f * 0.032f);

            std::vector<float> preYTiles;
            if (doGrainOrCorner) preYTiles.resize(size_t(tileH) * w);
            int prevHy0 = 0;

            for (int y0 = 0; y0 < h; y0 += tileH) {
                const int y1 = std::min(h, y0 + tileH);
                const int hy0 = std::max(0, y0 - maxRad);
                const int hy1 = std::min(h, y1 + maxRad);

                if (y0 > 0) {
                    for (int y = hy0; y < y0; y++) {
                        const float* prevRow = labTile.data() + size_t(y - prevHy0) * w * 3;
                        float* dstRow = labTile.data() + size_t(y - hy0) * w * 3;
                        std::memcpy(dstRow, prevRow, size_t(w) * 3 * sizeof(float));
                    }
                }

                const int convStart = (y0 == 0) ? hy0 : y0;
                const int convRows = hy1 - convStart;
                parallelFor(convRows, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        checkpoint(stop);
                        int y = convStart + r;
                        const float* src = rec.data() + size_t(y) * w * 3;
                        float* dst = labTile.data() + size_t(y - hy0) * w * 3;
                        for (int x = 0; x < w; x++) {
                            rec2020ToOklab(src + x * 3, dst + x * 3);
                        }
                    }
                });

                parallelFor(y1 - y0, [&](int r0, int r1) {
                    auto fastExpNeg = [](float u) -> float {
                        if (u > 10.0f) return 0.0f;
                        float d = 1.0f + u * (1.0f + u * (0.5f + u * (0.1666667f + u * 0.0416667f)));
                        return 1.0f / d;
                    };
                    for (int r = r0; r < r1; r++) {
                        checkpoint(stop);
                        int y = y0 + r;
                        float* rowRgb = rec.data() + size_t(y) * w * 3;
                        const float* cRow = labTile.data() + size_t(y - hy0) * w * 3;
                        float* preYRow = doGrainOrCorner ? (preYTiles.data() + size_t(r) * w) : nullptr;
                        for (int x = 0; x < w; x++) {
                            float* px = rowRgb + x * 3;
                            float rgbPos[3] = {px[0], px[1], px[2]};
                            softRolloffNegative(rgbPos);
                            float yLin = rec2020Y(rgbPos);
                            if (preYRow) preYRow[x] = yLin;
                            if (yLin <= 1e-7f) {
                                px[0] = rgbPos[0]; px[1] = rgbPos[1]; px[2] = rgbPos[2];
                                continue;
                            }

                            const float* cLab = cRow + x * 3;
                            float cL = cLab[0], cA = cLab[1], cB = cLab[2];
                            float spNoise = sampleSpatial(x, y);
                            float shadowBoost = 1.0f + 0.75f * (1.0f - smoothstepF(yLin, 0.02f, 0.14f));
                            float effSigC = plan.sigmaC * shadowBoost * std::clamp(spNoise, 0.75f, 2.0f);
                            float inv2SigC2 = 0.5f / (effSigC * effSigC);

                            float aSum = 0.0f, bSum = 0.0f, wSum = 0.0f;
                            float lSum = 0.0f, lWSum = 0.0f;
                            float localShadowLuma = std::clamp(plan.shadowLumaNR * spNoise, 0.0f, 0.55f);
                            float localChromaStr = std::clamp(plan.chromaStrength * spNoise, 0.0f, 1.0f);
                            bool doShadowLuma = localShadowLuma > 1e-4f && yLin < 0.14f;
                            int rad = (yLin <= 0.35f) ? plan.maxRadius : std::min(plan.maxRadius, 2);

                            for (int dy = -rad; dy <= rad; dy++) {
                                int sy = std::clamp(y + dy, 0, h - 1);
                                const float* nRow = labTile.data() + size_t(sy - hy0) * w * 3;
                                for (int dx = -rad; dx <= rad; dx++) {
                                    int sx = std::clamp(x + dx, 0, w - 1);
                                    const float* nLab = nRow + sx * 3;
                                    float dL = nLab[0] - cL;
                                    float dA = nLab[1] - cA;
                                    float dB = nLab[2] - cB;
                                    float dL2 = dL * dL;
                                    float dAB2 = dA * dA + dB * dB;
                                    float wgt = spatialW[dy + 3][dx + 3] * fastExpNeg(dL2 * inv2SigL2 + dAB2 * inv2SigC2);
                                    aSum += wgt * nLab[1];
                                    bSum += wgt * nLab[2];
                                    wSum += wgt;
                                    if (doShadowLuma && std::abs(dy) <= 1 && std::abs(dx) <= 1) {
                                        float lw = spatialW[dy + 3][dx + 3] * fastExpNeg(dL2 * inv2SigLShadow2);
                                        lSum += lw * nLab[0];
                                        lWSum += lw;
                                    }
                                }
                            }

                            float newL = cL;
                            if (doShadowLuma && lWSum > 1e-7f) {
                                float darkMask = 1.0f - smoothstepF(yLin, 0.03f, 0.14f);
                                newL = cL + (localShadowLuma * darkMask) * (lSum / lWSum - cL);
                            }
                            float newA = cA, newB = cB;
                            if (localChromaStr > 1e-4f && wSum > 1e-7f) {
                                float shadowWeight = 1.0f - 0.65f * smoothstepF(yLin, 0.08f, 0.40f);
                                float blend = std::clamp(localChromaStr * shadowWeight, 0.0f, 1.0f);
                                newA = cA + blend * (aSum / wSum - cA);
                                newB = cB + blend * (bSum / wSum - cB);
                            }
                            float modLab[3] = {newL, newA, newB};
                            float recon[3];
                            oklabToRec2020(modLab, recon);
                            softRolloffNegative(recon);
                            float yRecon = rec2020Y(recon);
                            if (yRecon > 1e-9f) {
                                float targetY = (newL == cL) ? yLin : (yLin * std::clamp(std::pow(newL / std::max(cL, 1e-5f), 3.0f), 0.7f, 1.3f));
                                float sc = targetY / yRecon;
                                recon[0] *= sc; recon[1] *= sc; recon[2] *= sc;
                            }
                            px[0] = recon[0]; px[1] = recon[1]; px[2] = recon[2];
                        }
                    }
                });

                if (doGrainOrCorner) {
                    auto tG0 = Clock::now();
                    parallelFor(y1 - y0, [&](int r0, int r1) {
                        for (int r = r0; r < r1; r++) {
                            checkpoint(stop);
                            int y = y0 + r;
                            float* rowRgb = rec.data() + size_t(y) * w * 3;
                            const float* preYRow = preYTiles.data() + size_t(r) * w;
                            float yn = ((float(y) + 0.5f) / float(h) - 0.5f) * 2.0f;
                            for (int x = 0; x < w; x++) {
                                float yLin = preYRow[x];
                                if (yLin <= 1e-7f) continue;
                                float* px = rowRgb + x * 3;
                                float out0 = px[0], out1 = px[1], out2 = px[2];
                                if (plan.cornerFalloffStops > 1e-4f) {
                                    float xn = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
                                    float r2 = std::clamp((xn * xn + yn * yn) * 0.5f, 0.0f, 1.0f);
                                    float corner = smoothstepF(r2, 0.45f, 1.0f);
                                    float gain = std::exp2(-plan.cornerFalloffStops * corner);
                                    out0 *= gain; out1 *= gain; out2 *= gain;
                                }
                                if (plan.microGrain > 1e-4f && yLin > 0.003f) {
                                    float u1 = hash21(uint32_t(x), uint32_t(y), 1u);
                                    float u2 = hash21(uint32_t(x), uint32_t(y), 2u);
                                    float noise = (u1 + u2) - 1.0f;
                                    float lumGate = smoothstepF(yLin, 0.004f, 0.035f) * (1.0f - smoothstepF(yLin, 0.65f, 0.95f));
                                    float g = std::max(0.0f, 1.0f + noise * plan.microGrain * lumGate);
                                    out0 *= g; out1 *= g; out2 *= g;
                                }
                                px[0] = out0; px[1] = out1; px[2] = out2;
                            }
                        }
                    });
                    auto tG1 = Clock::now();
                    long long gUs = std::chrono::duration_cast<std::chrono::microseconds>(tG1 - tG0).count();
                    st.grainUs += gUs;
                    t0 += (tG1 - tG0); // Exclude grain sub-pass from chromaDenoiseUs
                }

                prevHy0 = hy0;
            }
            st.chromaDenoiseUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
        } else if (doGrainOrCorner) {
            auto t0 = Clock::now();
            parallelFor(h, [&](int y0, int y1) {
                for (int y = y0; y < y1; y++) {
                    checkpoint(stop);
                    float* rowRgb = rec.data() + size_t(y) * w * 3;
                    float yn = ((float(y) + 0.5f) / float(h) - 0.5f) * 2.0f;
                    for (int x = 0; x < w; x++) {
                        float* px = rowRgb + x * 3;
                        float rgbPos[3] = {px[0], px[1], px[2]};
                        softRolloffNegative(rgbPos);
                        float yLin = rec2020Y(rgbPos);
                        if (yLin <= 1e-7f) continue;

                        float out0 = px[0], out1 = px[1], out2 = px[2];
                        if (plan.cornerFalloffStops > 1e-4f) {
                            float xn = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
                            float r2 = std::clamp((xn * xn + yn * yn) * 0.5f, 0.0f, 1.0f);
                            float corner = smoothstepF(r2, 0.45f, 1.0f);
                            float gain = std::exp2(-plan.cornerFalloffStops * corner);
                            out0 *= gain; out1 *= gain; out2 *= gain;
                        }
                        if (plan.microGrain > 1e-4f && yLin > 0.003f) {
                            float u1 = hash21(uint32_t(x), uint32_t(y), 1u);
                            float u2 = hash21(uint32_t(x), uint32_t(y), 2u);
                            float noise = (u1 + u2) - 1.0f;
                            float lumGate = smoothstepF(yLin, 0.004f, 0.035f) * (1.0f - smoothstepF(yLin, 0.65f, 0.95f));
                            float g = std::max(0.0f, 1.0f + noise * plan.microGrain * lumGate);
                            out0 *= g; out1 *= g; out2 *= g;
                        }
                        px[0] = out0; px[1] = out1; px[2] = out2;
                    }
                }
            });
            st.grainUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
        }
    }

    // Apply pre-LUT dual-scale Guided-Filter log-luminance microcontrast (G4/G5/G5A and G3.1)
    // plus G3.1 wide-radius optical falloff — tiled with exact 2*rWide halo carry-over so scratch
    // memory is ~20 MiB (G4/G5) or ~41 MiB (G3.1) instead of 380-476 MiB full-frame.
    void applyMicrocontrast(std::vector<float>& rec, int w, int h, float effectiveISO,
                            const std::atomic_bool& stop) const {
        if (table.empty() || w < 8 || h < 8) return;
        const float medium = p[4];
        const float fine = p[15];
        const float g31Vig = p[3];
        const bool doMicro = (medium > 1e-4f || fine > 1e-4f);
        if (!doMicro && g31Vig <= 1e-4f) return;

        const int longEdge = std::max(w, h);
        const float clampedISO = std::clamp(std::isfinite(effectiveISO) && effectiveISO > 0.0f ? effectiveISO : 100.0f, 16.0f, 25600.0f);
        const float noiseGate = std::min(1.0f, std::sqrt(160.0f / clampedISO));

        if (doMicro && !isG31Micro()) {
            // Exact G4 / G5 / G5A dual-scale guided filter in z = log2(Y + 0.002), tiled
            const int rWide = std::max(3, int(std::nearbyint(14.0 * double(longEdge) / 4032.0)));
            const int pad = 2 * rWide;
            const int tileH = std::max(256, 2 * pad);
            const bool authWin = authenticWindow();

            std::vector<float> zTile, abTile, smallZTile;
            std::vector<float> zCarry(size_t(pad) * w);
            bool hasCarry = false;

            for (int y0 = 0; y0 < h; y0 += tileH) {
                const int y1 = std::min(h, y0 + tileH);
                const int hy0 = std::max(0, y0 - pad);
                const int hy1 = std::min(h, y1 + pad);
                const int th = hy1 - hy0;

                zTile.resize(size_t(th) * w);
                if (hasCarry && y0 > 0) {
                    const int carryRows = y0 - hy0; // == pad
                    std::memcpy(zTile.data(), zCarry.data(), size_t(carryRows) * w * sizeof(float));
                }
                const int computeStart = (hasCarry && y0 > 0) ? y0 : hy0;
                const int computeRows = hy1 - computeStart;
                parallelFor(computeRows, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        int y = computeStart + r;
                        const float* px = rec.data() + size_t(y) * w * 3;
                        float* zp = zTile.data() + size_t(y - hy0) * w;
                        for (int x = 0; x < w; x++) {
                            float yVal = rec2020Y(px + x * 3);
                            zp[x] = std::log2(std::max(yVal, 0.0f) + 0.002f);
                        }
                    }
                });

                // Save bottom `pad` rows of unmodified z [y1 - pad, y1) for the next tile's top halo.
                if (y1 < h) {
                    const int carryStartY = y1 - pad;
                    std::memcpy(zCarry.data(),
                                zTile.data() + size_t(carryStartY - hy0) * w,
                                size_t(pad) * w * sizeof(float));
                    hasCarry = true;
                }

                guidedFilter(zTile, abTile, smallZTile, w, th, 2, 0.045f * 0.045f, stop);
                guidedFilterAB(zTile, abTile, w, th, rWide, 0.22f * 0.22f, stop);

                parallelFor(y1 - y0, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        checkpoint(stop);
                        int y = y0 + r;
                        int ty = y - hy0;
                        float* row = rec.data() + size_t(y) * w * 3;
                        for (int x = 0; x < w; x++) {
                            float* px = row + x * 3;
                            float rgbPos[3] = {px[0], px[1], px[2]};
                            softRolloffNegative(rgbPos);
                            float yVal = rec2020Y(rgbPos);
                            size_t tIdx = size_t(ty) * w + x;
                            float z = zTile[tIdx];
                            float lo = z, hi = z;
                            for (int dy = -1; dy <= 1; dy++) {
                                int sy = std::clamp(y + dy, 0, h - 1) - hy0;
                                const float* zRow = zTile.data() + size_t(sy) * w;
                                for (int dx = -1; dx <= 1; dx++) {
                                    int sx = std::clamp(x + dx, 0, w - 1);
                                    float v = zRow[sx];
                                    lo = std::min(lo, v);
                                    hi = std::max(hi, v);
                                }
                            }
                            float gate = smoothstepF(yVal, 0.008f, 0.065f)
                                       * (1.0f - smoothstepF(yVal, 0.48f, 1.40f))
                                       * (1.0f - smoothstepF(hi - lo, 0.38f, 1.15f))
                                       * noiseGate;
                            float win = authWin ? (smoothstepF(yVal, 0.065f, 0.18f) * (1.0f - smoothstepF(yVal, 0.50f, 0.78f))) : 0.0f;
                            float sZ = smallZTile[tIdx];
                            float lZ = abTile[tIdx * 2] * z + abTile[tIdx * 2 + 1];
                            float detail = medium * (1.0f + 0.55f * win) * (sZ - lZ) + fine * (z - sZ);
                            float stops = std::clamp(0.09f * std::tanh(gate * detail / 0.09f), lo - z, hi - z);
                            float gain = std::exp2(stops);
                            px[0] = rgbPos[0] * gain;
                            px[1] = rgbPos[1] * gain;
                            px[2] = rgbPos[2] * gain;
                        }
                    }
                });
            }
        } else if (doMicro && isG31Micro()) {
            // Exact G3.1 Guided-Filter microcontrast in z = log2(Y + 0.005) with rHi range clamp, tiled
            double scale = double(longEdge) / 4032.0;
            const int rLo = std::max(1, int(std::nearbyint(scale * 2.0)));
            const int rHi = std::max(3, int(std::nearbyint(scale * 18.0)));
            const int pad = 2 * rHi;
            const int tileH = std::max(256, 2 * pad);
            const float gainAmt = medium * noiseGate;

            std::vector<float> zTile, abTile, zFineTile, zLoTile, zHiTile;
            std::vector<float> zCarry(size_t(pad) * w);
            bool hasCarry = false;

            for (int y0 = 0; y0 < h; y0 += tileH) {
                const int y1 = std::min(h, y0 + tileH);
                const int hy0 = std::max(0, y0 - pad);
                const int hy1 = std::min(h, y1 + pad);
                const int th = hy1 - hy0;

                zTile.resize(size_t(th) * w);
                if (hasCarry && y0 > 0) {
                    std::memcpy(zTile.data(), zCarry.data(), size_t(y0 - hy0) * w * sizeof(float));
                }
                const int computeStart = (hasCarry && y0 > 0) ? y0 : hy0;
                const int computeRows = hy1 - computeStart;
                parallelFor(computeRows, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        int y = computeStart + r;
                        const float* px = rec.data() + size_t(y) * w * 3;
                        float* zp = zTile.data() + size_t(y - hy0) * w;
                        for (int x = 0; x < w; x++) {
                            float yVal = rec2020Y(px + x * 3);
                            zp[x] = std::log2(std::max(yVal, 0.0f) + 0.005f);
                        }
                    }
                });

                if (y1 < h) {
                    const int carryStartY = y1 - pad;
                    std::memcpy(zCarry.data(),
                                zTile.data() + size_t(carryStartY - hy0) * w,
                                size_t(pad) * w * sizeof(float));
                    hasCarry = true;
                }

                guidedFilter(zTile, abTile, zFineTile, w, th, rLo, 0.012f, stop);
                guidedFilterAB(zTile, abTile, w, th, rHi, 0.18f, stop);
                minMaxFilter2D(zTile, zLoTile, zHiTile, w, th, rHi, stop);

                parallelFor(y1 - y0, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        checkpoint(stop);
                        int y = y0 + r;
                        int ty = y - hy0;
                        float* row = rec.data() + size_t(y) * w * 3;
                        for (int x = 0; x < w; x++) {
                            float* px = row + x * 3;
                            float yVal = std::max(rec2020Y(px), 0.0f);
                            size_t tIdx = size_t(ty) * w + x;
                            float z = zTile[tIdx];
                            float zBase = abTile[tIdx * 2] * z + abTile[tIdx * 2 + 1];
                            float band = zFineTile[tIdx] - zBase;
                            float ab = std::abs(band);
                            float gate = smoothstepF(ab, 0.012f, 0.055f) * (1.0f - smoothstepF(ab, 0.45f, 0.95f));
                            float lumGate = smoothstepF(yVal, 0.008f, 0.045f) * (1.0f - smoothstepF(yVal, 0.65f, 1.25f));
                            float delta = std::clamp(gainAmt * gate * band * lumGate, -0.35f, 0.35f);
                            delta = std::clamp(delta, zLoTile[tIdx] - z, zHiTile[tIdx] - z);
                            if (delta != 0.0f && yVal > 1e-6f) {
                                float yNew = std::max(0.0f, std::exp2(z + delta) - 0.005f);
                                float sc = yNew / yVal;
                                px[0] *= sc; px[1] *= sc; px[2] *= sc;
                            }
                        }
                    }
                });
            }
        }

        // Optional G3.1 wide-radius optical falloff (Classic 0.16 stops, Character 0.28 stops)
        if (g31Vig > 1e-4f) {
            parallelFor(h, [&](int y0, int y1) {
                for (int y = y0; y < y1; y++) {
                    float* row = rec.data() + size_t(y) * w * 3;
                    float yn = ((float(y) + 0.5f) / float(h) - 0.5f) * 2.0f;
                    for (int x = 0; x < w; x++) {
                        float xn = ((float(x) + 0.5f) / float(w) - 0.5f) * 2.0f;
                        float r2 = std::clamp((xn * xn + yn * yn) * 0.5f, 0.0f, 1.0f);
                        float falloff = std::exp2(-g31Vig * std::pow(r2, 1.35f));
                        float* px = row + x * 3;
                        px[0] *= falloff; px[1] *= falloff; px[2] *= falloff;
                    }
                }
            });
        }
    }

    // Legacy Engine 1.0 linear-sRGB Oklab 5x5 chroma + edge-preserving luma denoising (wired to p[12]).
    // Processed in 256-row horizontal tiles with 2-row halo carry-over (~12 MiB peak scratch at 12MP).
    void applyLegacyDenoise(std::vector<float>& srgbLin, int w, int h, const std::atomic_bool& stop) const {
        if (p[5] == 0.0f || w < 4 || h < 4) return;
        const float strength = std::clamp(p[12], 0.0f, 1.0f);
        if (strength <= 1e-4f) return;

        constexpr int rad = 2;
        constexpr int tileH = 256;
        float spatialW[5][5];
        const float inv2SigS2 = 0.5f / (1.6f * 1.6f);
        for (int dy = -rad; dy <= rad; dy++) {
            for (int dx = -rad; dx <= rad; dx++) {
                spatialW[dy + rad][dx + rad] = std::exp(-float(dx * dx + dy * dy) * inv2SigS2);
            }
        }

        const float chromaBlend = std::clamp(0.20f + 0.80f * strength, 0.0f, 1.0f);
        const float lumaBlend = std::clamp(0.75f * strength, 0.0f, 0.80f);
        const float sigmaC = 0.025f + 0.060f * strength;
        const float sigmaLForC = 0.045f + 0.030f * strength;
        const float sigmaL = 0.010f + 0.045f * strength;
        const float inv2SigC2 = 0.5f / (sigmaC * sigmaC);
        const float inv2SigLForC2 = 0.5f / (sigmaLForC * sigmaLForC);
        const float inv2SigL2 = 0.5f / (sigmaL * sigmaL);

        const int maxBufRows = std::min(h, tileH + 2 * rad);
        std::vector<float> labTile(size_t(maxBufRows) * w * 3);
        int prevHy0 = 0;

        for (int y0 = 0; y0 < h; y0 += tileH) {
            const int y1 = std::min(h, y0 + tileH);
            const int hy0 = std::max(0, y0 - rad);
            const int hy1 = std::min(h, y1 + rad);

            // Carry over unmodified Oklab halo rows [hy0, y0) before tile writes overwrite srgbLin.
            if (y0 > 0) {
                for (int y = hy0; y < y0; y++) {
                    const float* prevRow = labTile.data() + size_t(y - prevHy0) * w * 3;
                    float* dstRow = labTile.data() + size_t(y - hy0) * w * 3;
                    std::memcpy(dstRow, prevRow, size_t(w) * 3 * sizeof(float));
                }
            }

            // Convert untouched srgbLin rows [y0, hy1) into labTile.
            const int convStart = (y0 == 0) ? hy0 : y0;
            const int convRows = hy1 - convStart;
            parallelFor(convRows, [&](int r0, int r1) {
                for (int r = r0; r < r1; r++) {
                    checkpoint(stop);
                    int y = convStart + r;
                    const float* src = srgbLin.data() + size_t(y) * w * 3;
                    float* dst = labTile.data() + size_t(y - hy0) * w * 3;
                    for (int x = 0; x < w; x++) {
                        srgbToOklab(src + x * 3, dst + x * 3);
                    }
                }
            });

            // 5x5 bilateral filter over tile rows [y0, y1) writing directly back into srgbLin.
            parallelFor(y1 - y0, [&](int r0, int r1) {
                auto fastExpNeg = [](float u) -> float {
                    if (u > 10.0f) return 0.0f;
                    float d = 1.0f + u * (1.0f + u * (0.5f + u * (0.1666667f + u * 0.0416667f)));
                    return 1.0f / d;
                };
                for (int r = r0; r < r1; r++) {
                    checkpoint(stop);
                    int y = y0 + r;
                    float* outRow = srgbLin.data() + size_t(y) * w * 3;
                    const float* cRow = labTile.data() + size_t(y - hy0) * w * 3;
                    for (int x = 0; x < w; x++) {
                        float* px = outRow + x * 3;
                        const float* cLab = cRow + x * 3;
                        float cL = cLab[0], cA = cLab[1], cB = cLab[2];
                        if (cL <= 1e-6f) continue;

                        float lSum = 0.0f, lWSum = 0.0f;
                        float aSum = 0.0f, bSum = 0.0f, cWSum = 0.0f;
                        for (int dy = -rad; dy <= rad; dy++) {
                            int sy = std::clamp(y + dy, 0, h - 1);
                            const float* nRow = labTile.data() + size_t(sy - hy0) * w * 3;
                            for (int dx = -rad; dx <= rad; dx++) {
                                int sx = std::clamp(x + dx, 0, w - 1);
                                const float* nLab = nRow + sx * 3;
                                float dL = nLab[0] - cL;
                                float dA = nLab[1] - cA;
                                float dB = nLab[2] - cB;
                                float dL2 = dL * dL;
                                float sw = spatialW[dy + rad][dx + rad];
                                float lw = sw * fastExpNeg(dL2 * inv2SigL2);
                                lSum += lw * nLab[0];
                                lWSum += lw;
                                float cw = sw * fastExpNeg(dL2 * inv2SigLForC2 + (dA * dA + dB * dB) * inv2SigC2);
                                aSum += cw * nLab[1];
                                bSum += cw * nLab[2];
                                cWSum += cw;
                            }
                        }
                        float newL = (lWSum > 1e-7f) ? (cL + lumaBlend * (lSum / lWSum - cL)) : cL;
                        float newA = (cWSum > 1e-7f) ? (cA + chromaBlend * (aSum / cWSum - cA)) : cA;
                        float newB = (cWSum > 1e-7f) ? (cB + chromaBlend * (bSum / cWSum - cB)) : cB;
                        float modLab[3] = {newL, newA, newB};
                        float recon[3];
                        oklabToSrgb(modLab, recon);
                        px[0] = std::max(recon[0], 0.0f);
                        px[1] = std::max(recon[1], 0.0f);
                        px[2] = std::max(recon[2], 0.0f);
                    }
                }
            });

            prevHy0 = hy0;
        }
    }

    // Legacy Engine 1.0 point transform (linear highlight shoulder + warmth + sat + 5-anchor tone curve)
    V applyLegacy(V c, bool& compressed) const {
        // Pure highlight-only C1 shoulder (identity <= 0.85, matching RawEngine.swift)
        double r = std::max(c[0], 0.0), g = std::max(c[1], 0.0), b = std::max(c[2], 0.0);
        double peak = std::max({r, g, b});
        if (peak > 0.85) {
            double u = (peak - 0.85) / 0.15;
            double mapped = 0.85 + 0.15 * (u / (1.0 + u));
            double sc = mapped / peak;
            r *= sc; g *= sc; b *= sc;
            compressed = true;
        }
        V out = {r, g, b};
        double lum = luminance(out);
        double curve[5] = {
            0.0,
            std::clamp(0.25 + p[9] * 0.10 - p[6] * 0.07, 0.02, 0.45),
            std::clamp(0.50 + p[9] * 0.03, 0.25, 0.75),
            std::clamp(0.75 + p[6] * 0.07 - p[10] * 0.07, 0.55, 0.96),
            std::clamp(1.0 - p[10] * 0.015, 0.90, 1.0)
        };
        for (int k = 0; k < 3; k++) {
            double v = lum + (out[k] - lum) * (1.0 + p[7]);
            if (p[7] > -0.99) v *= 1.0 + (1 - k) * p[8] * 0.25;
            // Apply 5-anchor tone curve in sRGB perceptual space (matching CIToneCurve)
            double clamped = std::clamp(v, 0.0, 1.0);
            double srgb = clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * std::pow(clamped, 1.0 / 2.4) - 0.055;
            double t = std::clamp(srgb, 0.0, 1.0) * 4.0;
            int j = std::min(3, int(t));
            double z = curve[j] + (t - j) * (curve[j + 1] - curve[j]);
            out[k] = z <= 0.04045 ? z / 12.92 : std::pow((z + 0.055) / 1.055, 2.4);
        }
        return out;
    }

    // Legacy Engine 1.0 optional sharpness & deterministic grain (only runs for Legacy profiles!).
    // Uses a 256-row tiled luma buffer (< 1 MiB vs 36 MiB full-frame RGB copy) and separates
    // sharpness (lumaMicrocontrastUs) and grain (grainUs) stage timings.
    void finishLegacy(std::vector<uint8_t>& pixels, int w, int h, const std::atomic_bool& stop,
                      StageTimings& st) const {
        if (p[5] == 0.0f || w < 3 || h < 3) return;
        using Clock = std::chrono::steady_clock;
        double sharp = p[11], grainAmt = p[13];
        if (sharp > 1e-4) {
            auto t0 = Clock::now();
            constexpr int tileH = 256;
            auto luma = [](const uint8_t* q) -> uint8_t { return uint8_t((54 * q[0] + 183 * q[1] + 19 * q[2]) >> 8); };
            std::vector<uint8_t> lumaTile(size_t(std::min(h, tileH + 2)) * w);
            std::vector<uint8_t> carryRow(static_cast<size_t>(w));
            bool hasCarry = false;
            for (int y0 = 1; y0 < h - 1; y0 += tileH) {
                int y1 = std::min(h - 1, y0 + tileH);
                int hy0 = y0 - 1;
                int hy1 = y1 + 1; // exclusive -> includes row y1
                if (hasCarry) {
                    std::memcpy(lumaTile.data(), carryRow.data(), size_t(w));
                }
                int startRow = hasCarry ? y0 : hy0;
                parallelFor(hy1 - startRow, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        int y = startRow + r;
                        const uint8_t* src = pixels.data() + size_t(y) * w * 3;
                        uint8_t* dst = lumaTile.data() + size_t(y - hy0) * w;
                        for (int x = 0; x < w; x++) dst[x] = luma(src + x * 3);
                    }
                });
                if (y1 < h - 1) {
                    std::memcpy(carryRow.data(), lumaTile.data() + size_t(y1 - 1 - hy0) * w, size_t(w));
                    hasCarry = true;
                }
                parallelFor(y1 - y0, [&](int r0, int r1) {
                    for (int r = r0; r < r1; r++) {
                        checkpoint(stop);
                        int y = y0 + r;
                        const uint8_t* lm1 = lumaTile.data() + size_t(y - 1 - hy0) * w;
                        const uint8_t* l0  = lumaTile.data() + size_t(y - hy0) * w;
                        const uint8_t* lp1 = lumaTile.data() + size_t(y + 1 - hy0) * w;
                        uint8_t* outRow = pixels.data() + size_t(y) * w * 3;
                        for (int x = 1; x < w - 1; x++) {
                            double avg = (lm1[x - 1] + lm1[x] + lm1[x + 1] +
                                          l0[x - 1]  + l0[x]  + l0[x + 1] +
                                          lp1[x - 1] + lp1[x] + lp1[x + 1]) / 9.0;
                            double delta = std::clamp(sharp * (double(l0[x]) - avg) * 0.65, -8.0, 8.0);
                            uint8_t* out = outRow + x * 3;
                            for (int k = 0; k < 3; k++) {
                                out[k] = uint8_t(std::clamp(double(out[k]) + delta + 0.5, 0.0, 255.0));
                            }
                        }
                    }
                });
            }
            st.lumaMicrocontrastUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
        }
        if (grainAmt > 1e-4) {
            auto t0 = Clock::now();
            parallelFor(h - 2, [&](int r0, int r1) {
                for (int y = r0 + 1; y < r1 + 1; y++) {
                    checkpoint(stop);
                    uint8_t* outRow = pixels.data() + size_t(y) * w * 3;
                    for (int x = 1; x < w - 1; x++) {
                        double u = (hash21(uint32_t(x), uint32_t(y), 3u) + hash21(uint32_t(x), uint32_t(y), 4u) - 1.0) * grainAmt * 14.0;
                        uint8_t* out = outRow + x * 3;
                        for (int k = 0; k < 3; k++) {
                            out[k] = uint8_t(std::clamp(double(out[k]) + u + 0.5, 0.0, 255.0));
                        }
                    }
                }
            });
            st.grainUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
        }
    }

    // Backwards-compatible point apply (used by Native_monitor live preview helper).
    V apply(V c, int x, int y, int w, int h, bool& compressed) const {
        if (!table.empty()) {
            if (p[3] > 0) {
                double dx = (x + .5) / w - .5, dy = (y + .5) / h - .5, r2 = 2 * (dx * dx + dy * dy);
                double falloff = exp2(-p[3] * std::pow(r2, 1.35));
                for (auto& v : c) v *= falloff;
            }
            return lookup(to2020 * c, table.data());
        }
        if (p[5] != 0.0f) return applyLegacy(c, compressed);
        return display(c, compressed);
    }
};
}
