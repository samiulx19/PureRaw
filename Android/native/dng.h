#pragma once
#include "lossless.h"
#include <map>
#include <string>
#include <atomic>
#include <fstream>
#include <mutex>
#include <thread>
namespace pure {
using Values = std::vector<double>;
inline void checkpoint(const std::atomic_bool& cancel) { check(!cancel, "Cancelled"); }

struct Field {
    int type, count, width;
    Bytes data;
    double at(int i = 0) const {
        check(i >= 0 && i < count, "Field index");
        int offset = i * width;
        if (type == 5 || type == 10) {
            auto a = data.u32(offset), b = data.u32(offset + 4);
            check(b, "Zero denominator");
            return type == 5 ? double(a) / b : double(int32_t(a)) / int32_t(b);
        }
        if (type == 11) {
            uint32_t bits = data.u32(offset);
            float f;
            memcpy(&f, &bits, 4);
            check(std::isfinite(f), "Nonfinite float tag");
            return double(f);
        }
        if (type == 12) {
            return data.real(offset);
        }
        if (type == 6) return double(int8_t(data.get(offset, 1)));
        if (type == 8) return double(int16_t(data.get(offset, 2)));
        if (type == 9) return double(int32_t(data.get(offset, 4)));
        check(type == 1 || type == 3 || type == 4 || type == 7, "Unexpected TIFF number");
        return data.get(offset, width);
    }
};

struct Directory {
    std::map<int, Field> tags;
    Directory(Bytes src, size_t pos) {
        int n = src.u16(pos);
        check(n <= 1024, "Large IFD");
        static constexpr int widths[] = {0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8};
        for (int i = 0; i < n; i++) {
            size_t off = pos + 2 + i * 12;
            int tag = src.u16(off), t = src.u16(off + 2);
            if (t < 1 || t > 12) continue;
            auto count = src.u32(off + 4);
            check(count < 16000000 && !has(tag), "Large or duplicate field");
            size_t len = size_t(count) * widths[t];
            tags[tag] = {t, int(count), widths[t], src.slice(len > 4 ? src.u32(off + 8) : off + 8, len)};
        }
    }
    bool has(int tag) const { return tags.count(tag); }
    const Field& field(int tag) const {
        if (!has(tag)) throw std::runtime_error("Missing DNG tag " + std::to_string(tag));
        return tags.at(tag);
    }
    int num(int tag, int fallback = -1) const {
        if (!has(tag) && fallback >= 0) return fallback;
        auto& f = field(tag);
        double v = f.at();
        check(f.count == 1 && v >= 0 && v < 2147483647 && v == floor(v), "Invalid integer");
        return int(v);
    }
    Values get(int tag, int n, Values fallback = {}) const {
        if (!has(tag) && !fallback.empty()) return fallback;
        auto& f = field(tag);
        check(f.count == n, "Tag dimensions");
        Values a(n);
        for (int i = 0; i < n; i++) a[i] = f.at(i);
        return a;
    }
};

struct GainMap {
    int top = 0, left = 0, bottom = 0, right = 0, dy = 1, dx = 1, rows = 0, cols = 0;
    double sy = 1.0, sx = 1.0, oy = 0.0, ox = 0.0;
    std::vector<float> gains;
    GainMap() = default;
    GainMap(Bytes b, int h, int w) {
        top = b.u32(0); left = b.u32(4); bottom = b.u32(8); right = b.u32(12);
        dy = b.u32(24); dx = b.u32(28); rows = b.u32(32); cols = b.u32(36);
        sy = b.real(40); sx = b.real(48); oy = b.real(56); ox = b.real(64);
        check(top >= 0 && left >= 0 && bottom <= h && right <= w && top < bottom && left < right &&
              b.u32(16) == 0 && b.u32(20) == 1 && b.u32(72) == 1 &&
              dy > 0 && dx > 0 && rows > 0 && rows <= 512 && cols > 0 && cols <= 512 &&
              sy > 0 && sx > 0 && b.n == size_t(76 + 4 * rows * cols), "Unsupported GainMap");
        gains.reserve(size_t(rows) * cols);
        for (int i = 0; i < rows * cols; i++) {
            uint32_t v = b.u32(76 + 4 * i);
            float f;
            memcpy(&f, &v, 4);
            check(std::isfinite(f) && f > 0, "Bad shading gain");
            gains.push_back(f);
        }
    }
    float at(int y, int x) const {
        if (y < top || x < left || y >= bottom || x >= right || (y - top) % dy || (x - left) % dx) return 1.0f;
        // DNG 1.4 spec: map spacing/origin are normalized to the opcode area [top, bottom) x [left, right).
        double ah = double(bottom - top);
        double aw = double(right - left);
        double a = std::clamp(((y - top + 0.5) / ah - oy) / sy, 0.0, double(rows - 1));
        double b = std::clamp(((x - left + 0.5) / aw - ox) / sx, 0.0, double(cols - 1));
        int i = int(a), j = int(b);
        int i1 = std::min(i + 1, rows - 1);
        int j1 = std::min(j + 1, cols - 1);
        const float* p0 = gains.data() + i * cols;
        const float* p1 = gains.data() + i1 * cols;
        double topRow = p0[j] + (b - j) * (p0[j1] - p0[j]);
        double botRow = p1[j] + (b - j) * (p1[j1] - p1[j]);
        return float(topRow + (a - i) * (botRow - topRow));
    }
};

struct Frame {
    int w, h, left, top, cw, ch, orientation;
    int exifIso = 0;
    bool isLinearRaw = false;
    std::vector<uint16_t> codes;
    std::vector<float> linear;
    // For LinearRaw (PhotometricInterpretation=34892, 3x16-bit computational fused DNGs):
    // interleaved Camera Native linear RGB [cw * ch * 3] normalized by Black/WhiteLevel (LSC already applied).
    std::vector<float> linearRgb;
    // Per-pixel raw normalized value before gain maps, quantized to uint8 [0..255] for clip-aware highlight recovery.
    // 255 corresponds to >= 1.0 (sensor white level). Lightweight (1 byte/px) and exact even under spatially varying GainMaps.
    std::vector<uint8_t> rawLevel;
    int cfa[4]{};
    std::array<int, 4> active{};
    double radial[7]{};
    double blackLevel[4]{};
    double whiteLevel = 1023.0;
    bool hasNoiseProfile = false;
    std::array<double, 3> noiseProfileS{0.0, 0.0, 0.0};
    std::array<double, 3> noiseProfileO{0.0, 0.0, 0.0};
    float noiseS = 0.0f, noiseO = 0.0f;
    std::vector<GainMap> gainMaps;
    bool vignette = false, warpSkipped = false;
    int maps = 0, badPixels = 0, opcodesSkipped = 0;
    long long clipped[4]{}, below = 0;

    int channel(int y, int x) const { return cfa[(y & 1) * 2 + (x & 1)]; }

    void readExifIso(Bytes src, const Directory& d) {
        auto tryRead = [&](const Directory& dir) -> bool {
            if (!dir.has(34855)) return false;
            double iso = dir.field(34855).at(0);
            if (std::isfinite(iso) && iso > 0 && iso < 1e6) {
                exifIso = int(iso + 0.5);
                return true;
            }
            return false;
        };
        if (d.has(34665)) {
            try {
                size_t pos = size_t(d.num(34665));
                Directory exif(src, pos);
                if (tryRead(exif)) return;
            } catch (...) {
                // Optional diagnostic/ISO tag; never fail decode on exotic ExifIFD.
            }
        }
        // Android DngCreator (TIFF/EP) writes ISOSpeedRatings (34855) directly in IFD0 without an ExifIFD pointer.
        try {
            tryRead(d);
        } catch (...) {
        }
    }

    void unpack(Bytes src, const Directory& d, const std::atomic_bool& cancel) {
        w = d.num(256); h = d.num(257); orientation = d.num(274, 1);
        check(w >= 2 && h >= 2 && w <= 12000 && h <= 12000 && size_t(w) * h <= 25000000ULL,
              "Resolution outside memory budget");
        int photo = d.num(262);
        readExifIso(src, d);

        if (photo == 34892) {
            // Computational LinearRaw DNG (3x16-bit uncompressed Camera Native RGB; LSC & fusion already applied)
            isLinearRaw = true;
            check(orientation >= 1 && orientation <= 8 && d.num(277, 0) == 3 &&
                  d.num(259, 1) == 1 && d.num(284, 1) == 1 && d.num(317, 1) == 1,
                  "Expected uncompressed 3x16-bit LinearRaw DNG");
            auto bps = d.get(258, 3);
            check(bps[0] == 16 && bps[1] == 16 && bps[2] == 16, "Expected 16-bit LinearRaw DNG");
            auto& offsets = d.field(273);
            auto& sizes = d.field(279);
            int rowsPerStrip = std::min(h, d.num(278, h));
            check(rowsPerStrip > 0 && offsets.count == sizes.count &&
                  offsets.count == (h + rowsPerStrip - 1) / rowsPerStrip, "Invalid LinearRaw strips");
            codes.resize(size_t(w) * h * 3);
            int idx = 0;
            for (int y = 0; y < h; y += rowsPerStrip, idx++) {
                checkpoint(cancel);
                int rows = std::min(rowsPerStrip, h - y);
                double off = offsets.at(idx), len = sizes.at(idx);
                size_t expectedBytes = size_t(rows) * w * 6;
                check(off >= 0 && off < src.n && len == double(expectedBytes), "Invalid LinearRaw strip");
                Bytes block = src.slice(size_t(off), expectedBytes);
                uint16_t* dst = codes.data() + size_t(y) * w * 3;
                if (src.little) {
                    std::memcpy(dst, block.p, expectedBytes);
                } else {
                    size_t n16 = size_t(rows) * w * 3;
                    for (size_t k = 0; k < n16; k++) dst[k] = block.u16(k * 2);
                }
            }
            return;
        }

        isLinearRaw = false;
        check(orientation >= 1 && orientation <= 8 && photo == 32803 &&
              d.num(258) == 16 && d.num(277, 1) == 1 && d.num(317, 1) == 1, "Expected 16-bit Bayer DNG");
        bool tiled = d.has(324);
        int tw = tiled ? d.num(322) : w;
        int th = tiled ? d.num(323) : std::min(h, d.num(278, h));
        int compression = d.num(259, 1);
        check(tw > 0 && tw <= w && th > 0 && th <= h && w % tw == 0 && (!tiled || h % th == 0), "Edge tiles");
        auto& offsets = d.field(tiled ? 324 : 273);
        auto& sizes = d.field(tiled ? 325 : 279);
        check(offsets.count == sizes.count && offsets.count == w / tw * ((h + th - 1) / th), "Invalid block count");
        codes.resize(size_t(w) * h);
        int i = 0;
        for (int y = 0; y < h; y += th) for (int x = 0; x < w; x += tw, i++) {
            checkpoint(cancel);
            double off = offsets.at(i), len = sizes.at(i);
            check(off >= 0 && off < src.n && len > 0 && len <= src.n, "Invalid strip");
            Bytes block = src.slice(size_t(off), size_t(len));
            int rows = std::min(th, h - y);
            auto out = codes.data() + size_t(w) * y + x;
            if (compression == 7) {
                Lossless decoder{block};
                decoder.decode(out, w, tw, rows);
            } else {
                check(compression == 1 && block.n == size_t(2 * tw * rows), "Unsupported compression or padding");
                for (int r = 0; r < rows; r++) for (int c = 0; c < tw; c++)
                    out[size_t(w) * r + c] = block.u16(2 * (tw * r + c));
            }
        }
    }

    void normalize(const Directory& d, const std::atomic_bool& cancel) {
        auto area = d.get(50829, 4, {0, 0, double(h), double(w)});
        for (auto v : area) check(v >= 0 && v <= std::max(h, w) && v == floor(v), "Invalid ActiveArea");
        int ay = int(area[0]), ax = int(area[1]), ah = int(area[2]) - ay, aw = int(area[3]) - ax;
        check(ay + ah <= h && ax + aw <= w && ah >= 2 && aw >= 2, "Active bounds");
        active = {ax, ay, ax + aw - 1, ay + ah - 1};
        auto origin = d.get(50719, 2, {0, 0}), size = d.get(50720, 2, {double(aw), double(ah)});
        for (auto v : {origin[0], origin[1], size[0], size[1]})
            check(v >= 0 && v <= std::max(w, h) && v == floor(v), "Fractional or invalid crop");
        left = ax + int(origin[0]); top = ay + int(origin[1]); cw = int(size[0]); ch = int(size[1]);
        check(cw >= 2 && ch >= 2 && left + cw <= ax + aw && top + ch <= ay + ah, "Crop bounds");

        if (isLinearRaw) {
            // LinearRaw (3-plane Camera Native RGB): normalize per-plane BlackLevel/WhiteLevel ONLY.
            // Do NOT re-apply Bayer demosaic or OpcodeList2 GainMap (already applied upstream).
            double blk[3] = {0.0, 0.0, 0.0};
            if (d.has(50714)) {
                const auto& bf = d.field(50714);
                for (int c = 0; c < 3; c++) blk[c] = bf.at(c < bf.count ? c : 0);
            }
            double wht[3] = {65535.0, 65535.0, 65535.0};
            if (d.has(50717)) {
                const auto& wf = d.field(50717);
                for (int c = 0; c < 3; c++) wht[c] = wf.at(c < wf.count ? c : 0);
            }
            for (int c = 0; c < 3; c++) {
                check(std::isfinite(blk[c]) && std::isfinite(wht[c]) && blk[c] < wht[c], "Invalid LinearRaw black/white");
            }
            whiteLevel = wht[0];
            for (int i = 0; i < 4; i++) blackLevel[i] = blk[i < 3 ? i : 0];
            double invSpan[3] = {1.0 / (wht[0] - blk[0]), 1.0 / (wht[1] - blk[1]), 1.0 / (wht[2] - blk[2])};

            // Parse optional NoiseProfile (3 planes) cleanly without throwing
            hasNoiseProfile = false;
            noiseProfileS = {0.0, 0.0, 0.0};
            noiseProfileO = {0.0, 0.0, 0.0};
            noiseS = 0.0f; noiseO = 0.0f;
            if (d.has(51041)) {
                const auto& nf = d.field(51041);
                if (nf.type == 12 && nf.count == 6) {
                    bool okAll = true;
                    for (int c = 0; c < 3; c++) {
                        double sv = 0.0, ov = 0.0;
                        if (!nf.data.tryReal(size_t(c * 2) * 8, sv) || !nf.data.tryReal(size_t(c * 2 + 1) * 8, ov) ||
                            sv <= 0.0 || sv > 1.0 || ov < 0.0 || ov > 1.0) { okAll = false; break; }
                        noiseProfileS[c] = sv;
                        noiseProfileO[c] = ov;
                    }
                    if (okAll) {
                        hasNoiseProfile = true;
                        noiseS = float((noiseProfileS[0] + noiseProfileS[1] + noiseProfileS[2]) / 3.0);
                        noiseO = float((noiseProfileO[0] + noiseProfileO[1] + noiseProfileO[2]) / 3.0);
                    }
                }
            }

            linearRgb.resize(size_t(w) * h * 3);
            for (int y = 0; y < ah; y++) {
                checkpoint(cancel);
                const uint16_t* srcRow = codes.data() + size_t(ay + y) * w * 3 + size_t(ax) * 3;
                float* dstRow = linearRgb.data() + size_t(ay + y) * w * 3 + size_t(ax) * 3;
                for (int x = 0; x < aw; x++) {
                    for (int c = 0; c < 3; c++) {
                        double v = double(srcRow[x * 3 + c]);
                        if (v >= wht[c]) clipped[c]++;
                        if (v < blk[c]) below++;
                        dstRow[x * 3 + c] = float((v - blk[c]) * invSpan[c]);
                    }
                }
            }
            return;
        }

        check(d.get(33421, 2) == Values{2, 2} && d.get(50710, 3, {0, 1, 2}) == Values{0, 1, 2}
              && d.num(50711, 1) == 1 && d.get(50718, 2, {1, 1}) == Values{1, 1}, "Unsupported mosaic geometry");
        auto pat = d.get(33422, 4);
        check((pat == Values{0, 1, 1, 2} || pat == Values{2, 1, 1, 0} ||
               pat == Values{1, 0, 2, 1} || pat == Values{1, 2, 0, 1}), "Not RGB Bayer");
        for (int i = 0; i < 4; i++) cfa[i ^ ((ay % 2) * 2 + ax % 2)] = int(pat[i]);
        auto repeat = d.get(50713, 2, {1, 1});
        for (auto v : repeat) check(v >= 1 && v <= 64 && v == floor(v), "Black repeat size");
        int nr = int(repeat[0]), nc = int(repeat[1]);
        auto black = d.get(50714, nr * nc);
        auto dx = d.get(50715, aw, Values(aw)), dy = d.get(50716, ah, Values(ah));

        // Support scalar or per-plane WhiteLevel (tag 50717).
        double white = 0;
        {
            auto& wf = d.field(50717);
            check(wf.count >= 1 && wf.count <= 4, "Invalid white count");
            white = wf.at(0);
            check(std::isfinite(white) && white > 0 && white <= 65535, "Invalid white");
        }
        whiteLevel = white;
        for (int sy = 0; sy < 2; sy++) for (int sx = 0; sx < 2; sx++) {
            blackLevel[sy * 2 + sx] = black[(sy % nr) * nc + (sx % nc)];
        }
        // Parse optional DNG NoiseProfile (tag 51041: 2*k doubles of (S_i, O_i) pairs).
        // Never throws on NaN/Inf/malformed entries; omits noise profile if invalid.
        hasNoiseProfile = false;
        noiseProfileS = {0.0, 0.0, 0.0};
        noiseProfileO = {0.0, 0.0, 0.0};
        noiseS = 0.0f; noiseO = 0.0f;
        if (d.has(51041)) {
            const auto& nf = d.field(51041);
            if (nf.type == 12 && nf.count >= 2 && (nf.count % 2) == 0 && nf.count <= 8) {
                const int pairs = nf.count / 2;
                std::vector<double> ps, po;
                ps.reserve(size_t(pairs));
                po.reserve(size_t(pairs));
                bool allValid = true;
                for (int pi = 0; pi < pairs; pi++) {
                    double sVal = 0.0, oVal = 0.0;
                    bool okS = nf.data.tryReal(size_t(pi * 2) * 8, sVal);
                    bool okO = nf.data.tryReal(size_t(pi * 2 + 1) * 8, oVal);
                    if (!okS || !okO || !std::isfinite(sVal) || !std::isfinite(oVal) ||
                        sVal <= 0.0 || sVal > 1.0 || oVal < 0.0 || oVal > 1.0) {
                        allValid = false;
                        break;
                    }
                    ps.push_back(sVal);
                    po.push_back(oVal);
                }
                if (allValid && !ps.empty()) {
                    if (pairs == 1) {
                        noiseProfileS = {ps[0], ps[0], ps[0]};
                        noiseProfileO = {po[0], po[0], po[0]};
                    } else if (pairs == 3) {
                        noiseProfileS = {ps[0], ps[1], ps[2]};
                        noiseProfileO = {po[0], po[1], po[2]};
                    } else if (pairs == 4) {
                        // Map 4-site CFA pairs to 3 RGB planes using active CFA layout
                        double chS[3]{}, chO[3]{};
                        int chN[3]{};
                        for (int pi = 0; pi < 4; pi++) {
                            int ch = cfa[pi];
                            chS[ch] += ps[pi];
                            chO[ch] += po[pi];
                            chN[ch]++;
                        }
                        for (int c = 0; c < 3; c++) {
                            noiseProfileS[c] = chN[c] > 0 ? (chS[c] / chN[c]) : ps[0];
                            noiseProfileO[c] = chN[c] > 0 ? (chO[c] / chN[c]) : po[0];
                        }
                    } else {
                        double avgS = 0.5 * (ps[0] + ps[1]);
                        double avgO = 0.5 * (po[0] + po[1]);
                        noiseProfileS = {avgS, avgS, avgS};
                        noiseProfileO = {avgO, avgO, avgO};
                    }
                    double meanS = (noiseProfileS[0] + noiseProfileS[1] + noiseProfileS[2]) / 3.0;
                    double meanO = (noiseProfileO[0] + noiseProfileO[1] + noiseProfileO[2]) / 3.0;
                    if (std::isfinite(meanS) && std::isfinite(meanO) && meanS > 0.0 && meanO >= 0.0) {
                        hasNoiseProfile = true;
                        noiseS = float(meanS);
                        noiseO = float(meanO);
                    }
                }
            }
        }
        Values lut;
        if (d.has(50712)) {
            auto n = d.field(50712).count;
            check(n >= 1 && n <= 65536, "Linearization table size");
            lut = d.get(50712, n);
        }

        std::vector<GainMap> gain;
        std::vector<int> defects;
        for (int tag : {51008, 51009, 51022}) if (d.has(tag)) {
            Bytes list = d.field(tag).data;
            list.little = false;
            unsigned n = list.u32(0);
            check(n <= 64, "Too many opcodes");
            size_t pos = 4;
            for (unsigned j = 0; j < n; j++) {
                auto id = list.u32(pos);
                auto flags = list.u32(pos + 8);
                auto len = list.u32(pos + 12);
                Bytes b = list.slice(pos + 16, len);
                pos += 16 + len;
                if (tag == 51009 && id == 9 && gain.size() < 8) {
                    gain.emplace_back(b, ah, aw);
                } else if (tag == 51009 && id == 5) {
                    unsigned count = b.u32(4);
                    unsigned rectCount = b.u32(8);
                    if (b.u32(0) <= 3 && rectCount == 0 && count <= 65536 && b.n == 12 + 8 * count) {
                        for (unsigned i = 0; i < count; i++) {
                            unsigned y = b.u32(12 + i * 8), x = b.u32(16 + i * 8);
                            check(y < unsigned(ah) && x < unsigned(aw), "Bad pixel outside active area");
                            defects.push_back((ay + int(y)) * w + ax + int(x));
                        }
                    } else {
                        opcodesSkipped++;
                    }
                } else if (tag == 51022 && id == 3 && len == 56 && !vignette) {
                    for (int k = 0; k < 7; k++) radial[k] = b.real(8 * k);
                    vignette = true;
                } else if (tag == 51022 && (id == 1 || id == 14)) {
                    warpSkipped = true;
                } else if (flags & 1u) {
                    // DNG spec: bit 0 of flags indicates an optional opcode safe to skip.
                    opcodesSkipped++;
                } else {
                    // Gracefully skip unknown vendor opcodes while surfacing count in diagnostics.
                    opcodesSkipped++;
                }
            }
            check(pos == list.n, "Opcode trailing bytes");
        }

        maps = int(gain.size());
        gainMaps = std::move(gain);
        linear.resize(size_t(w) * h);
        rawLevel.resize(size_t(w) * h);
        auto normRange = [&](int y0, int y1, int localClipped[4], int& localBelow) {
            for (int y = y0; y < y1; y++) {
                checkpoint(cancel);
                const double dyY = dy[y];
                const int bRow = (y % nr) * nc;
                const int clipRow = (y % 2) * 2;
                const size_t rowBase = size_t(ay + y) * w + ax;
                for (int x = 0; x < aw; x++) {
                    size_t p = rowBase + size_t(x);
                    double b = black[bRow + x % nc] + dyY + dx[x];
                    check(std::isfinite(b) && b < white, "Black >= white");
                    double v = lut.empty() ? double(codes[p]) : lut[std::min(size_t(codes[p]), lut.size() - 1)];
                    if (v >= white) localClipped[clipRow + (x % 2)]++;
                    if (v < b) localBelow++;
                    double s = (v - b) / (white - b);
                    rawLevel[p] = uint8_t(std::clamp(s * 255.0 + 0.5, 0.0, 255.0));
                    for (const auto& map : gainMaps) s *= map.at(y, x);
                    linear[p] = float(s);
                }
            }
        };
        const unsigned hw = std::thread::hardware_concurrency();
        const int nThreads = (ah >= 128) ? std::clamp(int(hw ? hw : 4), 1, 8) : 1;
        if (nThreads <= 1) {
            int lc[4]{}, lb = 0;
            normRange(0, ah, lc, lb);
            for (int k = 0; k < 4; k++) clipped[k] += lc[k];
            below += lb;
        } else {
            std::vector<std::thread> pool;
            pool.reserve(size_t(nThreads - 1));
            std::mutex accMu;
            std::exception_ptr err;
            auto runChunk = [&](int y0, int y1) {
                try {
                    int lc[4]{}, lb = 0;
                    normRange(y0, y1, lc, lb);
                    std::lock_guard<std::mutex> lock(accMu);
                    for (int k = 0; k < 4; k++) clipped[k] += lc[k];
                    below += lb;
                } catch (...) {
                    std::lock_guard<std::mutex> lock(accMu);
                    if (!err) err = std::current_exception();
                }
            };
            const int chunk = (ah + nThreads - 1) / nThreads;
            for (int t = 1; t < nThreads; t++) {
                int y0 = t * chunk;
                int y1 = std::min(ah, y0 + chunk);
                if (y0 < y1) pool.emplace_back(runChunk, y0, y1);
            }
            runChunk(0, std::min(ah, chunk));
            for (auto& th : pool) th.join();
            if (err) std::rethrow_exception(err);
        }
        // DngCreator lists isolated defects after shading. Only sample same-CFA neighbors.
        std::sort(defects.begin(), defects.end());
        for (int p : defects) {
            int x = p % w, y = p / w;
            std::array<float, 8> neighbors{};
            int n = 0;
            for (int dyOff : {-2, 0, 2}) for (int dxOff : {-2, 0, 2}) {
                if (dxOff == 0 && dyOff == 0) continue;
                if (x + dxOff < ax || x + dxOff >= ax + aw || y + dyOff < ay || y + dyOff >= ay + ah) continue;
                int q = p + dyOff * w + dxOff;
                if (!std::binary_search(defects.begin(), defects.end(), q))
                    neighbors[n++] = linear[q];
            }
            if (n > 0) {
                std::sort(neighbors.begin(), neighbors.begin() + n);
                linear[p] = (neighbors[(n - 1) / 2] + neighbors[n / 2]) * 0.5f;
                badPixels++;
            }
        }
    }
};
}
