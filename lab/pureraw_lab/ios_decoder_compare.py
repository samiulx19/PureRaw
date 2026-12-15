"""Desktop comparison utility: iOS CIRAWFilter qualification bundles vs PureRAW-decoder-v2-r2.

Compares lossless IEEE-754 Float32 linear arrays exported by PureRAW's iOS diagnostic
qualification spike against `PureRAW-decoder-v2-r2` decoded from the exact same Bayer DNG,
aligned in a common Linear ITU-R BT.2020 / D65 colour space.

Separates:
- Systematic global exposure scaling (EV)
- Channel-wise white-balance ratio drift (R/G, B/G)
- Neutral-axis chroma/tint preservation
- Exposure-matched linear absolute/relative errors & Oklab Delta-E
- Highlight reconstruction & above-unity headroom differences
- Spatial / demosaic high-frequency energy differences
- Float16 (RGBAh) vs Float32 (RGBAf) quantization error
- Direct Linear Rec.2020 vs Extended Linear sRGB -> Rec.2020 conversion consistency
"""

from __future__ import annotations

import hashlib
import json
import struct
import tempfile
import zipfile
from pathlib import Path
from typing import Any

import cv2
import numpy as np
import tifffile

from .decoder_v2 import DECODER_POLICY_V2_R2, decode_v2_dng
from .engine_v2 import REC_TO_SRGB_64, REC_XYZ_64, SRGB_XYZ_64, apply_exif_orientation, oklab_v2

SRGB_TO_REC2020_64 = np.linalg.solve(REC_XYZ_64, SRGB_XYZ_64)
Y_REC2020_64 = REC_XYZ_64[1]


def _load_bundle_root(bundle_path: Path, tmp_dir: Path) -> Path:
    bundle_path = Path(bundle_path)
    if bundle_path.is_dir():
        if (bundle_path / "qualification_manifest.json").exists():
            return bundle_path
        nested = list(bundle_path.rglob("qualification_manifest.json"))
        if nested:
            return nested[0].parent
        raise FileNotFoundError(f"No qualification_manifest.json found inside {bundle_path}")
    if bundle_path.suffix.lower() == ".zip":
        with zipfile.ZipFile(bundle_path, "r") as zf:
            zf.extractall(tmp_dir)
        nested = list(tmp_dir.rglob("qualification_manifest.json"))
        if not nested:
            raise FileNotFoundError(f"ZIP archive {bundle_path} does not contain qualification_manifest.json")
        return nested[0].parent
    raise ValueError(f"Unsupported bundle path (expected directory or .zip): {bundle_path}")


def _read_sample_f32(bundle_root: Path, desc: dict[str, Any]) -> np.ndarray:
    p = bundle_root / desc["relativePath"]
    raw = p.read_bytes()
    expected_sha = desc.get("sha256")
    if expected_sha:
        got = hashlib.sha256(raw).hexdigest()
        if got != expected_sha:
            raise ValueError(f"SHA-256 mismatch on sample {desc['relativePath']}: expected {expected_sha}, got {got}")
    arr = np.frombuffer(raw, dtype="<f4")
    h, w, c = int(desc["height"]), int(desc["width"]), int(desc.get("channels", 3))
    if arr.size != h * w * c:
        raise ValueError(f"Sample {desc['relativePath']} element count {arr.size} != {h}*{w}*{c}")
    return arr.reshape((h, w, c)).astype(np.float64)


def _to_linear_rec2020(arr_64: np.ndarray, color_space: str) -> np.ndarray:
    if color_space == "kCGColorSpaceExtendedLinearITUR_2020":
        return arr_64
    if color_space == "kCGColorSpaceExtendedLinearSRGB":
        return arr_64 @ SRGB_TO_REC2020_64.T
    raise ValueError(f"Unsupported iOS qualification colour space: {color_space}")


def _apply_dng_fix_vignette_radial(sensor_rec2020: np.ndarray, dng_path: Path) -> tuple[np.ndarray | None, dict[str, Any] | None]:
    """If the DNG carries OpcodeList3 Opcode ID 3 (FixVignetteRadial), apply it in sensor coordinates."""
    if not dng_path.exists():
        return None, None
    try:
        with tifffile.TiffFile(str(dng_path)) as tf:
            tag = tf.pages[0].tags.get("OpcodeList3")
            if tag is None or not isinstance(tag.value, (bytes, bytearray)) or len(tag.value) < 76:
                return None, None
            cnt, oid, ver, flags, nbytes = struct.unpack(">IIIII", tag.value[:20])
            if cnt < 1 or oid != 3 or nbytes < 56:
                return None, None
            k0, k1, k2, k3, k4, cx_n, cy_n = struct.unpack(">7d", tag.value[20:76])
    except Exception:
        return None, None

    hs, ws = sensor_rec2020.shape[:2]
    ys, xs = np.mgrid[0:hs, 0:ws].astype(np.float64)
    cx_p, cy_p = cx_n * ws, cy_n * hs
    m_rad = max(
        float(np.hypot(cx_p, cy_p)),
        float(np.hypot(ws - cx_p, cy_p)),
        float(np.hypot(cx_p, hs - cy_p)),
        float(np.hypot(ws - cx_p, hs - cy_p)),
    )
    r2 = ((xs - cx_p) ** 2 + (ys - cy_p) ** 2) / max(m_rad ** 2, 1e-12)
    g_vig = 1.0 + r2 * (k0 + r2 * (k1 + r2 * (k2 + r2 * (k3 + r2 * k4))))
    corrected = (sensor_rec2020.astype(np.float64) * g_vig[..., None]).astype(np.float32)
    info = {
        "opcode_id": 3,
        "opcode_name": "FixVignetteRadial",
        "version_hex": hex(ver),
        "coefficients_k0_to_k4": [round(float(x), 6) for x in (k0, k1, k2, k3, k4)],
        "optical_center_norm": [round(float(cx_n), 6), round(float(cy_n), 6)],
        "max_corner_gain": round(float(np.max(g_vig)), 4),
        "max_corner_gain_ev": round(float(np.log2(max(float(np.max(g_vig)), 1e-9))), 4),
    }
    return corrected, info


def _detect_strip_band_inversion(
    ios_lat_rec: np.ndarray,
    ref_oriented: np.ndarray,
    full_h: int,
    stride: int,
    strip_rows: int = 256,
) -> dict[str, Any]:
    """Detect V0.5.1 per-strip vertical inversion bug by comparing direct vs strip-unflipped correlation."""
    h_lat, w_lat = ios_lat_rec.shape[:2]
    y_ios = ios_lat_rec @ Y_REC2020_64
    ref_direct = ref_oriented[0::stride, 0::stride, :][:h_lat, :w_lat].astype(np.float64)
    y_dir = ref_direct @ Y_REC2020_64

    src_ys = []
    for lr in range(h_lat):
        gy = lr * stride
        s_start = (gy // strip_rows) * strip_rows
        h_strip = min(strip_rows, full_h - s_start)
        local_top = gy - s_start
        src_ys.append(min(full_h - 1, max(0, s_start + (h_strip - 1) - local_top)))
    ref_unflip = ref_oriented[np.array(src_ys, dtype=int), 0::stride, :][:, :w_lat, :].astype(np.float64)
    y_unf = ref_unflip @ Y_REC2020_64

    if np.std(y_ios) < 1e-8 or np.std(y_dir) < 1e-8 or np.std(y_unf) < 1e-8:
        return {"direct_corr": 1.0, "strip_unflipped_corr": 1.0, "strip_band_inversion_detected": False}
    c_dir = float(np.corrcoef(y_ios.ravel(), y_dir.ravel())[0, 1])
    c_unf = float(np.corrcoef(y_ios.ravel(), y_unf.ravel())[0, 1])
    return {
        "direct_corr": round(c_dir, 5),
        "strip_unflipped_corr": round(c_unf, 5),
        "strip_band_inversion_detected": bool(c_unf > c_dir + 0.03),
    }


def _slice_libraw_matching(ref_rec2020: np.ndarray, desc: dict[str, Any]) -> np.ndarray:
    x0, y0 = int(desc["originX"]), int(desc["originY"])
    w, h = int(desc["width"]), int(desc["height"])
    sx, sy = int(desc["strideX"]), int(desc["strideY"])
    if desc["kind"] == "strided_lattice":
        sliced = ref_rec2020[y0::sy, x0::sx, :]
        return sliced[:h, :w, :].astype(np.float64)
    return ref_rec2020[y0 : y0 + h, x0 : x0 + w, :].astype(np.float64)


def _rec2020_to_oklab(rec_64: np.ndarray) -> np.ndarray:
    srgb_lin = rec_64 @ REC_TO_SRGB_64.T
    return oklab_v2(np.maximum(srgb_lin, 0.0), dtype=np.float64)


def _bright_magenta_fraction(rec_64: np.ndarray, y_thresh: float = 0.75) -> float:
    y = rec_64 @ Y_REC2020_64
    mask = y >= y_thresh
    if not np.any(mask):
        return 0.0
    lab = _rec2020_to_oklab(rec_64[mask])
    a, b = lab[:, 1], lab[:, 2]
    chroma = np.hypot(a, b)
    hue = (np.degrees(np.arctan2(b, a)) + 360.0) % 360.0
    mag = ((hue >= 305.0) | (hue <= 15.0)) & (chroma > 0.04)
    return float(np.mean(mag))


def _compare_pair_rec2020(ios_rec: np.ndarray, ref_rec: np.ndarray) -> dict[str, Any]:
    """Compare aligned Linear Rec.2020/D65 float64 arrays, separating exposure, WB, colour, and highlights."""
    y_ios = ios_rec @ Y_REC2020_64
    y_ref = ref_rec @ Y_REC2020_64

    # Orientation vertical sanity check (detect accidental top-down vs bottom-up flip)
    c_direct = float(np.corrcoef(y_ios.ravel(), y_ref.ravel())[0, 1]) if np.std(y_ios) > 1e-8 and np.std(y_ref) > 1e-8 else 1.0
    c_flip = float(np.corrcoef(y_ios[::-1].ravel(), y_ref.ravel())[0, 1]) if np.std(y_ios) > 1e-8 and np.std(y_ref) > 1e-8 else 0.0

    # Robust midtone mask (unclipped, above noise floor)
    mid = (y_ref >= 0.02) & (y_ref <= 0.70) & (y_ios > 1e-4) & np.all(np.isfinite(ios_rec), axis=-1)
    if int(np.sum(mid)) < 16:
        mid = (y_ref > 1e-3) & (y_ios > 1e-4)

    ratios = y_ios[mid] / np.maximum(y_ref[mid], 1e-9)
    med_ratio = float(np.median(ratios)) if ratios.size else 1.0
    p10, p90 = np.percentile(ratios, [10, 90]) if ratios.size else (1.0, 1.0)
    trimmed = ratios[(ratios >= p10) & (ratios <= p90)]
    trimmed_ratio = float(np.mean(trimmed)) if trimmed.size else med_ratio
    ev_delta = float(np.log2(max(med_ratio, 1e-9)))

    # Exposure-matched iOS array (scale iOS down/up to LibRaw median midtone Y)
    match_scale = 1.0 / max(med_ratio, 1e-9)
    ios_matched = ios_rec * match_scale

    # Channel-wise white balance drift over unclipped midtones (R/G and B/G ratios)
    eps = 1e-6
    rg_ios = ios_rec[mid, 0] / np.maximum(ios_rec[mid, 1], eps)
    rg_ref = ref_rec[mid, 0] / np.maximum(ref_rec[mid, 1], eps)
    bg_ios = ios_rec[mid, 2] / np.maximum(ios_rec[mid, 1], eps)
    bg_ref = ref_rec[mid, 2] / np.maximum(ref_rec[mid, 1], eps)
    rg_ratio = float(np.median(rg_ios / np.maximum(rg_ref, eps))) if ratios.size else 1.0
    bg_ratio = float(np.median(bg_ios / np.maximum(bg_ref, eps))) if ratios.size else 1.0

    # Linear errors: raw vs exposure-matched
    diff_raw = np.abs(ios_rec - ref_rec)
    diff_matched = np.abs(ios_matched - ref_rec)
    rel_matched = diff_matched / np.maximum(np.abs(ref_rec), 0.01)

    # Oklab Delta-E on exposure-matched arrays
    lab_ios = _rec2020_to_oklab(ios_matched)
    lab_ref = _rec2020_to_oklab(ref_rec)
    de = np.linalg.norm(lab_ios - lab_ref, axis=-1)

    # Neutral preservation on low-chroma midtone pixels
    c_ref = np.hypot(lab_ref[..., 1], lab_ref[..., 2])
    neut_mask = mid & (c_ref < 0.025)
    if int(np.sum(neut_mask)) >= 8:
        da = lab_ios[neut_mask, 1] - lab_ref[neut_mask, 1]
        db = lab_ios[neut_mask, 2] - lab_ref[neut_mask, 2]
        dc = np.hypot(da, db)
        neutral_stats = {
            "pixel_count": int(np.sum(neut_mask)),
            "mean_oklab_chroma_drift": round(float(np.mean(dc)), 6),
            "p95_oklab_chroma_drift": round(float(np.percentile(dc, 95)), 6),
            "mean_da": round(float(np.mean(da)), 6),
            "mean_db": round(float(np.mean(db)), 6),
        }
    else:
        neutral_stats = {"pixel_count": int(np.sum(neut_mask)), "note": "Insufficient near-neutral midtone pixels."}

    # Highlight region comparison (Y_ref > 0.75)
    hl_mask = y_ref > 0.75
    hl_stats = {
        "highlight_pixel_count": int(np.sum(hl_mask)),
        "ios_above_one_pct": round(float(np.mean(np.any(ios_rec > 1.0, axis=-1)) * 100.0), 4),
        "libraw_above_one_pct": round(float(np.mean(np.any(ref_rec > 1.0, axis=-1)) * 100.0), 4),
        "ios_max_y": round(float(np.max(y_ios)), 4),
        "libraw_max_y": round(float(np.max(y_ref)), 4),
        "ios_bright_magenta_pct": round(_bright_magenta_fraction(ios_matched) * 100.0, 4),
        "libraw_bright_magenta_pct": round(_bright_magenta_fraction(ref_rec) * 100.0, 4),
        "matched_highlight_mean_oklab_de": round(float(np.mean(de[hl_mask])), 6) if np.any(hl_mask) else None,
    }

    return {
        "shape": list(ios_rec.shape),
        "orientation_sanity": {
            "direct_luma_corr": round(c_direct, 5),
            "vflip_luma_corr": round(c_flip, 5),
            "alignment_ok": bool(c_direct >= c_flip - 0.02),
        },
        "exposure_scaling": {
            "midtone_pixel_count": int(np.sum(mid)),
            "median_ratio_ios_over_libraw": round(med_ratio, 6),
            "trimmed_mean_ratio": round(trimmed_ratio, 6),
            "exposure_delta_ev": round(ev_delta, 4),
        },
        "white_balance_drift": {
            "rg_ratio_ios_over_libraw": round(rg_ratio, 6),
            "bg_ratio_ios_over_libraw": round(bg_ratio, 6),
            "rg_delta_stops": round(float(np.log2(max(rg_ratio, 1e-9))), 4),
            "bg_delta_stops": round(float(np.log2(max(bg_ratio, 1e-9))), 4),
        },
        "neutral_preservation": neutral_stats,
        "linear_error_raw": {
            "mae": round(float(np.mean(diff_raw)), 6),
            "rmse": round(float(np.sqrt(np.mean((ios_rec - ref_rec) ** 2))), 6),
            "p95_abs": round(float(np.percentile(diff_raw, 95)), 6),
            "max_abs": round(float(np.max(diff_raw)), 6),
        },
        "linear_error_exposure_matched": {
            "mae": round(float(np.mean(diff_matched)), 6),
            "rmse": round(float(np.sqrt(np.mean((ios_matched - ref_rec) ** 2))), 6),
            "p95_abs": round(float(np.percentile(diff_matched, 95)), 6),
            "max_abs": round(float(np.max(diff_matched)), 6),
            "median_relative": round(float(np.median(rel_matched[mid])), 6) if np.any(mid) else None,
        },
        "oklab_de_exposure_matched": {
            "mean": round(float(np.mean(de)), 6),
            "median": round(float(np.median(de)), 6),
            "p95": round(float(np.percentile(de, 95)), 6),
            "p99": round(float(np.percentile(de, 99)), 6),
        },
        "highlights": hl_stats,
    }


def _spatial_demosaic_metrics(ios_tile_rec: np.ndarray, ref_tile_rec: np.ndarray, match_scale: float) -> dict[str, float]:
    """Compare high-frequency edge & Laplacian energy on a 1:1 native 256x256 crop."""
    y_ios = (ios_tile_rec * match_scale @ Y_REC2020_64).astype(np.float32)
    y_ref = (ref_tile_rec @ Y_REC2020_64).astype(np.float32)

    lap_ios = cv2.Laplacian(y_ios, cv2.CV_32F, ksize=3)
    lap_ref = cv2.Laplacian(y_ref, cv2.CV_32F, ksize=3)
    gx_i, gy_i = cv2.Sobel(y_ios, cv2.CV_32F, 1, 0, ksize=3), cv2.Sobel(y_ios, cv2.CV_32F, 0, 1, ksize=3)
    gx_r, gy_r = cv2.Sobel(y_ref, cv2.CV_32F, 1, 0, ksize=3), cv2.Sobel(y_ref, cv2.CV_32F, 0, 1, ksize=3)
    grad_i = np.hypot(gx_i, gy_i)
    grad_r = np.hypot(gx_r, gy_r)

    sd_lap_r = float(np.std(lap_ref))
    sd_grad_r = float(np.mean(grad_r))
    corr_lap = float(np.corrcoef(lap_ios.ravel(), lap_ref.ravel())[0, 1]) if sd_lap_r > 1e-8 and np.std(lap_ios) > 1e-8 else 1.0

    return {
        "laplacian_sd_ratio_ios_over_libraw": round(float(np.std(lap_ios)) / max(sd_lap_r, 1e-9), 4),
        "sobel_mean_ratio_ios_over_libraw": round(float(np.mean(grad_i)) / max(sd_grad_r, 1e-9), 4),
        "high_freq_laplacian_corr": round(corr_lap, 5),
    }


def compare_ios_bundle_against_libraw(
    bundle_path: Path,
    dng_path: Path,
    *,
    strict_sha_match: bool = True,
    predecoded_ref_rec2020: np.ndarray | None = None,
) -> dict[str, Any]:
    """Run full comparison of an iOS qualification bundle against PureRAW-decoder-v2-r2."""
    dng_path = Path(dng_path)
    dng_sha = hashlib.sha256(dng_path.read_bytes()).hexdigest() if dng_path.exists() else None

    with tempfile.TemporaryDirectory(prefix="pureraw_ios_cmp_") as tmp:
        root = _load_bundle_root(bundle_path, Path(tmp))
        manifest = json.loads((root / "qualification_manifest.json").read_text(encoding="utf-8"))

        bundle_sha = manifest["source"]["sha256"]
        sha_matches = (dng_sha == bundle_sha) if dng_sha is not None else False
        if strict_sha_match and not sha_matches:
            raise ValueError(
                f"Source DNG SHA-256 mismatch! Bundle recorded {bundle_sha}, supplied DNG has {dng_sha}."
            )

        if predecoded_ref_rec2020 is not None:
            sensor_rec2020 = np.asarray(predecoded_ref_rec2020, dtype=np.float32)
            libraw_diag: dict[str, Any] = {"policy_id": DECODER_POLICY_V2_R2.policy_id, "source": "synthetic_predecoded"}
        else:
            dec = decode_v2_dng(dng_path, source_sha256=dng_sha, policy=DECODER_POLICY_V2_R2)
            sensor_rec2020 = dec.linear_rec2020
            libraw_diag = dec.diagnostics_dict()

        sensor_rec2020_vig, vig_info = _apply_dng_fix_vignette_radial(sensor_rec2020, dng_path)
        oriented_cache: dict[int, np.ndarray] = {}
        oriented_vig_cache: dict[int, np.ndarray] = {}
        loaded_variant_lattices: dict[str, np.ndarray] = {}
        variant_reports: dict[str, Any] = {}
        vignette_matched_reports: dict[str, Any] = {}

        for v in manifest["variants"]:
            vid = v["spec"]["id"]
            if v.get("error"):
                variant_reports[vid] = {"error": v["error"]}
                continue

            ori = int(v.get("orientationApplied", 1))
            if ori not in oriented_cache:
                oriented_cache[ori] = apply_exif_orientation(sensor_rec2020, ori)
                if sensor_rec2020_vig is not None:
                    oriented_vig_cache[ori] = apply_exif_orientation(sensor_rec2020_vig, ori)
            ref_oriented = oriented_cache[ori]
            ref_h, ref_w = ref_oriented.shape[:2]
            ios_h, ios_w = int(v["outputHeight"]), int(v["outputWidth"])

            dim_match = (ref_h == ios_h) and (ref_w == ios_w)
            color_space = v["spec"]["colorSpace"]

            sample_metrics: dict[str, Any] = {}
            lat_scale = 1.0
            for desc in v["samples"]:
                sname = desc["name"]
                ios_raw = _read_sample_f32(root, desc)
                ios_rec = _to_linear_rec2020(ios_raw, color_space)
                ref_slice = _slice_libraw_matching(ref_oriented, desc)
                # Guard against minor 1-2px sensor border crop difference between Apple & LibRaw
                mh = min(ios_rec.shape[0], ref_slice.shape[0])
                mw = min(ios_rec.shape[1], ref_slice.shape[1])
                ios_crop = ios_rec[:mh, :mw, :]
                ref_crop = ref_slice[:mh, :mw, :]

                metrics = _compare_pair_rec2020(ios_crop, ref_crop)
                if sname == "strided_lattice":
                    loaded_variant_lattices[vid] = ios_crop
                    lat_scale = 1.0 / max(metrics["exposure_scaling"]["median_ratio_ios_over_libraw"], 1e-9)
                    metrics["strip_inversion_check"] = _detect_strip_band_inversion(
                        ios_crop, ref_oriented, ref_h, int(desc.get("strideY", 10))
                    )
                    if ori in oriented_vig_cache:
                        ref_vig_slice = _slice_libraw_matching(oriented_vig_cache[ori], desc)[:mh, :mw, :]
                        vignette_matched_reports[vid] = _compare_pair_rec2020(ios_crop, ref_vig_slice)
                elif sname == "tile_0_center":
                    metrics["spatial_demosaic"] = _spatial_demosaic_metrics(ios_crop, ref_crop, lat_scale)
                sample_metrics[sname] = metrics

            variant_reports[vid] = {
                "decoder_version": v["appliedSettings"]["decoderVersion"],
                "color_space": color_space,
                "precision": v["spec"]["precision"],
                "orientation_applied": ori,
                "dimensions_ios": [ios_w, ios_h],
                "dimensions_libraw": [ref_w, ref_h],
                "dimensions_exact_match": dim_match,
                "decode_duration_ms": v["decodeDurationMs"],
                "samples": sample_metrics,
            }

        # Direct Float16 vs Float32 quantization check
        f16_quant: dict[str, Any] | None = None
        if "pre9_neutral_linear_srgb_f32" in loaded_variant_lattices and "pre9_neutral_linear_srgb_f16" in loaded_variant_lattices:
            a32 = loaded_variant_lattices["pre9_neutral_linear_srgb_f32"]
            a16 = loaded_variant_lattices["pre9_neutral_linear_srgb_f16"]
            mh, mw = min(a32.shape[0], a16.shape[0]), min(a32.shape[1], a16.shape[1])
            d16 = np.abs(a16[:mh, :mw] - a32[:mh, :mw])
            y32 = a32[:mh, :mw] @ Y_REC2020_64
            sh = (y32 > 1e-4) & (y32 < 0.01)
            f16_quant = {
                "mae_linear_rec2020": round(float(np.mean(d16)), 7),
                "p99_abs_linear_rec2020": round(float(np.percentile(d16, 99)), 7),
                "max_abs_linear_rec2020": round(float(np.max(d16)), 7),
                "shadow_lt_001_median_rel_err": round(float(np.median(d16[sh] / np.maximum(np.abs(a32[:mh, :mw][sh]), 1e-5))), 6) if np.any(sh) else None,
            }

        # Direct Rec.2020 vs extendedLinearSRGB -> Rec.2020 consistency check
        space_consistency: dict[str, Any] | None = None
        if "pre9_neutral_linear_srgb_f32" in loaded_variant_lattices and "pre9_neutral_linear_rec2020_f32" in loaded_variant_lattices:
            a_srgb = loaded_variant_lattices["pre9_neutral_linear_srgb_f32"]
            a_2020 = loaded_variant_lattices["pre9_neutral_linear_rec2020_f32"]
            mh, mw = min(a_srgb.shape[0], a_2020.shape[0]), min(a_srgb.shape[1], a_2020.shape[1])
            ds = np.abs(a_2020[:mh, :mw] - a_srgb[:mh, :mw])
            space_consistency = {
                "mae_rec2020_direct_vs_srgb_matrix": round(float(np.mean(ds)), 7),
                "p99_abs": round(float(np.percentile(ds, 99)), 7),
                "max_abs": round(float(np.max(ds)), 7),
            }

        # BaselineExposure=0 delta check (proves whether CIRAWFilter applies DNG BaselineExposure automatically)
        be_delta_check: dict[str, Any] | None = None
        if "pre9_neutral_linear_rec2020_f32" in loaded_variant_lattices and "pre9_baseline_exp_zero_f32" in loaded_variant_lattices:
            a_def = loaded_variant_lattices["pre9_neutral_linear_rec2020_f32"] @ Y_REC2020_64
            a_zero = loaded_variant_lattices["pre9_baseline_exp_zero_f32"] @ Y_REC2020_64
            mh, mw = min(a_def.shape[0], a_zero.shape[0]), min(a_def.shape[1], a_zero.shape[1])
            m = (a_zero[:mh, :mw] > 0.02) & (a_def[:mh, :mw] > 0.02)
            if np.any(m):
                ev_be = float(np.log2(np.median(a_def[:mh, :mw][m] / a_zero[:mh, :mw][m])))
                be_delta_check = {
                    "measured_default_over_be0_ev": round(ev_be, 4),
                    "dng_baseline_exposure_tag_ev": manifest["source"].get("dngBaselineExposure"),
                }

        return {
            "comparison_schema": "PureRAW-iOS-vs-LibRaw-Comparison-v1",
            "source_dng_sha256_bundle": bundle_sha,
            "source_dng_sha256_local": dng_sha,
            "sha256_verified_match": sha_matches,
            "device": manifest["device"],
            "runtime_capabilities": manifest["runtimeCapabilities"],
            "libraw_reference": libraw_diag,
            "dng_fix_vignette_radial": vig_info,
            "variants": variant_reports,
            "variants_after_dng_fix_vignette_radial": vignette_matched_reports if vignette_matched_reports else None,
            "float16_quantization_vs_float32": f16_quant,
            "rec2020_direct_vs_srgb_matrix_consistency": space_consistency,
            "baseline_exposure_probe": be_delta_check,
            "normalization_policy_note": (
                "Systematic exposure and colour-space deltas are reported strictly as measurements. "
                "Do NOT adjust frozen G3.1 creative parameters to compensate for decoder differences. "
                "Any iOS decoder normalization factor requires verified multi-capture measurements across lenses."
            ),
        }


def render_comparison_markdown(report: dict[str, Any]) -> str:
    dev = report["device"]
    lines = [
        "# PureRAW iOS CIRAWFilter vs LibRaw v2-r2 Decoder Comparison Report",
        "",
        f"- **Device:** `{dev['machineIdentifier']}` ({dev['systemName']} {dev['systemVersion']})",
        f"- **Source DNG SHA-256 Match:** `{report['sha256_verified_match']}` (`{report['source_dng_sha256_bundle']}`)",
        f"- **Active Pre-RAW-9 Decoder:** `{report['runtime_capabilities']['activeDecoderVersion']}` (Default: `{report['runtime_capabilities']['defaultDecoderVersion']}`)",
        "",
        "## Variant Summary (Full-Frame Strided Lattice in Linear Rec.2020/D65)",
        "| Variant | Align OK | Exposure Δ (EV) | WB R/G Δ (EV) | WB B/G Δ (EV) | Matched MAE | Matched Oklab ΔE (Mean / P95) | iOS >1.0 % | Center Lap Ratio |",
        "| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |",
    ]
    for vid, v in report["variants"].items():
        if "error" in v:
            lines.append(f"| `{vid}` | ERR | — | — | — | — | — | — | {v['error']} |")
            continue
        lat = v["samples"].get("strided_lattice")
        ctr = v["samples"].get("tile_0_center", {})
        if not lat:
            continue
        lap = ctr.get("spatial_demosaic", {}).get("laplacian_sd_ratio_ios_over_libraw", "—")
        lines.append(
            f"| `{vid}` | {lat['orientation_sanity']['alignment_ok']} | "
            f"{lat['exposure_scaling']['exposure_delta_ev']:+.4f} | "
            f"{lat['white_balance_drift']['rg_delta_stops']:+.4f} | "
            f"{lat['white_balance_drift']['bg_delta_stops']:+.4f} | "
            f"{lat['linear_error_exposure_matched']['mae']:.5f} | "
            f"{lat['oklab_de_exposure_matched']['mean']:.5f} / {lat['oklab_de_exposure_matched']['p95']:.5f} | "
            f"{lat['highlights']['ios_above_one_pct']:.3f}% | {lap} |"
        )
    if report.get("float16_quantization_vs_float32"):
        q = report["float16_quantization_vs_float32"]
        lines.extend([
            "",
            "## Float16 (RGBAh) vs Float32 (RGBAf) Quantization",
            f"- MAE (Linear Rec.2020): `{q['mae_linear_rec2020']}` · P99: `{q['p99_abs_linear_rec2020']}` · Max: `{q['max_abs_linear_rec2020']}` · Deep-shadow (<0.01) median rel err: `{q['shadow_lt_001_median_rel_err']}`",
        ])
    if report.get("rec2020_direct_vs_srgb_matrix_consistency"):
        sc = report["rec2020_direct_vs_srgb_matrix_consistency"]
        lines.extend([
            "",
            "## Direct Linear Rec.2020 vs Extended Linear sRGB -> Rec.2020 Consistency",
            f"- MAE: `{sc['mae_rec2020_direct_vs_srgb_matrix']}` · P99: `{sc['p99_abs']}` · Max: `{sc['max_abs']}`",
        ])
    if report.get("baseline_exposure_probe"):
        bp = report["baseline_exposure_probe"]
        lines.extend([
            "",
            "## BaselineExposure On-Device Proof",
            f"- Measured default vs `baselineExposure=0`: **`{bp['measured_default_over_be0_ev']:+.4f} EV`** (DNG tag: `{bp['dng_baseline_exposure_tag_ev']}`)",
        ])
    lines.extend(["", f"> {report['normalization_policy_note']}", ""])
    return "\n".join(lines)
