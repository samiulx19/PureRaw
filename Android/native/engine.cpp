#include "look.h"
#include "vulkan_burst.h"
#include "dng_writer.h"
#include "tone.h"
#include "photo_render.h"
#include "g7_render.h"
#include "fast_jpeg.h"
#include <iomanip>
#include <sstream>
#include <iostream>
#include <cstdio>
#ifdef _WIN32
#include <windows.h>
#include <psapi.h>
#else
#include <sys/resource.h>
#endif
#ifdef __ANDROID__
#include <jni.h>
#endif

namespace pure {
std::atomic_bool stop{false};

long peakKiB() {
#ifdef _WIN32
    PROCESS_MEMORY_COUNTERS counters{};
    return GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters)) ?
        long(counters.PeakWorkingSetSize / 1024) : -1;
#else
    struct rusage r{};
    return getrusage(RUSAGE_SELF, &r) ? -1 : r.ru_maxrss;
#endif
}

long currentRssKiB() {
#ifdef _WIN32
    PROCESS_MEMORY_COUNTERS counters{};
    return GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters)) ?
        long(counters.WorkingSetSize / 1024) : -1;
#else
    std::ifstream f("/proc/self/status");
    std::string line;
    while (std::getline(f, line)) {
        if (line.rfind("VmRSS:", 0) == 0) {
            std::istringstream iss(line.substr(6));
            long kb = -1;
            if (iss >> kb) return kb;
        }
    }
    return -1;
#endif
}

// Baseline bilinear demosaic preserved for Sensor Baseline regression parity.
inline V demosaicBilinear(const Frame& f, int x, int y) {
    auto& a = f.active;
    int l = x == a[0] ? 1 : -1, r = x == a[2] ? -1 : 1;
    int u = y == a[1] ? f.w : -f.w, d = y == a[3] ? -f.w : f.w;
    auto p = f.linear.data() + size_t(y) * f.w + x;
    int k = f.channel(y, x);
    V c{};
    c[k] = p[0];
    if (k == 1) {
        int h = f.channel(y, x + l);
        c[h] = 0.5 * (p[l] + p[r]);
        c[2 - h] = 0.5 * (p[u] + p[d]);
    } else {
        c[1] = 0.25 * (p[l] + p[r] + p[u] + p[d]);
        c[2 - k] = 0.25 * (p[l + u] + p[r + u] + p[l + d] + p[r + d]);
    }
    return c;
}

// Pass 1 of Hamilton-Adams Color-Difference Demosaicing: edge-directed Green plane over row slice [gY0, gY1].
inline void reconstructGreenStrip(const Frame& f, int gY0, int gY1, std::vector<float>& greenTile,
                                  const std::atomic_bool& cancel) {
    const auto& a = f.active;
    const int ax0 = a[0], ay0 = a[1], ax1 = a[2], ay1 = a[3];
    const int W = f.w;
    const int stripH = gY1 - gY0 + 1;
    greenTile.resize(size_t(stripH) * W);
    parallelFor(stripH, [&](int r0, int r1) {
        for (int ry = r0; ry < r1; ry++) {
            checkpoint(cancel);
            int y = gY0 + ry;
            const float* srcRow = f.linear.data() + size_t(y) * W;
            float* gRow = greenTile.data() + size_t(ry) * W;
            for (int x = ax0; x <= ax1; x++) {
                int k = f.channel(y, x);
                if (k == 1) {
                    gRow[x] = srcRow[x];
                } else {
                    int l = x == ax0 ? 1 : -1, r = x == ax1 ? -1 : 1;
                    int u = y == ay0 ? W : -W, d = y == ay1 ? -W : W;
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
                        float wH = 1.0f / (dH * dH);
                        float wV = 1.0f / (dV * dV);
                        float gEst = (gH * wH + gV * wV) / (wH + wV);
                        float gLo = std::min({gL, gR, gU, gD});
                        float gHi = std::max({gL, gR, gU, gD});
                        gRow[x] = std::clamp(gEst, gLo, gHi);
                    } else {
                        gRow[x] = 0.25f * (gL + gR + gU + gD);
                    }
                }
            }
        }
    });
}

inline float softClipU8(uint8_t rawU8) {
    // Real CMOS sensors typically saturate at ~95-98% of the DNG WhiteLevel tag (e.g. 3968/4095 = 0.964).
    // Smooth knee across 240..247 (0.941..0.969) catches physical green clipping before magenta casts form.
    float v = float(rawU8);
    if (v <= 240.0f) return 0.0f;
    if (v >= 247.0f) return 1.0f;
    float t = (v - 240.0f) / 7.0f;
    return t * t * (3.0f - 2.0f * t);
}

// Fast exact 9-element median via optimal 19-comparator sorting network (zero allocation).
inline float median9(float a[9]) {
    auto sw = [&](int i, int j) { if (a[i] > a[j]) std::swap(a[i], a[j]); };
    sw(1, 2); sw(4, 5); sw(7, 8);
    sw(0, 1); sw(3, 4); sw(6, 7);
    sw(1, 2); sw(4, 5); sw(7, 8);
    sw(0, 3); sw(5, 8); sw(4, 7);
    sw(3, 6); sw(1, 4); sw(2, 5);
    sw(4, 7); sw(4, 2); sw(6, 4);
    sw(4, 2);
    return a[4];
}

// Edge-gated 3x3 color-difference (R-G, B-G) median false-color / zipper suppression (Freeman 1988).
// Leaves Green luminance 100% untouched and skips flat/low-contrast pixels and clipped highlights,
// eliminating thin-wire magenta/cyan Bayer aliasing without softening textures or shifting flat patches.
inline void suppressFalseColorStrip(const std::vector<float>& wbExt, const std::vector<uint8_t>& clipExt,
                                    std::vector<float>& wbOut, int extRows, int rowOff, int tileRows, int sw,
                                    const std::atomic_bool& stop) {
    wbOut.resize(size_t(tileRows) * sw * 3);
    parallelFor(tileRows, [&](int r0, int r1) {
        for (int r = r0; r < r1; r++) {
            checkpoint(stop);
            int er = r + rowOff;
            int erU = std::max(0, er - 1);
            int erD = std::min(extRows - 1, er + 1);
            const float* rowU = wbExt.data() + size_t(erU) * sw * 3;
            const float* rowC = wbExt.data() + size_t(er)  * sw * 3;
            const float* rowD = wbExt.data() + size_t(erD) * sw * 3;
            const uint8_t* clipC = clipExt.data() + size_t(er) * sw * 3;
            float* dst = wbOut.data() + size_t(r) * sw * 3;

            for (int i = 0; i < sw; i++) {
                float rC = rowC[i * 3];
                float gC = rowC[i * 3 + 1];
                float bC = rowC[i * 3 + 2];
                const uint8_t* rc = clipC + i * 3;
                if (i == 0 || i == sw - 1 || rc[0] > 240 || rc[1] > 240 || rc[2] > 240) {
                    dst[i * 3] = rC; dst[i * 3 + 1] = gC; dst[i * 3 + 2] = bC;
                    continue;
                }
                // Check local Green luminance contrast (cheap early-out for ~80% of image pixels)
                float g00 = rowU[(i - 1) * 3 + 1], g01 = rowU[i * 3 + 1], g02 = rowU[(i + 1) * 3 + 1];
                float g10 = rowC[(i - 1) * 3 + 1],                        g12 = rowC[(i + 1) * 3 + 1];
                float g20 = rowD[(i - 1) * 3 + 1], g21 = rowD[i * 3 + 1], g22 = rowD[(i + 1) * 3 + 1];
                float gLo = std::min({g00, g01, g02, g10, gC, g12, g20, g21, g22});
                float gHi = std::max({g00, g01, g02, g10, gC, g12, g20, g21, g22});
                float relContrast = (gHi - gLo) / (std::max(0.0f, gC) + 0.035f);
                if (relContrast <= 0.14f) {
                    dst[i * 3] = rC; dst[i * 3 + 1] = gC; dst[i * 3 + 2] = bC;
                    continue;
                }
                float cdR[9] = {
                    rowU[(i - 1) * 3] - g00, rowU[i * 3] - g01, rowU[(i + 1) * 3] - g02,
                    rowC[(i - 1) * 3] - g10, rC - gC,           rowC[(i + 1) * 3] - g12,
                    rowD[(i - 1) * 3] - g20, rowD[i * 3] - g21, rowD[(i + 1) * 3] - g22
                };
                float cdB[9] = {
                    rowU[(i - 1) * 3 + 2] - g00, rowU[i * 3 + 2] - g01, rowU[(i + 1) * 3 + 2] - g02,
                    rowC[(i - 1) * 3 + 2] - g10, bC - gC,               rowC[(i + 1) * 3 + 2] - g12,
                    rowD[(i - 1) * 3 + 2] - g20, rowD[i * 3 + 2] - g21, rowD[(i + 1) * 3 + 2] - g22
                };
                float medR = median9(cdR);
                float medB = median9(cdB);
                float wEdge = smoothstepF(relContrast, 0.14f, 0.48f) * 0.88f;
                dst[i * 3]     = gC + (rC - gC) + wEdge * (medR - (rC - gC));
                dst[i * 3 + 1] = gC;
                dst[i * 3 + 2] = gC + (bC - gC) + wEdge * (medB - (bC - gC));
            }
        }
    });
}

// Pass 2 of Hamilton-Adams Color-Difference Demosaicing reading tiled green strip [gY0, gY1].
inline void demosaicColorDiffStrip(const Frame& f, const std::vector<float>& greenTile, int gY0, int x, int y,
                                   float outRaw[3], uint8_t rawClip[3]) {
    const auto& a = f.active;
    const int W = f.w;
    int l = x == a[0] ? 1 : -1, r = x == a[2] ? -1 : 1;
    int u = y == a[1] ? W : -W, d = y == a[3] ? -W : W;
    size_t idx = size_t(y) * W + x;
    size_t gIdx = size_t(y - gY0) * W + x;
    const float* p = f.linear.data() + idx;
    const float* g = greenTile.data() + gIdx;
    const uint8_t* rl = f.rawLevel.data() + idx;
    int k = f.channel(y, x);

    float g0 = g[0];
    outRaw[1] = g0;
    if (k == 1) {
        int hCh = f.channel(y, x + l);
        float cdH = 0.5f * ((p[l] - g[l]) + (p[r] - g[r]));
        float cdV = 0.5f * ((p[u] - g[u]) + (p[d] - g[d]));
        outRaw[hCh] = g0 + cdH;
        outRaw[2 - hCh] = g0 + cdV;

        rawClip[1] = rl[0];
        rawClip[hCh] = std::max(rl[l], rl[r]);
        rawClip[2 - hCh] = std::max(rl[u], rl[d]);
    } else {
        outRaw[k] = p[0];
        float cdLU = p[l + u] - g[l + u];
        float cdRD = p[r + d] - g[r + d];
        float cdRU = p[r + u] - g[r + u];
        float cdLD = p[l + d] - g[l + d];
        float gradD1 = 0.0005f + std::abs(p[l + u] - p[r + d]) + std::abs(g[l + u] - g[r + d]);
        float gradD2 = 0.0005f + std::abs(p[r + u] - p[l + d]) + std::abs(g[r + u] - g[l + d]);
        float w1 = 1.0f / (gradD1 * gradD1);
        float w2 = 1.0f / (gradD2 * gradD2);
        float cdOpp = (0.5f * (cdLU + cdRD) * w1 + 0.5f * (cdRU + cdLD) * w2) / (w1 + w2);
        outRaw[2 - k] = g0 + cdOpp;

        rawClip[k] = rl[0];
        rawClip[1] = std::max({rl[l], rl[r], rl[u], rl[d]});
        rawClip[2 - k] = std::max({rl[l + u], rl[r + u], rl[l + d], rl[r + d]});
    }
}

inline size_t oriented(int x, int y, int w, int h, int o) {
    if (o == 2 || o == 3 || o == 7 || o == 8) x = w - 1 - x;
    if (o == 3 || o == 4 || o == 6 || o == 7) y = h - 1 - y;
    return o >= 5 ? size_t(x) * h + y : size_t(y) * w + x;
}

inline std::array<float, 4> orientFaceBox(const std::array<float, 4>& fb, int o) {
    auto mapPt = [&](float u, float v) -> std::pair<float, float> {
        if (o == 2 || o == 3 || o == 7 || o == 8) u = 1.0f - u;
        if (o == 3 || o == 4 || o == 6 || o == 7) v = 1.0f - v;
        if (o >= 5) return {v, u};
        return {u, v};
    };
    auto p0 = mapPt(std::clamp(fb[0], 0.0f, 1.0f), std::clamp(fb[1], 0.0f, 1.0f));
    auto p1 = mapPt(std::clamp(fb[2], 0.0f, 1.0f), std::clamp(fb[3], 0.0f, 1.0f));
    return {
        std::min(p0.first, p1.first),
        std::min(p0.second, p1.second),
        std::max(p0.first, p1.first),
        std::max(p0.second, p1.second)
    };
}

struct Metrics {
    double mean = 0;
    double streetTrimEV = 0;
    int compressed = 0, over = 0, negative = 0, preDenoiseNegative = 0, white[3]{}, black[3]{};
    long long highlightsReconstructed = 0;
    long rssPeakRenderKiB = -1;
};

struct RenderComputeInfo {
    std::string chromaBackendUsed = "cpu";
    std::string g6BackendUsed = "n/a";
    std::string gpuDevice;
    bool gpuResidentChain = false;
    bool directUmaZeroCopy = false;
    bool directJpegWritten = false;
};

inline std::string jsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        if (c == '\\') out += "\\\\";
        else if (c == '"') out += "\\\"";
        else if (c == '\n') out += "\\n";
        else if (c == '\r') out += "\\r";
        else if (c >= 0x20) out.push_back(char(c));
    }
    return out;
}

// Full PureRAW computational rendering pipeline (CPU-5 / VK-1):
//   Sensor Baseline (!recipe.styled()): exact preserved neutral baseline path
//   Styled G5/G5A/G4/G3.1/Legacy (or Fused DNG only when emitJpeg == false):
//     1. Multithreaded Hamilton-Adams color-difference demosaic
//     2. Pre-matrix camera-space highlight reconstruction (eliminates pink/magenta highlights)
//     2b. Optional streaming Computational Linear DNG export (exact same scene-linear camera RGB)
//     3. Oriented linear Rec.2020 D65 conversion + radial vignette + BaselineExposure + bounded Street trim
//     4. Pre-LUT linear Oklab 7x7 chroma bilateral + restrained shadow luma NR + subtle corner falloff + filmic micro-grain
//     5. Pre-LUT dual-scale Guided-Filter log-luminance microcontrast (+ G3.1 optical falloff)
//     6. 33^3 tetrahedral LUT (or Legacy shoulder + sRGB curve) + single sRGB OETF
std::vector<uint8_t> render(Frame& f, const Color& color, Metrics& m, const Recipe& recipe,
                            int step, float effectiveISO, const TexturePlan& texPlan,
                            float effectiveFrames, StageTimings& st, ToneMetrics& tm,
                            StreamingLinearDngWriter* dngWriter = nullptr, bool emitJpeg = true,
                            long long* fusedDngWriteUs = nullptr,
                            ComputeBackend backend = ComputeBackend::Auto,
                            RenderComputeInfo* rci = nullptr,
                            const char* directJpegPath = nullptr,
                            G7SceneAnalysis* g7Sa = nullptr,
                            int mergedFrames = 1,
                            const SpatialNoiseMap* spatialNoise = nullptr,
                            float minTileEffFrames = 1.0f,
                            float maxTileGain = 1.0f) {
    using Clock = std::chrono::steady_clock;
    auto addUs = [](long long& acc, Clock::time_point t0) {
        acc += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - t0).count();
    };
    const int sw = f.cw / step, sh = f.ch / step;
    const int ow = f.orientation >= 5 ? sh : sw;
    const int oh = f.orientation >= 5 ? sw : sh;
    const size_t totalPx = size_t(ow) * oh;

    const double cx = f.radial[5] * (f.active[2] - f.active[0] + 1);
    const double cy = f.radial[6] * (f.active[3] - f.active[1] + 1);
    const double rx = std::max(cx, f.active[2] - f.active[0] + 1 - cx);
    const double ry = std::max(cy, f.active[3] - f.active[1] + 1 - cy);
    const double invR2 = 1.0 / (rx * rx + ry * ry);

    auto radialGain = [&](int x, int y) -> double {
        if (!f.vignette) return 1.0;
        double dx = x + 0.5 - f.active[0] - cx;
        double dy = y + 0.5 - f.active[1] - cy;
        double t = (dx * dx + dy * dy) * invR2, v = 0.0;
        for (int k = 4; k >= 0; k--) v = t * (f.radial[k] + v);
        double g = 1.0 + v;
        check(g > 0.0, "Negative radial gain");
        return g;
    };

    // Fast path for Sensor Baseline (preserves exact validate.py & 48-file baseline contract, multithreaded!)
    // Skip fast path if streaming Linear DNG is requested or input is already LinearRaw.
    if (!recipe.styled() && !f.isLinearRaw && (!dngWriter || !dngWriter->isOpen()) && emitJpeg) {
        auto t0 = Clock::now();
        std::vector<uint8_t> rgb(totalPx * 3);
        const double gain = std::exp2(color.ev + recipe.p[0]);
        std::mutex accMu;
        parallelFor(sh, [&](int j0, int j1) {
            Metrics local{};
            for (int j = j0; j < j1; j++) {
                checkpoint(stop);
                int y = f.top + j * step;
                for (int i = 0; i < sw; i++) {
                    int x = f.left + i * step;
                    V c = color.matrix * demosaicBilinear(f, x, y);
                    double scale = gain * radialGain(x, y);
                    for (double& v : c) { v *= scale; check(std::isfinite(v), "Nonfinite pixel"); }
                    double lum = luminance(c);
                    local.mean += lum;
                    local.over += lum > 1.0;
                    local.negative += lum <= 0.0;
                    bool comp = false;
                    V out = display(c, comp);
                    local.compressed += comp;
                    size_t dstIdx = 3 * oriented(i, j, sw, sh, f.orientation);
                    for (int k = 0; k < 3; k++) {
                        int v = encode(out[k]);
                        local.black[k] += (v == 0);
                        local.white[k] += (v == 255);
                        rgb[dstIdx + k] = uint8_t(v);
                    }
                }
            }
            std::lock_guard<std::mutex> lock(accMu);
            m.mean += local.mean; m.over += local.over; m.negative += local.negative;
            m.compressed += local.compressed;
            for (int k = 0; k < 3; k++) { m.black[k] += local.black[k]; m.white[k] += local.white[k]; }
        });
        m.mean /= double(totalPx);
        std::vector<float>().swap(f.linear);
        std::vector<uint8_t>().swap(f.rawLevel);
        addUs(st.demosaicUs, t0);
        return rgb;
    }

    // Styled / Computational Linear DNG path (G5 / G5A / G4 / G3.1 / Legacy / G6 / Fused DNG)
    // 1 & 2. Tiled Hamilton-Adams color-difference demosaic -> camera-space highlight reconstruction ->
    //        optional streaming Linear DNG write -> oriented linear Rec.2020 (or linear sRGB) + early raw release.
    const bool isLegacy = recipe.p[5] != 0.0f;
    const bool isBaselineOnly = !recipe.styled();
    const M& workingMat = (isLegacy || isBaselineOnly) ? color.wbMatrix : color.wbToRec2020;
    const double baseGain = std::exp2(color.ev);

    // Prepare GPU-resident planar Rec.2020 work buffers for full-res G6 renders on Vulkan:
    // On UMA SoCs (Dimensity 9400 Mali-G925 / Intel UHD), demosaic scatters directly into mapped
    // pooled GPU buffers -> ZERO 143 MiB CPU work alloc and ZERO 143 MiB upload memcpy!
    G6GpuWorkTarget g6Target{};
    std::vector<float> cpuPlanarR, cpuPlanarG, cpuPlanarB;
    std::vector<float> work;
    float* dstR = nullptr;
    float* dstG = nullptr;
    float* dstB = nullptr;
    bool usePlanarG6 = false;
    if (emitJpeg) {
        if ((recipe.useG6Engine() || recipe.useG7Engine()) && step == 1 && backend != ComputeBackend::Cpu && ow >= 4 && oh >= 4) {
            std::string prepErr;
            if (vk_detail::VulkanBurstContext::instance().prepareG6Work(ow, oh, g6Target, prepErr) && g6Target.gpuReady) {
                usePlanarG6 = true;
                if (g6Target.directUma) {
                    dstR = g6Target.r;
                    dstG = g6Target.g;
                    dstB = g6Target.b;
                } else {
                    cpuPlanarR.resize(totalPx);
                    cpuPlanarG.resize(totalPx);
                    cpuPlanarB.resize(totalPx);
                    dstR = cpuPlanarR.data();
                    dstG = cpuPlanarG.data();
                    dstB = cpuPlanarB.data();
                }
                if (rci && rci->gpuDevice.empty()) rci->gpuDevice = g6Target.deviceName;
            }
        }
        if (!usePlanarG6) {
            work.resize(totalPx * 3);
        }
    }

    std::mutex accMu;
    double preTrimSumY = 0.0;
    auto sampleRss = [&]() {
        long r = currentRssKiB();
        if (r > m.rssPeakRenderKiB) m.rssPeakRenderKiB = r;
    };
    sampleRss();

    // Shared cache-friendly oriented matrix scatter (32-column L1-tiled transpose when f.orientation >= 5
    // so rotated portrait captures write contiguous 512-byte cache-line bursts into UMA/DRAM).
    auto scatterMatrixStrip = [&](const float* srcStrip, int srcStridePixels, int jStart, int tileRows,
                                  const M& mat, bool applyRadial, bool useStepCoords) {
        const float m0 = float(mat.a[0]), m1 = float(mat.a[1]), m2 = float(mat.a[2]);
        const float m3 = float(mat.a[3]), m4 = float(mat.a[4]), m5 = float(mat.a[5]);
        const float m6 = float(mat.a[6]), m7 = float(mat.a[7]), m8 = float(mat.a[8]);
        const float bg = float(baseGain);
        const float yW0 = (isLegacy || isBaselineOnly) ? 0.2126f : kRecY[0];
        const float yW1 = (isLegacy || isBaselineOnly) ? 0.7152f : kRecY[1];
        const float yW2 = (isLegacy || isBaselineOnly) ? 0.0722f : kRecY[2];
        const int o = f.orientation;
        const int jEnd = jStart + tileRows;

        if (o >= 5) {
            constexpr int kTileW = 32;
            const int nBlocks = (sw + kTileW - 1) / kTileW;
            const bool flipX = (o == 7 || o == 8);
            const bool flipY = (o == 6 || o == 7);
            const int dstColBase = flipY ? (sh - jEnd) : jStart;

            parallelFor(nBlocks, [&](int b0, int b1) {
                std::vector<float> tR(size_t(kTileW) * tileRows);
                std::vector<float> tG(size_t(kTileW) * tileRows);
                std::vector<float> tB(size_t(kTileW) * tileRows);
                double localSumY = 0.0;
                long long localOver = 0, localNeg = 0;

                for (int blk = b0; blk < b1; blk++) {
                    checkpoint(stop);
                    const int i0 = blk * kTileW;
                    const int cols = std::min(kTileW, sw - i0);
                    for (int r = 0; r < tileRows; r++) {
                        const int j = jStart + r;
                        const int y = f.top + j * step;
                        const int c = flipY ? (tileRows - 1 - r) : r;
                        const float* rowSrc = useStepCoords
                            ? (srcStrip + size_t(y) * srcStridePixels * 3)
                            : (srcStrip + size_t(r) * srcStridePixels * 3);
                        for (int di = 0; di < cols; di++) {
                            const int i = i0 + di;
                            const int x = f.left + i * step;
                            const float* sp = useStepCoords ? (rowSrc + size_t(x) * 3) : (rowSrc + size_t(i) * 3);
                            const float s0 = sp[0], s1 = sp[1], s2 = sp[2];
                            const float scale = applyRadial ? float(baseGain * radialGain(x, y)) : bg;
                            const float f0 = (m0 * s0 + m1 * s1 + m2 * s2) * scale;
                            const float f1 = (m3 * s0 + m4 * s1 + m5 * s2) * scale;
                            const float f2 = (m6 * s0 + m7 * s1 + m8 * s2) * scale;
                            check(std::isfinite(f0) && std::isfinite(f1) && std::isfinite(f2), "Nonfinite pixel");
                            const float lum = yW0 * f0 + yW1 * f1 + yW2 * f2;
                            localSumY += double(lum);
                            if (lum > 1.0f) localOver++;
                            if (lum <= 0.0f) localNeg++;
                            const size_t tIdx = size_t(di) * tileRows + size_t(c);
                            tR[tIdx] = f0;
                            tG[tIdx] = f1;
                            tB[tIdx] = f2;
                        }
                    }
                    // Flush contiguous destination rows (tileRows floats = 512B cache-line bursts!)
                    for (int di = 0; di < cols; di++) {
                        const int i = i0 + di;
                        const int dstRow = flipX ? (sw - 1 - i) : i;
                        const size_t dstBase = size_t(dstRow) * sh + size_t(dstColBase);
                        const size_t srcBase = size_t(di) * tileRows;
                        if (usePlanarG6) {
                            std::memcpy(dstR + dstBase, tR.data() + srcBase, size_t(tileRows) * sizeof(float));
                            std::memcpy(dstG + dstBase, tG.data() + srcBase, size_t(tileRows) * sizeof(float));
                            std::memcpy(dstB + dstBase, tB.data() + srcBase, size_t(tileRows) * sizeof(float));
                        } else {
                            float* wOut = work.data() + dstBase * 3;
                            for (int c = 0; c < tileRows; c++) {
                                wOut[c * 3]     = tR[srcBase + c];
                                wOut[c * 3 + 1] = tG[srcBase + c];
                                wOut[c * 3 + 2] = tB[srcBase + c];
                            }
                        }
                    }
                }
                std::lock_guard<std::mutex> lock(accMu);
                preTrimSumY += localSumY;
                m.over += int(localOver);
                m.preDenoiseNegative += int(localNeg);
            });
        } else {
            const bool flipX = (o == 2 || o == 3);
            const bool flipY = (o == 3 || o == 4);
            parallelFor(tileRows, [&](int r0, int r1) {
                double localSumY = 0.0;
                long long localOver = 0, localNeg = 0;
                for (int r = r0; r < r1; r++) {
                    checkpoint(stop);
                    const int j = jStart + r;
                    const int y = f.top + j * step;
                    const int dstRow = flipY ? (sh - 1 - j) : j;
                    const size_t dstRowBase = size_t(dstRow) * sw;
                    const float* rowSrc = useStepCoords
                        ? (srcStrip + size_t(y) * srcStridePixels * 3)
                        : (srcStrip + size_t(r) * srcStridePixels * 3);
                    for (int i = 0; i < sw; i++) {
                        const int x = f.left + i * step;
                        const float* sp = useStepCoords ? (rowSrc + size_t(x) * 3) : (rowSrc + size_t(i) * 3);
                        const float s0 = sp[0], s1 = sp[1], s2 = sp[2];
                        const float scale = applyRadial ? float(baseGain * radialGain(x, y)) : bg;
                        const float f0 = (m0 * s0 + m1 * s1 + m2 * s2) * scale;
                        const float f1 = (m3 * s0 + m4 * s1 + m5 * s2) * scale;
                        const float f2 = (m6 * s0 + m7 * s1 + m8 * s2) * scale;
                        check(std::isfinite(f0) && std::isfinite(f1) && std::isfinite(f2), "Nonfinite pixel");
                        const float lum = yW0 * f0 + yW1 * f1 + yW2 * f2;
                        localSumY += double(lum);
                        if (lum > 1.0f) localOver++;
                        if (lum <= 0.0f) localNeg++;
                        const size_t dstIdx = dstRowBase + size_t(flipX ? (sw - 1 - i) : i);
                        if (usePlanarG6) {
                            dstR[dstIdx] = f0;
                            dstG[dstIdx] = f1;
                            dstB[dstIdx] = f2;
                        } else {
                            work[dstIdx * 3]     = f0;
                            work[dstIdx * 3 + 1] = f1;
                            work[dstIdx * 3 + 2] = f2;
                        }
                    }
                }
                std::lock_guard<std::mutex> lock(accMu);
                preTrimSumY += localSumY;
                m.over += int(localOver);
                m.preDenoiseNegative += int(localNeg);
            });
        }
    };

    if (f.isLinearRaw) {
        // Direct LinearRaw replay (computational fused DNG): already demosaiced & LSC-corrected!
        // Transform un-white-balanced Camera Native RGB -> working space cleanly with zero double-correction.
        auto tMat0 = Clock::now();
        const M& directMat = (isLegacy || isBaselineOnly) ? color.matrix : (to2020 * color.matrix);
        if (emitJpeg) {
            constexpr int kLinStrip = 128;
            for (int jStart = 0; jStart < sh; jStart += kLinStrip) {
                const int tileRows = std::min(kLinStrip, sh - jStart);
                scatterMatrixStrip(f.linearRgb.data(), f.w, jStart, tileRows, directMat, false, true);
            }
        }
        addUs(st.demosaicUs, tMat0);
        sampleRss();
    } else {
        const int jTile = (step == 1) ? 128 : 64;
        std::vector<float> greenTile;
        std::vector<float> wbExtTile;
        std::vector<float> wbTile;
        std::vector<uint8_t> clipTile;
        const float invN0 = float(color.invNeutral[0]);
        const float invN1 = float(color.invNeutral[1]);
        const float invN2 = float(color.invNeutral[2]);

        for (int jStart = 0; jStart < sh; jStart += jTile) {
            const int jEnd = std::min(sh, jStart + jTile);
            const int tileRows = jEnd - jStart;
            const int extStart = (step == 1) ? std::max(0, jStart - 1) : jStart;
            const int extEnd = (step == 1) ? std::min(sh, jEnd + 1) : jEnd;
            const int extRows = extEnd - extStart;
            const int rowOff = jStart - extStart;
            const int yMin = f.top + extStart * step;
            const int yMax = f.top + (extEnd - 1) * step;
            const int gY0 = std::max(f.active[1], yMin - 1);
            const int gY1 = std::min(f.active[3], yMax + 1);

            // 1. Demosaic strip (Pass 1 green + Pass 2 color-difference + edge-gated false-color suppression)
            auto tDem0 = Clock::now();
            reconstructGreenStrip(f, gY0, gY1, greenTile, stop);
            wbExtTile.resize(size_t(extRows) * sw * 3);
            clipTile.resize(size_t(extRows) * sw * 3);
            std::atomic_bool tileHasClip{false};

            parallelFor(extRows, [&](int r0, int r1) {
                bool localClip = false;
                for (int r = r0; r < r1; r++) {
                    checkpoint(stop);
                    int j = extStart + r;
                    int y = f.top + j * step;
                    float* wbRow = wbExtTile.data() + size_t(r) * sw * 3;
                    uint8_t* clipRow = clipTile.data() + size_t(r) * sw * 3;
                    for (int i = 0; i < sw; i++) {
                        int x = f.left + i * step;
                        float raw[3]{};
                        uint8_t rawClip[3]{};
                        demosaicColorDiffStrip(f, greenTile, gY0, x, y, raw, rawClip);
                        wbRow[i * 3]     = raw[0] * invN0;
                        wbRow[i * 3 + 1] = raw[1] * invN1;
                        wbRow[i * 3 + 2] = raw[2] * invN2;
                        clipRow[i * 3]     = rawClip[0];
                        clipRow[i * 3 + 1] = rawClip[1];
                        clipRow[i * 3 + 2] = rawClip[2];
                        if (r >= rowOff && r < rowOff + tileRows &&
                            (rawClip[0] > 240 || rawClip[1] > 240 || rawClip[2] > 240)) localClip = true;
                    }
                }
                if (localClip) tileHasClip.store(true, std::memory_order_relaxed);
            });
            if (step == 1) {
                suppressFalseColorStrip(wbExtTile, clipTile, wbTile, extRows, rowOff, tileRows, sw, stop);
            } else {
                wbTile.swap(wbExtTile);
            }
            addUs(st.demosaicUs, tDem0);

            // 2a. Camera-space highlight reconstruction (skipped in 0 ms when strip has no saturated candidates)
            if (tileHasClip.load(std::memory_order_relaxed)) {
                auto tHl0 = Clock::now();
                parallelFor(tileRows, [&](int r0, int r1) {
                    long long localHL = 0;
                    for (int r = r0; r < r1; r++) {
                        checkpoint(stop);
                        float* wbRow = wbTile.data() + size_t(r) * sw * 3;
                        const uint8_t* clipRow = clipTile.data() + size_t(r + rowOff) * sw * 3;
                        for (int i = 0; i < sw; i++) {
                            const uint8_t* rc = clipRow + i * 3;
                            if (rc[0] <= 240 && rc[1] <= 240 && rc[2] <= 240) continue;
                            float clipAmt[3] = {softClipU8(rc[0]), softClipU8(rc[1]), softClipU8(rc[2])};
                            V wb = {double(wbRow[i * 3]), double(wbRow[i * 3 + 1]), double(wbRow[i * 3 + 2])};
                            if (reconstructHighlights(wb, clipAmt)) {
                                localHL++;
                                wbRow[i * 3] = float(wb[0]);
                                wbRow[i * 3 + 1] = float(wb[1]);
                                wbRow[i * 3 + 2] = float(wb[2]);
                            }
                        }
                    }
                    if (localHL > 0) {
                        std::lock_guard<std::mutex> lock(accMu);
                        m.highlightsReconstructed += localHL;
                    }
                });
                addUs(st.highlightReconUs, tHl0);
            }

            // 2a-bis. Optional streaming Computational Linear DNG write (exact same scene-linear camera RGB,
            //         before color matrix, LUT, tone curve, sRGB OETF, or sharpening!)
            if (dngWriter && dngWriter->isOpen() && step == 1) {
                auto tDw0 = Clock::now();
                dngWriter->writeWbStrip(wbTile.data(), tileRows, sw, color.neutral);
                if (fusedDngWriteUs) addUs(*fusedDngWriteUs, tDw0);
            }

            if (!emitJpeg) continue;

            // 2b. Working-space color matrix + BaselineExposure + radial gain + cache-friendly oriented scatter
            auto tMat0 = Clock::now();
            scatterMatrixStrip(wbTile.data(), sw, jStart, tileRows, workingMat, f.vignette, false);
            addUs(st.demosaicUs, tMat0);
        }
        sampleRss();
    }
    // Release raw linear planes immediately before texture / photographic rendering.
    std::vector<float>().swap(f.linear);
    std::vector<float>().swap(f.linearRgb);
    std::vector<uint8_t>().swap(f.rawLevel);
    std::vector<GainMap>().swap(f.gainMaps);

    if (!emitJpeg) {
        return {};
    }

    // Experimental PureRAW G7 Adaptive Photographic Foundation (V0.12.2):
    // Strictly separated 5-stage pipeline reusing V0.11 GPU-resident planar Vulkan infrastructure
    // while keeping G6 completely unchanged as comparison baseline.
    if (recipe.useG7Engine()) {
        double preMeanY = preTrimSumY / double(totalPx);
        m.mean = preMeanY * std::exp2(double(recipe.p[0]));
        const bool doDeepShadow = (int(recipe.p[1] + 0.5f) != 0);
        TexturePlan g7Tex = texPlan;
        g7Tex.cornerFalloffStops = 0.0f;
        g7Tex.microGrain = 0.0f;
        // Computational reconstruction is primary NR; spatial smoothing stays minimal
        g7Tex.shadowLumaNR *= 0.45f;
        SpatialNoiseMap orientedSp = (spatialNoise && spatialNoise->valid())
            ? orientSpatialMap(*spatialNoise, f.orientation)
            : SpatialNoiseMap{};
        const float* spPtr = orientedSp.valid() ? orientedSp.scale.data() : nullptr;
        const int spW = orientedSp.valid() ? orientedSp.w : 0;
        const int spH = orientedSp.valid() ? orientedSp.h : 0;

        if (mergedFrames >= 2 && (effectiveISO / std::max(1.0f, effectiveFrames)) <= 160.0f) {
            // Preserve targeted spatial chroma cleanup when a burst has localized 1-frame moving regions
            // or high-gain lens corners at elevated ISO, while clean static center tiles stay untouched.
            bool hasNoisyLocalTiles = orientedSp.valid() && effectiveISO >= 250.0f &&
                                      (minTileEffFrames < 0.65f * effectiveFrames || maxTileGain > 1.8f);
            if (hasNoisyLocalTiles) {
                g7Tex.chromaStrength = std::max(g7Tex.chromaStrength, 0.16f);
                g7Tex.sigmaC = std::max(g7Tex.sigmaC, 0.024f);
                g7Tex.maxRadius = std::max(g7Tex.maxRadius, 2);
                g7Tex.shadowLumaNR = 0.0f;
            } else {
                g7Tex.chromaStrength = 0.0f;
                g7Tex.shadowLumaNR = 0.0f;
            }
        }

        std::array<std::array<float, 4>, 4> orientedFaces{};
        int orientedFaceCount = std::clamp(recipe.faceCount, 0, 4);
        if (orientedFaceCount > 0) {
            const float aw = float(std::max(1, f.active[2] - f.active[0] + 1));
            const float ah = float(std::max(1, f.active[3] - f.active[1] + 1));
            const float cw = float(std::max(1, f.cw));
            const float ch = float(std::max(1, f.ch));
            for (int fi = 0; fi < orientedFaceCount; fi++) {
                auto fb = recipe.faceBoxes[fi];
                fb[0] = (fb[0] * aw + float(f.active[0] - f.left)) / cw;
                fb[2] = (fb[2] * aw + float(f.active[0] - f.left)) / cw;
                fb[1] = (fb[1] * ah + float(f.active[1] - f.top)) / ch;
                fb[3] = (fb[3] * ah + float(f.active[1] - f.top)) / ch;
                orientedFaces[fi] = orientFaceBox(fb, f.orientation);
            }
        }
        const auto* facePtr = orientedFaceCount > 0 ? &orientedFaces : nullptr;

        const int sid = recipe.g7StyleId();
        G7StyleParams style = (sid == 1) ? G7StyleParams::classic()
                            : (sid == 2) ? G7StyleParams::street()
                            : (sid == 3) ? G7StyleParams::monochrome()
                            : G7StyleParams::natural();
        float burstRecoveryEv = std::isfinite(recipe.p[17]) ? std::clamp(recipe.p[17], -2.0f, 3.0f) : 0.0f;
        G7SceneAnalysis localSa{};
        G7SceneAnalysis& saRef = g7Sa ? *g7Sa : localSa;

        if (usePlanarG6) {
            std::vector<uint8_t> rgbOut;
            bool directOk = false;
            std::string cBe = "cpu", devName, g7Err;
            auto onRgbxReady = [&](const uint8_t* rgbx, int rw, int rh) {
                if (directJpegPath && directJpegPath[0] != '\0') {
                    auto tJpg0 = Clock::now();
                    directOk = writeJpegFast(directJpegPath, rw, rh, 4, rgbx, 95, stop);
                    check(directOk, "JPEG write failed");
                    addUs(st.jpegEncodeUs, tJpg0);
                } else {
                    rgbOut.resize(size_t(rw) * rh * 3);
                    parallelFor(rh, [&](int y0, int y1) {
                        for (int y = y0; y < y1; y++) {
                            const uint8_t* s = rgbx + size_t(y) * rw * 4;
                            uint8_t* d = rgbOut.data() + size_t(y) * rw * 3;
                            for (int x = 0; x < rw; x++) {
                                d[x * 3]     = s[x * 4];
                                d[x * 3 + 1] = s[x * 4 + 1];
                                d[x * 3 + 2] = s[x * 4 + 2];
                            }
                        }
                    });
                }
            };
            bool gpuOk = vk_detail::VulkanBurstContext::instance().runG7ResidentPipeline(
                ow, oh,
                g6Target.directUma ? nullptr : cpuPlanarR.data(),
                g6Target.directUma ? nullptr : cpuPlanarG.data(),
                g6Target.directUma ? nullptr : cpuPlanarB.data(),
                doDeepShadow, g7Tex, style, recipe.p[0], effectiveISO, effectiveFrames, burstRecoveryEv,
                f.hasNoiseProfile, f.noiseS, f.noiseO,
                stop, st, tm, saRef, m.compressed, m.negative, m.black, m.white,
                onRgbxReady, cBe, devName, g7Err,
                spPtr, spW, spH, orientedFaceCount, facePtr, recipe.manualWb()
            );
            std::vector<float>().swap(cpuPlanarR);
            std::vector<float>().swap(cpuPlanarG);
            std::vector<float>().swap(cpuPlanarB);
            if (gpuOk) {
                sampleRss();
                if (rci) {
                    rci->chromaBackendUsed = cBe;
                    rci->g6BackendUsed = "vulkan";
                    rci->gpuResidentChain = true;
                    rci->directUmaZeroCopy = g6Target.directUma;
                    rci->directJpegWritten = directOk;
                    if (!devName.empty()) rci->gpuDevice = devName;
                }
                return rgbOut;
            }
            work.resize(totalPx * 3);
            if (g6Target.directUma && g6Target.r && g6Target.g && g6Target.b) {
                for (size_t i = 0; i < totalPx; i++) {
                    work[i * 3]     = g6Target.r[i];
                    work[i * 3 + 1] = g6Target.g[i];
                    work[i * 3 + 2] = g6Target.b[i];
                }
            }
        }

        if (step == 1) {
            std::string cBe = "cpu";
            auto tCh0 = Clock::now();
            bool usedGpuChroma = runChromaDenoiseAdaptive(work, ow, oh, doDeepShadow, g7Tex, backend, cBe, stop,
                                                          spPtr, spW, spH);
            if (usedGpuChroma) {
                addUs(st.chromaDenoiseUs, tCh0);
                if (rci) rci->chromaBackendUsed = cBe;
            } else {
                if (doDeepShadow) {
                    auto tSh0 = Clock::now();
                    recipe.applyDeepShadowRecovery(work, ow, oh, stop);
                    addUs(st.chromaDenoiseUs, tSh0);
                }
                recipe.applyLinearTexture(work, ow, oh, effectiveISO, g7Tex, stop, st, spPtr, spW, spH);
                if (rci) rci->chromaBackendUsed = "cpu";
            }
        }
        sampleRss();
        auto rgb = renderPhotographicG7(
            work, ow, oh, style, recipe.p[0], effectiveISO, effectiveFrames, burstRecoveryEv,
            f.hasNoiseProfile, f.noiseS, f.noiseO,
            step, stop, st, tm, saRef, m.compressed, m.negative, m.black, m.white,
            spPtr, spW, spH, orientedFaceCount, facePtr, recipe.manualWb()
        );
        if (rci) {
            rci->g6BackendUsed = "cpu";
            rci->gpuResidentChain = false;
            rci->directUmaZeroCopy = false;
        }
        sampleRss();
        std::vector<float>().swap(work);
        return rgb;
    }

    // Next-Generation PureRAW G6 Unified Scene-Referred Photographic Renderer:
    // Cleanly decoupled from legacy tone.h + 33^3 LUT double-compression.
    if (recipe.useG6Engine()) {
        double preMeanY = preTrimSumY / double(totalPx);
        m.mean = preMeanY * std::exp2(double(recipe.p[0]));
        const bool doDeepShadow = (int(recipe.p[1] + 0.5f) != 0);
        TexturePlan g6Tex = texPlan;
        g6Tex.cornerFalloffStops = 0.0f;
        g6Tex.microGrain = 0.0f;
        g6Tex.shadowLumaNR *= 0.65f;
        PhotoProfile prof = recipe.g6ClassicStyle() ? PhotoProfile::classic() : PhotoProfile::natural();
        float burstRecoveryEv = std::isfinite(recipe.p[17]) ? std::clamp(recipe.p[17], -2.0f, 3.0f) : 0.0f;

        if (usePlanarG6) {
            std::vector<uint8_t> rgbOut;
            bool directOk = false;
            std::string cBe = "cpu", devName, g6Err;
            auto onRgbxReady = [&](const uint8_t* rgbx, int rw, int rh) {
                if (directJpegPath && directJpegPath[0] != '\0') {
                    auto tJpg0 = Clock::now();
                    directOk = writeJpegFast(directJpegPath, rw, rh, 4, rgbx, 95, stop);
                    check(directOk, "JPEG write failed");
                    addUs(st.jpegEncodeUs, tJpg0);
                } else {
                    rgbOut.resize(size_t(rw) * rh * 3);
                    parallelFor(rh, [&](int y0, int y1) {
                        for (int y = y0; y < y1; y++) {
                            const uint8_t* s = rgbx + size_t(y) * rw * 4;
                            uint8_t* d = rgbOut.data() + size_t(y) * rw * 3;
                            for (int x = 0; x < rw; x++) {
                                d[x * 3]     = s[x * 4];
                                d[x * 3 + 1] = s[x * 4 + 1];
                                d[x * 3 + 2] = s[x * 4 + 2];
                            }
                        }
                    });
                }
            };
            bool gpuOk = vk_detail::VulkanBurstContext::instance().runG6ResidentPipeline(
                ow, oh,
                g6Target.directUma ? nullptr : cpuPlanarR.data(),
                g6Target.directUma ? nullptr : cpuPlanarG.data(),
                g6Target.directUma ? nullptr : cpuPlanarB.data(),
                doDeepShadow, g6Tex, prof, recipe.p[0], effectiveISO, effectiveFrames, burstRecoveryEv,
                stop, st, tm, m.compressed, m.negative, m.black, m.white,
                onRgbxReady, cBe, devName, g6Err
            );
            std::vector<float>().swap(cpuPlanarR);
            std::vector<float>().swap(cpuPlanarG);
            std::vector<float>().swap(cpuPlanarB);
            if (gpuOk) {
                sampleRss();
                if (rci) {
                    rci->chromaBackendUsed = cBe;
                    rci->g6BackendUsed = "vulkan";
                    rci->gpuResidentChain = true;
                    rci->directUmaZeroCopy = g6Target.directUma;
                    rci->directJpegWritten = directOk;
                    if (!devName.empty()) rci->gpuDevice = devName;
                }
                return rgbOut;
            }
            // Safe automatic fallback to CPU if GPU G6 pipeline fails mid-execution
            work.resize(totalPx * 3);
            if (g6Target.directUma && g6Target.r && g6Target.g && g6Target.b) {
                for (size_t i = 0; i < totalPx; i++) {
                    work[i * 3]     = g6Target.r[i];
                    work[i * 3 + 1] = g6Target.g[i];
                    work[i * 3 + 2] = g6Target.b[i];
                }
            }
        }

        if (step == 1) {
            std::string cBe = "cpu";
            auto tCh0 = Clock::now();
            bool usedGpuChroma = runChromaDenoiseAdaptive(work, ow, oh, doDeepShadow, g6Tex, backend, cBe, stop);
            if (usedGpuChroma) {
                addUs(st.chromaDenoiseUs, tCh0);
                if (rci) rci->chromaBackendUsed = cBe;
            } else {
                if (doDeepShadow) {
                    auto tSh0 = Clock::now();
                    recipe.applyDeepShadowRecovery(work, ow, oh, stop);
                    addUs(st.chromaDenoiseUs, tSh0);
                }
                recipe.applyLinearTexture(work, ow, oh, effectiveISO, g6Tex, stop, st);
                if (rci) rci->chromaBackendUsed = "cpu";
            }
        }
        sampleRss();
        auto rgb = renderPhotographicG6(
            work, ow, oh, prof, recipe.p[0], effectiveISO, effectiveFrames, burstRecoveryEv,
            step, stop, st, tm, m.compressed, m.negative, m.black, m.white
        );
        if (rci) {
            rci->g6BackendUsed = "cpu";
            rci->gpuResidentChain = false;
            rci->directUmaZeroCopy = false;
        }
        sampleRss();
        std::vector<float>().swap(work);
        return rgb;
    }

    double preMeanY = preTrimSumY / double(totalPx);
    // Do not run Street positive-BaselineExposure trim on fused LinearRaw DNGs, whose BaselineExposure
    // encodes 16-bit HDR packing headroom rather than camera AE underexposure.
    double streetTrim = (recipe.isStreet() && !f.isLinearRaw) ? streetExposureTrimEV(color.ev, preMeanY) : 0.0;
    m.streetTrimEV = streetTrim;
    double totalTrimEv = double(recipe.p[0]) + streetTrim;
    if (std::abs(totalTrimEv) > 1e-6) {
        auto tTrim0 = Clock::now();
        float trimScale = float(std::exp2(totalTrimEv));
        parallelFor(oh, [&](int y0, int y1) {
            float* p = work.data() + size_t(y0) * ow * 3;
            size_t cnt = size_t(y1 - y0) * ow * 3;
            for (size_t i = 0; i < cnt; i++) p[i] *= trimScale;
        });
        m.mean = preMeanY * double(trimScale);
        addUs(st.drtLutUs, tTrim0);
    } else {
        m.mean = preMeanY;
    }

    // 3. Decoupled signed-linear deep-shadow recovery + optional Oklab chroma bilateral / micro-grain.
    //    Deep-shadow recovery runs even when chroma NR is bypassed on clean merged bursts so
    //    negative Red-channel read-noise dips never collapse asymmetrically to zero.
    if (!isLegacy && !isBaselineOnly && step == 1) {
        const bool doDeepShadow = (int(recipe.p[1] + 0.5f) != 0);
        std::string cBe = "cpu";
        auto tCh0 = Clock::now();
        bool usedGpuChroma = runChromaDenoiseAdaptive(work, ow, oh, doDeepShadow, texPlan, backend, cBe, stop);
        if (usedGpuChroma) {
            addUs(st.chromaDenoiseUs, tCh0);
            if (rci) rci->chromaBackendUsed = cBe;
        } else {
            if (doDeepShadow) {
                auto tSh0 = Clock::now();
                recipe.applyDeepShadowRecovery(work, ow, oh, stop);
                addUs(st.chromaDenoiseUs, tSh0);
            }
            recipe.applyLinearTexture(work, ow, oh, effectiveISO, texPlan, stop, st);
            if (rci) rci->chromaBackendUsed = "cpu";
        }
    } else if (isLegacy && step == 1) {
        auto t0 = Clock::now();
        recipe.applyLegacyDenoise(work, ow, oh, stop);
        addUs(st.chromaDenoiseUs, t0);
    }
    sampleRss();

    // 3b. Scene-Referred Adaptive Local Tone Mapping & Highlight Rolloff (halo-free Fast Guided Filter)
    //     Engages smoothly on high-DR / backlit scenes and applies burst highlight-protection EV recovery.
    if (!isLegacy && !isBaselineOnly && step == 1 && !recipe.table.empty()) {
        float burstRecoveryEv = std::isfinite(recipe.p[17]) ? std::clamp(recipe.p[17], -2.0f, 3.0f) : 0.0f;
        tm = applySceneToneMapping(work, ow, oh, effectiveISO, effectiveFrames, burstRecoveryEv, stop);
        sampleRss();
    }

    // 4. Pre-LUT Dual-Scale Guided-Filter Log-Luminance Microcontrast (+ G3.1 optical falloff)
    if (!isLegacy && !isBaselineOnly && step == 1) {
        auto t0 = Clock::now();
        recipe.applyMicrocontrast(work, ow, oh, effectiveISO, stop);
        addUs(st.lumaMicrocontrastUs, t0);
    }
    sampleRss();

    // 5. Final 33^3 Tetrahedral LUT (or Legacy/Baseline curve) + Single sRGB OETF
    auto tLut0 = Clock::now();
    std::vector<uint8_t> rgb(totalPx * 3);
    parallelFor(oh, [&](int y0, int y1) {
        int localComp = 0, localNeg = 0, localBlack[3]{}, localWhite[3]{};
        const float* lutPtr = recipe.table.empty() ? nullptr : recipe.table.data();
        for (int y = y0; y < y1; y++) {
            checkpoint(stop);
            const float* src = work.data() + size_t(y) * ow * 3;
            uint8_t* dst = rgb.data() + size_t(y) * ow * 3;
            for (int x = 0; x < ow; x++) {
                const float* px = src + x * 3;
                if (lutPtr) {
                    float inRgb[3] = {px[0], px[1], px[2]};
                    softRolloffNegative(inRgb);
                    if (rec2020Y(inRgb) <= 0.0f) localNeg++;
                    auto out = lookupF32(inRgb, lutPtr);
                    for (int k = 0; k < 3; k++) {
                        int v = encode(double(out[k]));
                        localBlack[k] += (v == 0);
                        localWhite[k] += (v == 255);
                        dst[x * 3 + k] = uint8_t(v);
                    }
                } else {
                    if (0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2] <= 0.0) localNeg++;
                    bool comp = false;
                    V out = isBaselineOnly
                        ? display({double(px[0]), double(px[1]), double(px[2])}, comp)
                        : recipe.applyLegacy({double(px[0]), double(px[1]), double(px[2])}, comp);
                    localComp += comp;
                    for (int k = 0; k < 3; k++) {
                        int v = encode(out[k]);
                        localBlack[k] += (v == 0);
                        localWhite[k] += (v == 255);
                        dst[x * 3 + k] = uint8_t(v);
                    }
                }
            }
        }
        std::lock_guard<std::mutex> lock(accMu);
        m.compressed += localComp;
        m.negative += localNeg;
        for (int k = 0; k < 3; k++) { m.black[k] += localBlack[k]; m.white[k] += localWhite[k]; }
    });
    sampleRss();
    std::vector<float>().swap(work);
    addUs(st.drtLutUs, tLut0);

    if (isLegacy && step == 1) {
        recipe.finishLegacy(rgb, ow, oh, stop, st);
    }
    return rgb;
}

// Only for DngCreator files produced locally, without a thumbnail or setLocation.
void privacy(Bytes src, const Directory& d) {
    auto inspect = [&](const Directory& dir, size_t pos) {
        for (int t : {330, 34853, 37500, 37510, 42032, 42033, 42037, 50735, 50740, 700, 33723, 34377, 40092, 40093})
            check(!dir.has(t), "Unsafe metadata in export");
        check(src.u32(pos + 2 + 12 * src.u16(pos)) == 0, "Multiple IFDs in export");
    };
    inspect(d, src.u32(4));
    if (d.has(34665)) {
        size_t pos = size_t(d.num(34665));
        inspect(Directory(src, pos), pos);
    }
}

std::string process(const char* path, const char* output, const char* dump = nullptr, bool verify = false,
                    const Recipe& recipe = {}, const std::vector<BurstAltFrame>& alts = {},
                    const char* fusedDngOut = nullptr, ComputeBackend backend = ComputeBackend::Auto) {
    using Clock = std::chrono::steady_clock;
    StageTimings st{};
    long rssBefore = currentRssKiB();
    auto start = Clock::now();
    std::ifstream in(path, std::ios::binary | std::ios::ate);
    auto size = in.tellg();
    const bool allowLargeLinear = size > 8 && size <= 128 * 1024 * 1024;
    check(allowLargeLinear, "Unreadable DNG or exceeds 128 MiB");
    std::vector<uint8_t> file(static_cast<size_t>(size));
    in.seekg(0);
    check(bool(in.read(reinterpret_cast<char*>(file.data()), size)), "Short DNG");
    Bytes src{file.data(), file.size(), file[0] == 'I'};
    check((src.u16(0) == 0x4949 || src.u16(0) == 0x4d4d) && src.u16(2) == 42, "Not TIFF");
    Directory d(src, src.u32(4));
    check(d.has(50706), "No DNG version");
    if (d.num(262) != 34892) {
        check(size <= 48 * 1024 * 1024, "Bayer DNG exceeds 48 MiB");
    }
    if (verify) {
        privacy(src, d);
        if (d.num(262) == 34892) {
            // Verify Computational LinearRaw DNG structure & bounds cleanly
            int lw = d.num(256), lh = d.num(257);
            check(lw >= 2 && lh >= 2 && d.num(277, 0) == 3 && d.num(259, 1) == 1, "Invalid LinearRaw DNG");
            auto bps = d.get(258, 3);
            check(bps[0] == 16 && bps[1] == 16 && bps[2] == 16, "Expected 16-bit LinearRaw DNG");
            double off = d.field(273).at(0), len = d.field(279).at(0);
            check(off > 0 && len == double(size_t(lw) * lh * 6) && off + len <= double(src.n), "Truncated LinearRaw DNG");
            return "{}";
        }
    }
    Frame f{};
    f.unpack(src, d, stop);
    if (verify) return "{}";
    if (dump) {
        std::ofstream raw(dump, std::ios::binary);
        raw.write(reinterpret_cast<char*>(f.codes.data()), f.codes.size() * 2);
        check(bool(raw), "Raw dump failed");
    }
    Color color(d, recipe.forceColorMatrix(), recipe.forceForwardMatrix(),
                recipe.hasOverrideNeutral ? &recipe.overrideNeutral : nullptr);
    auto unpacked = Clock::now();
    st.decodeUs = std::chrono::duration_cast<std::chrono::microseconds>(unpacked - start).count();

    f.normalize(d, stop);
    double fusedBaselineNoise = (f.isLinearRaw && d.has(50731)) ? d.field(50731).at(0) : 1.0;
    long rssAfterNorm = currentRssKiB();
    const bool wantFusedDng = (fusedDngOut != nullptr && fusedDngOut[0] != '\0');
    const bool emitJpeg = (output != nullptr && output[0] != '\0');
    if (!wantFusedDng) {
        // Keep `file` alive only until StreamingLinearDngWriter opens and copies source IFD tags
        std::vector<uint8_t>().swap(file);
    }
    std::vector<uint16_t>().swap(f.codes);
    auto decoded = Clock::now();
    st.lscBlackWhiteUs = std::chrono::duration_cast<std::chrono::microseconds>(decoded - unpacked).count();

    float effectiveISO = recipe.p[2] > 0.0f ? recipe.p[2] : (f.exifIso > 0 ? float(f.exifIso) : 100.0f);

    // Optional Multi-Frame RAW Super-Resolution OR Standard Bayer-domain Burst Fusion (Vulkan GPU / CPU).
    // Never re-run burst fusion / SR on already-fused LinearRaw DNG inputs!
    BurstMetrics bm{};
    SuperResMetrics srm{};
    BackendInfo backendInfo{};
    backendInfo.requested = (backend == ComputeBackend::Cpu) ? "cpu"
                          : (backend == ComputeBackend::Gpu) ? "gpu" : "auto";
    float effFrames = 1.0f;
    const float reqSrScale = (!f.isLinearRaw && recipe.superResScale() > 1.05f) ? recipe.superResScale() : 1.0f;
    if (!f.isLinearRaw && reqSrScale > 1.05f) {
        srm = reconstructSuperResAdaptive(
            f, f.gainMaps, alts, color.neutral, color.invNeutral, reqSrScale, effectiveISO, f.noiseS, f.noiseO,
            backend, backendInfo, bm, stop
        );
        // Effective frame SNR accounts for anisotropic kernel sampling + accepted base frames
        effFrames = (bm.mergedFrames >= 2)
            ? std::max(1.0f, float(bm.mergedFrames) * (srm.active ? 0.85f : std::clamp(bm.meanWienerKeep, 0.25f, 1.0f)))
            : 1.0f;
    } else if (!f.isLinearRaw) {
        bm = mergeBurstAdaptive(f, f.gainMaps, alts, effectiveISO, f.noiseS, f.noiseO, backend, backendInfo, stop);
        effFrames = (bm.mergedFrames >= 2)
            ? (1.0f + float(bm.mergedFrames - 1) * std::clamp(bm.meanWienerKeep, 0.25f, 1.0f))
            : 1.0f;
    } else {
        // Recover exact floating-point effective frame SNR from DNG BaselineNoise (tag 50731)
        // when re-developing computational fused LinearRaw DNGs so SNR gates & NR match original JPEG!
        if (std::isfinite(fusedBaselineNoise) && fusedBaselineNoise > 0.05 && fusedBaselineNoise < 0.99) {
            double exactEff = std::clamp(1.0 / (fusedBaselineNoise * fusedBaselineNoise), 1.0, 32.0);
            effFrames = float(exactEff);
            bm.mergedFrames = std::clamp(int(std::lround(exactEff)), 1, 16);
            bm.meanWienerKeep = 1.0f;
        }
    }
    if (!alts.empty() || srm.requested) {
        long rssAfterBurst = currentRssKiB();
        if (rssAfterBurst > rssAfterNorm) rssAfterNorm = rssAfterBurst;
    }

    // Variance-exact equivalent ISO for spatial NR after multi-frame Bayer burst merge / SR:
    // Shot-noise variance scales linearly with ISO and inversely with effective merged frame count.
    float texISO = effectiveISO / effFrames;
    int texMode = int(recipe.p[1] + 0.5f);
    TexturePlan texPlan = recipe.styled() && recipe.p[5] == 0.0f
        ? TexturePlan::resolve(texMode, texISO, recipe.allowFilmicPolish(), recipe.allowSubtleGrain(),
                               bm.mergedFrames, effectiveISO)
        : TexturePlan{};

    int step = recipe.p[14] > 1.0f && std::min(f.cw, f.ch) >= 8 ? 5 : 1;

    // Open streaming Computational Linear DNG writer if requested (reads max scene linear for HDR headroom).
    // Supports BOTH standard Bayer fusion (streamed strip-by-strip inside render()) AND
    // Multi-Frame RAW Super-Resolution (written directly from reconstructed f.linearRgb!).
    StreamingLinearDngWriter dngWriter;
    FusedDngInfo fusedInfo{};
    long long fusedDngWriteUs = 0;
    if (wantFusedDng && step == 1 && (!f.isLinearRaw || srm.requested)) {
        auto tDwOpen = Clock::now();
        float maxLin = 0.0f;
        if (srm.requested && f.isLinearRaw && !f.linearRgb.empty()) {
            size_t cnt = f.linearRgb.size();
            for (size_t i = 0; i < cnt; i++) {
                float v = f.linearRgb[i];
                if (std::isfinite(v) && v > maxLin) maxLin = v;
            }
        } else {
            for (int y = f.top; y < f.top + f.ch; y++) {
                const float* row = f.linear.data() + size_t(y) * f.w + f.left;
                for (int x = 0; x < f.cw; x++) {
                    float v = row[x];
                    if (std::isfinite(v) && v > maxLin) maxLin = v;
                }
            }
        }
        double headroomProbe = (maxLin > 0.92f) ? (double(maxLin) * 1.15) : double(maxLin);
        check(dngWriter.open(fusedDngOut, f, d, src, color, headroomProbe,
                             bm.mergedFrames, bm.shortBracketFrames, effFrames,
                             backendInfo.used, srm.effectiveScale),
              "Cannot open computational Linear DNG for writing");
        if (srm.requested && f.isLinearRaw && !f.linearRgb.empty()) {
            dngWriter.writeCameraLinearRgbPlane(f.linearRgb.data(), f.cw, f.ch);
            fusedInfo = dngWriter.closeAndFinish();
            check(fusedInfo.written, "Super-resolution computational Linear DNG write failed");
        }
        fusedDngWriteUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tDwOpen).count();
        fusedInfo.writeUs = fusedDngWriteUs;
    }
    std::vector<uint8_t>().swap(file);

    Metrics m;
    ToneMetrics tm{};
    G7SceneAnalysis g7Sa{};
    RenderComputeInfo rci{};
    m.rssPeakRenderKiB = std::max(rssBefore, rssAfterNorm);
    auto rgb = render(f, color, m, recipe, step, effectiveISO, texPlan, effFrames, st, tm,
                      dngWriter.isOpen() ? &dngWriter : nullptr, emitJpeg, &fusedDngWriteUs,
                      backend, &rci, emitJpeg ? output : nullptr, &g7Sa, bm.mergedFrames,
                      bm.spatialNoise.valid() ? &bm.spatialNoise : nullptr,
                      bm.minTileEffFrames, bm.maxTileGain);
    if (dngWriter.isOpen()) {
        auto tDwClose = Clock::now();
        fusedInfo = dngWriter.closeAndFinish();
        fusedDngWriteUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - tDwClose).count();
        fusedInfo.writeUs = fusedDngWriteUs;
        check(fusedInfo.written, "Computational Linear DNG write failed");
    }

    int w = f.cw / step, h = f.ch / step;
    if (f.orientation >= 5) std::swap(w, h);
    if (emitJpeg && !rci.directJpegWritten) {
        auto jpgStart = Clock::now();
        check(writeJpegFast(output, w, h, 3, rgb.data(), 95, stop), "JPEG write failed");
        st.jpegEncodeUs += std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - jpgStart).count();
    }
    checkpoint(stop);
    std::vector<uint8_t>().swap(rgb);
    long rssAfter = currentRssKiB();
    if (rssAfter > m.rssPeakRenderKiB) m.rssPeakRenderKiB = rssAfter;
    auto end = Clock::now();
    if (backendInfo.gpuDevice.empty() && !rci.gpuDevice.empty()) backendInfo.gpuDevice = rci.gpuDevice;
    if (rci.g6BackendUsed == "vulkan") backendInfo.vulkanAvailable = true;
    auto ms = [&](auto t) { return std::chrono::duration_cast<std::chrono::milliseconds>(t - start).count(); };
    auto usToMs = [](long long us) { return std::round(double(us) / 10.0) / 100.0; };
    const char* engineTag = recipe.useG7Engine()
        ? ((backendInfo.used == "vulkan" || rci.g6BackendUsed == "vulkan") ? "PureRAW-G7-VK" : "PureRAW-G7-CPU")
        : recipe.useG6Engine()
        ? ((backendInfo.used == "vulkan" || rci.g6BackendUsed == "vulkan") ? "PureRAW-G6-VK" : "PureRAW-G6-CPU")
        : ((backendInfo.used == "vulkan") ? "PureRAW-VK-1" : "PureRAW-CPU-5");
    std::ostringstream o;
    o << std::boolalpha << R"({"engine":")" << engineTag << R"(","isLinearRaw":)" << f.isLinearRaw
      << R"(,"jpegQuality":95,"width":)" << w
      << R"(,"height":)" << h << R"(,"decodeMs":)" << ms(decoded) << R"(,"totalMs":)" << ms(end)
      << R"(,"stageMs":{"decode":)" << usToMs(st.decodeUs)
      << R"(,"lscBlackWhite":)" << usToMs(st.lscBlackWhiteUs)
      << R"(,"burstAlign":)" << usToMs(bm.alignUs)
      << R"(,"burstMerge":)" << usToMs(bm.mergeUs)
      << R"(,"demosaic":)" << usToMs(st.demosaicUs)
      << R"(,"highlightRecon":)" << usToMs(st.highlightReconUs)
      << R"(,"fusedDngWrite":)" << usToMs(fusedDngWriteUs)
      << R"(,"chromaDenoise":)" << usToMs(st.chromaDenoiseUs)
      << R"(,"sceneTone":)" << usToMs(tm.toneUs)
      << R"(,"lumaMicrocontrast":)" << usToMs(st.lumaMicrocontrastUs)
      << R"(,"drtLut":)" << usToMs(st.drtLutUs)
      << R"(,"grain":)" << usToMs(st.grainUs)
      << R"(,"jpegEncode":)" << usToMs(st.jpegEncodeUs) << "}"
      << R"(,"compute":{"backendRequested":")" << backendInfo.requested
      << R"(","backendUsed":")" << backendInfo.used
      << R"(","chromaBackendUsed":")" << rci.chromaBackendUsed
      << R"(","g6BackendUsed":")" << rci.g6BackendUsed
      << R"(","gpuResidentChain":)" << rci.gpuResidentChain
      << R"(,"directUmaZeroCopy":)" << rci.directUmaZeroCopy
      << R"(,"vulkanAvailable":)" << backendInfo.vulkanAvailable
      << R"(,"gpuDevice":")" << jsonEscape(backendInfo.gpuDevice)
      << R"(","fallbackReason":")" << jsonEscape(backendInfo.fallbackReason) << R"("})"
      << R"(,"fusedDng":{"written":)" << fusedInfo.written
      << R"(,"width":)" << fusedInfo.width
      << R"(,"height":)" << fusedInfo.height
      << R"(,"bitsPerSample":)" << fusedInfo.bitsPerSample
      << R"(,"blackLevel":)" << fusedInfo.blackLevel
      << R"(,"whiteLevel":)" << fusedInfo.whiteLevel
      << R"(,"headroomScale":)" << fusedInfo.headroomScale
      << R"(,"headroomEv":)" << fusedInfo.headroomEv
      << R"(,"baselineExposureEv":)" << fusedInfo.baselineExposureEv
      << R"(,"bytes":)" << fusedInfo.bytesWritten << "}"
      << R"(,"burst":{"inputFrames":)" << bm.inputFrames
      << R"(,"mergedFrames":)" << bm.mergedFrames
      << R"(,"shortBracketFrames":)" << bm.shortBracketFrames
      << R"(,"totalTiles":)" << bm.totalTiles
      << R"(,"alignedTiles":)" << bm.alignedTiles
      << R"(,"rejectedTiles":)" << bm.rejectedTiles
      << R"(,"highlightRescuedPixels":)" << bm.highlightRescuedPixels
      << R"(,"meanShiftPx":)" << bm.meanShiftPx
      << R"(,"maxShiftPx":)" << bm.maxShiftPx
      << R"(,"meanWienerKeep":)" << bm.meanWienerKeep
      << R"(,"minTileEffFrames":)" << bm.minTileEffFrames
      << R"(,"p10TileEffFrames":)" << bm.p10TileEffFrames
      << R"(,"medianTileEffFrames":)" << bm.medianTileEffFrames
      << R"(,"maxTileGain":)" << bm.maxTileGain
      << R"(,"spatialNoiseMapActive":)" << bm.spatialNoise.valid()
      << R"(,"usedFallback":)" << bm.usedFallback
      << R"(,"fallbackReason":")" << jsonEscape(bm.fallbackReason) << R"("})"
      << R"(,"superRes":{"requested":)" << srm.requested
      << R"(,"active":)" << srm.active
      << R"(,"requestedScale":)" << srm.requestedScale
      << R"(,"effectiveScale":)" << srm.effectiveScale
      << R"(,"inputFrames":)" << srm.inputFrames
      << R"(,"acceptedFrames":)" << srm.acceptedFrames
      << R"(,"shortBracketFrames":)" << srm.shortBracketFrames
      << R"(,"outWidth":)" << srm.outWidth
      << R"(,"outHeight":)" << srm.outHeight
      << R"(,"roiWidth":)" << srm.roiWidth
      << R"(,"roiHeight":)" << srm.roiHeight
      << R"(,"subpixelCoverage":)" << srm.subpixelCoverage
      << R"(,"alignConfidence":)" << srm.alignConfidence
      << R"(,"localFallbackRate":)" << srm.localFallbackRate
      << R"(,"meanShiftPx":)" << srm.meanShiftPx
      << R"(,"maxShiftPx":)" << srm.maxShiftPx
      << R"(,"highlightRescuedPixels":)" << srm.highlightRescuedPixels
      << R"(,"fallbackTriggered":)" << srm.fallbackTriggered
      << R"(,"fallbackReason":")" << jsonEscape(srm.fallbackReason)
      << R"(","backendUsed":")" << jsonEscape(srm.backendUsed)
      << R"(","alignMs":)" << usToMs(srm.alignUs)
      << R"(,"kernelMs":)" << usToMs(srm.kernelUs)
      << R"(,"reconMs":)" << usToMs(srm.reconUs) << "}"
      << R"(,"tone":{"applied":)" << tm.applied
      << R"(,"drStops":)" << tm.drStops
      << R"(,"hdrAmount":)" << tm.hdrAmount
      << R"(,"globalLiftEv":)" << tm.globalLiftEv
      << R"(,"shadowLiftEv":)" << tm.shadowLiftEv
      << R"(,"highlightCompressEv":)" << tm.highlightCompressEv
      << R"(,"burstRecoveryEv":)" << tm.burstRecoveryEv << "}";
    if (recipe.useG7Engine()) {
        o << R"(,"g7":{"styleId":)" << recipe.g7StyleId()
          << R"(,"skyConfidence":)" << g7Sa.skyConfidence
          << R"(,"skyFraction":)" << g7Sa.skyFraction
          << R"(,"subjectConfidence":)" << g7Sa.subjectConfidence
          << R"(,"subjectFraction":)" << g7Sa.subjectFraction
          << R"(,"faceMetadataUsed":)" << g7Sa.faceMetadataUsed
          << R"(,"faceCount":)" << g7Sa.faceCount
          << R"(,"calibratedNoiseUsed":)" << g7Sa.calibratedNoiseUsed
          << R"(,"shadowSnrDb":)" << g7Sa.shadowSnrDb
          << R"(,"shadowSnrGate":)" << g7Sa.shadowSnrGate
          << R"(,"grayPixelA":)" << g7Sa.grayPixelA
          << R"(,"grayPixelB":)" << g7Sa.grayPixelB
          << R"(,"neutralFrac":)" << g7Sa.neutralFrac
          << R"(,"greyEdgeA":)" << g7Sa.greyEdgeA
          << R"(,"greyEdgeB":)" << g7Sa.greyEdgeB
          << R"(,"illuminantAgreement":)" << g7Sa.illuminantAgreement
          << R"(,"illuminantConfidence":)" << g7Sa.illuminantConfidence
          << R"(,"wbTintMul":[)" << g7Sa.wbTintMul[0] << "," << g7Sa.wbTintMul[1] << "," << g7Sa.wbTintMul[2] << "]"
          << R"(,"manualWbBypass":)" << g7Sa.manualWbBypass
          << R"(,"hdrHeadroomStops":)" << g7Sa.hdrHeadroomStops
          << R"(,"gainMapReady":)" << g7Sa.gainMapReady
          << R"(,"gainMapEmitted":)" << g7Sa.gainMapEmitted << "}";
    }
    o << R"(,"threads":)" << workerCount(h) << R"(,"processPeakKiB":)" << peakKiB()
      << R"(,"rssBeforeKiB":)" << rssBefore << R"(,"rssPeakRenderKiB":)" << m.rssPeakRenderKiB
      << R"(,"rssAfterKiB":)" << rssAfter
      << R"(,"effectiveISO":)" << effectiveISO << R"(,"baselineEV":)" << color.ev
      << R"(,"streetTrimEV":)" << m.streetTrimEV << R"(,"baselinePresent":)" << color.baseline
      << R"(,"forward":)" << color.forward << R"(,"colorMatrixForced":)" << color.colorMatrixForced
      << R"(,"forwardMatrixInconsistent":)" << color.forwardMatrixInconsistent
      << R"(,"fmCmMaxDelta":)" << color.fmCmMaxDelta
      << R"(,"colorMatrixSource":")" << color.colorMatrixSource << R"(")"
      << R"(,"illuminant1Weight":)" << color.weight << R"(,"solvedCctK":)" << std::round(color.solvedCctK)
      << R"(,"asShotNeutral":[)" << color.neutral[0] << "," << color.neutral[1] << "," << color.neutral[2] << "]"
      << R"(,"neutralOverridden":)" << color.neutralOverridden
      << R"(,"gainMaps":)" << f.maps << R"(,"badPixels":)" << f.badPixels
      << R"(,"vignette":)" << f.vignette << R"(,"warpSkipped":)" << f.warpSkipped
      << R"(,"opcodesSkipped":)" << f.opcodesSkipped << R"(,"belowBlack":)" << f.below
      << R"(,"highlightsReconstructed":)" << m.highlightsReconstructed
      << R"(,"chromaStrength":)" << texPlan.chromaStrength
      << R"(,"mediumMicro":)" << recipe.p[4] << R"(,"fineMicro":)" << recipe.p[15]
      << R"(,"sensorClipBySite":[)" << f.clipped[0] << "," << f.clipped[1] << "," << f.clipped[2] << "," << f.clipped[3]
      << R"(],"linearMeanY":)" << m.mean << R"(,"nonpositiveY":)" << m.negative
      << R"(,"preDenoiseNonpositiveY":)" << m.preDenoiseNegative << R"(,"aboveWhiteY":)" << m.over
      << R"(,"gamutCompressed":)" << m.compressed << R"(,"zeroRGB":[)" << m.black[0] << "," << m.black[1] << "," << m.black[2]
      << R"(],"clippedRGB":[)" << m.white[0] << "," << m.white[1] << "," << m.white[2] << "]}";
    return o.str();
}
}

#ifdef __ANDROID__
static pure::Recipe readRecipe(JNIEnv* env, jbyteArray bytes, jfloatArray settings) {
    pure::Recipe r;
    if (bytes) {
        pure::check(env->GetArrayLength(bytes) == int(pure::tableLength * 4), "Invalid profile length");
        r.table.resize(pure::tableLength);
        env->GetByteArrayRegion(bytes, 0, pure::tableLength * 4, reinterpret_cast<jbyte*>(r.table.data()));
    }
    if (settings) {
        int len = env->GetArrayLength(settings);
        pure::check(len == 15 || len == 18 || len == 19 || len == 36 || len == 39, "Invalid settings");
        int copyN = std::min(len, 19);
        env->GetFloatArrayRegion(settings, 0, copyN, r.p.data());
        if (len >= 36) {
            float fBuf[17]{};
            env->GetFloatArrayRegion(settings, 19, 17, fBuf);
            r.faceCount = std::clamp(int(fBuf[0] + 0.5f), 0, 4);
            for (int fi = 0; fi < r.faceCount; fi++) {
                r.faceBoxes[fi] = {fBuf[1 + fi * 4], fBuf[2 + fi * 4], fBuf[3 + fi * 4], fBuf[4 + fi * 4]};
            }
        }
        if (len == 39) {
            float nBuf[3]{};
            env->GetFloatArrayRegion(settings, 36, 3, nBuf);
            if (std::isfinite(nBuf[0]) && std::isfinite(nBuf[1]) && std::isfinite(nBuf[2]) &&
                nBuf[0] > 1e-5f && nBuf[1] > 1e-5f && nBuf[2] > 1e-5f) {
                r.hasOverrideNeutral = true;
                r.overrideNeutral = {double(nBuf[0]), double(nBuf[1]), double(nBuf[2])};
            }
        }
    }
    return r;
}

extern "C" JNIEXPORT void JNICALL Java_org_pureraw_camera_Native_monitor(
    JNIEnv* env, jobject, jintArray pixels, jint w, jbyteArray bytes, jfloatArray settings) {
    try {
        auto r = readRecipe(env, bytes, settings);
        int n = env->GetArrayLength(pixels);
        pure::check(w > 0 && n % w == 0, "Preview size");
        double linear[256];
        for (int i = 0; i < 256; i++) {
            double v = i / 255.;
            linear[i] = (v <= .04045 ? v / 12.92 : pow((v + .055) / 1.055, 2.4)) * exp2(r.p[0]);
        }
        auto p = env->GetIntArrayElements(pixels, nullptr);
        if (!p) return;
        for (int i = 0; i < n; i++) {
            bool compressed = false;
            auto v = r.apply({linear[(p[i] >> 16) & 255], linear[(p[i] >> 8) & 255], linear[p[i] & 255]},
                             i % w, i / w, w, n / w, compressed);
            p[i] = 0xff000000u | (pure::encode(v[0]) << 16) | (pure::encode(v[1]) << 8) | pure::encode(v[2]);
        }
        env->ReleaseIntArrayElements(pixels, p, 0);
    } catch (const std::exception& e) {
        env->ThrowNew(env->FindClass("java/io/IOException"), e.what());
    }
}

extern "C" JNIEXPORT void JNICALL Java_org_pureraw_camera_Native_cancel(JNIEnv*, jobject, jboolean v) {
    pure::stop = v;
}

extern "C" JNIEXPORT jstring JNICALL Java_org_pureraw_camera_Native_process(
    JNIEnv* env, jobject, jstring input, jstring output, jboolean verify, jbyteArray bytes, jfloatArray settings) {
    auto a = env->GetStringUTFChars(input, nullptr);
    auto b = env->GetStringUTFChars(output, nullptr);
    jstring result = nullptr;
    try {
        auto json = pure::process(a, b, nullptr, verify, readRecipe(env, bytes, settings));
        result = env->NewStringUTF(json.c_str());
    } catch (const std::exception& e) {
        env->ThrowNew(env->FindClass("java/io/IOException"), e.what());
    }
    env->ReleaseStringUTFChars(input, a);
    env->ReleaseStringUTFChars(output, b);
    return result;
}

extern "C" JNIEXPORT void JNICALL Java_org_pureraw_camera_Native_setVulkanCacheDir(
    JNIEnv* env, jobject, jstring cacheDir) {
    if (!cacheDir) return;
    auto c = env->GetStringUTFChars(cacheDir, nullptr);
    if (c) {
        pure::vk_detail::VulkanBurstContext::instance().setCacheDir(c);
        env->ReleaseStringUTFChars(cacheDir, c);
    }
}

extern "C" JNIEXPORT jstring JNICALL Java_org_pureraw_camera_Native_probeVulkan(JNIEnv* env, jobject) {
    std::string devName, reason;
    bool ok = pure::vk_detail::VulkanBurstContext::instance().probe(devName, reason);
    std::ostringstream o;
    o << std::boolalpha << R"({"available":)" << ok
      << R"(,"device":")" << pure::jsonEscape(devName)
      << R"(","reason":")" << pure::jsonEscape(reason) << R"("})";
    return env->NewStringUTF(o.str().c_str());
}

static std::vector<pure::BurstAltFrame> unpackAltFrames(JNIEnv* env, jobjectArray altBuffers, jfloatArray altMeta) {
    std::vector<pure::BurstAltFrame> alts;
    if (altBuffers && altMeta) {
        int nAlts = env->GetArrayLength(altBuffers);
        int metaLen = env->GetArrayLength(altMeta);
        int stride = (nAlts > 0 && metaLen == nAlts * 11) ? 11 : 10;
        pure::check(metaLen == nAlts * stride, "Invalid burst metadata length");
        std::vector<float> meta(static_cast<size_t>(metaLen));
        if (metaLen > 0) env->GetFloatArrayRegion(altMeta, 0, metaLen, meta.data());
        alts.reserve(static_cast<size_t>(nAlts));
        for (int i = 0; i < nAlts; i++) {
            jobject bufObj = env->GetObjectArrayElement(altBuffers, i);
            if (!bufObj) continue;
            void* ptr = env->GetDirectBufferAddress(bufObj);
            jlong cap = env->GetDirectBufferCapacity(bufObj);
            env->DeleteLocalRef(bufObj);
            if (!ptr || cap <= 0) continue;
            const float* m = meta.data() + i * stride;
            int w = int(m[0] + 0.5f);
            int h = int(m[1] + 0.5f);
            int strideBytes = int(m[2] + 0.5f);
            long long minBytes = static_cast<long long>(strideBytes > 0 ? strideBytes : w * 2) * h;
            if (w < 64 || h < 64 || cap < minBytes) continue;
            pure::BurstAltFrame af;
            af.rawCodes = reinterpret_cast<const uint16_t*>(ptr);
            af.width = w;
            af.height = h;
            af.rowStrideBytes = strideBytes;
            af.relGain = m[3] > 0.0f ? m[3] : 1.0f;
            af.black[0] = double(m[4]);
            af.black[1] = double(m[5]);
            af.black[2] = double(m[6]);
            af.black[3] = double(m[7]);
            af.white = double(m[8] > 0.0f ? m[8] : 1023.0f);
            af.noiseS = m[9];
            af.role = (stride >= 11) ? (m[10] >= 0.5f ? int8_t(1) : int8_t(0)) : int8_t(-1);
            alts.push_back(af);
        }
    }
    return alts;
}

extern "C" JNIEXPORT jstring JNICALL Java_org_pureraw_camera_Native_processBurst(
    JNIEnv* env, jobject, jstring input, jstring output, jbyteArray bytes, jfloatArray settings,
    jobjectArray altBuffers, jfloatArray altMeta) {
    auto a = env->GetStringUTFChars(input, nullptr);
    auto b = env->GetStringUTFChars(output, nullptr);
    jstring result = nullptr;
    try {
        auto recipe = readRecipe(env, bytes, settings);
        auto alts = unpackAltFrames(env, altBuffers, altMeta);
        auto json = pure::process(a, b, nullptr, false, recipe, alts, nullptr, pure::ComputeBackend::Auto);
        result = env->NewStringUTF(json.c_str());
    } catch (const std::exception& e) {
        env->ThrowNew(env->FindClass("java/io/IOException"), e.what());
    }
    env->ReleaseStringUTFChars(input, a);
    env->ReleaseStringUTFChars(output, b);
    return result;
}

extern "C" JNIEXPORT jstring JNICALL Java_org_pureraw_camera_Native_processBurstV2(
    JNIEnv* env, jobject, jstring input, jstring output, jstring fusedDngOut, jint backendMode,
    jbyteArray bytes, jfloatArray settings, jobjectArray altBuffers, jfloatArray altMeta) {
    auto a = env->GetStringUTFChars(input, nullptr);
    const char* b = output ? env->GetStringUTFChars(output, nullptr) : nullptr;
    const char* fOut = fusedDngOut ? env->GetStringUTFChars(fusedDngOut, nullptr) : nullptr;
    jstring result = nullptr;
    try {
        auto recipe = readRecipe(env, bytes, settings);
        auto alts = unpackAltFrames(env, altBuffers, altMeta);
        pure::ComputeBackend cb = (backendMode == 1) ? pure::ComputeBackend::Cpu
                                : (backendMode == 2) ? pure::ComputeBackend::Gpu
                                : pure::ComputeBackend::Auto;
        auto json = pure::process(a, b, nullptr, false, recipe, alts, fOut, cb);
        result = env->NewStringUTF(json.c_str());
    } catch (const std::exception& e) {
        env->ThrowNew(env->FindClass("java/io/IOException"), e.what());
    }
    env->ReleaseStringUTFChars(input, a);
    if (b) env->ReleaseStringUTFChars(output, b);
    if (fOut) env->ReleaseStringUTFChars(fusedDngOut, fOut);
    return result;
}

extern "C" JNIEXPORT jdouble JNICALL Java_org_pureraw_camera_Native_sharpness(
    JNIEnv* env, jobject, jobject directBuf, jint width, jint height, jint rowStrideBytes) {
    if (!directBuf) return 0.0;
    void* ptr = env->GetDirectBufferAddress(directBuf);
    jlong cap = env->GetDirectBufferCapacity(directBuf);
    if (!ptr || cap <= 0) return 0.0;
    long long needed = static_cast<long long>(rowStrideBytes > 0 ? rowStrideBytes : width * 2) * height;
    if (cap < needed) return 0.0;
    return pure::estimateRawSharpness(reinterpret_cast<const uint16_t*>(ptr), width, height, rowStrideBytes);
}
#else
static void applyCliPreset(pure::Recipe& r, const std::string& name) {
    // Infer profile microcontrast & texture plan matching Profiles.kt when invoked via CLI --look
    r.p[1] = 1.0f; // Leica Organic default
    if (name.find("G5_Street") != std::string::npos) {
        r.p[4] = 0.25f; r.p[15] = 0.030f; r.p[16] = float(1 | 2 | 8); // authenticWin + filmicPolish + streetTrim
    } else if (name.find("Authentic") != std::string::npos) {
        r.p[4] = 0.29f; r.p[15] = 0.042f; r.p[16] = float(1 | 2);     // authenticWin + filmicPolish
    } else if (name.find("Natural") != std::string::npos) {
        r.p[4] = 0.12f; r.p[15] = 0.022f; r.p[16] = 0.0f;
    } else if (name.find("Cinema") != std::string::npos) {
        r.p[4] = 0.16f; r.p[15] = 0.014f; r.p[16] = float(2);         // filmicPolish
    } else if (name.find("Documentary") != std::string::npos) {
        r.p[4] = 0.14f; r.p[15] = 0.0f; r.p[16] = float(4 | 16);      // subtleGrain + G31 micro
    } else if (name.find("Classic") != std::string::npos) {
        r.p[3] = 0.16f; r.p[4] = 0.22f; r.p[15] = 0.0f; r.p[16] = float(4 | 16);
    } else if (name.find("Character") != std::string::npos) {
        r.p[3] = 0.28f; r.p[4] = 0.18f; r.p[15] = 0.0f; r.p[16] = float(4 | 16);
    } else if (name.find("Neutral") != std::string::npos) {
        r.p[4] = 0.0f; r.p[15] = 0.0f; r.p[16] = 0.0f;
    }
}

int main(int argc, char** argv) {
    try {
        if (argc == 2 && std::string(argv[1]) == "--probe-vulkan") {
            std::string devName, reason;
            bool ok = pure::vk_detail::VulkanBurstContext::instance().probe(devName, reason);
            std::cout << std::boolalpha << R"({"available":)" << ok
                      << R"(,"device":")" << pure::jsonEscape(devName)
                      << R"(","reason":")" << pure::jsonEscape(reason) << R"("})" << "\n";
            return 0;
        }
        if (argc >= 5 && (std::string(argv[3]) == "--look" || std::string(argv[3]) == "--g6" || std::string(argv[3]) == "--g7")) {
            pure::Recipe r;
            std::string modeArg = argv[3];
            if (modeArg == "--g7") {
                std::string g7Style = argv[4];
                r.p[1] = 1.0f; // Organic texture default
                int sid = (g7Style == "classic") ? 1 : (g7Style == "street") ? 2 : (g7Style == "mono" || g7Style == "monochrome") ? 3 : 0;
                r.p[16] = float(256 | (sid << 9));
            } else if (modeArg == "--g6") {
                std::string g6Style = argv[4];
                r.p[1] = 1.0f; // Organic texture default
                int g6Flags = 64 | ((g6Style == "classic") ? 128 : 0);
                r.p[16] = float(g6Flags);
            } else {
                r.table.resize(pure::tableLength);
                std::string lutPath = argv[4];
                std::ifstream in(lutPath, std::ios::binary);
                pure::check(bool(in.read(reinterpret_cast<char*>(r.table.data()), r.table.size() * 4)), "Missing table");
                applyCliPreset(r, lutPath);
            }
            std::vector<std::string> altPaths;
            std::vector<std::pair<std::string, float>> shortPaths;
            std::string fusedDngOut;
            bool noJpeg = false;
            pure::ComputeBackend backend = pure::ComputeBackend::Auto;
            for (int i = 5; i < argc; ) {
                std::string flag = argv[i];
                if (flag == "--no-street-trim") { r.p[16] = float(int(r.p[16]) & ~8); i += 1; }
                else if (flag == "--color-matrix") { r.p[16] = float(int(r.p[16]) | 32); i += 1; }
                else if (flag == "--force-forward-matrix") { r.p[16] = float(int(r.p[16]) | 2048); i += 1; }
                else if (flag == "--manual-wb") { r.p[16] = float(int(r.p[16]) | 4096); i += 1; }
                else if (flag == "--small") { r.p[14] = 5.0f; i += 1; }
                else if (flag == "--no-jpeg") { noJpeg = true; i += 1; }
                else if (flag == "--burst") {
                    i += 1;
                    while (i < argc && std::string(argv[i]).rfind("--", 0) != 0) {
                        altPaths.push_back(argv[i]);
                        i += 1;
                    }
                } else if (flag == "--short-bracket" && i + 2 < argc) {
                    shortPaths.push_back({argv[i + 1], std::stof(argv[i + 2])});
                    i += 3;
                } else if (i + 1 < argc) {
                    if (flag == "--texture") r.p[1] = std::stof(argv[i + 1]);
                    else if (flag == "--iso") r.p[2] = std::stof(argv[i + 1]);
                    else if (flag == "--trim") r.p[0] = std::stof(argv[i + 1]);
                    else if (flag == "--recovery-ev") r.p[17] = std::stof(argv[i + 1]);
                    else if (flag == "--sr") r.p[18] = std::stof(argv[i + 1]);
                    else if (flag == "--face") {
                        float fx0 = 0, fy0 = 0, fx1 = 0, fy1 = 0;
                        if (r.faceCount < 4 && std::sscanf(argv[i + 1], "%f,%f,%f,%f", &fx0, &fy0, &fx1, &fy1) == 4) {
                            r.faceBoxes[r.faceCount++] = {fx0, fy0, fx1, fy1};
                        }
                    }
                    else if (flag == "--as-shot-neutral") {
                        double nr = 0, ng = 0, nb = 0;
                        if (std::sscanf(argv[i + 1], "%lf,%lf,%lf", &nr, &ng, &nb) == 3 && nr > 1e-6 && ng > 1e-6 && nb > 1e-6) {
                            r.hasOverrideNeutral = true;
                            r.overrideNeutral = {nr, ng, nb};
                        }
                    }
                    else if (flag == "--fused-dng") fusedDngOut = argv[i + 1];
                    else if (flag == "--backend") {
                        std::string b = argv[i + 1];
                        if (b == "cpu") backend = pure::ComputeBackend::Cpu;
                        else if (b == "gpu" || b == "vulkan") backend = pure::ComputeBackend::Gpu;
                        else backend = pure::ComputeBackend::Auto;
                    }
                    i += 2;
                } else {
                    break;
                }
            }
            // Load optional alternate DNGs (+ short HDR brackets) for CLI burst validation
            std::vector<std::vector<uint16_t>> altStorage;
            std::vector<pure::BurstAltFrame> alts;
            auto loadAltDng = [&](const std::string& ap, float relGain) {
                std::ifstream ain(ap, std::ios::binary | std::ios::ate);
                auto asz = ain.tellg();
                pure::check(asz > 8 && asz <= 48 * 1024 * 1024, "Unreadable burst DNG");
                std::vector<uint8_t> afile(static_cast<size_t>(asz));
                ain.seekg(0);
                pure::check(bool(ain.read(reinterpret_cast<char*>(afile.data()), asz)), "Short burst DNG");
                pure::Bytes asrc{afile.data(), afile.size(), afile[0] == 'I'};
                pure::Directory ad(asrc, asrc.u32(4));
                pure::Frame af{};
                af.unpack(asrc, ad, pure::stop);
                auto blRep = ad.get(50713, 2, {1, 1});
                int bnr = int(blRep[0]), bnc = int(blRep[1]);
                auto bl = ad.get(50714, bnr * bnc);
                double wl = ad.field(50717).at(0);
                pure::BurstAltFrame entry{};
                entry.width = af.w;
                entry.height = af.h;
                entry.relGain = relGain;
                entry.white = wl;
                for (int sy = 0; sy < 2; sy++) for (int sx = 0; sx < 2; sx++) {
                    entry.black[sy * 2 + sx] = bl[(sy % bnr) * bnc + (sx % bnc)];
                }
                altStorage.push_back(std::move(af.codes));
                alts.push_back(entry);
            };
            for (const auto& ap : altPaths) { loadAltDng(ap, 1.0f); alts.back().role = 0; }
            for (const auto& sp : shortPaths) { loadAltDng(sp.first, sp.second); alts.back().role = 1; }
            for (size_t k = 0; k < alts.size(); k++) alts[k].rawCodes = altStorage[k].data();
            const char* outJpg = noJpeg ? "" : argv[2];
            const char* outDng = fusedDngOut.empty() ? nullptr : fusedDngOut.c_str();
            std::cout << pure::process(argv[1], outJpg, nullptr, false, r, alts, outDng, backend) << "\n";
            return 0;
        }
        if (argc >= 5 && std::string(argv[3]) == "--legacy") {
            pure::Recipe r;
            r.p[5] = 1.0f;
            std::string preset = argv[4];
            if (preset == "authentic") {
                float d[8] = {.10f, -.08f, .06f, -.05f, .35f, .12f, .08f, .12f};
                for (int k = 0; k < 8; k++) r.p[6 + k] = d[k];
            } else if (preset == "monochrome") {
                float d[8] = {.18f, -1.0f, 0.0f, -.08f, .30f, .14f, .08f, .18f};
                for (int k = 0; k < 8; k++) r.p[6 + k] = d[k];
            } else {
                float d[8] = {.02f, 0.0f, 0.0f, 0.0f, .18f, .05f, .05f, 0.0f};
                for (int k = 0; k < 8; k++) r.p[6 + k] = d[k];
            }
            for (int i = 5; i + 1 < argc; i += 2) {
                std::string flag = argv[i];
                if (flag == "--nr") r.p[12] = std::stof(argv[i + 1]);
                else if (flag == "--iso") r.p[2] = std::stof(argv[i + 1]);
                else if (flag == "--trim") r.p[0] = std::stof(argv[i + 1]);
            }
            std::cout << pure::process(argv[1], argv[2], nullptr, false, r) << "\n";
            return 0;
        }
        pure::check(argc == 3 || argc == 4,
                    "usage: neutral input.dng output.jpg [codes.bin | --look table [--texture 0|1|2] [--iso N] [--trim EV]] or neutral input.dng --verify");
        std::cout << pure::process(argv[1], argv[2], argc == 4 ? argv[3] : nullptr, std::string(argv[2]) == "--verify") << "\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << e.what() << "\n";
        return 1;
    }
}
#endif
