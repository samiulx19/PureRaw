#pragma once
// Clean-room Apache-2.0 Multithreaded Baseline Sequential JPEG Encoder (ITU-T T.81 / ISO 10918-1).
// Uses standard Annex K quantization/Huffman tables, Arai-Agui-Nakajima (AAN) 8x8 DCT,
// and standard DRI + RST0..RST7 restart intervals for 8-core parallel encoding of RGB (comp=3)
// or zero-copy GPU RGBX (comp=4) buffers with zero per-byte stream callback overhead.
#include "dng.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <vector>

namespace pure {

namespace fast_jpeg_detail {

static constexpr uint8_t kZigZag[64] = {
     0,  1,  5,  6, 14, 15, 27, 28,
     2,  4,  7, 13, 16, 26, 29, 42,
     3,  8, 12, 17, 25, 30, 41, 43,
     9, 11, 18, 24, 31, 40, 44, 53,
    10, 19, 23, 32, 39, 45, 52, 54,
    20, 22, 33, 38, 46, 51, 55, 60,
    21, 34, 37, 47, 50, 56, 59, 61,
    35, 36, 48, 49, 57, 58, 62, 63
};

static constexpr int kYQT[64] = {
    16,11,10,16,24,40,51,61, 12,12,14,19,26,58,60,55,
    14,13,16,24,40,57,69,56, 14,17,22,29,51,87,80,62,
    18,22,37,56,68,109,103,77, 24,35,55,64,81,104,113,92,
    49,64,78,87,103,121,120,101, 72,92,95,98,112,100,103,99
};

static constexpr int kUVQT[64] = {
    17,18,24,47,99,99,99,99, 18,21,26,66,99,99,99,99,
    24,26,56,99,99,99,99,99, 47,66,99,99,99,99,99,99,
    99,99,99,99,99,99,99,99, 99,99,99,99,99,99,99,99,
    99,99,99,99,99,99,99,99, 99,99,99,99,99,99,99,99
};

// ITU-T T.81 Annex K standard Huffman bit-length counts and symbol tables
static constexpr uint8_t kDcLumBits[16] = {0,1,5,1,1,1,1,1,1,0,0,0,0,0,0,0};
static constexpr uint8_t kDcLumVals[12] = {0,1,2,3,4,5,6,7,8,9,10,11};
static constexpr uint8_t kAcLumBits[16] = {0,2,1,3,3,2,4,3,5,5,4,4,0,0,1,0x7d};
static constexpr uint8_t kAcLumVals[162] = {
    0x01,0x02,0x03,0x00,0x04,0x11,0x05,0x12,0x21,0x31,0x41,0x06,0x13,0x51,0x61,0x07,
    0x22,0x71,0x14,0x32,0x81,0x91,0xa1,0x08,0x23,0x42,0xb1,0xc1,0x15,0x52,0xd1,0xf0,
    0x24,0x33,0x62,0x72,0x82,0x09,0x0a,0x16,0x17,0x18,0x19,0x1a,0x25,0x26,0x27,0x28,
    0x29,0x2a,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,
    0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,
    0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x83,0x84,0x85,0x86,0x87,0x88,0x89,
    0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,
    0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,
    0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xe1,0xe2,
    0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
    0xf9,0xfa
};

static constexpr uint8_t kDcChrBits[16] = {0,3,1,1,1,1,1,1,1,1,1,0,0,0,0,0};
static constexpr uint8_t kDcChrVals[12] = {0,1,2,3,4,5,6,7,8,9,10,11};
static constexpr uint8_t kAcChrBits[16] = {0,2,1,2,4,4,3,4,7,5,4,4,0,1,2,0x77};
static constexpr uint8_t kAcChrVals[162] = {
    0x00,0x01,0x02,0x03,0x11,0x04,0x05,0x21,0x31,0x06,0x12,0x41,0x51,0x07,0x61,0x71,
    0x13,0x22,0x32,0x81,0x08,0x14,0x42,0x91,0xa1,0xb1,0xc1,0x09,0x23,0x33,0x52,0xf0,
    0x15,0x62,0x72,0xd1,0x0a,0x16,0x24,0x34,0xe1,0x25,0xf1,0x17,0x18,0x19,0x1a,0x26,
    0x27,0x28,0x29,0x2a,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,
    0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,
    0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x82,0x83,0x84,0x85,0x86,0x87,
    0x88,0x89,0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,
    0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,
    0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,
    0xe2,0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
    0xf9,0xfa
};

struct HuffCode {
    uint16_t code;
    uint8_t bits;
};

struct HuffTables {
    std::array<HuffCode, 256> yDc{}, yAc{}, uvDc{}, uvAc{};
    std::array<HuffCode, 4096> valLut{}; // indexed by (v + 2048) for v in [-2047..2047]

    static void build(const uint8_t bits[16], const uint8_t* vals, std::array<HuffCode, 256>& out) {
        out.fill({0, 0});
        uint16_t code = 0;
        int idx = 0;
        for (int len = 1; len <= 16; len++) {
            for (int c = 0; c < bits[len - 1]; c++) {
                out[vals[idx++]] = {code++, uint8_t(len)};
            }
            code <<= 1;
        }
    }

    HuffTables() {
        build(kDcLumBits, kDcLumVals, yDc);
        build(kAcLumBits, kAcLumVals, yAc);
        build(kDcChrBits, kDcChrVals, uvDc);
        build(kAcChrBits, kAcChrVals, uvAc);
        for (int v = -2047; v <= 2047; v++) {
            int mag = v < 0 ? -v : v;
            uint8_t nbits = 0;
            int tmp = mag;
            while (tmp > 0) { tmp >>= 1; nbits++; }
            uint16_t bits = (v < 0) ? uint16_t(v - 1) & uint16_t((1u << nbits) - 1u)
                                    : uint16_t(v);
            valLut[size_t(v + 2048)] = {bits, nbits};
        }
    }
};

inline const HuffTables& huffTables() {
    static const HuffTables t;
    return t;
}

inline void dct1D8(float& d0, float& d1, float& d2, float& d3,
                   float& d4, float& d5, float& d6, float& d7) {
    float tmp0 = d0 + d7, tmp7 = d0 - d7;
    float tmp1 = d1 + d6, tmp6 = d1 - d6;
    float tmp2 = d2 + d5, tmp5 = d2 - d5;
    float tmp3 = d3 + d4, tmp4 = d3 - d4;

    float tmp10 = tmp0 + tmp3, tmp13 = tmp0 - tmp3;
    float tmp11 = tmp1 + tmp2, tmp12 = tmp1 - tmp2;

    d0 = tmp10 + tmp11;
    d4 = tmp10 - tmp11;
    float z1 = (tmp12 + tmp13) * 0.707106781f;
    d2 = tmp13 + z1;
    d6 = tmp13 - z1;

    tmp10 = tmp4 + tmp5;
    tmp11 = tmp5 + tmp6;
    tmp12 = tmp6 + tmp7;

    float z5 = (tmp10 - tmp12) * 0.382683433f;
    float z2 = 0.541196100f * tmp10 + z5;
    float z4 = 1.306562965f * tmp12 + z5;
    float z3 = tmp11 * 0.707106781f;

    float z11 = tmp7 + z3, z13 = tmp7 - z3;
    d5 = z13 + z2;
    d3 = z13 - z2;
    d1 = z11 + z4;
    d7 = z11 - z4;
}

struct BitWriter {
    std::vector<uint8_t>& out;
    uint64_t bitBuf = 0;
    int bitCnt = 0;

    inline void write(uint32_t code, int nbits) {
        bitBuf = (bitBuf << nbits) | uint64_t(code);
        bitCnt += nbits;
        while (bitCnt >= 8) {
            bitCnt -= 8;
            uint8_t b = uint8_t((bitBuf >> bitCnt) & 0xFFu);
            out.push_back(b);
            if (b == 0xFF) out.push_back(0x00);
        }
    }

    inline void write(HuffCode hc) {
        write(hc.code, hc.bits);
    }

    inline void flushToByte() {
        if (bitCnt > 0) {
            int pad = 8 - bitCnt;
            write((1u << pad) - 1u, pad);
        }
    }
};

inline int processDU(BitWriter& bw, float d[64], const float fdtbl[64], int dcPrev,
                     const std::array<HuffCode, 256>& htDc,
                     const std::array<HuffCode, 256>& htAc,
                     const std::array<HuffCode, 4096>& valLut) {
    // Pass 1: rows
    for (int r = 0; r < 64; r += 8) {
        dct1D8(d[r], d[r+1], d[r+2], d[r+3], d[r+4], d[r+5], d[r+6], d[r+7]);
    }
    // Pass 2: columns
    for (int c = 0; c < 8; c++) {
        dct1D8(d[c], d[c+8], d[c+16], d[c+24], d[c+32], d[c+40], d[c+48], d[c+56]);
    }
    // Quantize & zig-zag
    int du[64];
    for (int i = 0; i < 64; i++) {
        float v = d[i] * fdtbl[i];
        du[kZigZag[i]] = int(v >= 0.0f ? (v + 0.5f) : (v - 0.5f));
    }

    // Encode DC difference
    int dc = du[0];
    int diff = std::clamp(dc - dcPrev, -2047, 2047);
    if (diff == 0) {
        bw.write(htDc[0]);
    } else {
        HuffCode vc = valLut[size_t(diff + 2048)];
        bw.write(htDc[vc.bits]);
        bw.write(vc);
    }

    // Encode AC coefficients
    int end0 = 63;
    while (end0 > 0 && du[end0] == 0) end0--;
    if (end0 == 0) {
        bw.write(htAc[0]);
        return dc;
    }
    const HuffCode eob = htAc[0];
    const HuffCode zrl = htAc[0xF0];
    for (int i = 1; i <= end0; i++) {
        int start = i;
        while (du[i] == 0 && i <= end0) i++;
        int nrzeroes = i - start;
        while (nrzeroes >= 16) {
            bw.write(zrl);
            nrzeroes -= 16;
        }
        int v = std::clamp(du[i], -2047, 2047);
        HuffCode vc = valLut[size_t(v + 2048)];
        bw.write(htAc[(nrzeroes << 4) + vc.bits]);
        bw.write(vc);
    }
    if (end0 != 63) bw.write(eob);
    return dc;
}

} // namespace fast_jpeg_detail

// Multithreaded Baseline Sequential 4:4:4 JPEG writer (quality 91..100, default 95).
// Supports tightly packed RGB (comp=3) and zero-copy GPU RGBX (comp=4, alpha ignored).
inline bool writeJpegFast(const char* path, int width, int height, int comp,
                          const uint8_t* data, int quality, const std::atomic_bool& stop) {
    using namespace fast_jpeg_detail;
    if (!path || !data || width <= 0 || height <= 0 || (comp != 3 && comp != 4)) return false;

    quality = std::clamp(quality, 91, 100); // 4:4:4 high-quality photographic JPEG
    const int qScale = 200 - quality * 2;

    static constexpr float kAasf[8] = {
        1.0f * 2.828427125f, 1.387039845f * 2.828427125f, 1.306562965f * 2.828427125f, 1.175875602f * 2.828427125f,
        1.0f * 2.828427125f, 0.785694958f * 2.828427125f, 0.541196100f * 2.828427125f, 0.275899379f * 2.828427125f
    };
    uint8_t yTable[64], uvTable[64];
    float fdtblY[64], fdtblUV[64];
    for (int i = 0; i < 64; i++) {
        int yti = std::clamp((kYQT[i] * qScale + 50) / 100, 1, 255);
        int uvti = std::clamp((kUVQT[i] * qScale + 50) / 100, 1, 255);
        yTable[kZigZag[i]] = uint8_t(yti);
        uvTable[kZigZag[i]] = uint8_t(uvti);
    }
    for (int row = 0, k = 0; row < 8; row++) {
        for (int col = 0; col < 8; col++, k++) {
            fdtblY[k]  = 1.0f / (float(yTable[kZigZag[k]])  * kAasf[row] * kAasf[col]);
            fdtblUV[k] = 1.0f / (float(uvTable[kZigZag[k]]) * kAasf[row] * kAasf[col]);
        }
    }

    const int mcuCols = (width + 7) / 8;
    const int mcuRows = (height + 7) / 8;
    // Choose strip height so each strip stays within uint16 DRI limit while exposing ample parallelism
    const int maxRowsPerDri = std::max(1, 65535 / std::max(1, mcuCols));
    const int targetStrips = (mcuCols * mcuRows >= 4096) ? 32 : 1;
    const int stripMcuRows = std::min(maxRowsPerDri, std::max(1, (mcuRows + targetStrips - 1) / targetStrips));
    const int numStrips = (mcuRows + stripMcuRows - 1) / stripMcuRows;
    const int dri = (numStrips > 1) ? (mcuCols * stripMcuRows) : 0;

    // Build JFIF + DQT + SOF0 + DHT + optional DRI + SOS header
    std::vector<uint8_t> header;
    header.reserve(700);
    auto pushArr = [&](const uint8_t* p, size_t n) { header.insert(header.end(), p, p + n); };
    static constexpr uint8_t head0[] = {
        0xFF,0xD8, 0xFF,0xE0,0x00,0x10,'J','F','I','F',0,1,1,0,0,1,0,1,0,0,
        0xFF,0xDB,0x00,0x84, 0x00
    };
    const uint8_t head1[] = {
        0xFF,0xC0,0x00,0x11, 8,
        uint8_t(height >> 8), uint8_t(height & 0xFF),
        uint8_t(width >> 8),  uint8_t(width & 0xFF),
        3, 1,0x11,0, 2,0x11,1, 3,0x11,1,
        0xFF,0xC4,0x01,0xA2, 0x00
    };
    pushArr(head0, sizeof(head0));
    pushArr(yTable, 64);
    header.push_back(0x01);
    pushArr(uvTable, 64);
    pushArr(head1, sizeof(head1));
    pushArr(kDcLumBits, 16); pushArr(kDcLumVals, 12);
    header.push_back(0x10);
    pushArr(kAcLumBits, 16); pushArr(kAcLumVals, 162);
    header.push_back(0x01);
    pushArr(kDcChrBits, 16); pushArr(kDcChrVals, 12);
    header.push_back(0x11);
    pushArr(kAcChrBits, 16); pushArr(kAcChrVals, 162);
    if (dri > 0) {
        const uint8_t driMarker[] = {0xFF, 0xDD, 0x00, 0x04, uint8_t(dri >> 8), uint8_t(dri & 0xFF)};
        pushArr(driMarker, sizeof(driMarker));
    }
    static constexpr uint8_t head2[] = {0xFF,0xDA,0x00,0x0C, 3, 1,0x00, 2,0x11, 3,0x11, 0,0x3F,0};
    pushArr(head2, sizeof(head2));

    // Encode strips in parallel across all CPU cores (bypassing workerCount's 64-row threshold!)
    const auto& ht = huffTables();
    std::vector<std::vector<uint8_t>> strips(static_cast<size_t>(numStrips));
    const size_t estBytesPerStrip = std::max<size_t>(4096, size_t(width) * stripMcuRows * 4);
    const size_t rowStride = size_t(width) * size_t(comp);

    auto encodeRange = [&](int s0, int s1) {
        for (int s = s0; s < s1; s++) {
            checkpoint(stop);
            auto& buf = strips[size_t(s)];
            buf.reserve(estBytesPerStrip);
            BitWriter bw{buf, 0, 0};
            int dcY = 0, dcU = 0, dcV = 0;
            const int mr0 = s * stripMcuRows;
            const int mr1 = std::min(mcuRows, mr0 + stripMcuRows);

            for (int mr = mr0; mr < mr1; mr++) {
                const int yBase = mr * 8;
                const uint8_t* rowPtrs[8];
                for (int r = 0; r < 8; r++) {
                    int ry = (yBase + r < height) ? (yBase + r) : (height - 1);
                    rowPtrs[r] = data + size_t(ry) * rowStride;
                }
                for (int mc = 0; mc < mcuCols; mc++) {
                    const int xBase = mc * 8;
                    float Y[64], U[64], V[64];
                    if (xBase + 8 <= width) {
                        for (int r = 0, pos = 0; r < 8; r++) {
                            const uint8_t* p = rowPtrs[r] + size_t(xBase) * comp;
                            for (int c = 0; c < 8; c++, pos++, p += comp) {
                                float rf = float(p[0]), gf = float(p[1]), bf = float(p[2]);
                                Y[pos] =  0.29900f * rf + 0.58700f * gf + 0.11400f * bf - 128.0f;
                                U[pos] = -0.16874f * rf - 0.33126f * gf + 0.50000f * bf;
                                V[pos] =  0.50000f * rf - 0.41869f * gf - 0.08131f * bf;
                            }
                        }
                    } else {
                        for (int r = 0, pos = 0; r < 8; r++) {
                            const uint8_t* rp = rowPtrs[r];
                            for (int c = 0; c < 8; c++, pos++) {
                                int cx = (xBase + c < width) ? (xBase + c) : (width - 1);
                                const uint8_t* p = rp + size_t(cx) * comp;
                                float rf = float(p[0]), gf = float(p[1]), bf = float(p[2]);
                                Y[pos] =  0.29900f * rf + 0.58700f * gf + 0.11400f * bf - 128.0f;
                                U[pos] = -0.16874f * rf - 0.33126f * gf + 0.50000f * bf;
                                V[pos] =  0.50000f * rf - 0.41869f * gf - 0.08131f * bf;
                            }
                        }
                    }
                    dcY = processDU(bw, Y, fdtblY,  dcY, ht.yDc,  ht.yAc,  ht.valLut);
                    dcU = processDU(bw, U, fdtblUV, dcU, ht.uvDc, ht.uvAc, ht.valLut);
                    dcV = processDU(bw, V, fdtblUV, dcV, ht.uvDc, ht.uvAc, ht.valLut);
                }
            }
            bw.flushToByte();
            if (s + 1 < numStrips) {
                buf.push_back(0xFF);
                buf.push_back(uint8_t(0xD0 + (s & 7)));
            }
        }
    };

    const unsigned hw = std::thread::hardware_concurrency();
    const int nThreads = (numStrips >= 4) ? std::clamp(int(hw ? hw : 4), 1, std::min(8, numStrips)) : 1;
    if (nThreads <= 1) {
        encodeRange(0, numStrips);
    } else {
        std::vector<std::thread> pool;
        pool.reserve(size_t(nThreads - 1));
        std::mutex errMu;
        std::exception_ptr err;
        auto runChunk = [&](int s0, int s1) {
            try { encodeRange(s0, s1); }
            catch (...) {
                std::lock_guard<std::mutex> lock(errMu);
                if (!err) err = std::current_exception();
            }
        };
        const int chunk = (numStrips + nThreads - 1) / nThreads;
        for (int t = 1; t < nThreads; t++) {
            int s0 = t * chunk;
            int s1 = std::min(numStrips, s0 + chunk);
            if (s0 < s1) pool.emplace_back(runChunk, s0, s1);
        }
        runChunk(0, std::min(numStrips, chunk));
        for (auto& th : pool) th.join();
        if (err) std::rethrow_exception(err);
    }

    std::ofstream jpg(path, std::ios::binary | std::ios::trunc);
    if (!jpg) return false;
    jpg.write(reinterpret_cast<const char*>(header.data()), std::streamsize(header.size()));
    for (const auto& s : strips) {
        if (!s.empty()) jpg.write(reinterpret_cast<const char*>(s.data()), std::streamsize(s.size()));
    }
    static constexpr uint8_t eoi[2] = {0xFF, 0xD9};
    jpg.write(reinterpret_cast<const char*>(eoi), 2);
    jpg.close();
    return bool(jpg);
}

} // namespace pure
