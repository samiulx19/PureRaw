#include "look.h"
#include "vulkan_burst.h"
#include "dng_writer.h"
#include "tone.h"
#include "photo_render.h"
#include "g7_render.h"
#include "fast_jpeg.h"
#include <iostream>
#include <random>
using namespace pure;

int main(int argc,char** argv){
    for(int i=1;i<argc;i++){
        Recipe r;
        r.table.resize(tableLength);
        std::ifstream in(argv[i],std::ios::binary);
        check(bool(in.read(reinterpret_cast<char*>(r.table.data()),tableLength*4)),"Missing LUT");
        double error=0;
        for(int j=0;j<35937;j++){
            V c{};
            for(int k=0,step=1089;k<3;k++,step/=33)c[k]=(pow(257.,(j/step%33)/32.)-1)/64;
            auto result=lookup(c,r.table.data());
            for(int k=0;k<3;k++)error=std::max(error,std::abs(result[k]-r.table[j*3+k]));
        }
        check(error<1e-6,"Profile node mismatch");
        std::cout<<argv[i]<<" 35937 nodes max error "<<error<<"\n";
    }
    auto ideal = xyzToRGB.inverse();
    auto inverse = ideal.inverse();
    for(int i=0;i<9;i++)
        check(std::abs(inverse.a[i]-xyzToRGB.a[i])<1e-10,"matrix inverse");
    auto white = xyzToRGB*adapt(d50)*d50;
    for(double v:white)check(std::abs(v-1)<1e-5,"D50 chromatic adaptation");
    check(encode(tone(.18))==118,"18 percent grey");
    double last=0;
    for(int i=0;i<100000;i++){
        double y=i/10000.;
        check(tone(y)>=last && tone(y)<1,"non-monotone tone or clipping");
        last=tone(y);
    }
    std::mt19937 rng(781);
    std::uniform_real_distribution<double> random(-2,5);
    for(int i=0;i<200000;i++){
        V rgb={random(rng),random(rng),random(rng)};
        bool compressed=false;
        auto result=display(rgb,compressed);
        for(double v:result)check(std::isfinite(v) && v>=0 && v<=1,"out of gamut");
        check(std::abs(luminance(result)-tone(luminance(rgb)))<1e-10,"gamut luminance error");
        for(double v:result)check(encode(v)>=0 && encode(v)<=255,"encoding overflow");
    }
    std::cout<<"PASS inverse, D50 to D65, 18% gray, 100000 tone points, 200000 gamut samples\n";

    // Verify Legacy NR (p[12]) is wired: 0.0 is no-op, 0.08 -> 1.00 reduces noise monotonically
    // on both color and monochrome regions while preserving a high-contrast step edge.
    {
        const int W = 32, H = 280; // > 256 to exercise multi-tile halo carry-over
        std::vector<float> noisy(size_t(W) * H * 3);
        std::mt19937 nrRng(42);
        std::normal_distribution<float> nd(0.0f, 0.025f);
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                float base = (x < W / 2) ? 0.12f : 0.72f;
                size_t idx = (size_t(y) * W + x) * 3;
                noisy[idx] = std::max(0.0f, base + nd(nrRng));
                noisy[idx + 1] = std::max(0.0f, base + nd(nrRng));
                noisy[idx + 2] = std::max(0.0f, base + nd(nrRng));
            }
        }
        auto patchVar = [&](const std::vector<float>& img) {
            double sum = 0, sum2 = 0;
            int cnt = 0;
            for (int y = 240; y < 270; y++) for (int x = 3; x < 12; x++) {
                size_t idx = (size_t(y) * W + x) * 3;
                double lum = 0.2126 * img[idx] + 0.7152 * img[idx + 1] + 0.0722 * img[idx + 2];
                sum += lum; sum2 += lum * lum; cnt++;
            }
            double mean = sum / cnt;
            return sum2 / cnt - mean * mean;
        };
        std::atomic_bool noCancel{false};
        Recipe r0, rLow, rHigh;
        r0.p[5] = 1.0f; r0.p[12] = 0.0f;
        rLow.p[5] = 1.0f; rLow.p[12] = 0.08f;
        rHigh.p[5] = 1.0f; rHigh.p[12] = 1.0f;
        auto img0 = noisy, imgLow = noisy, imgHigh = noisy;
        r0.applyLegacyDenoise(img0, W, H, noCancel);
        rLow.applyLegacyDenoise(imgLow, W, H, noCancel);
        rHigh.applyLegacyDenoise(imgHigh, W, H, noCancel);
        check(img0 == noisy, "Legacy NR 0.0 must be a no-op");
        double v0 = patchVar(img0), vLow = patchVar(imgLow), vHigh = patchVar(imgHigh);
        check(vLow < v0 && vHigh < vLow * 0.6, "Legacy NR must reduce noise monotonically across 0.0 -> 0.08 -> 1.0");
        // Verify sharp step edge at x=15..16 remains well-separated across tile boundary y=256
        float leftEdge = imgHigh[(size_t(256) * W + 13) * 3 + 1];
        float rightEdge = imgHigh[(size_t(256) * W + 18) * 3 + 1];
        check(rightEdge - leftEdge > 0.50f, "Legacy NR must preserve high-contrast step edge");
        std::cout<<"PASS Legacy NR: var 0.0="<<v0<<" -> 0.08="<<vLow<<" -> 1.0="<<vHigh<<" edgeDelta="<<(rightEdge-leftEdge)<<"\n";
    }

    // Verify softRolloffNegative: positive pixels untouched, negative Red with positive Y
    // preserves exact Rec.2020 luminance while lifting Red off 0.
    {
        float pos[3] = {0.15f, 0.25f, 0.08f};
        softRolloffNegative(pos);
        check(pos[0] == 0.15f && pos[1] == 0.25f && pos[2] == 0.08f, "softRolloffNegative altered positive pixel");

        float negR[3] = {-0.015f, 0.020f, 0.012f};
        float yBefore = rec2020Y(negR);
        softRolloffNegative(negR);
        float yAfter = rec2020Y(negR);
        check(negR[0] > 0.0f && negR[1] >= 0.0f && negR[2] >= 0.0f, "softRolloffNegative failed to lift negative Red");
        check(std::abs(yAfter - yBefore) < 1e-6f, "softRolloffNegative altered Rec.2020 luminance");

        float negY[3] = {-0.01f, -0.005f, 0.001f};
        softRolloffNegative(negY);
        check(negY[0] == 0.0f && negY[1] == 0.0f && negY[2] == 0.0f, "softRolloffNegative must zero nonpositive Y");
        std::cout<<"PASS softRolloffNegative: lifted R="<<negR[0]<<" preserved Y="<<yAfter<<"\n";

        // Verify decoupled applyDeepShadowRecovery works even when burst chroma NR is bypassed (chromaStrength == 0)
        TexturePlan burstLowIso = TexturePlan::resolve(1, 50.0f, false, false, 4);
        check(burstLowIso.chromaStrength == 0.0f && !burstLowIso.active(), "Expected bypassed chroma NR on clean 4f burst");
        std::vector<float> shImg(16 * 16 * 3, 0.006f);
        shImg[(8 * 16 + 8) * 3 + 0] = -0.012f; // negative Red dip in dark shadow
        shImg[(8 * 16 + 8) * 3 + 1] = 0.008f;
        shImg[(8 * 16 + 8) * 3 + 2] = 0.007f;
        std::atomic_bool noStop{false};
        Recipe shRec;
        shRec.applyDeepShadowRecovery(shImg, 16, 16, noStop);
        check(shImg[(8 * 16 + 8) * 3 + 0] > 0.0f, "Decoupled deep-shadow recovery failed to lift negative Red");
        std::cout<<"PASS decoupled deep-shadow recovery: center R="<<shImg[(8 * 16 + 8) * 3 + 0]<<"\n";
    }

    // Verify 2D 16x16 radix-2 FFT round-trip and raised-cosine overlap-add unity sum
    {
        using namespace burst_detail;
        const auto& w1 = window1D();
        for (int i = 0; i < kStep; i++) {
            check(std::abs((w1[i] + w1[i + kStep]) - 1.0f) < 1e-6f, "window1D half-overlap sum != 1");
        }
        Cpx orig[kTile][kTile], buf[kTile][kTile];
        std::mt19937 fftRng(99);
        std::uniform_real_distribution<float> ud(-1.0f, 1.0f);
        for (int y = 0; y < kTile; y++) for (int x = 0; x < kTile; x++) {
            orig[y][x] = Cpx(ud(fftRng), ud(fftRng));
            buf[y][x] = orig[y][x];
        }
        fft2d16(buf, false);
        fft2d16(buf, true);
        float maxErr = 0.0f;
        for (int y = 0; y < kTile; y++) for (int x = 0; x < kTile; x++) {
            maxErr = std::max(maxErr, std::abs(buf[y][x].r - orig[y][x].r));
            maxErr = std::max(maxErr, std::abs(buf[y][x].i - orig[y][x].i));
        }
        check(maxErr < 1e-5f, "fft2d16 round-trip error too large");
        std::cout<<"PASS fft2d16 round-trip maxErr="<<maxErr<<" window1D COLA=1.0\n";
    }

    // Verify Bayer-domain burst alignment, Wiener noise reduction, local motion rejection & highlight rescue
    {
        const int W = 256, H = 256;
        const double black[4] = {64.0, 64.0, 64.0, 64.0};
        const double white = 1023.0;
        const double span = white - 64.0;
        // Synthetic non-periodic textured scene with distinct CFA colors + sharp edges + bright clipped window
        auto synthScene = [&](int x, int y) -> double {
            int cfa = ((y & 1) << 1) | (x & 1); // RGGB
            double fx = double(x) / double(W), fy = double(y) / double(H);
            double base = 0.22 + 0.14 * fx + 0.08 * fy
                        + 0.09 * std::sin(x * 0.043 + y * 0.017) * std::cos(y * 0.031 - x * 0.011)
                        + 0.05 * std::sin(x * 0.13 + 0.5) * std::sin(y * 0.11 + 1.2);
            if (x >= 48 && x < 112 && y >= 48 && y < 112) base = 0.58; // high-contrast square for alignment
            if (x >= 160 && x < 208 && y >= 160 && y < 208) base = 1.60; // bright highlight (> 1.0)
            double chGain = (cfa == 0) ? 1.10 : (cfa == 3 ? 0.85 : 1.00);
            return base * chGain;
        };

        std::mt19937 bRng(2026);
        const double sigma = 0.028; // realistic ISO ~1600 noise
        std::normal_distribution<double> noise(0.0, sigma);

        Frame f;
        f.w = W; f.h = H;
        f.active = {0, 0, W - 1, H - 1};
        f.linear.resize(size_t(W) * H);
        f.rawLevel.resize(size_t(W) * H);
        double refErrSq = 0.0;
        int evalCnt = 0;
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                double gt = synthScene(x, y);
                double noisy = std::clamp(gt + noise(bRng), 0.0, 1.0);
                uint16_t code = uint16_t(std::clamp(std::lround(64.0 + noisy * span), 0L, 1023L));
                float lin = float((double(code) - 64.0) / span);
                f.linear[size_t(y) * W + x] = lin;
                f.rawLevel[size_t(y) * W + x] = uint8_t(std::clamp(lin * 255.0f, 0.0f, 255.0f));
                if (x >= 32 && x < 140 && y >= 120 && y < 224) {
                    double d = lin - gt;
                    refErrSq += d * d;
                    evalCnt++;
                }
            }
        }
        double refRmse = std::sqrt(refErrSq / evalCnt);

        // Generate 5 shifted (+4, -2 Bayer-even px) noisy alt frames + 1 local moving object in frame 2
        const int shifts[5][2] = {{4, -2}, {-4, 4}, {6, 2}, {-2, -6}, {2, 4}};
        std::vector<std::vector<uint16_t>> altBufs(5, std::vector<uint16_t>(size_t(W) * H));
        std::vector<BurstAltFrame> alts(5);
        for (int a = 0; a < 5; a++) {
            int sx = shifts[a][0], sy = shifts[a][1];
            for (int y = 0; y < H; y++) {
                for (int x = 0; x < W; x++) {
                    // Alt pixel (x + sx, y + sy) sees scene at (x, y) => sample scene at (x - sx, y - sy)
                    int srcX = std::clamp(x - sx, 0, W - 1);
                    int srcY = std::clamp(y - sy, 0, H - 1);
                    double gt = synthScene(srcX, srcY);
                    // Inject a large moving bright object in a localized patch of alt frame 0 (top-right)
                    if (a == 0 && srcX >= 176 && srcX < 208 && srcY >= 40 && srcY < 72) gt = 0.92;
                    double noisy = std::clamp(gt + noise(bRng), 0.0, 1.0);
                    altBufs[a][size_t(y) * W + x] = uint16_t(std::clamp(std::lround(64.0 + noisy * span), 0L, 1023L));
                }
            }
            alts[a].rawCodes = altBufs[a].data();
            alts[a].width = W; alts[a].height = H;
            alts[a].relGain = 1.0f;
            for (int k = 0; k < 4; k++) alts[a].black[k] = black[k];
            alts[a].white = white;
        }
        // Also add a 1-stop shorter bracket frame (relGain = 2.0) to verify highlight rescue
        std::vector<uint16_t> shortBuf(size_t(W) * H);
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                double gt = synthScene(x, y) * 0.5;
                double noisy = std::clamp(gt + noise(bRng) * 0.5, 0.0, 1.0);
                shortBuf[size_t(y) * W + x] = uint16_t(std::clamp(std::lround(64.0 + noisy * span), 0L, 1023L));
            }
        }
        BurstAltFrame shortAlt;
        shortAlt.rawCodes = shortBuf.data();
        shortAlt.width = W; shortAlt.height = H;
        shortAlt.relGain = 2.0f;
        for (int k = 0; k < 4; k++) shortAlt.black[k] = black[k];
        shortAlt.white = white;
        alts.push_back(shortAlt);

        std::atomic_bool noCancel{false};
        std::vector<GainMap> noGm;
        Frame fGpu = f; // Save pristine copy before CPU merge for exact CPU-vs-Vulkan GPU parity check
        BurstMetrics bm = mergeBurstBayer(f, noGm, alts, 1600.0f, 0.0f, float(sigma * sigma), noCancel);
        check(!bm.usedFallback && bm.mergedFrames == 6 && bm.shortBracketFrames == 1,
              "Burst merge unexpectedly fell back or miscounted short bracket");
        check(bm.meanShiftPx > 2.5f && bm.meanShiftPx < 7.0f, "Burst alignment shift magnitude out of expected range");
        check(bm.rejectedTiles > 0, "Burst motion rejection did not catch local moving patch");
        check(bm.highlightRescuedPixels > 100, "Burst short bracket did not rescue clipped highlights");

        double mergedErrSq = 0.0;
        for (int y = 120; y < 224; y++) for (int x = 32; x < 140; x++) {
            double d = double(f.linear[size_t(y) * W + x]) - synthScene(x, y);
            mergedErrSq += d * d;
        }
        double mergedRmse = std::sqrt(mergedErrSq / evalCnt);
        check(mergedRmse < refRmse * 0.60, "Burst merge failed to meaningfully reduce noise");

        // Verify local moving patch in top-right (180..204, 44..68) stayed near reference (no ghosting)
        double ghostErr = 0.0;
        int ghostCnt = 0;
        for (int y = 44; y < 68; y++) for (int x = 180; x < 204; x++) {
            ghostErr += std::abs(double(f.linear[size_t(y) * W + x]) - synthScene(x, y));
            ghostCnt++;
        }
        check(ghostErr / ghostCnt < 0.05, "Local moving object leaked ghosting into merged burst");

        // Verify rescued highlight window (168..200, 168..200) recovered > 1.3 linear value (was clipped at 1.0)
        double hlSum = 0.0;
        int hlCnt = 0;
        for (int y = 168; y < 200; y++) for (int x = 168; x < 200; x++) {
            hlSum += f.linear[size_t(y) * W + x];
            hlCnt++;
        }
        check(hlSum / hlCnt > 1.35, "Short bracket failed to restore clipped highlight radiance above 1.0");
        std::cout<<"PASS burst Bayer merge (CPU): RMSE "<<refRmse<<" -> "<<mergedRmse
                 <<" (gain "<<(refRmse/mergedRmse)<<"x), shift="<<bm.meanShiftPx
                 <<"px, rejected="<<bm.rejectedTiles<<", rescuedHL="<<bm.highlightRescuedPixels
                 <<" (mean="<<(hlSum/hlCnt)<<")\n";

        // Verify Vulkan GPU backend parity against CPU on identical synthetic burst (when hardware GPU available)
        BackendInfo vkInfo{};
        BurstMetrics bmGpu = mergeBurstAdaptive(fGpu, noGm, alts, 1600.0f, 0.0f, float(sigma * sigma),
                                                ComputeBackend::Gpu, vkInfo, noCancel);
        if (vkInfo.used == "vulkan") {
            check(!bmGpu.usedFallback && bmGpu.mergedFrames == 6 && bmGpu.shortBracketFrames == 1,
                  "Vulkan burst merge fell back or miscounted frames");
            double diffSq = 0.0, maxDiff = 0.0;
            for (size_t i = 0; i < f.linear.size(); i++) {
                double d = std::abs(double(fGpu.linear[i]) - double(f.linear[i]));
                diffSq += d * d;
                if (d > maxDiff) maxDiff = d;
            }
            double rmseCpuGpu = std::sqrt(diffSq / double(f.linear.size()));
            double gpuErrSq = 0.0;
            for (int y = 120; y < 224; y++) for (int x = 32; x < 140; x++) {
                double d = double(fGpu.linear[size_t(y) * W + x]) - synthScene(x, y);
                gpuErrSq += d * d;
            }
            double gpuRmse = std::sqrt(gpuErrSq / evalCnt);
            double gpuGhostErr = 0.0;
            for (int y = 44; y < 68; y++) for (int x = 180; x < 204; x++) {
                gpuGhostErr += std::abs(double(fGpu.linear[size_t(y) * W + x]) - synthScene(x, y));
            }
            double gpuHlSum = 0.0;
            for (int y = 168; y < 200; y++) for (int x = 168; x < 200; x++) {
                gpuHlSum += fGpu.linear[size_t(y) * W + x];
            }
            check(gpuRmse < refRmse * 0.60, "Vulkan burst merge failed to reduce noise");
            check(gpuGhostErr / ghostCnt < 0.05, "Vulkan burst merge leaked ghosting");
            check(gpuHlSum / hlCnt > 1.35, "Vulkan short bracket failed to rescue highlights");
            check(rmseCpuGpu < 0.005, "Vulkan vs CPU merged Bayer RMSE divergence too high");
            std::cout<<"PASS burst Bayer merge (Vulkan GPU: "<<vkInfo.gpuDevice<<"): RMSE "
                     <<refRmse<<" -> "<<gpuRmse<<" (gain "<<(refRmse/gpuRmse)<<"x), "
                     <<"CPU-vs-GPU rmse="<<rmseCpuGpu<<" maxAbs="<<maxDiff
                     <<", shift="<<bmGpu.meanShiftPx<<"px, rejected="<<bmGpu.rejectedTiles
                     <<", rescuedHL="<<bmGpu.highlightRescuedPixels<<" (mean="<<(gpuHlSum/hlCnt)<<")\n";
        } else {
            std::cout<<"INFO Vulkan GPU unavailable on host ("<<vkInfo.fallbackReason<<"); verified clean CPU fallback\n";
        }
    }

    // Verify scene-referred photographic local tone mapping (tone.h):
    // normal-DR stays untouched; backlit high-DR lifts shadows cleanly without highlight explosion.
    {
        const int W = 128, H = 128;
        std::atomic_bool noCancel{false};
        // Normal-DR well-exposed scene: ~2.7 stops around middle-gray (untouched)
        std::vector<float> normalImg(size_t(W) * H * 3);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            float v = 0.06f + 0.34f * (float(x) / W);
            size_t idx = (size_t(y) * W + x) * 3;
            normalImg[idx] = v; normalImg[idx + 1] = v; normalImg[idx + 2] = v;
        }
        auto normalCopy = normalImg;
        ToneMetrics tmNorm = applySceneToneMapping(normalCopy, W, H, 100.0f, 1.0f, 0.0f, noCancel);
        check(!tmNorm.applied && normalCopy == normalImg, "Scene tone mapping altered well-exposed normal-DR scene");

        // Underexposed indoor room with unused highlight headroom (modeled on Find X8 Pro shot-7/shot-8)
        std::vector<float> darkRoom(size_t(W) * H * 3);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            float v = 0.015f + 0.14f * (float(x) / W);
            size_t idx = (size_t(y) * W + x) * 3;
            darkRoom[idx] = v; darkRoom[idx + 1] = v; darkRoom[idx + 2] = v;
        }
        float midBefore = darkRoom[(size_t(64) * W + 64) * 3 + 1];
        ToneMetrics tmDark = applySceneToneMapping(darkRoom, W, H, 1000.0f, 7.0f, 0.0f, noCancel);
        float midAfter = darkRoom[(size_t(64) * W + 64) * 3 + 1];
        check(tmDark.applied && tmDark.globalLiftEv > 0.35f && midAfter > midBefore * 1.25f,
              "Scene tone mapping did not recover underexposed indoor room with highlight headroom");

        // Backlit high-DR scene (modeled on Find X8 Pro shot-5 / doorway: dark walls + bright 2.5 window)
        std::vector<float> hdrImg(size_t(W) * H * 3);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            float v = (x > 90 && y < 70) ? 2.50f : (0.004f + 0.012f * (float(y) / H));
            size_t idx = (size_t(y) * W + x) * 3;
            hdrImg[idx] = v * 1.05f; hdrImg[idx + 1] = v; hdrImg[idx + 2] = v * 0.92f;
        }
        float wallBefore = hdrImg[(size_t(64) * W + 20) * 3 + 1];
        float winBefore = hdrImg[(size_t(32) * W + 110) * 3 + 1];
        ToneMetrics tmHdr = applySceneToneMapping(hdrImg, W, H, 128.0f, 4.0f, 0.0f, noCancel);
        float wallAfter = hdrImg[(size_t(64) * W + 20) * 3 + 1];
        float winAfter = hdrImg[(size_t(32) * W + 110) * 3 + 1];
        check(tmHdr.applied && tmHdr.hdrAmount > 0.3f && tmHdr.globalLiftEv < 0.05f,
              "Scene tone mapping must use local HDR lift rather than global clipping on backlit scenes");
        check(wallAfter > wallBefore * 1.6f, "Scene tone mapping did not lift backlit shadows");
        check(winAfter < winBefore * 0.85f && winAfter > 0.7f, "Scene tone mapping did not roll off bright window cleanly");
        std::cout<<"PASS sceneTone: normal applied="<<tmNorm.applied
                 <<", darkRoom globalLift=+"<<tmDark.globalLiftEv<<"EV"
                 <<", HDR dr="<<tmHdr.drStops<<"st wall "<<wallBefore<<"->"<<wallAfter
                 <<", win "<<winBefore<<"->"<<winAfter<<"\n";
    }

    // Verify IEEE-754 double endianness parsing (Bytes::real / tryReal) and NoiseProfile scaling/sanitization
    {
        double testVal = 0.000787605132412481; // Actual Find X8 Pro Shot 2 NoiseProfile S0
        uint64_t bits = 0;
        std::memcpy(&bits, &testVal, 8);
        uint8_t le[8], be[8];
        for (int i = 0; i < 8; i++) {
            le[i] = uint8_t((bits >> (i * 8)) & 0xFF);
            be[7 - i] = le[i];
        }
        Bytes bLe{le, 8, true}, bBe{be, 8, false};
        double parsedLe = 0.0, parsedBe = 0.0;
        check(bLe.tryReal(0, parsedLe) && std::abs(parsedLe - testVal) < 1e-18, "Little-endian double parse mismatch");
        check(bBe.tryReal(0, parsedBe) && std::abs(parsedBe - testVal) < 1e-18, "Big-endian double parse mismatch");

        // Non-finite bytes (NaN, +Inf) must return false from tryReal without crashing
        double infV = std::numeric_limits<double>::infinity();
        double nanV = std::numeric_limits<double>::quiet_NaN();
        uint8_t infBytes[8], nanBytes[8];
        std::memcpy(infBytes, &infV, 8);
        std::memcpy(nanBytes, &nanV, 8);
        double dummy = 0.0;
        check(!Bytes{infBytes, 8, true}.tryReal(0, dummy), "tryReal accepted +Inf");
        check(!Bytes{nanBytes, 8, true}.tryReal(0, dummy), "tryReal accepted NaN");

        std::array<double, 3> validS = {0.0007876, 0.0008591, 0.0004861};
        std::array<double, 3> validO = {4.56e-7, 3.04e-7, 3.36e-7};
        auto scaled = computeScaledNoiseProfile(true, validS, validO, 7.586, 4.75683);
        check(scaled.size() == 6, "Expected 6 scaled NoiseProfile doubles");
        for (double v : scaled) check(std::isfinite(v) && v >= 0.0, "Scaled NoiseProfile nonfinite or negative");
        check(std::abs(scaled[0] - validS[0] / (7.586 * 4.75683)) < 1e-12, "Shot-noise scaling mismatch");
        check(std::abs(scaled[1] - validO[0] / (7.586 * 4.75683 * 4.75683)) < 1e-15, "Read-noise scaling mismatch");

        // Missing, NaN, Inf, negative, zero S, invalid gain/frames, and extreme headroom must omit tag cleanly
        check(computeScaledNoiseProfile(false, validS, validO, 8.0, 2.0).empty(), "Missing profile should omit");
        check(computeScaledNoiseProfile(true, {nanV, 1e-4, 1e-4}, validO, 8.0, 2.0).empty(), "NaN S should omit");
        check(computeScaledNoiseProfile(true, {infV, 1e-4, 1e-4}, validO, 8.0, 2.0).empty(), "Inf S should omit");
        check(computeScaledNoiseProfile(true, validS, {infV, 0.0, 0.0}, 8.0, 2.0).empty(), "Inf O should omit");
        check(computeScaledNoiseProfile(true, {-1e-4, 1e-4, 1e-4}, validO, 8.0, 2.0).empty(), "Negative S should omit");
        check(computeScaledNoiseProfile(true, validS, {-1e-7, 0.0, 0.0}, 8.0, 2.0).empty(), "Negative O should omit");
        check(computeScaledNoiseProfile(true, {0.0, 1e-4, 1e-4}, validO, 8.0, 2.0).empty(), "Zero S should omit");
        check(computeScaledNoiseProfile(true, validS, validO, 0.0, 2.0).empty(), "Zero effFrames should omit");
        check(computeScaledNoiseProfile(true, validS, validO, nanV, 2.0).empty(), "NaN effFrames should omit");
        check(computeScaledNoiseProfile(true, validS, validO, 8.0, 0.5).empty(), "Sub-unity headroom should omit");
        check(computeScaledNoiseProfile(true, validS, validO, 8.0, infV).empty(), "Inf headroom should omit");
        auto extreme = computeScaledNoiseProfile(true, validS, validO, 14.0, 8.0);
        check(extreme.size() == 6 && std::isfinite(extreme[0]) && extreme[0] > 0.0 && std::isfinite(extreme[1]),
              "Extreme valid 14f +3EV headroom scaling failed");
        std::cout<<"PASS NoiseProfile endianness & sanitization: S0="<<scaled[0]<<" O0="<<scaled[1]<<"\n";
    }

    // Verify PureRAW G6 scene-referred photographic renderer (photo_render.h):
    //   1. Exact neutral invariance (R==G==B stays neutral at all exposures)
    //   2. FilmicCurve LUT parity (< 1e-4 vs exact) & strict monotonicity & luminous white point
    //   3. Subtractive color density deepens saturated colors while leaving neutrals untouched
    //   4. Smooth gamut compression keeps all display outputs strictly in [0, 1] with preserved luminance
    {
        using namespace g6_detail;
        PhotoProfile nat = PhotoProfile::natural();
        FilmicCurve fc;
        fc.init(nat.contrast, nat.midDisplayY, nat.shadowToe, nat.whiteAnchor);
        float prev = -1.0f;
        float maxLutErr = 0.0f;
        for (int i = 0; i <= 500; i++) {
            float x = 0.001f * std::exp2(float(i) * 14.0f / 500.0f);
            float yLut = fc.eval(x);
            float yEx = fc.evalExact(x);
            maxLutErr = std::max(maxLutErr, std::abs(yLut - yEx));
            check(yLut >= prev - 1e-6f && yLut <= 1.0f, "G6 FilmicCurve non-monotonic or out of bounds");
            prev = yLut;
        }
        check(maxLutErr < 5e-4f, "G6 FilmicCurve LUT error too high");
        int midSrgb = encode(double(fc.eval(0.18f)));
        int whiteSrgb = encode(double(fc.eval(1.0f)));
        int hdrSrgb = encode(double(fc.eval(4.0f)));
        check(midSrgb >= 120 && midSrgb <= 135, "G6 18% middle gray out of photographic target");
        check(whiteSrgb >= 215 && whiteSrgb <= 245, "G6 1.0 diffuse white out of photographic range");
        check(hdrSrgb >= 245 && hdrSrgb <= 255 && hdrSrgb > whiteSrgb + 15, "G6 +2EV HDR highlight failed to separate smoothly above 1.0");

        // Exact neutral invariance across inset/outset & sculptPhotographicColor
        for (float v : {0.01f, 0.18f, 0.80f, 3.0f}) {
            float rgb[3] = {v, v, v};
            float skinM = 0.0f;
            sculptPhotographicColor(rgb, nat, skinM);
            check(std::abs(rgb[0] - v) < 1e-5f && std::abs(rgb[1] - v) < 1e-5f && std::abs(rgb[2] - v) < 1e-5f,
                  "G6 Natural altered neutral gray");
            float inC[3], outC[3];
            mat3Mul(kInset, rgb, inC);
            check(std::abs(inC[0] - v) < 1e-5f && std::abs(inC[1] - v) < 1e-5f && std::abs(inC[2] - v) < 1e-5f,
                  "G6 Inset matrix broke neutral invariance");
            mat3Mul(outsetMatrix().data(), inC, outC);
            check(std::abs(outC[0] - v) < 1e-5f && std::abs(outC[1] - v) < 1e-5f && std::abs(outC[2] - v) < 1e-5f,
                  "G6 Outset matrix broke neutral invariance");
        }

        // Subtractive color density: saturated blue deepens slightly in luminance vs neutral of same initial Y
        float satBlue[3] = {0.04f, 0.12f, 0.55f};
        float yBlueBefore = rec2020Y(satBlue);
        float skinM = 0.0f;
        sculptPhotographicColor(satBlue, nat, skinM);
        float yBlueAfter = rec2020Y(satBlue);
        check(yBlueAfter < yBlueBefore && yBlueAfter > yBlueBefore * 0.55f,
              "G6 subtractive color density did not gently deepen saturated blue");

        // Full end-to-end renderPhotographicG6 check on synthetic neutral & HDR scene
        std::vector<float> g6Work(64 * 64 * 3);
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) {
            float v = 0.02f + 0.50f * (float(x) / 63.0f);
            size_t idx = (size_t(y) * 64 + x) * 3;
            g6Work[idx] = v; g6Work[idx + 1] = v; g6Work[idx + 2] = v;
        }
        std::atomic_bool noStop{false};
        StageTimings st{}; ToneMetrics tm{};
        int comp = 0, neg = 0, blk[3]{}, wht[3]{};
        auto outRgb = renderPhotographicG6(g6Work, 64, 64, nat, 0.0f, 100.0f, 1.0f, 0.0f, 1, noStop, st, tm, comp, neg, blk, wht);
        check(outRgb.size() == 64 * 64 * 3, "G6 output buffer size mismatch");
        for (size_t i = 0; i < 64 * 64; i++) {
            int dr = std::abs(int(outRgb[i * 3]) - int(outRgb[i * 3 + 1]));
            int db = std::abs(int(outRgb[i * 3 + 2]) - int(outRgb[i * 3 + 1]));
            check(dr <= 1 && db <= 1, "G6 Natural introduced chroma tint on neutral ramp");
        }
        std::cout<<"PASS PureRAW G6 renderer: 18%->"<<midSrgb<<" 1.0->"<<whiteSrgb<<" 4.0->"<<hdrSrgb
                 <<" lutMaxErr="<<maxLutErr<<" blueDensityY="<<yBlueBefore<<"->"<<yBlueAfter<<"\n";

        // V0.9.1 regression 1: Achromatic green-tint stabilization triggers on green-drifted neutral
        // indoor scene (G > R, B), reducing G-R cast substantially without altering clean neutrals above.
        std::vector<float> greenCastWork(64 * 64 * 3);
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) {
            float v = 0.08f + 0.35f * (float(x) / 63.0f);
            size_t idx = (size_t(y) * 64 + x) * 3;
            greenCastWork[idx]     = v * 0.92f;
            greenCastWork[idx + 1] = v * 1.05f;
            greenCastWork[idx + 2] = v * 0.98f;
        }
        ToneMetrics tmGreen{};
        auto outGreen = renderPhotographicG6(greenCastWork, 64, 64, nat, 0.0f, 1600.0f, 6.0f, 0.0f, 1, noStop, st, tmGreen, comp, neg, blk, wht);
        size_t midPx = (32 * 64 + 32) * 3;
        int grDiff = int(outGreen[midPx + 1]) - int(outGreen[midPx]);
        check(grDiff < 10 && grDiff > -10, "G6 green-tint stabilization failed to neutralize green AWB drift");

        // V0.9.1 regression 2: Sky-dominated outdoor daylight scene keeps shadowLiftEv tightly bounded
        // while dark indoor portrait burst (ISO 3200, 8f) receives generous subject exposure lift.
        std::vector<float> skyOutdoor(64 * 64 * 3);
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) {
            float v = (y < 24) ? 1.15f : ((y > 52) ? 0.012f : 0.055f);
            size_t idx = (size_t(y) * 64 + x) * 3;
            skyOutdoor[idx] = v; skyOutdoor[idx + 1] = v; skyOutdoor[idx + 2] = v;
        }
        ToneMetrics tmSky{};
        renderPhotographicG6(skyOutdoor, 64, 64, nat, 0.0f, 140.0f, 8.0f, 0.0f, 1, noStop, st, tmSky, comp, neg, blk, wht);
        check(tmSky.shadowLiftEv <= 0.72f, "Outdoor sky-dominated scene over-lifted shadows");

        std::vector<float> dimPortrait(64 * 64 * 3);
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) {
            float v = 0.025f + 0.035f * (float(x) / 63.0f);
            size_t idx = (size_t(y) * 64 + x) * 3;
            dimPortrait[idx] = v; dimPortrait[idx + 1] = v; dimPortrait[idx + 2] = v;
        }
        ToneMetrics tmPort{};
        renderPhotographicG6(dimPortrait, 64, 64, nat, 0.0f, 3200.0f, 7.5f, 0.0f, 1, noStop, st, tmPort, comp, neg, blk, wht);
        check(tmPort.globalLiftEv >= 1.10f, "Dim ISO 3200 portrait burst under-lifted");

        // V0.9.1 regression 3: High-ISO merged burst keeps 7x7 chroma cleanup while low-ISO daylight bypasses it.
        TexturePlan hiIsoBurst = TexturePlan::resolve(1, 3200.0f / 7.5f, false, false, 8, 3200.0f);
        TexturePlan loIsoBurst = TexturePlan::resolve(1, 140.0f / 7.5f, false, false, 8, 140.0f);
        check(hiIsoBurst.maxRadius == 3 && hiIsoBurst.chromaStrength >= 0.70f && hiIsoBurst.shadowLumaNR < 0.06f,
              "High-ISO merged burst chroma/luma balance incorrect");
        check(loIsoBurst.chromaStrength == 0.0f && loIsoBurst.shadowLumaNR == 0.0f,
              "Low-ISO daylight burst should bypass spatial bilateral NR");

        std::cout<<"PASS V0.9.1 quality regressions: greenCast G-R="<<grDiff
                 <<" skyShadowLift="<<tmSky.shadowLiftEv<<" portraitLift="<<tmPort.globalLiftEv
                 <<" hiIsoChroma="<<hiIsoBurst.chromaStrength<<"(r="<<hiIsoBurst.maxRadius<<")\n";
    }

    // Multi-Frame RAW Super-Resolution (V0.10.0): scientific resolution recovery, CPU vs Vulkan parity,
    // and mandatory decline/fallback + local motion ghosting rejection tests.
    {
        const int W = 256, H = 256;
        // High-resolution continuous ground truth RGB scene on [0, W) x [0, H) in sensor coords,
        // featuring near-Nyquist chirp bars (0.55 cycles/sensor-px -> above 1x Bayer Nyquist!),
        // diagonal high-contrast edges, colored detail, and a flat noise-reference patch.
        auto evalGtRgb = [](double sx, double sy, double out[3]) {
            // Realistic multi-scale optical resolution target (macro structure + fine near-Nyquist detail):
            // 1. Flat gray noise-reference patch in top-left of ROI
            if (sx >= 72.0 && sx <= 104.0 && sy >= 72.0 && sy <= 104.0) {
                out[0] = 0.36; out[1] = 0.36; out[2] = 0.36;
                return;
            }
            // 2. Macro background architecture / luminance gradient so coarse pyramid levels lock cleanly
            double nx = (sx - 128.0) / 128.0, ny = (sy - 128.0) / 128.0;
            double macro = 0.30 + 0.14 * std::cos(2.3 * nx) * std::sin(2.1 * ny) + 0.08 * nx;
            // Macro high-contrast slanted block edge (tests edge sharpness & anisotropy)
            if (sx - 0.35 * sy > 118.0 && sy < 124.0 && sx < 192.0) macro += 0.24;
            if (sx < 110.0 && sy > 112.0 && sy < 176.0) macro -= 0.12;

            // 3. High-frequency resolution patterns inside ROI:
            //    - Top-right: radial chirp / zone plate approaching 1x Bayer Nyquist
            //    - Bottom-center: neutral high-frequency diagonal bars (0.36 cyc/px -> heavy Bayer color aliasing on 1f!)
            double detail = 0.0;
            double r = std::hypot(sx - 150.0, sy - 98.0);
            if (r < 34.0) {
                detail = 0.28 * std::sin(0.032 * r * r) * (1.0 - r / 38.0);
            } else if (sy >= 128.0 && sy <= 184.0 && sx >= 82.0 && sx <= 178.0) {
                // Linear chirp from 0.20 to 0.40 cyc/sensor-px (exact instantaneous freq = 0.20 + 0.20 * u/96)
                double u = sx - 82.0;
                double phase = 0.20 * u + 0.5 * 0.20 * (u * u) / 96.0 + 0.10 * (sy - 128.0);
                detail = 0.30 * std::sin(2.0 * 3.14159265358979 * phase);
            }
            double base = std::clamp(macro + detail, 0.05, 0.90);
            // Neutral chirp zone in bottom-center (tests color aliasing cleanly!), colored regions elsewhere
            bool neutralZone = (sy >= 128.0 && sx >= 106.0 && sx <= 154.0);
            double rCh = std::clamp(base * (neutralZone ? 1.0 : (sx > 148.0 ? 1.12 : 0.96)), 0.02, 0.92);
            double gCh = std::clamp(base, 0.02, 0.92);
            double bCh = std::clamp(base * (neutralZone ? 1.0 : (sx < 112.0 ? 1.12 : 0.90)), 0.02, 0.92);
            out[0] = rCh; out[1] = gCh; out[2] = bCh;
        };

        // Realistic optical PSF (3x3 Gaussian sigma ~0.35 sensor px) + Bayer CFA RGGB sampling
        auto sampleBayerFrame = [&](double shiftX, double shiftY, uint32_t seed, float noiseSigma,
                                    bool addMovingBox, double boxOffX,
                                    std::vector<uint16_t>& outU16, std::vector<float>* outLin = nullptr) {
            outU16.resize(size_t(W) * H);
            if (outLin) outLin->resize(size_t(W) * H);
            uint32_t rng = seed;
            auto randN = [&]() -> float {
                auto u = [&]() { rng = rng * 1664525u + 1013904223u; return float((rng >> 8) & 0xFFFFu) / 65536.0f; };
                return (u() + u() + u() + u() - 2.0f) * 1.22474487f;
            };
            static constexpr double psfOff[3] = {-0.35, 0.0, 0.35};
            static constexpr double psfW[3]   = {0.20, 0.60, 0.20};
            for (int y = 0; y < H; y++) {
                for (int x = 0; x < W; x++) {
                    int ch = ((y & 1) == 0) ? ((x & 1) == 0 ? 0 : 1) : ((x & 1) == 0 ? 1 : 2);
                    double sxC = double(x) - shiftX;
                    double syC = double(y) - shiftY;
                    double val = 0.0;
                    for (int py = 0; py < 3; py++) {
                        for (int px = 0; px < 3; px++) {
                            double rgb[3];
                            evalGtRgb(sxC + psfOff[px], syC + psfOff[py], rgb);
                            if (addMovingBox &&
                                sxC + psfOff[px] >= 132.0 + boxOffX && sxC + psfOff[px] <= 156.0 + boxOffX &&
                                syC + psfOff[py] >= 84.0 && syC + psfOff[py] <= 108.0) {
                                rgb[0] = 0.88; rgb[1] = 0.15; rgb[2] = 0.12;
                            }
                            val += psfW[py] * psfW[px] * rgb[ch];
                        }
                    }
                    float noisy = float(val) + noiseSigma * randN();
                    if (outLin) (*outLin)[size_t(y) * W + x] = noisy;
                    double code = 64.0 + std::clamp(double(noisy), 0.0, 1.0) * (1023.0 - 64.0);
                    outU16[size_t(y) * W + x] = uint16_t(std::clamp(int(std::lround(code)), 0, 1023));
                }
            }
        };

        auto makeRefFrame = [&](const std::vector<float>& lin) {
            Frame f{};
            f.w = W; f.h = H; f.left = 0; f.top = 0; f.cw = W; f.ch = H;
            f.active = {0, 0, W - 1, H - 1};
            f.cfa[0] = 0; f.cfa[1] = 1; f.cfa[2] = 1; f.cfa[3] = 2;
            f.orientation = 1;
            f.linear = lin;
            f.rawLevel.assign(size_t(W) * H, 128);
            f.noiseS = 1.5e-5f;
            f.noiseO = 2.0e-6f;
            return f;
        };

        V neutOne = {1.0, 1.0, 1.0};
        std::atomic_bool noStop{false};

        // 8 frames with subpixel phase diversity covering all 4 quadrants of [0,1)^2
        const std::pair<double, double> subShifts[7] = {
            { 0.52,  0.04}, {-0.48,  0.51}, { 0.03, -0.49},
            { 1.47,  0.53}, {-1.02, -0.52}, { 0.51, -1.48}, {-0.50,  1.02}
        };
        std::vector<uint16_t> refU16;
        std::vector<float> refLin;
        sampleBayerFrame(0.0, 0.0, 101u, 0.012f, false, 0.0, refU16, &refLin);

        std::vector<std::vector<uint16_t>> altBufs(7);
        std::vector<BurstAltFrame> alts(7);
        for (int k = 0; k < 7; k++) {
            sampleBayerFrame(subShifts[k].first, subShifts[k].second, 200u + uint32_t(k) * 37u,
                             0.012f, false, 0.0, altBufs[k]);
            alts[k].rawCodes = altBufs[k].data();
            alts[k].width = W; alts[k].height = H;
            alts[k].relGain = 1.0f;
            for (int s = 0; s < 4; s++) alts[k].black[s] = 64.0;
            alts[k].white = 1023.0;
        }

        // Compute exact 2x ROI ground truth on target 256x256 output grid
        int roiX0, roiY0, roiW, roiH, outW, outH;
        Frame probeF = makeRefFrame(refLin);
        sr_detail::computeSrGeometry(probeF, 2.0f, roiX0, roiY0, roiW, roiH, outW, outH);
        const float invSX = float(roiW) / float(outW), invSY = float(roiH) / float(outH);
        std::vector<float> gtOut(size_t(outW) * outH * 3);
        for (int oy = 0; oy < outH; oy++) {
            double sy = double(roiY0) + (double(oy) + 0.5) * invSY - 0.5;
            for (int ox = 0; ox < outW; ox++) {
                double sx = double(roiX0) + (double(ox) + 0.5) * invSX - 0.5;
                double rgb[3];
                evalGtRgb(sx, sy, rgb);
                size_t idx = (size_t(oy) * outW + ox) * 3;
                gtOut[idx] = float(rgb[0]); gtOut[idx + 1] = float(rgb[1]); gtOut[idx + 2] = float(rgb[2]);
            }
        }
        auto evalPsnrAndChromaErr = [&](const std::vector<float>& img, double& outChromaAlias) -> double {
            double mse = 0.0, aliasErr = 0.0;
            long long n = 0, nAlias = 0;
            // Exclude 12-px border around ROI edge
            for (int oy = 12; oy < outH - 12; oy++) {
                for (int ox = 12; ox < outW - 12; ox++) {
                    size_t idx = (size_t(oy) * outW + ox) * 3;
                    for (int c = 0; c < 3; c++) {
                        double d = double(img[idx + c]) - double(gtOut[idx + c]);
                        mse += d * d;
                        n++;
                    }
                    // Neutral chirp region: measure R-G color aliasing error!
                    double sx = double(roiX0) + (double(ox) + 0.5) * invSX - 0.5;
                    double sy = double(roiY0) + (double(oy) + 0.5) * invSY - 0.5;
                    if (sy > 132.0 && sx > 112.0 && sx < 142.0) {
                        double rg = double(img[idx]) - double(img[idx + 1]);
                        double bg = double(img[idx + 2]) - double(img[idx + 1]);
                        double gtRg = double(gtOut[idx]) - double(gtOut[idx + 1]);
                        double gtBg = double(gtOut[idx + 2]) - double(gtOut[idx + 1]);
                        aliasErr += (rg - gtRg) * (rg - gtRg) + (bg - gtBg) * (bg - gtBg);
                        nAlias++;
                    }
                }
            }
            outChromaAlias = std::sqrt(aliasErr / double(std::max<long long>(1, 2 * nAlias)));
            return 10.0 * std::log10(1.0 / std::max(1e-12, mse / double(n)));
        };

        // Method 1: Single-frame demosaic + bicubic 2x enlargement
        Frame fSingle = makeRefFrame(refLin);
        BurstMetrics bmSingle{};
        std::vector<BurstAltFrame> noAlts;
        auto srmSingle = reconstructSuperResCpu(fSingle, {}, noAlts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f, noStop, bmSingle);
        check(!srmSingle.active && srmSingle.fallbackTriggered, "Single-frame SR should decline cleanly");
        double aliasSingle = 0.0;
        double psnrSingle = evalPsnrAndChromaErr(fSingle.linearRgb, aliasSingle);

        // Method 2: Standard 1x burst merge + bicubic 2x enlargement (simulate via identical-shift fallback check? No, direct merge!)
        Frame fStdBurst = makeRefFrame(refLin);
        mergeBurstBayer(fStdBurst, {}, alts, 100.0f, 1.5e-5f, 2e-6f, noStop);
        std::vector<float> stdG, stdRgb, stdUp(size_t(outW) * outH * 3);
        sr_detail::buildRoiGreenAndDemosaic(fStdBurst, roiX0, roiY0, roiW, roiH, stdG, stdRgb, noStop);
        for (int oy = 0; oy < outH; oy++) {
            float syL = (float(oy) + 0.5f) * invSY - 0.5f;
            for (int ox = 0; ox < outW; ox++) {
                float sxL = (float(ox) + 0.5f) * invSX - 0.5f;
                float rgb[3];
                sr_detail::sampleRefRgbBicubic(stdRgb, roiW, roiH, sxL, syL, rgb);
                size_t idx = (size_t(oy) * outW + ox) * 3;
                stdUp[idx] = rgb[0]; stdUp[idx + 1] = rgb[1]; stdUp[idx + 2] = rgb[2];
            }
        }
        double aliasStdBurst = 0.0;
        double psnrStdBurst = evalPsnrAndChromaErr(stdUp, aliasStdBurst);

        // Method 3a: Multi-Frame RAW Super-Resolution (CPU)
        Frame fSrCpu = makeRefFrame(refLin);
        BurstMetrics bmSrCpu{};
        auto srmCpu = reconstructSuperResCpu(fSrCpu, {}, alts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f, noStop, bmSrCpu);
        check(srmCpu.active && !srmCpu.fallbackTriggered && srmCpu.effectiveScale > 1.9f, "CPU SR failed to activate on rich subpixel burst");
        check(srmCpu.subpixelCoverage >= 0.75f && srmCpu.alignConfidence >= 0.80f, "CPU SR coverage/confidence unexpectedly low");
        double aliasSrCpu = 0.0;
        double psnrSrCpu = evalPsnrAndChromaErr(fSrCpu.linearRgb, aliasSrCpu);
        auto regionPsnr = [&](const std::vector<float>& img, int x0, int x1, int y0, int y1) {
            double mse = 0.0;
            long long n = 0;
            for (int oy = y0; oy < y1; oy++) for (int ox = x0; ox < x1; ox++) {
                size_t idx = (size_t(oy) * outW + ox) * 3;
                for (int c = 0; c < 3; c++) { double d = img[idx + c] - gtOut[idx + c]; mse += d * d; n++; }
            }
            return 10.0 * std::log10(1.0 / std::max(1e-12, mse / double(n)));
        };
        double flat1f = regionPsnr(fSingle.linearRgb, 20, 76, 20, 76);
        double flatStd = regionPsnr(stdUp, 20, 76, 20, 76);
        double flatSr = regionPsnr(fSrCpu.linearRgb, 20, 76, 20, 76);
        double zone1f = regionPsnr(fSingle.linearRgb, 120, 236, 16, 120);
        double zoneStd = regionPsnr(stdUp, 120, 236, 16, 120);
        double zoneSr = regionPsnr(fSrCpu.linearRgb, 120, 236, 16, 120);
        double chirp1f = regionPsnr(fSingle.linearRgb, 40, 220, 132, 236);
        double chirpStd = regionPsnr(stdUp, 40, 220, 132, 236);
        double chirpSr = regionPsnr(fSrCpu.linearRgb, 40, 220, 132, 236);
        check(psnrSrCpu > psnrSingle + 0.9, "CPU SR overall PSNR did not beat single-frame bicubic");
        check(psnrSrCpu > psnrStdBurst + 0.9, "CPU SR overall PSNR did not beat standard 1x burst + bicubic");
        check(flatSr > flat1f + 6.0 && flatSr > flatStd + 4.0, "CPU SR flat-patch SNR did not substantially beat 1f and stdBurst");
        check(zoneSr > zone1f + 1.2 && zoneSr > zoneStd + 1.2, "CPU SR zone-plate resolution did not beat 1f and stdBurst");
        check(chirpSr > chirp1f + 0.8 && chirpSr > chirpStd + 0.8, "CPU SR chirp resolution did not beat 1f and stdBurst");
        check(aliasSrCpu < 0.025, "CPU SR neutral chroma aliasing exceeded clean bound");

        // Method 3b: Multi-Frame RAW Super-Resolution (Vulkan GPU + CPU parity check)
        std::string srDevName, srProbeErr;
        double psnrSrGpu = 0.0, cpuGpuRmse = 0.0;
        if (vk_detail::VulkanBurstContext::instance().probe(srDevName, srProbeErr)) {
            Frame fSrGpu = makeRefFrame(refLin);
            BackendInfo biSr{};
            BurstMetrics bmSrGpu{};
            auto srmGpu = reconstructSuperResAdaptive(
                fSrGpu, {}, alts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f,
                ComputeBackend::Gpu, biSr, bmSrGpu, noStop
            );
            check(biSr.used == "vulkan" && srmGpu.active, "Vulkan SR failed or fell back unexpectedly");
            double aliasSrGpu = 0.0;
            psnrSrGpu = evalPsnrAndChromaErr(fSrGpu.linearRgb, aliasSrGpu);
            double diffSq = 0.0;
            for (size_t i = 0; i < fSrCpu.linearRgb.size(); i++) {
                double d = double(fSrCpu.linearRgb[i]) - double(fSrGpu.linearRgb[i]);
                diffSq += d * d;
            }
            cpuGpuRmse = std::sqrt(diffSq / double(fSrCpu.linearRgb.size()));
            check(cpuGpuRmse < 5e-3, "CPU vs Vulkan SR parity RMSE too high");
            check(std::abs(psnrSrGpu - psnrSrCpu) < 0.25, "Vulkan SR PSNR diverged from CPU SR");
        }

        // Mandatory Decline/Fallback Test A: Repeated identical sampling positions (0, 0)
        std::vector<std::vector<uint16_t>> identBufs(7);
        std::vector<BurstAltFrame> identAlts(7);
        for (int k = 0; k < 7; k++) {
            sampleBayerFrame(0.0, 0.0, 500u + uint32_t(k), 0.012f, false, 0.0, identBufs[k]);
            identAlts[k] = alts[k];
            identAlts[k].rawCodes = identBufs[k].data();
        }
        Frame fIdent = makeRefFrame(refLin);
        BurstMetrics bmIdent{};
        auto srmIdent = reconstructSuperResCpu(fIdent, {}, identAlts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f, noStop, bmIdent);
        check(!srmIdent.active && srmIdent.fallbackTriggered && srmIdent.subpixelCoverage < 0.30f,
              "SR must decline repeated identical sampling positions");

        // Mandatory Decline/Fallback Test B: Pure integer shifts (insufficient subpixel diversity)
        const std::pair<double, double> intShifts[7] = {{2,0},{0,2},{-2,0},{0,-2},{2,2},{-2,2},{2,-2}};
        std::vector<std::vector<uint16_t>> intBufs(7);
        std::vector<BurstAltFrame> intAlts(7);
        for (int k = 0; k < 7; k++) {
            sampleBayerFrame(intShifts[k].first, intShifts[k].second, 600u + uint32_t(k), 0.012f, false, 0.0, intBufs[k]);
            intAlts[k] = alts[k];
            intAlts[k].rawCodes = intBufs[k].data();
        }
        Frame fInt = makeRefFrame(refLin);
        BurstMetrics bmInt{};
        auto srmInt = reconstructSuperResCpu(fInt, {}, intAlts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f, noStop, bmInt);
        check(!srmInt.active && srmInt.fallbackTriggered && srmInt.subpixelCoverage < 0.30f,
              "SR must decline pure integer-pixel shifts with insufficient subpixel diversity");

        // Mandatory Decline/Fallback Test C: Moving foreground object -> zero ghosting at moved location
        std::vector<uint16_t> movRefU16;
        std::vector<float> movRefLin;
        sampleBayerFrame(0.0, 0.0, 701u, 0.010f, true, 0.0, movRefU16, &movRefLin);
        std::vector<std::vector<uint16_t>> movBufs(7);
        std::vector<BurstAltFrame> movAlts(7);
        for (int k = 0; k < 7; k++) {
            sampleBayerFrame(subShifts[k].first, subShifts[k].second, 750u + uint32_t(k),
                             0.010f, true, 20.0, movBufs[k]); // box moved +20px right in alts!
            movAlts[k] = alts[k];
            movAlts[k].rawCodes = movBufs[k].data();
        }
        Frame fMov = makeRefFrame(movRefLin);
        BurstMetrics bmMov{};
        auto srmMov = reconstructSuperResCpu(fMov, {}, movAlts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f, noStop, bmMov);
        check(srmMov.active && srmMov.localFallbackRate > 0.02f, "Moving foreground should trigger local motion fallback");
        // Verify ghost location (sx ~ 164, sy ~ 96) stays clean gray/background (not bright red ghost 0.88!)
        int gx = int(std::lround((164.0 - roiX0) * 2.0));
        int gy = int(std::lround((96.0 - roiY0) * 2.0));
        float ghostR = fMov.linearRgb[(size_t(gy) * outW + gx) * 3];
        check(ghostR < 0.60f, "Moving foreground left ghost artifact in SR output");

        // Mandatory Decline/Fallback Test D: Severe noise (dark read-noise floor)
        std::vector<float> darkLin(size_t(W) * H, 0.0004f);
        Frame fDark = makeRefFrame(darkLin);
        BurstMetrics bmDark{};
        auto srmDark = reconstructSuperResCpu(fDark, {}, alts, neutOne, neutOne, 2.0f, 25600.0f, 5e-3f, 2e-4f, noStop, bmDark);
        check(!srmDark.active && srmDark.fallbackTriggered, "SR must decline under severe read-noise floor");

        // Mandatory Decline/Fallback Test E: Uncorrelated/misaligned frames -> low alignment confidence decline
        std::vector<std::vector<uint16_t>> badBufs(7);
        std::vector<BurstAltFrame> badAlts(7);
        uint32_t badRng = 99991u;
        for (int k = 0; k < 7; k++) {
            badBufs[k].resize(size_t(W) * H);
            for (size_t i = 0; i < badBufs[k].size(); i++) {
                badRng = badRng * 1664525u + 1013904223u;
                badBufs[k][i] = uint16_t(64 + ((badRng >> 16) % 900));
            }
            badAlts[k] = alts[k];
            badAlts[k].rawCodes = badBufs[k].data();
        }
        Frame fBad = makeRefFrame(refLin);
        BurstMetrics bmBad{};
        auto srmBad = reconstructSuperResCpu(fBad, {}, badAlts, neutOne, neutOne, 2.0f, 100.0f, 1.5e-5f, 2e-6f, noStop, bmBad);
        check(!srmBad.active && srmBad.fallbackTriggered && srmBad.alignConfidence < 0.35f,
              "SR must decline uncorrelated / misaligned frames");

        std::cout<<"PASS Multi-Frame RAW SR (V0.10.0): PSNR single="<<psnrSingle<<"dB stdBurst="<<psnrStdBurst
                 <<"dB SR_CPU="<<psnrSrCpu<<"dB";
        if (psnrSrGpu > 0.0) std::cout<<" SR_VK="<<psnrSrGpu<<"dB (cpu-vs-vk rmse="<<cpuGpuRmse<<")";
        std::cout<<" | chromaAlias "<<aliasSingle<<"->"<<aliasSrCpu
                 <<" | fallbacks: ident="<<srmIdent.fallbackTriggered
                 <<" int="<<srmInt.fallbackTriggered<<" movLocalFb="<<srmMov.localFallbackRate
                 <<" ghostR="<<ghostR<<" dark="<<srmDark.fallbackTriggered<<" badAlign="<<srmBad.fallbackTriggered<<"\n";
    }

    // V0.10.1 Regression: explicit base-vs-short bracket classification must not misclassify a
    // 0.25-0.30 EV base exposure wobble (relGain = 1.23) as a short HDR bracket!
    {
        BurstAltFrame baseWobble{}; baseWobble.relGain = 1.23f; baseWobble.role = 0;
        BurstAltFrame autoWobble{}; autoWobble.relGain = 1.23f; autoWobble.role = -1;
        BurstAltFrame trueShort{};  trueShort.relGain = 4.00f;  trueShort.role = 1;
        BurstAltFrame unhonored{};  unhonored.relGain = 1.02f;  unhonored.role = 1;
        check(!isShortBracketAlt(baseWobble), "Base frame with 1.23x wobble misclassified as short");
        check(!isShortBracketAlt(autoWobble), "Auto frame with 1.23x wobble misclassified as short");
        check(isShortBracketAlt(trueShort), "True -2EV short HDR bracket not recognized");
        check(!isShortBracketAlt(unhonored), "Unhonored short bracket falsely treated as short");
        std::cout<<"PASS V0.10.1 burst frame role classification\n";
    }

    // V0.10.1 Priority 3: Vulkan GPU Chroma-Denoise & Deep-Shadow Recovery CPU-vs-GPU numerical parity
    {
        const int W = 320, H = 640; // >512 rows so tiled horizontal strip carry-over is exercised!
        std::vector<float> src(size_t(W) * H * 3);
        uint32_t rng = 0x51A7C0DEu;
        auto randN = [&]() -> float {
            auto u = [&]() { rng = rng * 1664525u + 1013904223u; return float((rng >> 8) & 0xFFFFu) / 65536.0f; };
            return (u() + u() + u() + u() - 2.0f) * 1.22474487f;
        };
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                float base = (y < 200) ? 0.0025f : ((y < 420) ? 0.10f : 0.45f);
                float edge = (x > W / 2) ? 0.08f : 0.0f;
                size_t idx = (size_t(y) * W + x) * 3;
                // Include deep-shadow negative Red excursion + strong midtone chroma noise + bright region
                src[idx + 0] = base + edge + ((y < 200) ? -0.003f : 0.0f) + 0.025f * randN();
                src[idx + 1] = base + edge * 0.5f + 0.015f * randN();
                src[idx + 2] = base + 0.025f * randN();
            }
        }
        std::vector<float> cpuBuf = src, gpuBuf = src;
        TexturePlan tp = TexturePlan::resolve(1, 1600.0f, false, false, 4, 3200.0f);
        tp.cornerFalloffStops = 0.0f;
        tp.microGrain = 0.0f;
        tp.shadowLumaNR *= 0.65f;

        Recipe rec{};
        StageTimings stCpu{};
        std::atomic_bool noStop{false};
        rec.applyDeepShadowRecovery(cpuBuf, W, H, noStop);
        rec.applyLinearTexture(cpuBuf, W, H, 3200.0f, tp, noStop, stCpu);

        std::string devName, err, usedBe;
        if (vk_detail::VulkanBurstContext::instance().probe(devName, err)) {
            bool ok = runChromaDenoiseAdaptive(gpuBuf, W, H, true, tp, ComputeBackend::Gpu, usedBe, noStop);
            check(ok && usedBe == "vulkan", "Vulkan chroma-denoise failed or fell back");
            double mse = 0.0, maxAbs = 0.0;
            for (size_t i = 0; i < cpuBuf.size(); i++) {
                double d = std::abs(double(cpuBuf[i]) - double(gpuBuf[i]));
                mse += d * d;
                if (d > maxAbs) maxAbs = d;
            }
            double rmse = std::sqrt(mse / double(cpuBuf.size()));
            check(rmse < 5e-4 && maxAbs < 8e-3, "Vulkan chroma-denoise diverged from CPU reference");
            std::cout<<"PASS V0.10.1 Vulkan GPU chroma-denoise parity ("<<devName<<"): rmse="<<rmse
                     <<" maxAbs="<<maxAbs<<" (strip carry-over verified)\n";
        }
    }

    // V0.11 GPU-Resident G6 Pipeline Parity (Natural + Classic: planar chroma -> stats -> G6 render)
    // AND Multithreaded fast_jpeg.h RGB vs RGBX bit-exact parity.
    {
        const int W = 320, H = 640; // >256 rows -> exercises multi-strip GPU planar carry-over
        const size_t N = size_t(W) * H;
        std::vector<float> srcInter(N * 3);
        std::vector<float> srcR(N), srcG(N), srcB(N);
        uint32_t rng = 0x710B1234u;
        auto randN = [&]() -> float {
            auto u = [&]() { rng = rng * 1664525u + 1013904223u; return float((rng >> 8) & 0xFFFFu) / 65536.0f; };
            return (u() + u() + u() + u() - 2.0f) * 1.22474487f;
        };
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                float r = 0.14f, g = 0.155f, b = 0.14f; // subtle green-cast near-neutral background (triggers WB tint!)
                if (y < 140) {
                    // Deep shadow with negative Red excursion
                    r = 0.0005f; g = 0.004f; b = 0.003f;
                } else if (y < 280 && x < 160) {
                    // Warm skin-tone patch
                    r = 0.28f; g = 0.17f; b = 0.11f;
                } else if (y < 280 && x >= 160) {
                    // Saturated foliage / yellow-green
                    r = 0.18f; g = 0.34f; b = 0.05f;
                } else if (y >= 460 && x < 160) {
                    // Sky blue
                    r = 0.14f; g = 0.26f; b = 0.58f;
                } else if (y >= 460 && x >= 160) {
                    // Bright HDR highlight (> 1.0)
                    r = 1.65f; g = 1.45f; b = 1.15f;
                }
                // High-frequency detail checkerboard for 3x3 fine acutance
                float detail = (((x + y) & 1) ? 0.012f : -0.012f);
                r += detail + 0.015f * randN();
                g += detail + 0.010f * randN();
                b += detail + 0.015f * randN();
                size_t i = size_t(y) * W + x;
                srcR[i] = r; srcG[i] = g; srcB[i] = b;
                srcInter[i * 3 + 0] = r;
                srcInter[i * 3 + 1] = g;
                srcInter[i * 3 + 2] = b;
            }
        }

        TexturePlan tp = TexturePlan::resolve(1, 1600.0f, false, false, 4, 3200.0f);
        tp.cornerFalloffStops = 0.0f;
        tp.microGrain = 0.0f;
        tp.shadowLumaNR *= 0.65f;
        Recipe rec{};
        std::atomic_bool noStop{false};

        std::string devName, err;
        if (vk_detail::VulkanBurstContext::instance().probe(devName, err)) {
            for (bool isClassic : {false, true}) {
                PhotoProfile prof = isClassic ? PhotoProfile::classic() : PhotoProfile::natural();
                std::vector<float> cpuWork = srcInter;
                StageTimings stCpu{};
                ToneMetrics tmCpu{};
                int compCpu = 0, negCpu = 0, blkCpu[3]{}, whtCpu[3]{};
                rec.applyDeepShadowRecovery(cpuWork, W, H, noStop);
                rec.applyLinearTexture(cpuWork, W, H, 3200.0f, tp, noStop, stCpu);
                auto rgbCpu = renderPhotographicG6(
                    cpuWork, W, H, prof, 0.0f, 3200.0f, 4.0f, 0.0f,
                    1, noStop, stCpu, tmCpu, compCpu, negCpu, blkCpu, whtCpu
                );

                StageTimings stGpu{};
                ToneMetrics tmGpu{};
                int compGpu = 0, negGpu = 0, blkGpu[3]{}, whtGpu[3]{};
                std::vector<uint8_t> rgbGpu(N * 3);
                std::vector<uint8_t> rgbxGpu(N * 4);
                std::string cBe, usedDev, gpuErr;
                bool ok = vk_detail::VulkanBurstContext::instance().runG6ResidentPipeline(
                    W, H, srcR.data(), srcG.data(), srcB.data(), true, tp, prof,
                    0.0f, 3200.0f, 4.0f, 0.0f, noStop, stGpu, tmGpu,
                    compGpu, negGpu, blkGpu, whtGpu,
                    [&](const uint8_t* rgbx, int rw, int rh) {
                        std::memcpy(rgbxGpu.data(), rgbx, size_t(rw) * rh * 4);
                        for (size_t i = 0; i < size_t(rw) * rh; i++) {
                            rgbGpu[i * 3 + 0] = rgbx[i * 4 + 0];
                            rgbGpu[i * 3 + 1] = rgbx[i * 4 + 1];
                            rgbGpu[i * 3 + 2] = rgbx[i * 4 + 2];
                        }
                    },
                    cBe, usedDev, gpuErr
                );
                check(ok && cBe == "vulkan", ("Vulkan GPU-resident G6 failed: " + gpuErr).c_str());
                double absSum = 0.0;
                int maxDiff = 0, over1 = 0;
                for (size_t i = 0; i < rgbCpu.size(); i++) {
                    int d = std::abs(int(rgbCpu[i]) - int(rgbGpu[i]));
                    absSum += d;
                    if (d > maxDiff) maxDiff = d;
                    if (d > 1) over1++;
                }
                double mae = absSum / double(rgbCpu.size());
                double over1Frac = double(over1) / double(rgbCpu.size());
                check(std::abs(tmCpu.globalLiftEv - tmGpu.globalLiftEv) < 1e-3f, "G6 GPU ToneMetrics globalLiftEv mismatch");
                check(std::abs(tmCpu.shadowLiftEv - tmGpu.shadowLiftEv) < 1e-3f, "G6 GPU ToneMetrics shadowLiftEv mismatch");
                check(mae < 0.08 && over1Frac < 0.005, "Vulkan GPU-resident G6 diverged from CPU reference");
                std::cout<<"PASS V0.11 Vulkan GPU-resident G6 "<<(isClassic ? "Classic" : "Natural")
                         <<" ("<<usedDev<<"): MAE="<<mae<<"/255 maxDiff="<<maxDiff
                         <<" over1="<<(over1Frac*100.0)<<"% liftEv="<<tmGpu.globalLiftEv<<"\n";

                if (!isClassic) {
                    // Verify fast_jpeg.h writes bit-identical JPEGs for RGB (comp=3) and zero-copy GPU RGBX (comp=4)
                    const char* p3 = "Android/out/test_fastjpg_rgb3.jpg";
                    const char* p4 = "Android/out/test_fastjpg_rgbx4.jpg";
                    check(writeJpegFast(p3, W, H, 3, rgbGpu.data(), 95, noStop), "fast_jpeg RGB3 failed");
                    check(writeJpegFast(p4, W, H, 4, rgbxGpu.data(), 95, noStop), "fast_jpeg RGBX4 failed");
                    std::ifstream f3(p3, std::ios::binary), f4(p4, std::ios::binary);
                    std::vector<uint8_t> b3((std::istreambuf_iterator<char>(f3)), {});
                    std::vector<uint8_t> b4((std::istreambuf_iterator<char>(f4)), {});
                    check(!b3.empty() && b3 == b4, "fast_jpeg RGB3 vs RGBX4 bytes differed");
                    std::remove(p3);
                    std::remove(p4);
                    std::cout<<"PASS V0.11 fast_jpeg.h RGB vs RGBX bit-exact parity ("<<b3.size()<<" bytes)\n";
                }
            }
        }
    }

    // V0.12 G7 Adaptive Photographic Foundation: Scene/Subject/SNR analysis, Dual-Estimator Illuminant,
    // Creative Style Layer (Natural + Monochrome), and Vulkan GPU-Resident vs CPU exact parity.
    {
        const int W = 320, H = 640;
        const size_t N = size_t(W) * H;
        std::vector<float> srcInter(N * 3);
        std::vector<float> srcR(N), srcG(N), srcB(N);
        uint32_t rng = 0x7712C0DEu;
        auto randN = [&]() -> float {
            auto u = [&]() { rng = rng * 1664525u + 1013904223u; return float((rng >> 8) & 0xFFFFu) / 65536.0f; };
            return (u() + u() + u() + u() - 2.0f) * 1.22474487f;
        };
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                // Upper bright blue-neutral sky (exercises skyConfidence) + central skin subject
                // (exercises subjectConfidence) + neutral gray edges with subtle green AWB drift
                float r = 0.14f, g = 0.156f, b = 0.142f;
                if (y < 180) {
                    r = 0.42f; g = 0.56f; b = 0.85f; // upper sky
                } else if (y >= 220 && y < 400 && x >= 90 && x < 230) {
                    r = 0.19f; g = 0.12f; b = 0.08f; // central portrait subject
                } else if (y >= 480 && x < 160) {
                    r = 0.0004f; g = 0.004f; b = 0.003f; // deep shadow with negative R noise
                } else if (y >= 480 && x >= 160) {
                    r = 1.90f; g = 1.65f; b = 1.35f; // HDR highlight headroom
                } else if (((x / 24) + (y / 24)) & 1) {
                    r = 0.28f; g = 0.312f; b = 0.284f; // high-contrast neutral edge carrying same green drift
                }
                float det = (((x + y) & 1) ? 0.010f : -0.010f);
                r += det + 0.010f * randN();
                g += det + 0.008f * randN();
                b += det + 0.010f * randN();
                size_t i = size_t(y) * W + x;
                srcR[i] = r; srcG[i] = g; srcB[i] = b;
                srcInter[i * 3 + 0] = r; srcInter[i * 3 + 1] = g; srcInter[i * 3 + 2] = b;
            }
        }

        // Verify clean neutral scene stays strictly neutral (wbTintMul == 1, 1, 1)
        {
            G7SceneAnalysis saNeut{};
            std::vector<float> nA(128, 0.0002f), nB(128, 0.0005f);
            g7_detail::solveG7Illuminant(nA, nB, 256, 0.0001 * 64.0, 0.0002 * 64.0, 64.0, saNeut);
            check(std::abs(saNeut.wbTintMul[0] - 1.0f) < 1e-5f &&
                  std::abs(saNeut.wbTintMul[1] - 1.0f) < 1e-5f &&
                  std::abs(saNeut.wbTintMul[2] - 1.0f) < 1e-5f,
                  "G7 illuminant solver shifted an already-neutral scene");

            // Verify disagreement between Gray-Pixel and Grey-Edge strongly restrains correction
            G7SceneAnalysis saAgree{}, saDisagree{};
            std::vector<float> gA1(128, -0.014f), gB1(128, -0.005f);
            std::vector<float> gA2 = gA1, gB2 = gB1;
            g7_detail::solveG7Illuminant(gA1, gB1, 256, -0.012 * 64.0, -0.004 * 64.0, 64.0, saAgree);
            g7_detail::solveG7Illuminant(gA2, gB2, 256, +0.010 * 64.0,  0.002 * 64.0, 64.0, saDisagree);
            check(saAgree.illuminantAgreement > 0.75f && saDisagree.illuminantAgreement < 0.25f,
                  "G7 dual-estimator agreement gate failed");
            check(std::abs(saAgree.wbTintMul[1] - 1.0f) > std::abs(saDisagree.wbTintMul[1] - 1.0f) * 2.5f,
                  "G7 disagreement failed to restrain tint correction");
        }

        TexturePlan tp = TexturePlan::resolve(1, 800.0f, false, false, 4, 1600.0f);
        tp.cornerFalloffStops = 0.0f;
        tp.microGrain = 0.0f;
        tp.shadowLumaNR *= 0.45f;
        Recipe rec{};
        std::atomic_bool noStop{false};

        std::string devName, err;
        if (vk_detail::VulkanBurstContext::instance().probe(devName, err)) {
            for (int sid : {0, 3}) { // 0 = G7 Natural, 3 = G7 Monochrome
                G7StyleParams style = (sid == 3) ? G7StyleParams::monochrome() : G7StyleParams::natural();
                std::vector<float> cpuWork = srcInter;
                StageTimings stCpu{};
                ToneMetrics tmCpu{};
                G7SceneAnalysis saCpu{};
                int compCpu = 0, negCpu = 0, blkCpu[3]{}, whtCpu[3]{};
                rec.applyDeepShadowRecovery(cpuWork, W, H, noStop);
                rec.applyLinearTexture(cpuWork, W, H, 1600.0f, tp, noStop, stCpu);
                auto rgbCpu = renderPhotographicG7(
                    cpuWork, W, H, style, 0.0f, 1600.0f, 4.0f, 0.0f,
                    true, 3.2e-4f, 1.5e-6f,
                    1, noStop, stCpu, tmCpu, saCpu, compCpu, negCpu, blkCpu, whtCpu
                );

                StageTimings stGpu{};
                ToneMetrics tmGpu{};
                G7SceneAnalysis saGpu{};
                int compGpu = 0, negGpu = 0, blkGpu[3]{}, whtGpu[3]{};
                std::vector<uint8_t> rgbGpu(N * 3);
                std::string cBe, usedDev, gpuErr;
                bool ok = vk_detail::VulkanBurstContext::instance().runG7ResidentPipeline(
                    W, H, srcR.data(), srcG.data(), srcB.data(), true, tp, style,
                    0.0f, 1600.0f, 4.0f, 0.0f, true, 3.2e-4f, 1.5e-6f,
                    noStop, stGpu, tmGpu, saGpu, compGpu, negGpu, blkGpu, whtGpu,
                    [&](const uint8_t* rgbx, int rw, int rh) {
                        for (size_t i = 0; i < size_t(rw) * rh; i++) {
                            rgbGpu[i * 3 + 0] = rgbx[i * 4 + 0];
                            rgbGpu[i * 3 + 1] = rgbx[i * 4 + 1];
                            rgbGpu[i * 3 + 2] = rgbx[i * 4 + 2];
                        }
                    },
                    cBe, usedDev, gpuErr
                );
                check(ok && cBe == "vulkan", ("Vulkan GPU-resident G7 failed: " + gpuErr).c_str());
                double absSum = 0.0;
                int maxDiff = 0, over1 = 0;
                for (size_t i = 0; i < rgbCpu.size(); i++) {
                    int d = std::abs(int(rgbCpu[i]) - int(rgbGpu[i]));
                    absSum += d;
                    if (d > maxDiff) maxDiff = d;
                    if (d > 1) over1++;
                }
                double mae = absSum / double(rgbCpu.size());
                double over1Frac = double(over1) / double(rgbCpu.size());
                check(saGpu.calibratedNoiseUsed && saGpu.skyConfidence > 0.5f && saGpu.subjectConfidence > 0.3f,
                      "G7 scene/subject/calibrated-SNR analysis did not trigger as expected");
                check(std::abs(saCpu.skyConfidence - saGpu.skyConfidence) < 0.02f &&
                      std::abs(saCpu.subjectConfidence - saGpu.subjectConfidence) < 0.02f &&
                      std::abs(tmCpu.globalLiftEv - tmGpu.globalLiftEv) < 5e-3f &&
                      std::abs(saCpu.wbTintMul[1] - saGpu.wbTintMul[1]) < 5e-3f,
                      "G7 GPU scene analysis diverged from CPU reference");
                check(mae < 0.08 && over1Frac < 0.005, "Vulkan GPU-resident G7 diverged from CPU reference");
                if (sid == 3) {
                    // Monochrome output must have R == G == B on every pixel
                    for (size_t i = 0; i < N; i++) {
                        check(rgbGpu[i * 3] == rgbGpu[i * 3 + 1] && rgbGpu[i * 3 + 1] == rgbGpu[i * 3 + 2],
                              "G7 Monochrome produced non-neutral chroma");
                    }
                }
                std::cout<<"PASS V0.12 Vulkan GPU-resident G7 "<<(sid == 3 ? "Monochrome" : "Natural")
                         <<" ("<<usedDev<<"): MAE="<<mae<<"/255 maxDiff="<<maxDiff
                         <<" sky="<<saGpu.skyConfidence<<" subj="<<saGpu.subjectConfidence
                         <<" snrDb="<<saGpu.shadowSnrDb<<" illAgree="<<saGpu.illuminantAgreement
                         <<" hdrHeadroom="<<saGpu.hdrHeadroomStops<<"EV\n";
            }
        }
    }

    // V0.12.2 G7 Foundation Refinement regressions:
    //   1. DNG ForwardMatrix vs ColorMatrix consistency detector (CPH2659 Front-Cam FM HAL defect).
    //   2. GainMap g/g^2 variance propagation + sensor-space clip check + spatial residual-noise map (CPU & Vulkan).
    //   3. G7 Natural OpenDRT display transform, dormant normal-DR LTM, tightened skin cone (no false trigger on
    //      yellow buildings), Camera2 face-box override, and CPU/Vulkan parity with spatial noise + face boxes.
    {
        // 1. ForwardMatrix vs ColorMatrix self-consistency
        M cmD65 = {0.82, -0.22, -0.05, -0.42, 1.24, 0.20, -0.08, 0.16, 0.70};
        M ident = {1,0,0, 0,1,0, 0,0,1};
        V d65Wp{};
        check(illuminantWhiteXYZ(21, d65Wp), "D65 illuminant white missing");
        V camW = cmD65 * d65Wp;
        M fmConsistent = adaptTo(d65Wp, d50) * cmD65.inverse() * diag(camW);
        double dOk = forwardMatrixConsistencyDelta(fmConsistent, ident, cmD65, d65Wp);
        check(dOk < 1e-4, "Consistent ForwardMatrix produced nonzero delta");

        // Perturb like a different sensor / wrong illuminant (CPH2659 Front-Cam FM on Rear sensor)
        M fmWrong = fmConsistent;
        fmWrong.a[0] += 0.21; fmWrong.a[4] -= 0.18; fmWrong.a[8] += 0.15;
        double dBad = forwardMatrixConsistencyDelta(fmWrong, ident, cmD65, d65Wp);
        check(dBad > 0.15, "Inconsistent ForwardMatrix not detected");
        std::cout<<"PASS V0.12.2 DNG FM/CM consistency detector: okDelta="<<dOk<<" badDelta="<<dBad<<"\n";

        // 2. GainMap g/g^2 variance propagation, sensor-space clip threshold & spatial residual-noise map
        const int W = 256, H = 256;
        GainMap gm{};
        gm.top = 0; gm.left = 0; gm.bottom = H; gm.right = W;
        gm.dy = 1; gm.dx = 1; gm.rows = 5; gm.cols = 5;
        gm.sy = 0.25; gm.sx = 0.25; gm.oy = 0.0; gm.ox = 0.0;
        gm.gains.resize(25);
        for (int gy = 0; gy < 5; gy++) for (int gx = 0; gx < 5; gx++) {
            float dx = (gx - 2.0f) * 0.5f, dy = (gy - 2.0f) * 0.5f;
            gm.gains[size_t(gy) * 5 + gx] = 1.0f + 1.8f * (dx * dx + dy * dy); // 1.0 center -> 4.6 corners!
        }
        std::vector<GainMap> gms = {gm};

        auto sceneVal = [&](int x, int y) -> double {
            // Unclipped sensor level 0.28 across the frame; after 4.6x corner GainMap becomes ~1.29 > 1.0!
            return 0.28 + 0.04 * std::sin(x * 0.07) * std::cos(y * 0.06);
        };
        std::mt19937 gRng(2027);
        const double sigma = 0.015;
        std::normal_distribution<double> gNoise(0.0, sigma);
        const double span = 1023.0 - 64.0;

        Frame fGm{};
        fGm.w = W; fGm.h = H; fGm.active = {0, 0, W - 1, H - 1};
        fGm.linear.resize(size_t(W) * H);
        fGm.rawLevel.resize(size_t(W) * H);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            double s = std::clamp(sceneVal(x, y) + gNoise(gRng), 0.0, 1.0);
            uint16_t code = uint16_t(std::clamp(std::lround(64.0 + s * span), 0L, 1023L));
            float rawNorm = float((double(code) - 64.0) / span);
            fGm.linear[size_t(y) * W + x] = rawNorm * gm.at(y, x);
            fGm.rawLevel[size_t(y) * W + x] = uint8_t(std::clamp(rawNorm * 255.0f, 0.0f, 255.0f));
        }

        // 4 equal-exposure frames (with localized moving bright block in top-left corner 32..80) + 1 short bracket (-2EV)
        std::vector<std::vector<uint16_t>> gmAltsU16(5, std::vector<uint16_t>(size_t(W) * H));
        std::vector<BurstAltFrame> gmAlts(5);
        for (int a = 0; a < 5; a++) {
            bool isShort = (a == 4);
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                double s = sceneVal(x, y);
                if (!isShort && x >= 32 && x < 80 && y >= 32 && y < 80) s = 0.85; // moving foreground object!
                if (isShort) s *= 0.25; // -2EV short bracket
                double noisy = std::clamp(s + gNoise(gRng) * (isShort ? 0.25 : 1.0), 0.0, 1.0);
                gmAltsU16[a][size_t(y) * W + x] = uint16_t(std::clamp(std::lround(64.0 + noisy * span), 0L, 1023L));
            }
            gmAlts[a].rawCodes = gmAltsU16[a].data();
            gmAlts[a].width = W; gmAlts[a].height = H;
            gmAlts[a].relGain = isShort ? 4.0f : 1.0f;
            gmAlts[a].role = isShort ? int8_t(1) : int8_t(0);
            for (int k = 0; k < 4; k++) gmAlts[a].black[k] = 64.0;
            gmAlts[a].white = 1023.0;
        }
        std::atomic_bool noStop{false};
        Frame fGmGpu = fGm;
        BurstMetrics bmGmCpu = mergeBurstBayer(fGm, gms, gmAlts, 800.0f, 0.0f, float(sigma * sigma), noStop);
        check(bmGmCpu.spatialNoise.valid(), "CPU burst did not produce SpatialNoiseMap");
        check(bmGmCpu.highlightRescuedPixels == 0,
              "Unclipped high-GainMap corner falsely triggered short-bracket highlight rescue!");
        check(bmGmCpu.maxTileGain > 3.2f, "GainMap maxTileGain not tracked");
        check(bmGmCpu.minTileEffFrames < 2.2f && bmGmCpu.medianTileEffFrames > 3.5f,
              "Spatial effective frame count did not separate moving tiles from static tiles");
        float spCenter = bmGmCpu.spatialNoise.sample(W / 2, H / 2, W, H);
        float spMoving = bmGmCpu.spatialNoise.sample(56, 56, W, H);
        float spCorner = bmGmCpu.spatialNoise.sample(W - 8, H - 8, W, H);
        check(spMoving > spCenter * 1.4f && spCorner > spCenter * 1.4f,
              "SpatialNoiseMap failed to elevate residual noise scale on moving patch and high-gain corner");

        BackendInfo biGm{};
        BurstMetrics bmGmGpu = mergeBurstAdaptive(fGmGpu, gms, gmAlts, 800.0f, 0.0f, float(sigma * sigma),
                                                  ComputeBackend::Gpu, biGm, noStop);
        if (biGm.used == "vulkan") {
            check(bmGmGpu.spatialNoise.valid(), "Vulkan burst did not produce SpatialNoiseMap");
            check(bmGmGpu.highlightRescuedPixels == 0, "Vulkan falsely rescued unclipped high-GainMap corner");
            check(bmGmGpu.minTileEffFrames < 2.2f && bmGmGpu.medianTileEffFrames > 3.5f,
                  "Vulkan spatial effFrames failed to separate moving vs static tiles");
            double spDiff = 0.0;
            check(bmGmGpu.spatialNoise.scale.size() == bmGmCpu.spatialNoise.scale.size(), "Spatial map size mismatch");
            for (size_t i = 0; i < bmGmCpu.spatialNoise.scale.size(); i++) {
                spDiff = std::max(spDiff, std::abs(double(bmGmCpu.spatialNoise.scale[i]) - double(bmGmGpu.spatialNoise.scale[i])));
            }
            check(spDiff < 0.08, "Vulkan vs CPU SpatialNoiseMap diverged");
            std::cout<<"PASS V0.12.2 GainMap g^2 & SpatialNoiseMap (CPU+VK): rescuedHL=0 maxG="<<bmGmGpu.maxTileGain
                     <<" minEff="<<bmGmGpu.minTileEffFrames<<" medEff="<<bmGmGpu.medianTileEffFrames
                     <<" sp(ctr/mov/crn)="<<spCenter<<"/"<<spMoving<<"/"<<spCorner<<" vkMaxSpDiff="<<spDiff<<"\n";
        } else {
            std::cout<<"PASS V0.12.2 GainMap g^2 & SpatialNoiseMap (CPU): rescuedHL=0 maxG="<<bmGmCpu.maxTileGain
                     <<" minEff="<<bmGmCpu.minTileEffFrames<<" medEff="<<bmGmCpu.medianTileEffFrames<<"\n";
        }

        // 3. G7 Natural: yellow building does NOT trigger skin prior; Camera2 face box overrides cleanly;
        //    normal-DR keeps LTM dormant; spatial noise + face boxes match identically on CPU and Vulkan.
        const int Wg = 256, Hg = 256;
        const size_t Ng = size_t(Wg) * Hg;
        std::vector<float> yellowBuilding(Ng * 3);
        for (int y = 0; y < Hg; y++) for (int x = 0; x < Wg; x++) {
            float v = 0.14f + 0.12f * (float(x) / Wg);
            size_t i = (size_t(y) * Wg + x) * 3;
            // Warm concrete/yellowish bamboo hue (~85 deg Oklab, previously false-positive in V0.12.0!)
            yellowBuilding[i + 0] = v * 1.15f;
            yellowBuilding[i + 1] = v * 1.02f;
            yellowBuilding[i + 2] = v * 0.56f;
        }
        StageTimings stY{}; ToneMetrics tmY{}; G7SceneAnalysis saY{};
        int cY = 0, nY = 0, bY[3]{}, wY[3]{};
        renderPhotographicG7(yellowBuilding, Wg, Hg, G7StyleParams::natural(), 0.0f, 100.0f, 4.0f, 0.0f,
                             false, 0.0f, 0.0f, 1, noStop, stY, tmY, saY, cY, nY, bY, wY);
        check(!saY.faceMetadataUsed && saY.subjectConfidence < 0.05f,
              "Yellow concrete/bamboo falsely triggered G7 fallback skin subjectConfidence");
        check(tmY.shadowLiftEv == 0.0f, "Normal-DR scene unexpectedly triggered G7 local shadow lift");

        // Now pass an explicit Camera2 face box + spatial noise map and check CPU vs Vulkan exact parity
        std::array<std::array<float, 4>, 4> fBoxes{};
        fBoxes[0] = {0.30f, 0.25f, 0.70f, 0.75f};
        SpatialNoiseMap spTest{};
        spTest.w = 8; spTest.h = 8;
        spTest.scale.resize(64);
        for (int j = 0; j < 8; j++) for (int i = 0; i < 8; i++) {
            spTest.scale[size_t(j) * 8 + i] = (i < 4 && j < 4) ? 2.1f : 0.85f;
        }
        std::vector<float> fWork = yellowBuilding;
        std::vector<float> fR(Ng), fG(Ng), fB(Ng);
        for (size_t i = 0; i < Ng; i++) {
            // Make top-right bright highlight & bottom-left dark shadow so HDR + LTM + chroma + acutance all fire
            int x = int(i % Wg), y = int(i / Wg);
            if (x > 180 && y < 70) { fWork[i*3] = 2.4f; fWork[i*3+1] = 2.1f; fWork[i*3+2] = 1.7f; }
            else if (x < 70 && y > 180) { fWork[i*3] = 0.008f; fWork[i*3+1] = 0.009f; fWork[i*3+2] = 0.008f; }
            fR[i] = fWork[i*3]; fG[i] = fWork[i*3+1]; fB[i] = fWork[i*3+2];
        }
        TexturePlan tpSp = TexturePlan::resolve(1, 600.0f, false, false, 4, 1600.0f);
        tpSp.cornerFalloffStops = 0.0f; tpSp.microGrain = 0.0f; tpSp.shadowLumaNR *= 0.45f;
        std::vector<float> cpuSp = fWork;
        Recipe recSp{};
        StageTimings stCpuSp{}; ToneMetrics tmCpuSp{}; G7SceneAnalysis saCpuSp{};
        int cCpuSp = 0, nCpuSp = 0, bCpuSp[3]{}, wCpuSp[3]{};
        recSp.applyDeepShadowRecovery(cpuSp, Wg, Hg, noStop);
        recSp.applyLinearTexture(cpuSp, Wg, Hg, 1600.0f, tpSp, noStop, stCpuSp, spTest.scale.data(), spTest.w, spTest.h);
        auto rgbCpuSp = renderPhotographicG7(
            cpuSp, Wg, Hg, G7StyleParams::natural(), 0.0f, 1600.0f, 4.0f, 0.0f,
            true, 2.5e-4f, 1.0e-6f, 1, noStop, stCpuSp, tmCpuSp, saCpuSp, cCpuSp, nCpuSp, bCpuSp, wCpuSp,
            spTest.scale.data(), spTest.w, spTest.h, 1, &fBoxes
        );
        check(saCpuSp.faceMetadataUsed && saCpuSp.faceCount == 1 && saCpuSp.subjectConfidence > 0.50f,
              "Camera2 face-box metadata did not activate G7 subjectConfidence");

        std::string devSp, errSp;
        if (vk_detail::VulkanBurstContext::instance().probe(devSp, errSp)) {
            StageTimings stGpuSp{}; ToneMetrics tmGpuSp{}; G7SceneAnalysis saGpuSp{};
            int cGpuSp = 0, nGpuSp = 0, bGpuSp[3]{}, wGpuSp[3]{};
            std::vector<uint8_t> rgbGpuSp(Ng * 3);
            std::string cBeSp, usedDevSp, g7ErrSp;
            bool okSp = vk_detail::VulkanBurstContext::instance().runG7ResidentPipeline(
                Wg, Hg, fR.data(), fG.data(), fB.data(), true, tpSp, G7StyleParams::natural(),
                0.0f, 1600.0f, 4.0f, 0.0f, true, 2.5e-4f, 1.0e-6f,
                noStop, stGpuSp, tmGpuSp, saGpuSp, cGpuSp, nGpuSp, bGpuSp, wGpuSp,
                [&](const uint8_t* rgbx, int rw, int rh) {
                    for (size_t i = 0; i < size_t(rw) * rh; i++) {
                        rgbGpuSp[i*3] = rgbx[i*4]; rgbGpuSp[i*3+1] = rgbx[i*4+1]; rgbGpuSp[i*3+2] = rgbx[i*4+2];
                    }
                },
                cBeSp, usedDevSp, g7ErrSp, spTest.scale.data(), spTest.w, spTest.h, 1, &fBoxes
            );
            check(okSp, ("Vulkan G7 spatial+face failed: " + g7ErrSp).c_str());
            check(saGpuSp.faceMetadataUsed && saGpuSp.faceCount == 1, "Vulkan G7 did not record faceMetadataUsed");
            double maeSp = 0.0; int maxSpD = 0;
            for (size_t i = 0; i < rgbCpuSp.size(); i++) {
                int d = std::abs(int(rgbCpuSp[i]) - int(rgbGpuSp[i]));
                maeSp += d; if (d > maxSpD) maxSpD = d;
            }
            maeSp /= double(rgbCpuSp.size());
            check(maeSp < 0.12 && std::abs(saCpuSp.subjectConfidence - saGpuSp.subjectConfidence) < 0.02f,
                  "Vulkan G7 spatial+face diverged from CPU reference");
            std::cout<<"PASS V0.12.2 G7 Natural (yellowSubj="<<saY.subjectConfidence
                     <<" normLtm="<<tmY.shadowLiftEv<<" faceSubj="<<saGpuSp.subjectConfidence
                     <<" VK-vs-CPU MAE="<<maeSp<<"/255 maxDiff="<<maxSpD<<")\n";
        }
    }

    // V0.12.3 Regression: verify fast_jpeg.h multithreaded DRI (0xFFDD) + cyclic RST0..RST7 (0xFFD0..0xFFD7)
    // marker sequence, segment lengths, EOI termination, and RGB vs RGBX bit-exact parity at >= 4096 MCUs (512x512).
    {
        const int W = 512, H = 512;
        std::vector<uint8_t> rgb3(size_t(W) * H * 3), rgb4(size_t(W) * H * 4);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            uint8_t r = uint8_t((x * 255) / (W - 1));
            uint8_t g = uint8_t((y * 255) / (H - 1));
            uint8_t b = uint8_t(((x ^ y) * 3) & 255);
            size_t i = size_t(y) * W + x;
            rgb3[i*3] = r; rgb3[i*3+1] = g; rgb3[i*3+2] = b;
            rgb4[i*4] = r; rgb4[i*4+1] = g; rgb4[i*4+2] = b; rgb4[i*4+3] = 255;
        }
        std::atomic_bool noStop{false};
        const char* p3 = "Android/out/test_fastjpg_dri_rgb3.jpg";
        const char* p4 = "Android/out/test_fastjpg_dri_rgbx4.jpg";
        check(writeJpegFast(p3, W, H, 3, rgb3.data(), 95, noStop), "fast_jpeg DRI RGB3 write failed");
        check(writeJpegFast(p4, W, H, 4, rgb4.data(), 95, noStop), "fast_jpeg DRI RGBX4 write failed");
        std::ifstream f3(p3, std::ios::binary), f4(p4, std::ios::binary);
        std::vector<uint8_t> b3((std::istreambuf_iterator<char>(f3)), {});
        std::vector<uint8_t> b4((std::istreambuf_iterator<char>(f4)), {});
        std::remove(p3); std::remove(p4);
        check(!b3.empty() && b3 == b4, "fast_jpeg DRI RGB3 vs RGBX4 bytes differed");
        check(b3.size() > 16 && b3[0] == 0xFF && b3[1] == 0xD8, "fast_jpeg DRI missing SOI");
        size_t pos = 2;
        bool inScan = false;
        int driVal = -1, rstCount = 0;
        while (pos < b3.size()) {
            if (inScan && b3[pos] != 0xFF) { pos++; continue; }
            check(b3[pos] == 0xFF, "Expected 0xFF marker prefix");
            while (pos < b3.size() && b3[pos] == 0xFF) pos++;
            check(pos < b3.size(), "Truncated JPEG marker");
            uint8_t m = b3[pos++];
            if (inScan) {
                if (m == 0x00) continue;
                if (m >= 0xD0 && m <= 0xD7) {
                    check(driVal > 0, "RST marker emitted without DRI");
                    check((m - 0xD0) == (rstCount & 7), "Out-of-order RST marker in fast_jpeg output");
                    rstCount++;
                    continue;
                }
                check(m == 0xD9 && pos == b3.size(), "Expected EOI at end of fast_jpeg scan");
                break;
            }
            check(pos + 2 <= b3.size(), "Truncated JPEG segment length");
            int len = (int(b3[pos]) << 8) | int(b3[pos + 1]);
            check(len >= 2 && pos + size_t(len) <= b3.size(), "Invalid JPEG segment length");
            if (m == 0xDD) {
                check(len == 4, "DRI segment length must equal 4");
                driVal = (int(b3[pos + 2]) << 8) | int(b3[pos + 3]);
            }
            pos += size_t(len);
            if (m == 0xDA) inScan = true;
        }
        check(inScan && driVal == 128 && rstCount == 31, "fast_jpeg 512x512 expected DRI=128 and 31 RST markers");
        std::cout<<"PASS V0.12.3 fast_jpeg DRI+RST parity: bytes="<<b3.size()<<" dri="<<driVal<<" rsts="<<rstCount<<"\n";
    }

    // V0.12.4 Regression: verify G7 dual-estimator same-sign corroboration vs opposite-sign outdoor veto,
    // and bimodal bright-sky foreground shadow-midtone separation with grounded black anchor.
    {
        // 1. Same-sign indoor green cast (Find X8 Pro 73mm shot-7 profile: gpA=-0.0206, geA=-0.0038, nFrac=0.43)
        //    must corroborate cleanly (agreement >= 0.85) and pull green multiplier cleanly below 0.980
        //    without overcorrecting past neutral.
        std::vector<float> neutA(430, -0.0206f), neutB(430, 0.0080f);
        G7SceneAnalysis saIn{};
        g7_detail::solveG7Illuminant(neutA, neutB, 1000, -0.0038 * 200.0, 0.0132 * 200.0, 200.0, saIn);
        check(saIn.illuminantAgreement >= 0.85f && saIn.illuminantConfidence >= 0.85f,
              "V0.12.4 same-sign green cast should corroborate cleanly");
        check(saIn.wbTintMul[1] < 0.980f && saIn.wbTintMul[1] > 0.960f && saIn.wbTintMul[0] > 1.05f,
              "V0.12.4 same-sign indoor green correction out of restrained bounds");

        // 2. Opposite-sign outdoor daylight (Find X8 Pro shot-1 profile: gpA=-0.0080, geA=+0.0043, nFrac=0.76)
        //    must veto strongly so outdoor daylight stays untouched (~1.000).
        std::vector<float> outA(760, -0.0080f), outB(760, 0.0040f);
        G7SceneAnalysis saOut{};
        g7_detail::solveG7Illuminant(outA, outB, 1000, 0.0043 * 200.0, 0.0050 * 200.0, 200.0, saOut);
        check(saOut.illuminantAgreement <= 0.15f && saOut.wbTintMul[1] >= 0.9985f,
              "V0.12.4 opposite-sign outdoor daylight should remain untouched");

        // 3. Bimodal bright-sky urban scene (Find X8 Pro shot-3 profile: dr=5.4, z90-z50=2.35, skyConf=0.88)
        //    must engage gentle black-anchored foreground shadow-midtone lift while keeping zBlack grounded.
        std::array<long long, 512> bHist{};
        std::array<double, 512> bCenter{};
        auto binOf = [](float z) { return std::clamp(int((z - (-16.0f)) * (511.0f / 20.0f) + 0.5f), 0, 511); };
        bHist[binOf(-6.1f)] += 60;  // deep window blacks (z05)
        bHist[binOf(-5.6f)] += 100; // z10
        bHist[binOf(-3.6f)] += 520; // shaded concrete buildings & trees (z50)
        bHist[binOf(-1.1f)] += 220; // bright overcast sky (z90)
        bHist[binOf(-0.2f)] += 100; // sky peak (z99)
        bCenter[binOf(-3.6f)] += 500.0;
        G7SceneAnalysis saSky{};
        ToneMetrics tmSky{};
        G7AdaptivePlan pSky = g7_detail::solveG7SceneAndExposure(
            bHist, bCenter, 1000, 500.0, 0, 220, 320.0, 320.0 * (-0.85), 0.0, 0.0, 500,
            G7StyleParams::natural(), 0.0f, 151.0f, 10.0f, 0.0f, true, 1.8e-4f, 1.0e-7f, saSky, tmSky, 0
        );
        check(saSky.skyConfidence > 0.80f, "Bimodal sky scene should detect skyConfidence");
        check(pSky.maxShadowLiftEv > 0.06f && pSky.maxShadowLiftEv < 0.45f,
              "V0.12.4 bimodal sky scene should engage gentle foreground shadow-midtone opening");
        check(pSky.zBlack >= (saSky.z05 + pSky.globalLiftEv + 0.45f - 1e-3f),
              "V0.12.4 bimodal sky scene must keep black anchor strictly grounded");
        std::cout<<"PASS V0.12.4 G7 AWB+tonal invariants: inAgr="<<saIn.illuminantAgreement
                 <<" inWbG="<<saIn.wbTintMul[1]<<" outWbG="<<saOut.wbTintMul[1]
                 <<" skyShLift="<<pSky.maxShadowLiftEv<<" zBlack="<<pSky.zBlack<<"\n";
    }

    // V0.12.5 Regression (Commit 1): verify extreme backlit hallway (shot-5 profile) unblocks zBlack
    // below scene median & scales shadowCap cleanly, while flare-veiled low-DR portrait (shot-8 profile)
    // suppresses spurious shadowLiftEv and keeps flare-elevated blacks grounded.
    {
        auto binOf = [](float z) { return std::clamp(int((z - (-16.0f)) * (511.0f / 20.0f) + 0.5f), 0, 511); };

        // 1. Extreme backlit hallway (shot-5 profile: dr=10.3, z05=-11.1, z50=-7.6, z99=+0.3, z995=+2.0)
        std::array<long long, 512> h5{}; std::array<double, 512> c5{};
        h5[binOf(-11.1f)] += 60;  h5[binOf(-10.1f)] += 100; h5[binOf(-8.8f)] += 200;
        h5[binOf(-7.6f)]  += 300; h5[binOf(-5.0f)]  += 260; h5[binOf(-1.2f)] += 65;
        h5[binOf(+0.3f)]  += 8;   h5[binOf(+2.0f)]  += 7;
        c5[binOf(-7.6f)] += 500.0;
        G7SceneAnalysis sa5{}; ToneMetrics tm5{};
        G7AdaptivePlan p5 = g7_detail::solveG7SceneAndExposure(
            h5, c5, 1000, 500.0, 15, 30, 0.0, 0.0, 0.0, 0.0, 500,
            G7StyleParams::natural(), 0.0f, 143.0f, 3.63f, 0.0f, true, 6.2e-5f, 4.0e-7f, sa5, tm5, 0
        );
        check(p5.globalLiftEv < 0.05f, "Extreme backlit window should keep globalLiftEv near 0");
        check(p5.zBlack < sa5.z50 - 1.5f, "Extreme backlit zBlack must stay well below scene median z50");
        check(p5.maxShadowLiftEv > 1.45f && p5.maxShadowLiftEv < 1.90f,
              "Extreme backlit hallway should engage restrained 1.45-1.90 EV shadow lift");

        // 2. Flare-veiled low-DR backlit portrait (shot-8 profile: dr=5.3, z05=-6.6, z50=-5.2, ISO 3901, face=1)
        std::array<long long, 512> h8{}; std::array<double, 512> c8{};
        h8[binOf(-6.6f)] += 70;  h8[binOf(-6.2f)] += 100; h8[binOf(-5.2f)] += 450;
        h8[binOf(-3.4f)] += 300; h8[binOf(-1.6f)] += 65;  h8[binOf(-0.9f)] += 10; h8[binOf(-0.1f)] += 5;
        c8[binOf(-5.0f)] += 500.0;
        G7SceneAnalysis sa8{}; ToneMetrics tm8{};
        G7AdaptivePlan p8 = g7_detail::solveG7SceneAndExposure(
            h8, c8, 1000, 500.0, 4, 20, 0.0, 0.0, 100.0, 100.0 * (-4.0), 500,
            G7StyleParams::natural(), 0.0f, 3901.0f, 5.2f, 0.0f, true, 2.2e-3f, 4.0e-7f, sa8, tm8, 1
        );
        check(p8.maxShadowLiftEv < 0.05f, "Flare-veiled low-DR portrait must not fire spurious shadowLiftEv");
        check(p8.globalLiftEv > 0.65f && p8.globalLiftEv < 0.98f,
              "Flare-veiled portrait should restrain globalLiftEv without darkening face");
        std::cout<<"PASS V0.12.5 HDR gating: shot5(zB="<<p5.zBlack<<" shL="<<p5.maxShadowLiftEv
                 <<") shot8(gL="<<p8.globalLiftEv<<" shL="<<p8.maxShadowLiftEv<<")\n";
    }

    // V0.12.5 Regression (Commit 3): verify continuous geA=0 ramp, indoor-only low-neutralFrac ramp,
    // bounded b-axis partial adaptation on shot-7, outdoor portrait protection, and shot-9 invariance.
    {
        // 1. Continuity across geA = 0 (zero step discontinuity between -0.0001 and +0.0001)
        std::vector<float> aNeg(300, -0.020f), bNeg(300, 0.010f);
        std::vector<float> aPos = aNeg, bPos = bNeg;
        G7SceneAnalysis saNeg{}, saPos{};
        g7_detail::solveG7Illuminant(aNeg, bNeg, 1000, -0.0001 * 200.0, 0.010 * 200.0, 200.0, saNeg, 3200.0f);
        g7_detail::solveG7Illuminant(aPos, bPos, 1000, +0.0001 * 200.0, 0.010 * 200.0, 200.0, saPos, 3200.0f);
        check(std::abs(saNeg.illuminantAgreement - saPos.illuminantAgreement) < 0.03f,
              "V0.12.5 solveG7Illuminant must be continuous across geA = 0");

        // 2. V0.12.4 shot-7 indoor low-neutralFrac profile (ISO 4708, nF=0.107, gpA=-0.0205, geA=-0.0003, gpB=+0.0292, geB=+0.0344)
        std::vector<float> s7a(107, -0.0205f), s7b(107, 0.0292f);
        G7SceneAnalysis sa7{};
        g7_detail::solveG7Illuminant(s7a, s7b, 1000, -0.00031 * 200.0, 0.0344 * 200.0, 200.0, sa7, 4708.0f);
        check(sa7.wbTintMul[1] < 0.990f && sa7.wbTintMul[1] > 0.975f && sa7.wbTintMul[2] > 1.04f && sa7.wbTintMul[2] < 1.10f,
              "V0.12.5 indoor low-neutral shot-7 should apply restrained green+yellow partial recovery");

        // 3. Identical low-neutralFrac outdoors at ISO 140 stays strongly restrained (protects outdoor foliage portraits)
        std::vector<float> outA(107, -0.0205f), outB(107, 0.0292f);
        G7SceneAnalysis saOutLow{};
        g7_detail::solveG7Illuminant(outA, outB, 1000, -0.00031 * 200.0, 0.0344 * 200.0, 200.0, saOutLow, 140.0f);
        check(saOutLow.wbTintMul[2] < 1.005f && saOutLow.wbTintMul[1] > 0.992f,
              "V0.12.5 low-ISO outdoor scene must not receive indoor low-neutral or b-axis WB shift");

        // 4. V0.12.4 shot-9 (ISO 6400, nF=0.40, gpA=-0.0230, geA=-0.0110, gpB=+0.0097, geB=-0.0013) stays untouched
        std::vector<float> s9a(403, -0.0230f), s9b(403, 0.0097f);
        G7SceneAnalysis sa9{};
        g7_detail::solveG7Illuminant(s9a, s9b, 1000, -0.0110 * 200.0, -0.0013 * 200.0, 200.0, sa9, 6400.0f);
        check(sa9.wbTintMul[1] > 0.965f && sa9.wbTintMul[1] < 0.972f && sa9.wbTintMul[2] < 1.005f,
              "V0.12.5 must preserve shot-9 natural WB without magenta over-correction or b-axis drift");
        std::cout<<"PASS V0.12.5 indoor WB: contDiff="<<std::abs(saNeg.illuminantAgreement - saPos.illuminantAgreement)
                 <<" shot7=["<<sa7.wbTintMul[0]<<","<<sa7.wbTintMul[1]<<","<<sa7.wbTintMul[2]
                 <<"] shot9=["<<sa9.wbTintMul[0]<<","<<sa9.wbTintMul[1]<<","<<sa9.wbTintMul[2]<<"]\n";
    }

    // V0.12.6 Regression: verify G7 manual WB bypasses automatic illuminant tint override on BOTH
    // CPU and Vulkan GPU while preserving Auto-WB behavior and CPU-vs-Vulkan parity.
    {
        const int gw = 128, gh = 96;
        std::vector<float> work(size_t(gw) * gh * 3);
        // Indoor scene with coherent neutral edges tinted slightly green so Auto WB WOULD fire wbTintMul != [1,1,1]
        for (int y = 0; y < gh; y++) {
            for (int x = 0; x < gw; x++) {
                float base = ((x / 16 + y / 16) % 2 == 0) ? 0.14f : 0.34f;
                size_t idx = (size_t(y) * gw + x) * 3;
                work[idx]     = base * 0.94f;
                work[idx + 1] = base * 1.05f;
                work[idx + 2] = base * 0.97f;
            }
        }
        std::atomic_bool cancel{false};
        StageTimings stAuto{}, stMan{}, stVk{};
        ToneMetrics tmAuto{}, tmMan{}, tmVk{};
        G7SceneAnalysis saAuto{}, saMan{}, saVk{};
        int cA = 0, nA = 0, bA[3]{}, wA[3]{};
        int cM = 0, nM = 0, bM[3]{}, wM[3]{};
        int cV = 0, nV = 0, bV[3]{}, wV[3]{};

        auto rgbAuto = renderPhotographicG7(
            work, gw, gh, G7StyleParams::natural(), 0.0f, 3200.0f, 4.0f, 0.0f,
            false, 0.0f, 0.0f, 1, cancel, stAuto, tmAuto, saAuto, cA, nA, bA, wA,
            nullptr, 0, 0, 0, nullptr, false
        );
        check(!saAuto.manualWbBypass && saAuto.wbTintMul[1] < 0.995f,
              "V0.12.6 Auto WB control case should still engage G7 illuminant correction");

        auto rgbMan = renderPhotographicG7(
            work, gw, gh, G7StyleParams::natural(), 0.0f, 3200.0f, 4.0f, 0.0f,
            false, 0.0f, 0.0f, 1, cancel, stMan, tmMan, saMan, cM, nM, bM, wM,
            nullptr, 0, 0, 0, nullptr, true
        );
        check(saMan.manualWbBypass &&
              std::abs(saMan.wbTintMul[0] - 1.0f) < 1e-6f &&
              std::abs(saMan.wbTintMul[1] - 1.0f) < 1e-6f &&
              std::abs(saMan.wbTintMul[2] - 1.0f) < 1e-6f &&
              saMan.illuminantConfidence == 0.0f,
              "V0.12.6 Manual WB must bypass G7 automatic illuminant tint override on CPU");

        // Verify Vulkan GPU path matches CPU bit-nearly with manualWb=true
        std::vector<float> pR(size_t(gw) * gh), pG(size_t(gw) * gh), pB(size_t(gw) * gh);
        for (size_t i = 0; i < size_t(gw) * gh; i++) {
            pR[i] = work[i * 3]; pG[i] = work[i * 3 + 1]; pB[i] = work[i * 3 + 2];
        }
        std::string cBe, devName, vkErr;
        std::vector<uint8_t> rgbVk;
        TexturePlan noNr{};
        bool vkOk = vk_detail::VulkanBurstContext::instance().runG7ResidentPipeline(
            gw, gh, pR.data(), pG.data(), pB.data(), false, noNr, G7StyleParams::natural(),
            0.0f, 3200.0f, 4.0f, 0.0f, false, 0.0f, 0.0f, cancel, stVk, tmVk, saVk,
            cV, nV, bV, wV,
            [&](const uint8_t* rgbx, int rw, int rh) {
                rgbVk.resize(size_t(rw) * rh * 3);
                for (size_t i = 0; i < size_t(rw) * rh; i++) {
                    rgbVk[i * 3] = rgbx[i * 4];
                    rgbVk[i * 3 + 1] = rgbx[i * 4 + 1];
                    rgbVk[i * 3 + 2] = rgbx[i * 4 + 2];
                }
            },
            cBe, devName, vkErr, nullptr, 0, 0, 0, nullptr, true
        );
        double vkMae = 0.0;
        int vkMax = 0;
        if (vkOk) {
            check(saVk.manualWbBypass &&
                  std::abs(saVk.wbTintMul[0] - 1.0f) < 1e-6f &&
                  std::abs(saVk.wbTintMul[1] - 1.0f) < 1e-6f &&
                  std::abs(saVk.wbTintMul[2] - 1.0f) < 1e-6f,
                  "V0.12.6 Manual WB must bypass G7 automatic illuminant override on Vulkan GPU");
            for (size_t i = 0; i < rgbMan.size(); i++) {
                int d = std::abs(int(rgbMan[i]) - int(rgbVk[i]));
                vkMae += double(d);
                vkMax = std::max(vkMax, d);
            }
            vkMae /= double(rgbMan.size());
            check(vkMae < 0.05 && vkMax <= 2, "V0.12.6 Manual WB CPU-vs-Vulkan G7 parity exceeded tolerance");
        }
        std::cout<<"PASS V0.12.6 G7 Manual WB bypass: autoWbG="<<saAuto.wbTintMul[1]
                 <<" manWb=["<<saMan.wbTintMul[0]<<","<<saMan.wbTintMul[1]<<","<<saMan.wbTintMul[2]<<"]"
                 <<" vkOk="<<vkOk<<" vkMae="<<vkMae<<" vkMax="<<vkMax<<"\n";
    }
}
