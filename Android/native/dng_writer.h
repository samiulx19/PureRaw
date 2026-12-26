#pragma once
// Clean-room Apache-2.0 Adobe DNG 1.4 Streaming Computational Linear DNG Writer.
// Exports demosaiced, LSC-corrected, multi-frame fused scene-linear Camera Native RGB
// (PhotometricInterpretation = 34892 LinearRaw, 3x16-bit unsigned integer, uncompressed)
// with BlackLevel pedestal (512) for signed shadow preservation and BaselineExposure
// headroom scaling so HDR radiance (>1.0) is preserved without clipping or double-WB/LSC.
#include "color.h"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <sstream>
#include <string>
#include <vector>

namespace pure {

struct FusedDngInfo {
    bool written = false;
    std::string path;
    int width = 0;
    int height = 0;
    int bitsPerSample = 16;
    int blackLevel = 512;
    int whiteLevel = 65535;
    double headroomScale = 1.0;
    double headroomEv = 0.0;
    double baselineExposureEv = 0.0;
    long long bytesWritten = 0;
    long long writeUs = 0;
};

namespace dng_write_detail {

struct TagEntry {
    uint16_t tag;
    uint16_t type;
    uint32_t count;
    std::vector<uint8_t> data;
};

inline void pushU16(std::vector<uint8_t>& b, uint16_t v) {
    b.push_back(uint8_t(v & 0xFF));
    b.push_back(uint8_t((v >> 8) & 0xFF));
}
inline void pushU32(std::vector<uint8_t>& b, uint32_t v) {
    b.push_back(uint8_t(v & 0xFF));
    b.push_back(uint8_t((v >> 8) & 0xFF));
    b.push_back(uint8_t((v >> 16) & 0xFF));
    b.push_back(uint8_t((v >> 24) & 0xFF));
}
inline void pushI32(std::vector<uint8_t>& b, int32_t v) {
    pushU32(b, static_cast<uint32_t>(v));
}
inline void pushF64(std::vector<uint8_t>& b, double v) {
    uint64_t u = 0;
    std::memcpy(&u, &v, 8);
    for (int i = 0; i < 8; i++) b.push_back(uint8_t((u >> (i * 8)) & 0xFF));
}

inline TagEntry makeU16(uint16_t tag, std::initializer_list<uint16_t> vals) {
    TagEntry e{tag, 3, uint32_t(vals.size()), {}};
    for (uint16_t v : vals) pushU16(e.data, v);
    return e;
}
inline TagEntry makeU32(uint16_t tag, std::initializer_list<uint32_t> vals) {
    TagEntry e{tag, 4, uint32_t(vals.size()), {}};
    for (uint32_t v : vals) pushU32(e.data, v);
    return e;
}
inline TagEntry makeU8(uint16_t tag, std::initializer_list<uint8_t> vals) {
    return TagEntry{tag, 1, uint32_t(vals.size()), std::vector<uint8_t>(vals)};
}
inline TagEntry makeAscii(uint16_t tag, const std::string& s) {
    std::vector<uint8_t> d(s.begin(), s.end());
    d.push_back(0);
    return TagEntry{tag, 2, uint32_t(d.size()), std::move(d)};
}
inline TagEntry makeSRational(uint16_t tag, const std::vector<double>& vals, int32_t denom = 10000) {
    TagEntry e{tag, 10, uint32_t(vals.size()), {}};
    for (double v : vals) {
        int32_t num = int32_t(std::llround(std::clamp(v, -200000.0, 200000.0) * double(denom)));
        pushI32(e.data, num);
        pushI32(e.data, denom);
    }
    return e;
}
inline TagEntry makeURational(uint16_t tag, const std::vector<double>& vals, uint32_t denom = 1000000) {
    TagEntry e{tag, 5, uint32_t(vals.size()), {}};
    for (double v : vals) {
        uint32_t num = uint32_t(std::llround(std::clamp(v, 0.0, 4000.0) * double(denom)));
        pushU32(e.data, num);
        pushU32(e.data, denom);
    }
    return e;
}
inline TagEntry makeDoubles(uint16_t tag, const std::vector<double>& vals) {
    TagEntry e{tag, 12, uint32_t(vals.size()), {}};
    for (double v : vals) pushF64(e.data, v);
    return e;
}

inline std::string readAsciiTag(const Directory& d, int tag) {
    if (!d.has(tag)) return {};
    const auto& f = d.field(tag);
    if (f.type != 2 || f.count <= 0) return {};
    std::string s(reinterpret_cast<const char*>(f.data.p), size_t(f.count));
    while (!s.empty() && s.back() == '\0') s.pop_back();
    return s;
}

inline bool copyTagExact(const Directory& d, int tag, std::vector<TagEntry>& out) {
    if (!d.has(tag)) return false;
    const auto& f = d.field(tag);
    if (f.count <= 0) return false;
    TagEntry e{uint16_t(tag), uint16_t(f.type), uint32_t(f.count), {}};
    if (f.type == 2 || f.type == 1 || f.type == 6 || f.type == 7) {
        e.data.assign(f.data.p, f.data.p + f.data.n);
    } else if (f.type == 3 || f.type == 8) {
        for (int i = 0; i < f.count; i++) pushU16(e.data, uint16_t(f.data.u16(size_t(i) * 2)));
    } else if (f.type == 4 || f.type == 9 || f.type == 11) {
        for (int i = 0; i < f.count; i++) pushU32(e.data, f.data.u32(size_t(i) * 4));
    } else if (f.type == 5 || f.type == 10) {
        for (int i = 0; i < f.count; i++) {
            pushU32(e.data, f.data.u32(size_t(i) * 8));
            pushU32(e.data, f.data.u32(size_t(i) * 8 + 4));
        }
    } else if (f.type == 12) {
        for (int i = 0; i < f.count; i++) pushF64(e.data, f.data.real(size_t(i) * 8));
    } else {
        return false;
    }
    out.push_back(std::move(e));
    return true;
}

// Serialize a single IFD starting at `startOffset` and returning (serializedBytes, tagPatchOffsets).
inline std::vector<uint8_t> serializeIfd(std::vector<TagEntry>& entries, uint32_t startOffset,
                                         uint32_t* outStripOffFieldPos = nullptr,
                                         uint32_t* outExifPtrFieldPos = nullptr) {
    std::sort(entries.begin(), entries.end(), [](const TagEntry& a, const TagEntry& b) {
        return a.tag < b.tag;
    });
    const uint32_t ifdSize = 2u + uint32_t(entries.size()) * 12u + 4u;
    uint32_t extraCursor = startOffset + ifdSize;
    std::vector<uint8_t> buf;
    buf.reserve(ifdSize + 1024);
    pushU16(buf, uint16_t(entries.size()));
    std::vector<std::vector<uint8_t>> extras;

    for (const auto& e : entries) {
        pushU16(buf, e.tag);
        pushU16(buf, e.type);
        pushU32(buf, e.count);
        uint32_t valFieldPos = startOffset + uint32_t(buf.size());
        if (e.tag == 273 && outStripOffFieldPos) *outStripOffFieldPos = valFieldPos;
        if (e.tag == 34665 && outExifPtrFieldPos) *outExifPtrFieldPos = valFieldPos;

        if (e.data.size() <= 4) {
            for (size_t i = 0; i < 4; i++) buf.push_back(i < e.data.size() ? e.data[i] : 0);
        } else {
            pushU32(buf, extraCursor);
            extras.push_back(e.data);
            extraCursor += uint32_t(e.data.size());
            if (extraCursor & 1u) {
                extras.back().push_back(0);
                extraCursor += 1u;
            }
        }
    }
    pushU32(buf, 0u); // next IFD offset = 0 (single IFD, privacy-clean)
    for (const auto& ex : extras) buf.insert(buf.end(), ex.begin(), ex.end());
    return buf;
}

} // namespace dng_write_detail

// Computes validated, variance-exact 3-plane DNG NoiseProfile (tag 51041) for a fused Linear DNG.
// Returns 6 finite nonnegative doubles [S_r, O_r, S_g, O_g, S_b, O_b], or an empty vector when a valid
// sensor noise profile or scaling factor cannot be established (in which case tag 51041 MUST be omitted).
inline std::vector<double> computeScaledNoiseProfile(
    bool hasNoiseProfile,
    const std::array<double, 3>& srcS,
    const std::array<double, 3>& srcO,
    double effectiveFrames,
    double headroomScale) {
    if (!hasNoiseProfile) return {};
    if (!std::isfinite(effectiveFrames) || effectiveFrames < 1.0 || effectiveFrames > 1024.0) return {};
    if (!std::isfinite(headroomScale) || headroomScale < 1.0 || headroomScale > 64.0) return {};

    std::vector<double> out;
    out.reserve(6);
    const double divS = effectiveFrames * headroomScale;
    const double divO = effectiveFrames * headroomScale * headroomScale;
    if (!std::isfinite(divS) || !std::isfinite(divO) || divS <= 0.0 || divO <= 0.0) return {};

    for (int c = 0; c < 3; c++) {
        double sIn = srcS[c];
        double oIn = srcO[c];
        if (!std::isfinite(sIn) || !std::isfinite(oIn) || sIn <= 0.0 || sIn > 1.0 || oIn < 0.0 || oIn > 1.0) {
            return {};
        }
        double sOut = sIn / divS;
        double oOut = oIn / divO;
        if (!std::isfinite(sOut) || !std::isfinite(oOut) || sOut <= 0.0 || oOut < 0.0) {
            return {};
        }
        out.push_back(sOut);
        out.push_back(oOut);
    }
    return out;
}

class StreamingLinearDngWriter {
public:
    static constexpr uint16_t kBlackPedestal = 512;
    static constexpr uint16_t kWhiteLevel = 65535;

    bool open(const std::string& path, const Frame& f, const Directory& srcDir, Bytes srcBytes,
              const Color& color, double maxSceneLinear, int mergedFrames, int shortFrames,
              float effFrames, const std::string& backendUsed, float srEffectiveScale = 1.0f) {
        using namespace dng_write_detail;
        info_ = FusedDngInfo{};
        info_.path = path;
        info_.width = f.cw;
        info_.height = f.ch;
        info_.blackLevel = kBlackPedestal;
        info_.whiteLevel = kWhiteLevel;

        // Compute clean headroom scale so HDR values > 1.0 are never clipped in 16-bit integer DNG.
        double headroomScale = 1.0;
        if (maxSceneLinear > 1.02) {
            double stops = std::ceil(std::log2(maxSceneLinear) * 4.0) / 4.0;
            headroomScale = std::clamp(std::exp2(stops), 1.0, 8.0);
        }
        double headroomEv = std::log2(headroomScale);
        double outBaselineEv = color.ev + headroomEv;
        info_.headroomScale = headroomScale;
        info_.headroomEv = headroomEv;
        info_.baselineExposureEv = outBaselineEv;
        invScale_ = float(double(kWhiteLevel - kBlackPedestal) / headroomScale);

        const uint64_t pixelBytes = uint64_t(f.cw) * uint64_t(f.ch) * 3ULL * 2ULL;
        if (pixelBytes > 0xE0000000ULL) return false;

        // Build clean EXIF sub-IFD (strictly whitelisted capture metadata; zero GPS/MakerNote/serials)
        std::vector<TagEntry> exifTags;
        auto copyExifFrom = [&](const Directory& dir) {
            for (int t : {33434, 33437, 34855, 36867, 36868, 37386, 41989}) {
                bool exists = false;
                for (const auto& e : exifTags) if (e.tag == t) { exists = true; break; }
                if (!exists) copyTagExact(dir, t, exifTags);
            }
        };
        if (srcDir.has(34665)) {
            try {
                Directory srcExif(srcBytes, size_t(srcDir.num(34665)));
                copyExifFrom(srcExif);
            } catch (...) {}
        }
        copyExifFrom(srcDir);

        // Build IFD0 entries (Adobe DNG 1.4 LinearRaw, 3x16-bit Camera Native RGB, LSC already applied)
        std::vector<TagEntry> ifd0;
        ifd0.push_back(makeU32(254, {0u})); // NewSubfileType = 0 (Full-resolution image)
        ifd0.push_back(makeU32(256, {uint32_t(f.cw)}));
        ifd0.push_back(makeU32(257, {uint32_t(f.ch)}));
        ifd0.push_back(makeU16(258, {16, 16, 16}));
        ifd0.push_back(makeU16(259, {1}));     // Uncompressed (universally supported by Lightroom/ACR/LibRaw/Darktable)
        ifd0.push_back(makeU16(262, {34892})); // PhotometricInterpretation = LinearRaw (distinct from CFA 32803)

        std::ostringstream desc;
        desc << std::fixed << std::setprecision(2)
             << "PureRAW computational linear DNG (camera RGB, LSC applied, merged="
             << mergedFrames << ", shortHDR=" << shortFrames;
        if (srEffectiveScale > 1.05f) {
            desc << ", superRes=" << srEffectiveScale << "x";
        }
        if (color.forwardMatrixInconsistent) {
            desc << ", omittedInconsistentFM";
        }
        desc << ", headroom=+" << headroomEv << "EV, backend=" << backendUsed << ")";
        ifd0.push_back(makeAscii(270, desc.str()));

        std::string makeStr = readAsciiTag(srcDir, 271);
        std::string modelStr = readAsciiTag(srcDir, 272);
        if (!makeStr.empty()) ifd0.push_back(makeAscii(271, makeStr));
        if (!modelStr.empty()) ifd0.push_back(makeAscii(272, modelStr));

        ifd0.push_back(makeU32(273, {0u})); // StripOffsets (patched after layout)
        ifd0.push_back(makeU16(274, {uint16_t(f.orientation)}));
        ifd0.push_back(makeU16(277, {3}));  // SamplesPerPixel = 3
        ifd0.push_back(makeU32(278, {uint32_t(f.ch)})); // RowsPerStrip = full height
        ifd0.push_back(makeU32(279, {uint32_t(pixelBytes)}));
        ifd0.push_back(makeU16(284, {1}));  // PlanarConfiguration = Chunky (RGBRGB...)
        ifd0.push_back(makeAscii(305, "PureRAW Android 0.12.6 (Computational Linear DNG)"));
        ifd0.push_back(makeU16(339, {1, 1, 1})); // SampleFormat = unsigned integer
        if (!exifTags.empty()) ifd0.push_back(makeU32(34665, {0u})); // ExifIFD pointer (patched)

        // Core DNG 1.4 tags
        ifd0.push_back(makeU8(50706, {1, 4, 0, 0})); // DNGVersion 1.4.0.0
        ifd0.push_back(makeU8(50707, {1, 4, 0, 0})); // DNGBackwardVersion 1.4.0.0
        std::string ucm = readAsciiTag(srcDir, 50708);
        ifd0.push_back(makeAscii(50708, ucm.empty() ? "PureRAW Computational Camera" : ucm));

        // Black/White levels + ActiveArea/DefaultCrop aligned to cropped LinearRaw image
        ifd0.push_back(makeU16(50713, {1, 1})); // BlackLevelRepeatDim
        ifd0.push_back(makeU32(50714, {kBlackPedestal, kBlackPedestal, kBlackPedestal}));
        ifd0.push_back(makeU32(50717, {kWhiteLevel, kWhiteLevel, kWhiteLevel}));
        ifd0.push_back(makeU32(50719, {0u, 0u})); // DefaultCropOrigin
        ifd0.push_back(makeU32(50720, {uint32_t(f.cw), uint32_t(f.ch)})); // DefaultCropSize
        ifd0.push_back(makeU32(50829, {0u, 0u, uint32_t(f.ch), uint32_t(f.cw)})); // ActiveArea

        // Preserve original sensor color calibration & AsShotNeutral verbatim (ZERO double-WB / double-matrix!).
        // Intentionally OMIT OpcodeList2 (51009 GainMap) because LSC is already applied!
        // Omit optional ForwardMatrix1/2 (50964, 50965) when proven inconsistent with the sensor's calibrated
        // ColorMatrix1/2 (e.g. HAL copying another camera's ForwardMatrix), so external RAW developers fall
        // back cleanly to the sensor's valid ColorMatrix + Bradford adaptation.
        for (int t : {50721, 50722, 50723, 50724, 50727, 50778, 50779}) {
            copyTagExact(srcDir, t, ifd0);
        }
        if (color.neutralOverridden) {
            ifd0.push_back(makeURational(50728, {color.neutral[0], color.neutral[1], color.neutral[2]}, 1000000));
        } else {
            copyTagExact(srcDir, 50728, ifd0);
        }
        if (!color.forwardMatrixInconsistent) {
            for (int t : {50964, 50965}) {
                copyTagExact(srcDir, t, ifd0);
            }
        }

        // Exact HDR-preserving BaselineExposure = origEv + log2(headroomScale)
        ifd0.push_back(makeSRational(50730, {std::isfinite(outBaselineEv) ? outBaselineEv : 0.0}, 10000));
        double safeEffFrames = (std::isfinite(double(effFrames)) && effFrames >= 1.0f) ? double(effFrames) : 1.0;
        double baseNoise = 1.0 / std::sqrt(safeEffFrames);
        ifd0.push_back(makeURational(50731, {std::isfinite(baseNoise) ? baseNoise : 1.0}, 10000)); // BaselineNoise
        ifd0.push_back(makeURational(50732, {1.0}, 10000));                                        // BaselineSharpness

        // Updated 3-plane NoiseProfile reflecting multi-frame SNR improvement (Var(y) = S/(N*H)*y + O/(N*H^2)).
        // Omit optional tag 51041 cleanly whenever a valid finite profile cannot be established.
        auto scaledNoise = computeScaledNoiseProfile(
            f.hasNoiseProfile, f.noiseProfileS, f.noiseProfileO, safeEffFrames, headroomScale
        );
        if (scaledNoise.size() == 6) {
            ifd0.push_back(makeDoubles(51041, scaledNoise));
        }

        // Assemble TIFF header + IFD0 + optional ExifIFD
        std::vector<uint8_t> header;
        header.reserve(4096);
        header.push_back('I'); header.push_back('I'); // Little-endian
        pushU16(header, 42);
        pushU32(header, 8); // IFD0 offset

        uint32_t stripOffPos = 0, exifPtrPos = 0;
        auto ifd0Bytes = serializeIfd(ifd0, 8u, &stripOffPos, &exifPtrPos);
        header.insert(header.end(), ifd0Bytes.begin(), ifd0Bytes.end());

        if (!exifTags.empty() && exifPtrPos > 0) {
            if (header.size() & 1u) header.push_back(0);
            uint32_t exifOff = uint32_t(header.size());
            std::memcpy(header.data() + exifPtrPos, &exifOff, 4);
            auto exifBytes = serializeIfd(exifTags, exifOff);
            header.insert(header.end(), exifBytes.begin(), exifBytes.end());
        }

        // Align pixel payload to 16-byte boundary
        while (header.size() & 15u) header.push_back(0);
        uint32_t pixelOff = uint32_t(header.size());
        std::memcpy(header.data() + stripOffPos, &pixelOff, 4);

        out_.open(path, std::ios::binary | std::ios::trunc);
        if (!out_) return false;
        out_.write(reinterpret_cast<const char*>(header.data()), std::streamsize(header.size()));
        if (!out_) return false;
        headerBytes_ = header.size();
        rowsWritten_ = 0;
        open_ = true;
        return true;
    }

    // Stream-write a strip of white-balanced camera-space RGB rows (float or double), converting back to
    // un-white-balanced Camera Native RGB by multiplying `color.neutral` so AsShotNeutral is never applied twice!
    template <typename T>
    void writeWbStrip(const T* wbRgb, int rows, int width, const V& cameraNeutral) {
        if (!open_ || rows <= 0) return;
        const size_t nVals = size_t(rows) * size_t(width) * 3;
        rowBuf_.resize(nVals);
        const float n0 = float(cameraNeutral[0]) * invScale_;
        const float n1 = float(cameraNeutral[1]) * invScale_;
        const float n2 = float(cameraNeutral[2]) * invScale_;
        const float ped = float(kBlackPedestal);
        auto convertRange = [&](int r0, int r1) {
            const size_t startPx = size_t(r0) * size_t(width);
            const size_t endPx = size_t(r1) * size_t(width);
            for (size_t i = startPx; i < endPx; i++) {
                float r = float(wbRgb[i * 3])     * n0 + ped;
                float g = float(wbRgb[i * 3 + 1]) * n1 + ped;
                float b = float(wbRgb[i * 3 + 2]) * n2 + ped;
                rowBuf_[i * 3]     = uint16_t(std::clamp(int(std::lround(r)), 0, int(kWhiteLevel)));
                rowBuf_[i * 3 + 1] = uint16_t(std::clamp(int(std::lround(g)), 0, int(kWhiteLevel)));
                rowBuf_[i * 3 + 2] = uint16_t(std::clamp(int(std::lround(b)), 0, int(kWhiteLevel)));
            }
        };
        if (rows >= 32) {
            parallelFor(rows, convertRange);
        } else {
            convertRange(0, rows);
        }
        out_.write(reinterpret_cast<const char*>(rowBuf_.data()), std::streamsize(nVals * sizeof(uint16_t)));
        rowsWritten_ += rows;
    }

    // Stream-write an already reconstructed un-white-balanced Camera Native RGB float plane
    // (used for Multi-Frame RAW Super-Resolution output so recovered detail & HDR headroom
    // are preserved verbatim in 16-bit Adobe DNG 1.4 LinearRaw).
    void writeCameraLinearRgbPlane(const float* camRgb, int width, int height) {
        if (!open_ || !camRgb || width <= 0 || height <= 0) return;
        const int stripRows = 128;
        const float scale = invScale_;
        const float ped = float(kBlackPedestal);
        for (int y0 = 0; y0 < height; y0 += stripRows) {
            int rows = std::min(stripRows, height - y0);
            size_t pxCount = size_t(rows) * size_t(width);
            rowBuf_.resize(pxCount * 3);
            const float* src = camRgb + size_t(y0) * size_t(width) * 3;
            for (size_t i = 0; i < pxCount; i++) {
                float r = src[i * 3]     * scale + ped;
                float g = src[i * 3 + 1] * scale + ped;
                float b = src[i * 3 + 2] * scale + ped;
                rowBuf_[i * 3]     = uint16_t(std::clamp(int(std::lround(r)), 0, int(kWhiteLevel)));
                rowBuf_[i * 3 + 1] = uint16_t(std::clamp(int(std::lround(g)), 0, int(kWhiteLevel)));
                rowBuf_[i * 3 + 2] = uint16_t(std::clamp(int(std::lround(b)), 0, int(kWhiteLevel)));
            }
            out_.write(reinterpret_cast<const char*>(rowBuf_.data()), std::streamsize(pxCount * 3 * sizeof(uint16_t)));
            rowsWritten_ += rows;
        }
    }

    FusedDngInfo closeAndFinish() {
        if (!open_) return info_;
        out_.flush();
        bool ok = bool(out_) && (rowsWritten_ == info_.height);
        out_.close();
        open_ = false;
        info_.written = ok;
        info_.bytesWritten = ok ? (static_cast<long long>(headerBytes_) + static_cast<long long>(info_.width) * info_.height * 6LL) : 0;
        return info_;
    }

    bool isOpen() const { return open_; }

private:
    std::ofstream out_;
    std::vector<uint16_t> rowBuf_;
    FusedDngInfo info_{};
    float invScale_ = 65023.0f;
    size_t headerBytes_ = 0;
    int rowsWritten_ = 0;
    bool open_ = false;
};

} // namespace pure
