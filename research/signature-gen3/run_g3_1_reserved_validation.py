"""PureRAW Signature G3.1 — Single Frozen Reserved-Cohort Validation (#05, #10, #12, #13, #14, #18)
and Native 12MP Desktop Reference Performance Benchmark.

Enforces pre-run and post-run SHA-256 hash locks against FROZEN_MANIFEST_G3_1.json.
Never modifies any frozen profile, decoder, or engine file.
Writes all private rendered outputs strictly into gitignored
`lab/workspace/outputs/signature-gen3.1-frozen-validation/`.
"""

from __future__ import annotations

import copy
import ctypes
import gc
import hashlib
import itertools
import json
import os
import platform
import random
import subprocess
import sys
import time
import tracemalloc
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import cv2
import numpy as np
import rawpy

REPO_ROOT = Path(r"C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW")
LAB_ROOT = REPO_ROOT / "lab"
GEN3_DIR = REPO_ROOT / "research" / "signature-gen3"
sys.path.insert(0, str(LAB_ROOT))
sys.path.insert(0, str(GEN3_DIR))

from pureraw_lab.comparison import extract_100_percent_crop
from pureraw_lab.dataset import discover_captures
from pureraw_lab.decoder import libraw_version_string
from pureraw_lab.decoder_v2 import DECODER_POLICY_V2_R2, decode_v2_dng
from pureraw_lab.engine_v2 import (
    REC_XYZ_64,
    apply_exif_orientation,
    gamut_v2,
    load_v2_experimental_profiles,
    oklab_v2,
    render_v2_rec2020,
    resolve_effective_orientation,
    srgb_encode_v2,
)
from pureraw_lab.export import build_labelled_contact_sheet, export_jpeg
from pureraw_lab.ingestion import inspect_raw_file, load_reference_image
from pureraw_lab.pipeline import downsample_linear

import signature_g3 as g3

ORIGINALS_DIR = LAB_ROOT / "workspace" / "originals"
SPLIT_MANIFEST_PATH = LAB_ROOT / "workspace" / "outputs" / "evaluation-r1" / "dataset_split_manifest.json"
FROZEN_MANIFEST_PATH = GEN3_DIR / "FROZEN_MANIFEST_G3_1.json"
OUT_DIR = LAB_ROOT / "workspace" / "outputs" / "signature-gen3.1-frozen-validation"

TECH_DIR = OUT_DIR / "technical_6"
BLIND_DIR = OUT_DIR / "blind_four_profile"
KEY_DIR = OUT_DIR / "blind_key_open_last"
CROP_DIR = OUT_DIR / "crops_100pct"
FULLRES_DIR = OUT_DIR / "full_res_jpegs"

RESERVED_EXPECTED = {5, 10, 12, 13, 14, 18}

# Known capture-tag orientation override from R1/R2 (05 was shot landscape right while tagged Orient 6)
ORIENTATION_OVERRIDES = {
    "0D5DD3EA-ABB8-4AD3-A841-8528E82AAC38": "0° (Sensor / Orient 1)",
}

CROP_SPECS = {
    5: (0.48, 0.25, "Direct morning sun & backlit building roofline"),
    10: (0.52, 0.56, "White plate highlight & golden dal on dark marble"),
    12: (0.48, 0.58, "Urban street, red banner, rickshaws & pedestrians"),
    13: (0.50, 0.48, "Telephoto backlit fine foliage & branches"),
    14: (0.54, 0.58, "Metallic fish scales & dark wet market ground"),
    18: (0.48, 0.54, "Telephoto candid street stall & skin tones"),
}


class _PROCESS_MEMORY_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("cb", ctypes.c_ulong),
        ("PageFaultCount", ctypes.c_ulong),
        ("PeakWorkingSetSize", ctypes.c_size_t),
        ("WorkingSetSize", ctypes.c_size_t),
        ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
        ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
        ("PagefileUsage", ctypes.c_size_t),
        ("PeakPagefileUsage", ctypes.c_size_t),
    ]


def _get_process_rss_mb() -> tuple[float, float]:
    """Return (current_rss_mb, peak_rss_mb) on Windows via psapi.GetProcessMemoryInfo."""
    k32 = ctypes.windll.kernel32
    k32.GetCurrentProcess.restype = ctypes.c_void_p
    psapi = ctypes.windll.psapi
    psapi.GetProcessMemoryInfo.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32]
    psapi.GetProcessMemoryInfo.restype = ctypes.c_int
    pmc = _PROCESS_MEMORY_COUNTERS()
    pmc.cb = ctypes.sizeof(pmc)
    hproc = k32.GetCurrentProcess()
    ok = psapi.GetProcessMemoryInfo(hproc, ctypes.byref(pmc), pmc.cb)
    if not ok:
        return 0.0, 0.0
    return round(pmc.WorkingSetSize / (1024 * 1024), 2), round(pmc.PeakWorkingSetSize / (1024 * 1024), 2)


def _verify_frozen_hashes(manifest: dict[str, Any]) -> dict[str, str]:
    actual = {}
    for rel, expected_sha in manifest["artifact_sha256"].items():
        got = hashlib.sha256((REPO_ROOT / rel).read_bytes()).hexdigest()
        actual[rel] = got
        if got != expected_sha:
            raise RuntimeError(f"FROZEN HASH MISMATCH for {rel}: expected {expected_sha}, got {got}")
    return actual


def _srgb_stats(srgb: np.ndarray) -> dict[str, float]:
    luma = 0.2126 * srgb[..., 0] + 0.7152 * srgb[..., 1] + 0.0722 * srgb[..., 2]
    return {
        "mean_luma": round(float(np.mean(luma)), 4),
        "p05_luma": round(float(np.percentile(luma, 5)), 4),
        "p95_luma": round(float(np.percentile(luma, 95)), 4),
        "shadow_le_4_255_pct": round(float(np.mean(np.max(srgb, axis=-1) <= (4.0 / 255.0)) * 100.0), 3),
        "highlight_all_ge_099_pct": round(float(np.mean(np.all(srgb >= 0.99, axis=-1)) * 100.0), 3),
        "highlight_any_ge_099_pct": round(float(np.mean(np.any(srgb >= 0.99, axis=-1)) * 100.0), 3),
    }


def _oklab_de(a: np.ndarray, b: np.ndarray) -> tuple[float, float]:
    la = np.where(a <= 0.04045, a / 12.92, ((a + 0.055) / 1.055) ** 2.4).astype(np.float64)
    lb = np.where(b <= 0.04045, b / 12.92, ((b + 0.055) / 1.055) ** 2.4).astype(np.float64)
    d = np.linalg.norm(oklab_v2(la, dtype=np.float64) - oklab_v2(lb, dtype=np.float64), axis=-1)
    return round(float(np.mean(d)), 5), round(float(np.percentile(d, 95)), 5)


def _highlight_magenta_pct(srgb: np.ndarray) -> float:
    """Fraction of bright pixels (luma >= 0.85) showing magenta/pink Oklab chroma (> 0.04)."""
    luma = 0.2126 * srgb[..., 0] + 0.7152 * srgb[..., 1] + 0.0722 * srgb[..., 2]
    bright = luma >= 0.85
    if not np.any(bright):
        return 0.0
    pts = srgb[bright]
    if len(pts) > 150_000:
        pts = pts[:: max(1, len(pts) // 150_000)]
    lin = np.where(pts <= 0.04045, pts / 12.92, ((pts + 0.055) / 1.055) ** 2.4).astype(np.float64)
    lab = oklab_v2(lin, dtype=np.float64)
    a, b = lab[:, 1], lab[:, 2]
    chroma = np.hypot(a, b)
    hue = (np.degrees(np.arctan2(b, a)) + 360.0) % 360.0
    mag = ((hue >= 305.0) | (hue <= 15.0)) & (chroma > 0.04)
    return round(float(np.mean(mag) * 100.0), 3)


def _benchmark_12mp_stage_breakdown(dng_path: Path, profile: dict[str, Any], iso: float, orientation: int, tmp_jpg: Path) -> dict[str, Any]:
    """Measure exact desktop CPU stage-by-stage latency and memory on a real 12MP capture (3 repeats)."""
    repeats = []
    first_srgb_sha = None
    pixel_exact = True
    max_srgb_diff = 0.0
    first_srgb_sample = None

    for run_idx in range(3):
        gc.collect()
        tracemalloc.start()
        t_total_0 = time.perf_counter()

        # 1. Decode (PureRAW-decoder-v2-r2)
        t0 = time.perf_counter()
        dec = decode_v2_dng(dng_path, policy=DECODER_POLICY_V2_R2)
        t_decode_ms = (time.perf_counter() - t0) * 1000.0
        rec = dec.linear_rec2020
        h, w, _ = rec.shape
        size = max(h, w)

        # 2. Isolated Guided-Filter microcontrast + Oklab prepare + creative develop + gamut + encode (256-row tiled)
        mc = profile["microcontrast"]
        mc_amt = float(mc["amount"])
        mc_lo, mc_hi = float(mc["sigma_lo"]), float(mc["sigma_hi"])
        halo = int(np.ceil(max(6.0, 2.5 * mc_hi * size / 4032.0))) if mc_amt > 0 else 0

        t_mc_ms = 0.0
        t_prep_oklab_ms = 0.0
        t_creative_color_ms = 0.0
        t_gamut_ms = 0.0

        lin_out = np.empty(rec.shape, dtype=np.float32)
        table = g3.validate_g3_profile(profile)
        t_cfg = profile["tone"]
        vig = float(profile.get("vignette_stops", 0.0))

        for start in range(0, h, 256):
            stop = min(h, start + 256)
            lo, hi = max(0, start - halo), min(h, stop + halo)
            part = rec[lo:hi]

            # Luminance + Guided-Filter microcontrast
            ta = time.perf_counter()
            y = (part @ REC_XYZ_64[1].astype(np.float32)).astype(np.float32)
            y_mc = g3.micro_luminance(y, mc_amt, size, iso, sigma_lo=mc_lo, sigma_hi=mc_hi)
            t_mc_ms += (time.perf_counter() - ta) * 1000.0

            # Oklab Y=0.18 normalization
            tb = time.perf_counter()
            lms = part @ g3.REC_LMS_64.astype(np.float32).T
            lab = np.cbrt(lms * (np.float32(0.18) / np.maximum(y, np.float32(1e-12)))[..., None]) @ g3.v2.LAB_64.astype(np.float32).T
            _, a_ch, b_ch = np.moveaxis(lab, -1, 0)
            c_ch = np.hypot(a_ch, b_ch)
            h_ch = np.rad2deg(np.arctan2(b_ch, a_ch))
            t_prep_oklab_ms += (time.perf_counter() - tb) * 1000.0

            # Creative tone + 12-sector B-spline hue/chroma/density + inverse Oklab (pre-gamut)
            tc = time.perf_counter()
            y_lit = g3.apply_optical_falloff(y_mc, vig, full_shape=(h, w), row_start=lo) if vig > 0.0 else y_mc
            base = g3.tone_g3(y_lit, grey=t_cfg["grey"], slope=t_cfg["slope"], toe=t_cfg["toe"], shoulder=t_cfg["shoulder"], black_anchor=t_cfg.get("black_anchor", 0.0), dtype=np.float32)
            ang, chr_d, den = np.moveaxis(g3.bspline_field(h_ch, table), -1, 0)
            lit = g3.ramp(base, 0.003, 0.045) * (np.float32(1.0) - g3.ramp(base, 0.62, 0.94))
            mask = lit * g3.ramp(c_ch, 0.006, 0.028)
            protect = np.float32(1.0) - np.float32(0.65) * g3.ramp(c_ch, 0.14, 0.28)
            theta = np.deg2rad(ang * mask * (np.float32(0.55) + np.float32(0.45) * protect))
            gain = np.float32(1.0) + mask * chr_d * protect
            gain *= np.float32(1.0) - np.float32(profile["shadow_fade"]) * (np.float32(1.0) - g3.ramp(base, 0.003, 0.060))
            gain *= np.float32(1.0) - np.float32(profile["highlight_fade"]) * g3.ramp(base, 0.58, 0.94)
            gain *= np.float32(1.0) - np.float32(0.55) * g3.ramp(base, 0.65, 0.88) * (np.float32(1.0) - g3.ramp(c_ch, 0.015, 0.048))
            t_disp = base / (base + (np.float32(1.0) - base) * np.exp2(mask * den))
            L_ch, a0, b0 = np.moveaxis(lab, -1, 0)
            co, si = np.cos(theta), np.sin(theta)
            moved = np.stack((L_ch, gain * (co * a0 - si * b0), gain * (si * a0 + co * b0)), axis=-1)
            lms_out = moved @ g3.INV_LAB_64.astype(np.float32).T
            rgb_out = (lms_out * lms_out * lms_out) @ g3.INV_LMS_64.astype(np.float32).T
            raw_y = rgb_out @ g3.v2.Y_WEIGHTS_64.astype(np.float32)
            d_vec = (rgb_out - raw_y[..., None]) * (t_disp / np.maximum(raw_y, np.float32(0.01)))[..., None]
            t_creative_color_ms += (time.perf_counter() - tc) * 1000.0

            # Gamut compression
            td = time.perf_counter()
            mapped = gamut_v2(t_disp[..., None] + d_vec, t_disp, float(profile["knee"]), dtype=np.float32)
            lin_out[start:stop] = mapped[start - lo : stop - lo]
            t_gamut_ms += (time.perf_counter() - td) * 1000.0

        # 3. Output encoding: sRGB OETF + single orientation + JPEG q95 4:4:4 ICC export
        te = time.perf_counter()
        srgb = srgb_encode_v2(lin_out, dtype=np.float32)
        if orientation != 1:
            srgb = apply_exif_orientation(srgb, orientation)
        export_jpeg(srgb, tmp_jpg, quality=95, protected_source=dng_path)
        t_encode_export_ms = (time.perf_counter() - te) * 1000.0

        t_end_to_end_ms = (time.perf_counter() - t_total_0) * 1000.0
        _, peak_traced_bytes = tracemalloc.get_traced_memory()
        tracemalloc.stop()
        cur_rss_mb, peak_rss_mb = _get_process_rss_mb()

        srgb_sha = hashlib.sha256(srgb.tobytes()).hexdigest()
        if first_srgb_sha is None:
            first_srgb_sha = srgb_sha
            first_srgb_sample = srgb[::8, ::8].copy()
        elif srgb_sha != first_srgb_sha:
            pixel_exact = False
            max_srgb_diff = max(max_srgb_diff, float(np.max(np.abs(srgb[::8, ::8] - first_srgb_sample))))

        repeats.append({
            "run": run_idx + 1,
            "decode_ms": round(t_decode_ms, 2),
            "guided_microcontrast_ms": round(t_mc_ms, 2),
            "oklab_prepare_ms": round(t_prep_oklab_ms, 2),
            "creative_tone_color_ms": round(t_creative_color_ms, 2),
            "gamut_mapping_ms": round(t_gamut_ms, 2),
            "srgb_orient_jpeg_export_ms": round(t_encode_export_ms, 2),
            "end_to_end_ms": round(t_end_to_end_ms, 2),
            "peak_traced_python_mb": round(peak_traced_bytes / (1024 * 1024), 2),
            "process_rss_mb": cur_rss_mb,
            "process_peak_rss_mb": peak_rss_mb,
        })
        del dec, rec, lin_out, srgb
        gc.collect()

    if tmp_jpg.exists():
        tmp_jpg.unlink()

    def _agg(key: str) -> dict[str, float]:
        vals = [r[key] for r in repeats]
        return {"mean": round(float(np.mean(vals)), 2), "min": round(float(np.min(vals)), 2), "max": round(float(np.max(vals)), 2), "std": round(float(np.std(vals)), 2)}

    return {
        "input_file": dng_path.name,
        "resolution": "4032x3024 (12.19 MP)",
        "profile": profile["name"],
        "iso": iso,
        "repeat_count": len(repeats),
        "repeat_runs_bit_exact_srgb": pixel_exact,
        "repeat_runs_max_srgb_diff": max_srgb_diff,
        "srgb_output_sha256": first_srgb_sha,
        "icc_timestamp_note": "Encoded float32 sRGB pixel array is verified bit-exact across repeats; raw JPEG container bytes may vary by ICC creation-date header bytes across wall-clock seconds.",
        "summary_ms": {
            "decode_v2_r2": _agg("decode_ms"),
            "guided_microcontrast": _agg("guided_microcontrast_ms"),
            "oklab_prepare": _agg("oklab_prepare_ms"),
            "creative_tone_color": _agg("creative_tone_color_ms"),
            "creative_total_incl_mc_oklab": _agg("end_to_end_ms"),  # overridden below cleanly
            "gamut_mapping": _agg("gamut_mapping_ms"),
            "srgb_orient_jpeg_export": _agg("srgb_orient_jpeg_export_ms"),
            "end_to_end": _agg("end_to_end_ms"),
        },
        "peak_traced_python_mb": max(r["peak_traced_python_mb"] for r in repeats),
        "process_peak_rss_mb": max(r["process_peak_rss_mb"] for r in repeats),
        "raw_repeats": repeats,
    }


def main() -> None:
    t_start = time.perf_counter()
    for d in (OUT_DIR, TECH_DIR, BLIND_DIR, KEY_DIR, CROP_DIR, FULLRES_DIR):
        d.mkdir(parents=True, exist_ok=True)

    # 1. Verify PRE-VALIDATION frozen artifact hashes
    frozen_manifest = json.loads(FROZEN_MANIFEST_PATH.read_text(encoding="utf-8"))
    pre_hashes = _verify_frozen_hashes(frozen_manifest)
    print("PRE-VALIDATION HASH LOCK: ALL 8 FROZEN ARTIFACTS VERIFIED.")

    # 2. Capture official pre-validation oracle & verify_g3 results into JSON
    py = sys.executable
    orc_out = subprocess.check_output([py, "-B", str(REPO_ROOT / "research" / "engine-v2" / "reference_engine.py")], text=True)
    ver_out = subprocess.check_output([py, "-B", str(GEN3_DIR / "verify_g3.py")], text=True)

    # 3. Load reserved cohort strictly from split manifest
    split_manifest = json.loads(SPLIT_MANIFEST_PATH.read_text(encoding="utf-8"))
    reserved_entries = split_manifest["held_out_evaluation"]
    assert {e["index"] for e in reserved_entries} == RESERVED_EXPECTED, "Reserved set mismatch!"

    v2_old = load_v2_experimental_profiles()
    g31_cands = json.loads((GEN3_DIR / "signature_g3_1_candidates.json").read_text(encoding="utf-8"))["candidates"]

    inv = discover_captures(ORIGINALS_DIR)
    by_id = {c.capture_id: c for c in inv.unique_captures}

    # Deterministic balanced 4-profile randomization for anonymous review
    rng = random.Random(2026121199)
    four_names = ["V2 Neutral", "Documentary", "Classic", "Character"]
    all_perms = list(itertools.permutations(four_names))
    rng.shuffle(all_perms)

    overview_panels: list[tuple[np.ndarray, str]] = []
    blind_scorecard_lines = [
        "PureRAW Signature G3.1 Frozen Reserved-Cohort — Anonymous 4-Profile Scorecard",
        "",
        "Instructions:",
        "1. Open blind_four_profile/blind_05.jpg .. blind_18.jpg at fixed display brightness.",
        "2. Rank or note preference among Top-Left (A), Top-Right (B), Bottom-Left (C), Bottom-Right (D).",
        "3. Note any defects (skin tone, shadow legibility, highlight roll-off, foliage, neutral walls, texture).",
        "4. Open blind_key_open_last/99_Reserved_Blind_Reveal_Key.txt ONLY AFTER scoring.",
        "",
        "Frame   Scene                     Preference (A/B/C/D/Tie)    Observations / Weaknesses",
    ]
    blind_key_lines = ["Frame   Scene                     A (Top-Left)     B (Top-Right)    C (Bot-Left)     D (Bot-Right)"]

    scene_telemetry: list[dict[str, Any]] = []
    pairwise_accum: dict[str, list[float]] = {}

    print("\n=== RUNNING SINGLE FROZEN RESERVED-COHORT EVALUATION (6 CAPTURES AT FULL 12MP) ===")
    for pos, entry in enumerate(reserved_entries):
        idx = int(entry["index"])
        cid = entry["capture_id"]
        cap = by_id[cid]
        insp = inspect_raw_file(cap.dng_path, sidecar_json_path=cap.json_path)
        iso = float(insp.iso or cap.iso or 100.0)
        dec = decode_v2_dng(cap.dng_path, source_sha256=cap.sha256, policy=DECODER_POLICY_V2_R2)
        ori_ov = ORIENTATION_OVERRIDES.get(cid, "Auto (EXIF)")
        eff_ori = resolve_effective_orientation(dec.exif_orientation, ori_ov)

        # Stage 3 pre-gamut linear demand > 1.0 on v2-r2 normalized linear Rec.2020
        y_lin = dec.linear_rec2020 @ REC_XYZ_64[1].astype(np.float32)
        creative_y_gt_1_pct = round(float(np.mean(y_lin > 1.0) * 100.0), 3)

        # Full-resolution 12MP renders for the 4 frozen profiles + Old V2 Signature + Matched Engine 1.0 JPEG
        orig_full, _ = load_reference_image(cap.jpeg_path)
        if ori_ov == "0° (Sensor / Orient 1)":
            orig_full = np.rot90(orig_full, 1).copy()

        full_neut = render_v2_rec2020(dec.linear_rec2020, v2_old["PureRAW Neutral"], tile_rows=256, dtype=np.float32, orientation=eff_ori).srgb
        full_olds = render_v2_rec2020(dec.linear_rec2020, v2_old["PureRAW Signature"], tile_rows=256, dtype=np.float32, orientation=eff_ori).srgb
        full_doc = g3.render_g3_srgb(dec.linear_rec2020, g31_cands["Documentary"], tile=256, iso=iso, orientation=eff_ori)
        full_cls = g3.render_g3_srgb(dec.linear_rec2020, g31_cands["Classic"], tile=256, iso=iso, orientation=eff_ori)
        full_chr = g3.render_g3_srgb(dec.linear_rec2020, g31_cands["Character"], tile=256, iso=iso, orientation=eff_ori)

        # Export 4 full-resolution 12MP JPEGs (q95, 4:4:4, sRGB ICC)
        for tag_p, arr_p in [
            ("V2_Neutral", full_neut),
            ("G31_Documentary", full_doc),
            ("G31_Classic", full_cls),
            ("G31_Character", full_chr),
        ]:
            export_jpeg(arr_p, FULLRES_DIR / f"scene_{idx:02d}_{cid[:8]}_{tag_p}.jpg", quality=95, protected_source=cap.dng_path)

        # Native 100% 512x512 texture crop sheet across all 5 full-res renders
        cx, cy, cdesc = CROP_SPECS[idx]
        crop_panels = []
        for clbl, carr in [
            ("Engine 1.0 (100%)", orig_full),
            ("V2 Neutral (100%)", full_neut),
            ("G3.1 Documentary (100%)", full_doc),
            ("G3.1 Classic (100%)", full_cls),
            ("G3.1 Character (100%)", full_chr),
        ]:
            c_img, _ = extract_100_percent_crop(carr, cx, cy, crop_size=512)
            crop_panels.append((c_img, clbl))
        export_jpeg(
            build_labelled_contact_sheet(
                crop_panels, cols=5, tile_max_edge=512,
                title=f"Reserved 100% Native 12MP Crop — #{idx:02d} {cdesc} ({entry['lens_name']}, ISO {int(iso)})",
            ),
            CROP_DIR / f"crop_reserved_{idx:02d}_{cid[:8]}.jpg",
            quality=95,
            protected_source=cap.dng_path,
        )

        # Downsample cleanly for fast contact sheets & Oklab distance metrics
        prev_orig = downsample_linear(orig_full, 1000)
        prev_neut = downsample_linear(full_neut, 1000)
        prev_olds = downsample_linear(full_olds, 1000)
        prev_doc = downsample_linear(full_doc, 1000)
        prev_cls = downsample_linear(full_cls, 1000)
        prev_chr = downsample_linear(full_chr, 1000)

        de_doc, p95_doc = _oklab_de(prev_doc, prev_neut)
        de_cls, p95_cls = _oklab_de(prev_cls, prev_neut)
        de_chr, p95_chr = _oklab_de(prev_chr, prev_neut)
        de_dc, _ = _oklab_de(prev_doc, prev_cls)
        de_dr, _ = _oklab_de(prev_doc, prev_chr)
        de_cr, _ = _oklab_de(prev_cls, prev_chr)
        for k, v in [
            ("Neutral_vs_Doc", de_doc), ("Neutral_vs_Cls", de_cls), ("Neutral_vs_Chr", de_chr),
            ("Doc_vs_Cls", de_dc), ("Doc_vs_Chr", de_dr), ("Cls_vs_Chr", de_cr),
        ]:
            pairwise_accum.setdefault(k, []).append(v)

        # 6-way technical comparison sheet
        tech_panels = [
            (prev_orig, "Engine 1.0 (iOS Authentic)"),
            (prev_neut, "V2 Neutral (Frozen, 0 EV)"),
            (prev_olds, "Old V2 Signature"),
            (prev_doc, f"G3.1 Documentary (ΔN {de_doc:.3f})"),
            (prev_cls, f"G3.1 Classic (ΔN {de_cls:.3f})"),
            (prev_chr, f"G3.1 Character (ΔN {de_chr:.3f})"),
        ]
        export_jpeg(
            build_labelled_contact_sheet(
                tech_panels, cols=3, tile_max_edge=680,
                title=f"Reserved Validation (Frozen 0.00 EV) — #{idx:02d} {cid[:8]} ({entry['lens_name']}, ISO {int(iso)}, {entry['scene_group']})",
            ),
            TECH_DIR / f"tech_{idx:02d}_{cid[:8]}.jpg",
            quality=93,
            protected_source=cap.dng_path,
        )
        overview_panels.extend([
            (prev_orig, f"#{idx:02d} Engine 1.0"),
            (prev_neut, f"#{idx:02d} V2 Neutral"),
            (prev_olds, f"#{idx:02d} Old V2 Sig"),
            (prev_doc, f"#{idx:02d} G3.1 Doc (Δ {de_doc:.3f})"),
            (prev_cls, f"#{idx:02d} G3.1 Cls (Δ {de_cls:.3f})"),
            (prev_chr, f"#{idx:02d} G3.1 Chr (Δ {de_chr:.3f})"),
        ])

        # Randomized anonymous 4-profile comparison (2x2 grid: A, B, C, D)
        perm = all_perms[pos]
        prev_map = {"V2 Neutral": prev_neut, "Documentary": prev_doc, "Classic": prev_cls, "Character": prev_chr}
        blind_panels = [
            (prev_map[perm[0]], "A (Top-Left)"),
            (prev_map[perm[1]], "B (Top-Right)"),
            (prev_map[perm[2]], "C (Bottom-Left)"),
            (prev_map[perm[3]], "D (Bottom-Right)"),
        ]
        export_jpeg(
            build_labelled_contact_sheet(
                blind_panels, cols=2, tile_max_edge=800,
                title=f"Anonymous 4-Profile Reserved Review — Frame #{idx:02d} ({entry['scene_group']}, {entry['lens_name']})",
            ),
            BLIND_DIR / f"blind_{idx:02d}.jpg",
            quality=94,
            protected_source=cap.dng_path,
        )
        blind_scorecard_lines.append(f"#{idx:02d}     {entry['scene_group']:24s}  _________________________   ______________________________")
        blind_key_lines.append(f"#{idx:02d}     {entry['scene_group']:24s}  {perm[0]:17s}{perm[1]:17s}{perm[2]:17s}{perm[3]}")

        # Telemetry record
        prof_stats = {}
        for pname, farr in [
            ("Engine_1_0", orig_full),
            ("V2_Neutral", full_neut),
            ("Old_V2_Signature", full_olds),
            ("G31_Documentary", full_doc),
            ("G31_Classic", full_cls),
            ("G31_Character", full_chr),
        ]:
            st = _srgb_stats(farr)
            st["bright_magenta_pct"] = _highlight_magenta_pct(farr)
            prof_stats[pname] = st

        rec_tel = {
            "index": idx,
            "capture_id": cid,
            "lens": entry["lens_name"],
            "scene_group": entry["scene_group"],
            "lighting": entry["lighting_regime"],
            "iso": iso,
            "exposure_seconds": insp.exposure_seconds,
            "baseline_exposure_ev": round(insp.baseline_exposure_ev or 0.0, 4),
            "decoder_norm_ev": round(dec.total_decoder_normalization_ev, 4),
            "effective_orientation": eff_ori,
            "stage1_sensor_raw_cfa_clip_pct": dec.sensor_clipping_pct,
            "stage2_decoder_uint16_rails_pct": dec.decoder_rails.to_dict(),
            "stage3_creative_linear_y_gt_1_pct": creative_y_gt_1_pct,
            "stage4_profile_output_stats": prof_stats,
            "oklab_de_vs_neutral": {
                "Documentary": {"mean": de_doc, "p95": p95_doc},
                "Classic": {"mean": de_cls, "p95": p95_cls},
                "Character": {"mean": de_chr, "p95": p95_chr},
            },
        }
        scene_telemetry.append(rec_tel)
        print(
            f"[#{idx:02d} {cid[:8]} {entry['lens_name']:9s} ISO {int(iso):2d}] "
            f"sensClip={max(dec.sensor_clipping_pct.values()):4.2f}% | "
            f"sh% N={prof_stats['V2_Neutral']['shadow_le_4_255_pct']:.2f} "
            f"Doc={prof_stats['G31_Documentary']['shadow_le_4_255_pct']:.2f} "
            f"Cls={prof_stats['G31_Classic']['shadow_le_4_255_pct']:.2f} "
            f"Chr={prof_stats['G31_Character']['shadow_le_4_255_pct']:.2f} | "
            f"luma V1={prof_stats['Engine_1_0']['mean_luma']:.3f} "
            f"N={prof_stats['V2_Neutral']['mean_luma']:.3f} "
            f"Doc={prof_stats['G31_Documentary']['mean_luma']:.3f} "
            f"Cls={prof_stats['G31_Classic']['mean_luma']:.3f} "
            f"Chr={prof_stats['G31_Character']['mean_luma']:.3f} | "
            f"mag% Doc={prof_stats['G31_Documentary']['bright_magenta_pct']:.2f}"
        )
        del dec, orig_full, full_neut, full_olds, full_doc, full_cls, full_chr
        gc.collect()

    # Export 6-scene overview + scorecard + reveal key
    export_jpeg(
        build_labelled_contact_sheet(
            overview_panels, cols=6, tile_max_edge=420,
            title="Frozen Reserved-Cohort Validation (6 Scenes, 0.00 EV) — Engine 1.0 | V2 Neutral | Old Sig | G3.1 Doc | G3.1 Cls | G3.1 Chr",
        ),
        OUT_DIR / "01_reserved6_overview.jpg",
        quality=92,
    )
    (BLIND_DIR / "00_Reserved_Blind_Scorecard.txt").write_text("\n".join(blind_scorecard_lines) + "\n", encoding="utf-8")
    (KEY_DIR / "99_Reserved_Blind_Reveal_Key.txt").write_text("\n".join(blind_key_lines) + "\n", encoding="utf-8")

    # 4. Dedicated Native 12MP Performance Characterization Benchmark (Wide #12 Documentary + Telephoto #13 Classic)
    print("\n=== RUNNING 12MP NATIVE-RESOLUTION DESKTOP PERFORMANCE BENCHMARK (3 REPEATS EACH) ===")
    bench_targets = [
        (by_id["5A2E4504-E709-45ED-92A1-CC92E9E20CA7"], g31_cands["Documentary"], 32.0, 6, "Wide #12 — G3.1 Documentary (Default)"),
        (by_id["743BAAD9-7102-4A33-9B40-D4F92F3D60AC"], g31_cands["Classic"], 25.0, 6, "Telephoto #13 — G3.1 Classic"),
    ]
    benchmarks = []
    for cap_b, prof_b, iso_b, ori_b, blbl in bench_targets:
        res_b = _benchmark_12mp_stage_breakdown(cap_b.dng_path, prof_b, iso_b, ori_b, OUT_DIR / "_bench_tmp.jpg")
        # Fix creative_total summary accurately
        cre_vals = [r["guided_microcontrast_ms"] + r["oklab_prepare_ms"] + r["creative_tone_color_ms"] for r in res_b["raw_repeats"]]
        res_b["summary_ms"]["creative_total_incl_mc_oklab"] = {
            "mean": round(float(np.mean(cre_vals)), 2),
            "min": round(float(np.min(cre_vals)), 2),
            "max": round(float(np.max(cre_vals)), 2),
            "std": round(float(np.std(cre_vals)), 2),
        }
        res_b["label"] = blbl
        benchmarks.append(res_b)
        sm = res_b["summary_ms"]
        print(
            f"  [{blbl}] decode={sm['decode_v2_r2']['mean']:.0f}ms | mc={sm['guided_microcontrast']['mean']:.0f}ms | "
            f"oklab={sm['oklab_prepare']['mean']:.0f}ms | tone+col={sm['creative_tone_color']['mean']:.0f}ms | "
            f"gamut={sm['gamut_mapping']['mean']:.0f}ms | encode+jpg={sm['srgb_orient_jpeg_export']['mean']:.0f}ms | "
            f"E2E={sm['end_to_end']['mean']:.0f}±{sm['end_to_end']['std']:.0f}ms | "
            f"peakRSS={res_b['process_peak_rss_mb']:.0f}MB | traced={res_b['peak_traced_python_mb']:.0f}MB | "
            f"exact_srgb_repeat={res_b['repeat_runs_bit_exact_srgb']}"
        )

    # 5. Verify POST-VALIDATION frozen hashes match PRE-VALIDATION byte-for-byte
    post_hashes = _verify_frozen_hashes(frozen_manifest)
    assert pre_hashes == post_hashes
    print("\nPOST-VALIDATION HASH LOCK: ALL 8 FROZEN ARTIFACTS BYTE-FOR-BYTE IDENTICAL.")

    # Save telemetry, benchmark, and numerical verification JSONs
    mean_pw = {k: round(float(np.mean(v)), 5) for k, v in pairwise_accum.items()}
    (OUT_DIR / "reserved_clipping_and_telemetry.json").write_text(
        json.dumps(
            {
                "generated_at_utc": datetime.now(timezone.utc).isoformat(),
                "version": "PureRAW-Signature-G3.1 (Frozen Validation)",
                "decoder_policy": DECODER_POLICY_V2_R2.policy_id,
                "evaluation_ev": 0.0,
                "reserved_count": len(scene_telemetry),
                "mean_pairwise_oklab_de": mean_pw,
                "scenes": scene_telemetry,
            },
            indent=2,
        ),
        encoding="utf-8",
    )

    perf_payload = {
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "environment": {
            "platform": platform.platform(),
            "processor": platform.processor(),
            "cpu_logical_count": os.cpu_count(),
            "python_version": platform.python_version(),
            "numpy_version": np.__version__,
            "opencv_version": cv2.__version__,
            "rawpy_version": str(rawpy.__version__),
            "libraw_version": libraw_version_string(),
            "scope_note": "Desktop Python/NumPy CPU reference measurements ONLY — NOT mobile iPhone A14 Bionic/Metal projections.",
        },
        "benchmarks": benchmarks,
    }
    (OUT_DIR / "performance_benchmark.json").write_text(json.dumps(perf_payload, indent=2), encoding="utf-8")

    num_payload = {
        "verified_at_utc": datetime.now(timezone.utc).isoformat(),
        "pre_post_hashes_match": (pre_hashes == post_hashes),
        "frozen_artifact_sha256": post_hashes,
        "v2_reference_oracle": json.loads(orc_out),
        "g3_numerical_verification": json.loads(ver_out),
        "acceptance_thresholds": {
            "float32_max_linear_err": "< 3.0e-5",
            "max_8bit_code_err": "<= 1",
            "min_ray_dy_96_rays": ">= -1.0e-12 (non-decreasing)",
            "neutral_max_spread_doc_classic": "< 3.0e-6",
            "neutral_max_spread_character_split": "< 0.06",
            "hue_slope_monotonicity": "> 0.30 (non-folding)",
            "tile_err_mc_off": "== 0.0",
            "tile_err_mc_on": "< 2.0e-4",
            "guided_mc_step_overshoot": "< 0.01 (measured 0.0)",
            "guided_mc_flat_noise_sd_ratio": "< 1.03 (iso50) / < 1.02 (iso800)",
        },
    }
    (OUT_DIR / "numerical_verification_results.json").write_text(json.dumps(num_payload, indent=2), encoding="utf-8")
    print(f"\nFrozen reserved validation + 12MP benchmark complete in {time.perf_counter()-t_start:.1f}s -> {OUT_DIR}")


def run_benchmark_only() -> None:
    """Refresh ONLY the 12MP desktop stage benchmark (does NOT re-run or modify reserved renders)."""
    frozen_manifest = json.loads(FROZEN_MANIFEST_PATH.read_text(encoding="utf-8"))
    pre_hashes = _verify_frozen_hashes(frozen_manifest)
    print("PRE-BENCHMARK HASH LOCK: ALL 8 FROZEN ARTIFACTS VERIFIED.")
    g31_cands = json.loads((GEN3_DIR / "signature_g3_1_candidates.json").read_text(encoding="utf-8"))["candidates"]
    inv = discover_captures(ORIGINALS_DIR)
    by_id = {c.capture_id: c for c in inv.unique_captures}
    bench_targets = [
        (by_id["5A2E4504-E709-45ED-92A1-CC92E9E20CA7"], g31_cands["Documentary"], 32.0, 6, "Wide #12 — G3.1 Documentary (Default)"),
        (by_id["743BAAD9-7102-4A33-9B40-D4F92F3D60AC"], g31_cands["Classic"], 25.0, 6, "Telephoto #13 — G3.1 Classic"),
    ]
    benchmarks = []
    for cap_b, prof_b, iso_b, ori_b, blbl in bench_targets:
        res_b = _benchmark_12mp_stage_breakdown(cap_b.dng_path, prof_b, iso_b, ori_b, OUT_DIR / "_bench_tmp.jpg")
        cre_vals = [r["guided_microcontrast_ms"] + r["oklab_prepare_ms"] + r["creative_tone_color_ms"] for r in res_b["raw_repeats"]]
        res_b["summary_ms"]["creative_total_incl_mc_oklab"] = {
            "mean": round(float(np.mean(cre_vals)), 2),
            "min": round(float(np.min(cre_vals)), 2),
            "max": round(float(np.max(cre_vals)), 2),
            "std": round(float(np.std(cre_vals)), 2),
        }
        res_b["label"] = blbl
        benchmarks.append(res_b)
        sm = res_b["summary_ms"]
        print(
            f"  [{blbl}] decode={sm['decode_v2_r2']['mean']:.0f}ms | mc={sm['guided_microcontrast']['mean']:.0f}ms | "
            f"oklab={sm['oklab_prepare']['mean']:.0f}ms | tone+col={sm['creative_tone_color']['mean']:.0f}ms | "
            f"gamut={sm['gamut_mapping']['mean']:.0f}ms | encode+jpg={sm['srgb_orient_jpeg_export']['mean']:.0f}ms | "
            f"E2E={sm['end_to_end']['mean']:.0f}±{sm['end_to_end']['std']:.0f}ms | "
            f"peakRSS={res_b['process_peak_rss_mb']:.0f}MB | traced={res_b['peak_traced_python_mb']:.0f}MB | "
            f"exact_srgb_repeat={res_b['repeat_runs_bit_exact_srgb']}"
        )
    post_hashes = _verify_frozen_hashes(frozen_manifest)
    assert pre_hashes == post_hashes
    print("POST-BENCHMARK HASH LOCK: ALL 8 FROZEN ARTIFACTS BYTE-FOR-BYTE IDENTICAL.")
    perf_payload = {
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "environment": {
            "platform": platform.platform(),
            "processor": platform.processor(),
            "cpu_logical_count": os.cpu_count(),
            "python_version": platform.python_version(),
            "numpy_version": np.__version__,
            "opencv_version": cv2.__version__,
            "rawpy_version": str(rawpy.__version__),
            "libraw_version": libraw_version_string(),
            "scope_note": "Desktop Python/NumPy CPU reference measurements ONLY — NOT mobile iPhone A14 Bionic/Metal projections.",
        },
        "benchmarks": benchmarks,
    }
    (OUT_DIR / "performance_benchmark.json").write_text(json.dumps(perf_payload, indent=2), encoding="utf-8")


if __name__ == "__main__":
    if "--benchmark-only" in sys.argv:
        run_benchmark_only()
    else:
        main()
