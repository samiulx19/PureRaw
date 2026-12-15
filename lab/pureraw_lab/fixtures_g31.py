"""Deterministic portable cross-platform numerical parity fixture generator for PureRAW G3.1.

Produces raw little-endian IEEE-754 float32 (.bin) arrays + versioned `manifest.json`
for verifying future Swift / Metal / C++ implementations directly against the frozen
float64 reference oracle without relaxing any numerical acceptance thresholds.

All inputs are 100% synthetic (non-private) and safe for Git tracking.
"""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
from typing import Any

import numpy as np

from .engine_v2 import REC_XYZ_64, gamut_v2, load_v2_experimental_profiles, render_v2_rec2020, srgb_encode_v2
from .signature_g31 import (
    FROZEN_PROFILES_BY_ID,
    G31_ENGINE_VERSION,
    _load_frozen_g31_raw_candidates,
    _load_frozen_signature_g3_module,
    frozen_manifest_sha256,
    profile_parameters_sha256,
    verify_frozen_manifest,
)

FIXTURE_SCHEMA_VERSION = "PureRAW-G3.1-Parity-Fixtures-v1"
TARGET_PROFILE_IDS = (
    "pureraw.v2.neutral",
    "pureraw.g3_1.documentary",
    "pureraw.g3_1.classic",
    "pureraw.g3_1.character",
)

UNRELAXED_TOLERANCES: dict[str, Any] = {
    "float32_max_linear_abs_err": 3.0e-5,
    "max_8bit_srgb_code_err": 1,
    "min_luminance_ray_dy": -1.0e-12,
    "neutral_max_spread_neutral_doc_classic": 3.0e-6,
    "neutral_max_spread_character_split_tone": 0.06,
    "hue_monotonicity_min_slope": 0.30,
    "tile_vs_fullframe_err_mc_off": 0.0,
    "tile_vs_fullframe_err_mc_on_with_halo": 2.0e-4,
    "guided_filter_step_overshoot_max": 0.01,
    "guided_filter_step_undershoot_max": 0.01,
    "guided_filter_flat_noise_sd_ratio_iso50_max": 1.03,
    "guided_filter_flat_noise_sd_ratio_iso800_max": 1.02,
}


def _write_f32_bin(path: Path, arr: np.ndarray) -> dict[str, Any]:
    path.parent.mkdir(parents=True, exist_ok=True)
    f32 = np.ascontiguousarray(arr, dtype="<f4")
    raw = f32.tobytes(order="C")
    path.write_bytes(raw)
    return {
        "file": path.name,
        "dtype": "ieee754_float32",
        "byte_order": "little",
        "layout": "row_major_C",
        "shape": list(f32.shape),
        "byte_length": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
        "min": round(float(np.min(f32)), 7),
        "max": round(float(np.max(f32)), 7),
    }


def _eval_g31_pointwise_stages_64(rgb_rec2020_64: np.ndarray, raw_profile: dict[str, Any]) -> dict[str, np.ndarray]:
    """Compute exact float64 intermediate & final pointwise stages matching frozen signature_g3.py."""
    g3 = _load_frozen_signature_g3_module()
    table = g3.validate_g3_profile(raw_profile)
    t_cfg = raw_profile["tone"]

    x = np.asarray(rgb_rec2020_64, dtype=np.float64)
    y = x @ REC_XYZ_64[1]
    lms = x @ g3.REC_LMS_64.T
    y_safe = np.maximum(y, 1e-12)
    lab = np.cbrt(lms * (0.18 / y_safe)[..., None]) @ g3.v2.LAB_64.T
    L_ch, a_ch, b_ch = np.moveaxis(lab, -1, 0)
    c_ch = np.hypot(a_ch, b_ch)
    h_ch = np.rad2deg(np.arctan2(b_ch, a_ch))

    base = g3.tone_g3(
        y,
        grey=t_cfg["grey"],
        slope=t_cfg["slope"],
        toe=t_cfg["toe"],
        shoulder=t_cfg["shoulder"],
        black_anchor=t_cfg.get("black_anchor", 0.0),
        dtype=np.float64,
    )
    bspline = g3.bspline_field(h_ch, table).astype(np.float64)
    ang, chr_d, den = np.moveaxis(bspline, -1, 0)

    lit = g3.ramp(base, 0.003, 0.045) * (1.0 - g3.ramp(base, 0.62, 0.94))
    mask = lit * g3.ramp(c_ch, 0.006, 0.028)
    protect = 1.0 - 0.65 * g3.ramp(c_ch, 0.14, 0.28)
    theta = np.deg2rad(ang * mask * (0.55 + 0.45 * protect))

    gain = 1.0 + mask * chr_d * protect
    gain *= 1.0 - float(raw_profile["shadow_fade"]) * (1.0 - g3.ramp(base, 0.003, 0.060))
    gain *= 1.0 - float(raw_profile["highlight_fade"]) * g3.ramp(base, 0.58, 0.94)
    gain *= 1.0 - 0.55 * g3.ramp(base, 0.65, 0.88) * (1.0 - g3.ramp(c_ch, 0.015, 0.048))

    t_disp = base / (base + (1.0 - base) * np.exp2(mask * den))
    co, si = np.cos(theta), np.sin(theta)
    a1 = gain * (co * a_ch - si * b_ch)
    b1 = gain * (si * a_ch + co * b_ch)

    st = raw_profile.get("split_tone", {})
    sh_a = float(st.get("shadow_a", 0.0))
    sh_b = float(st.get("shadow_b", 0.0))
    hi_a = float(st.get("highlight_a", 0.0))
    hi_b = float(st.get("highlight_b", 0.0))
    if any(abs(v) > 0.0 for v in (sh_a, sh_b, hi_a, hi_b)):
        w_sh = g3.ramp(t_disp, 0.004, 0.035) * (1.0 - g3.ramp(t_disp, 0.08, 0.28))
        w_hi = g3.ramp(t_disp, 0.24, 0.52) * (1.0 - g3.ramp(t_disp, 0.78, 0.97))
        a1 = a1 + w_sh * sh_a + w_hi * hi_a
        b1 = b1 + w_sh * sh_b + w_hi * hi_b

    moved = np.stack((L_ch, a1, b1), axis=-1)
    lms_out = moved @ g3.INV_LAB_64.T
    rgb_out = (lms_out * lms_out * lms_out) @ g3.INV_LMS_64.T
    raw_y = rgb_out @ g3.v2.Y_WEIGHTS_64
    d_vec = (rgb_out - raw_y[..., None]) * (t_disp / np.maximum(raw_y, 0.01))[..., None]
    pre_gamut = t_disp[..., None] + d_vec
    post_gamut = gamut_v2(pre_gamut, t_disp, float(raw_profile["knee"]), dtype=np.float64)
    srgb = srgb_encode_v2(post_gamut, dtype=np.float64)

    # Hard self-check: intermediate stage chain MUST agree bit-for-bit with frozen develop_g3 float64 oracle
    p_pw = json.loads(json.dumps(raw_profile))
    p_pw["microcontrast"]["amount"] = 0.0
    p_pw["vignette_stops"] = 0.0
    direct_64 = g3.develop_g3(g3.prepare_g3(x, dtype=np.float64, micro_amount=0.0), p_pw)
    oracle_diff = float(np.max(np.abs(post_gamut - direct_64)))
    assert oracle_diff <= 1e-15, f"Intermediate stage decomposition drifted from frozen develop_g3 by {oracle_diff}"

    return {
        "stage1_y_rec2020": y,
        "stage2_oklab_norm": lab,
        "stage3_tone_base": base,
        "stage3b_bspline_deg_chr_den": bspline,
        "stage4_pre_gamut_linear_srgb": pre_gamut,
        "stage5_post_gamut_linear_srgb": post_gamut,
        "stage6_srgb_encoded": srgb,
    }


def _eval_profile_pointwise_64(rgb_rec2020_64: np.ndarray, profile_id: str) -> dict[str, np.ndarray]:
    spec = FROZEN_PROFILES_BY_ID[profile_id]
    if spec.family == "g3_1":
        raw_profile = _load_frozen_g31_raw_candidates()[spec.source_key]
        return _eval_g31_pointwise_stages_64(rgb_rec2020_64, raw_profile)

    # V2 Neutral reference (float64 oracle via engine_v2)
    v2_rec = load_v2_experimental_profiles()[spec.source_key]
    orig_shape = rgb_rec2020_64.shape
    grid = np.asarray(rgb_rec2020_64, dtype=np.float64).reshape(-1, 1, 3)
    res = render_v2_rec2020(grid, v2_rec, tile_rows=grid.shape[0], dtype=np.float64, orientation=1, return_display_linear=True)
    return {
        "stage1_y_rec2020": (rgb_rec2020_64 @ REC_XYZ_64[1]),
        "stage5_post_gamut_linear_srgb": res.display_linear.reshape(orig_shape),
        "stage6_srgb_encoded": res.srgb.reshape(orig_shape),
    }


def generate_g31_parity_fixtures(output_dir: Path) -> dict[str, Any]:
    """Generate the complete portable cross-platform numerical parity fixture suite."""
    frozen_hashes = verify_frozen_manifest()
    g3 = _load_frozen_signature_g3_module()
    raw_cands = _load_frozen_g31_raw_candidates()
    v2_profs = load_v2_experimental_profiles()

    out_dir = Path(output_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    rng = np.random.default_rng(20261211)
    manifest: dict[str, Any] = {
        "schema_version": FIXTURE_SCHEMA_VERSION,
        "engine_version": G31_ENGINE_VERSION,
        "precision": "ieee754_float32 (expected values computed in float64 oracle, serialized little-endian float32)",
        "byte_order": "little",
        "layout": "row_major_C",
        "input_color_space": "Linear ITU-R BT.2020 D65 (decoder-relative, camera WB applied once)",
        "output_linear_color_space": "Display Linear sRGB IEC 61966-2-1 D65",
        "output_encoded_color_space": "sRGB IEC 61966-2-1 D65 (OETF encoded)",
        "orientation": 1,
        "frozen_manifest_sha256": frozen_manifest_sha256(),
        "frozen_artifact_sha256": frozen_hashes,
        "profile_parameters_sha256": {pid: profile_parameters_sha256(pid) for pid in TARGET_PROFILE_IDS},
        "tolerances": UNRELAXED_TOLERANCES,
        "suites": {},
    }

    # -------------------------------------------------------------------------
    # Suite 1: 8,192 high-dynamic-range Rec.2020 pixels + intermediate stages
    # (Plus dedicated signed-Rec.2020 subset for V2 Neutral & clamped G3.1 boundary)
    # -------------------------------------------------------------------------
    n_hdr = 8192
    log_y = rng.uniform(-7.0, 3.8, size=(n_hdr, 1))
    hdr_in = (2.0 ** log_y * rng.uniform(0.02, 1.85, size=(n_hdr, 3))).astype(np.float32)

    s1_meta: dict[str, Any] = {
        "description": "8,192 random high-dynamic-range linear Rec.2020/D65 pixels (0.0 .. ~25.0) with intermediate and final stages.",
        "input": _write_f32_bin(out_dir / "s1_random_hdr_8192_in_rec2020.bin", hdr_in),
        "profiles": {},
    }
    for pid in TARGET_PROFILE_IDS:
        tag = pid.split(".")[-1]
        stages = _eval_profile_pointwise_64(hdr_in.astype(np.float64), pid)
        prof_files = {}
        for st_name, st_arr in stages.items():
            prof_files[st_name] = _write_f32_bin(out_dir / f"s1_{tag}_{st_name}.bin", st_arr)
        if FROZEN_PROFILES_BY_ID[pid].family == "g3_1":
            p_no_mc = json.loads(json.dumps(raw_cands[FROZEN_PROFILES_BY_ID[pid].source_key]))
            p_no_mc["microcontrast"]["amount"] = 0.0
            p_no_mc["vignette_stops"] = 0.0
            prep32 = g3.prepare_g3(hdr_in.reshape(64, 128, 3), dtype=np.float32, micro_amount=0.0, iso=100.0)
            r32_pw = g3.develop_g3(prep32, p_no_mc, full_shape=(64, 128), row_start=0).reshape(n_hdr, 3)
            max_lin_err = float(np.max(np.abs(r32_pw.astype(np.float64) - stages["stage5_post_gamut_linear_srgb"])))
        else:
            r32_pw = render_v2_rec2020(hdr_in.reshape(64, 128, 3), v2_profs["PureRAW Neutral"], tile_rows=64, dtype=np.float32, return_display_linear=True).display_linear.reshape(n_hdr, 3)
            max_lin_err = float(np.max(np.abs(r32_pw.astype(np.float64) - stages["stage5_post_gamut_linear_srgb"])))
        assert max_lin_err < UNRELAXED_TOLERANCES["float32_max_linear_abs_err"], f"{pid} float32 err {max_lin_err}"
        s1_meta["profiles"][pid] = {
            "verified_python_float32_max_linear_err": max_lin_err,
            "outputs": prof_files,
        }
    manifest["suites"]["random_hdr_8192"] = s1_meta

    # -------------------------------------------------------------------------
    # Suite 2: Neutral-axis ramp (512 samples including exact 0.0 and 0.18)
    # -------------------------------------------------------------------------
    ramp_vals = np.concatenate([
        np.array([0.0, 1e-6, 0.18], dtype=np.float64),
        np.geomspace(1e-5, 16.0, 509, dtype=np.float64),
    ])
    ramp_vals = np.sort(ramp_vals).astype(np.float32)
    neutral_in = np.repeat(ramp_vals[:, None], 3, axis=1)
    s2_meta: dict[str, Any] = {
        "description": "512 neutral-axis (R=G=B) linear Rec.2020 samples including exact 0.0 and 0.18 middle grey.",
        "input": _write_f32_bin(out_dir / "s2_neutral_ramp_512_in_rec2020.bin", neutral_in),
        "profiles": {},
    }
    for pid in TARGET_PROFILE_IDS:
        tag = pid.split(".")[-1]
        stages = _eval_profile_pointwise_64(neutral_in.astype(np.float64), pid)
        lin = stages["stage5_post_gamut_linear_srgb"]
        spread = float(np.max(np.max(lin, axis=-1) - np.min(lin, axis=-1)))
        limit = (
            UNRELAXED_TOLERANCES["neutral_max_spread_character_split_tone"]
            if pid.endswith("character")
            else UNRELAXED_TOLERANCES["neutral_max_spread_neutral_doc_classic"]
        )
        assert spread < limit, f"{pid} neutral spread {spread} >= {limit}"
        s2_meta["profiles"][pid] = {
            "measured_max_channel_spread": spread,
            "linear_srgb": _write_f32_bin(out_dir / f"s2_{tag}_linear_srgb.bin", lin),
            "srgb": _write_f32_bin(out_dir / f"s2_{tag}_srgb.bin", stages["stage6_srgb_encoded"]),
        }
    manifest["suites"]["neutral_axis_ramp"] = s2_meta

    # -------------------------------------------------------------------------
    # Suite 3: 96 luminance rays × 64 levels (monotonicity verification)
    # -------------------------------------------------------------------------
    ray_dirs = rng.uniform(0.05, 1.0, size=(96, 3))
    ray_dirs = ray_dirs / (ray_dirs @ REC_XYZ_64[1])[:, None]
    scales = np.geomspace(1e-4, 12.0, 64, dtype=np.float64)
    rays_in = (ray_dirs[:, None, :] * scales[None, :, None]).astype(np.float32)
    s3_meta: dict[str, Any] = {
        "description": "96 chromaticity rays × 64 monotonically increasing luminance steps for ray luminance monotonicity checks.",
        "input": _write_f32_bin(out_dir / "s3_luminance_rays_96x64_in_rec2020.bin", rays_in),
        "profiles": {},
    }
    for pid in TARGET_PROFILE_IDS:
        tag = pid.split(".")[-1]
        stages = _eval_profile_pointwise_64(rays_in.astype(np.float64), pid)
        lin = stages["stage5_post_gamut_linear_srgb"]
        y_out = lin @ g3.v2.Y_WEIGHTS_64
        min_dy = float(np.min(np.diff(y_out, axis=1)))
        assert min_dy >= UNRELAXED_TOLERANCES["min_luminance_ray_dy"], f"{pid} min_dy={min_dy}"
        s3_meta["profiles"][pid] = {
            "measured_min_ray_dy": min_dy,
            "linear_srgb": _write_f32_bin(out_dir / f"s3_{tag}_linear_srgb.bin", lin),
            "srgb": _write_f32_bin(out_dir / f"s3_{tag}_srgb.bin", stages["stage6_srgb_encoded"]),
        }
    manifest["suites"]["luminance_rays_96"] = s3_meta

    # -------------------------------------------------------------------------
    # Suite 4: Hue boundary & 12-sector periodic B-spline continuity (720 samples @ 0.5 deg)
    # -------------------------------------------------------------------------
    angles = np.linspace(-180.0, 179.5, 720, dtype=np.float64)
    rad = np.deg2rad(angles)
    L_ref = np.full_like(angles, 0.5646)  # ~Y=0.18 in Oklab
    C_ref = np.full_like(angles, 0.085)
    lab_ring = np.stack([L_ref, C_ref * np.cos(rad), C_ref * np.sin(rad)], axis=-1)
    lms_ring = lab_ring @ g3.INV_LAB_64.T
    srgb_ring = (lms_ring ** 3) @ g3.INV_LMS_64.T
    rec_ring = np.linalg.solve(REC_XYZ_64, g3.v2.SRGB_XYZ_64 @ srgb_ring.T).T.astype(np.float32)

    s4_meta: dict[str, Any] = {
        "description": "720 hue samples (0.5 deg step crossing -180/+180 deg and all 12 30-deg B-spline knots) at Y~0.18.",
        "input": _write_f32_bin(out_dir / "s4_hue_ring_720_in_rec2020.bin", rec_ring),
        "profiles": {},
    }
    for pid in TARGET_PROFILE_IDS:
        tag = pid.split(".")[-1]
        stages = _eval_profile_pointwise_64(rec_ring.astype(np.float64), pid)
        entry: dict[str, Any] = {
            "linear_srgb": _write_f32_bin(out_dir / f"s4_{tag}_linear_srgb.bin", stages["stage5_post_gamut_linear_srgb"]),
            "srgb": _write_f32_bin(out_dir / f"s4_{tag}_srgb.bin", stages["stage6_srgb_encoded"]),
        }
        if "stage3b_bspline_deg_chr_den" in stages:
            entry["bspline_deg_chr_den"] = _write_f32_bin(
                out_dir / f"s4_{tag}_bspline_deg_chr_den.bin",
                stages["stage3b_bspline_deg_chr_den"],
            )
        s4_meta["profiles"][pid] = entry
    manifest["suites"]["hue_boundary_spline"] = s4_meta

    # -------------------------------------------------------------------------
    # Suite 5: Extreme signed & high-range Rec.2020 corner cases (256 samples)
    # -------------------------------------------------------------------------
    explicit_corners = np.array([
        [0.0, 0.0, 0.0],
        [-0.5, -0.5, -0.5],
        [-0.5, 0.18, 0.18],
        [0.18, -0.5, 0.18],
        [0.18, 0.18, -0.5],
        [1e-12, 1e-12, 1e-12],
        [0.18, 0.18, 0.18],
        [1.0, 0.0, 0.0],  # pure Rec.2020 red (outside sRGB)
        [0.0, 1.0, 0.0],  # pure Rec.2020 green (outside sRGB)
        [0.0, 0.0, 1.0],  # pure Rec.2020 blue (outside sRGB)
        [16.0, 0.0, 0.0],
        [0.0, 16.0, 0.0],
        [0.0, 0.0, 16.0],
        [16.0, 16.0, 16.0],
        [64.0, 64.0, 64.0],
        [64.0, 0.02, -0.2],
    ], dtype=np.float32)
    extra_ext = rng.uniform(-0.5, 32.0, size=(256 - len(explicit_corners), 3)).astype(np.float32)
    extreme_in = np.vstack([explicit_corners, extra_ext])
    s5_meta: dict[str, Any] = {
        "description": "256 extreme signed negatives (-0.5), zeros, 1e-12, pure Rec.2020 primaries, and +64.0 HDR inputs (V2 Neutral preserves signed Rec.2020 directly; G3.1 clamps negative Rec.2020 channels to 0.0 at its documented nonnegative decoder boundary).",
        "input": _write_f32_bin(out_dir / "s5_extreme_signed_hdr_256_in_rec2020.bin", extreme_in),
        "profiles": {},
    }
    for pid in TARGET_PROFILE_IDS:
        tag = pid.split(".")[-1]
        in_for_prof = extreme_in.astype(np.float64) if pid == "pureraw.v2.neutral" else np.maximum(extreme_in.astype(np.float64), 0.0)
        stages = _eval_profile_pointwise_64(in_for_prof, pid)
        assert np.all(np.isfinite(stages["stage5_post_gamut_linear_srgb"]))
        assert np.all(np.isfinite(stages["stage6_srgb_encoded"]))
        s5_meta["profiles"][pid] = {
            "negative_channel_policy": "signed_preserved" if pid == "pureraw.v2.neutral" else "clamped_to_zero_at_g3_1_input_boundary",
            "linear_srgb": _write_f32_bin(out_dir / f"s5_{tag}_linear_srgb.bin", stages["stage5_post_gamut_linear_srgb"]),
            "srgb": _write_f32_bin(out_dir / f"s5_{tag}_srgb.bin", stages["stage6_srgb_encoded"]),
        }
    manifest["suites"]["extreme_signed_hdr"] = s5_meta

    # -------------------------------------------------------------------------
    # Suite 6: Guided Filter synthetic step edge & flat-noise patches (128×128)
    # -------------------------------------------------------------------------
    edge_y = np.full((128, 128), 0.08, dtype=np.float32)
    edge_y[:, 64:] = 0.65
    edge_mc = g3.micro_luminance(edge_y, 0.22, 4032, 50.0, sigma_lo=2.0, sigma_hi=18.0)
    overshoot = float(max(0.0, np.max(edge_mc) - 0.65))
    undershoot = float(max(0.0, 0.08 - np.min(edge_mc)))
    assert overshoot == 0.0 and undershoot == 0.0

    noise50 = np.clip(0.18 + rng.normal(0.0, 0.004, size=(128, 128)), 0.01, 0.9).astype(np.float32)
    noise800 = np.clip(0.18 + rng.normal(0.0, 0.004, size=(128, 128)), 0.01, 0.9).astype(np.float32)
    noise50_mc = g3.micro_luminance(noise50, 0.22, 4032, 50.0, sigma_lo=2.0, sigma_hi=18.0)
    noise800_mc = g3.micro_luminance(noise800, 0.22, 4032, 800.0, sigma_lo=2.0, sigma_hi=18.0)
    sd_r50 = float(np.std(noise50_mc) / np.std(noise50))
    sd_r800 = float(np.std(noise800_mc) / np.std(noise800))
    assert sd_r50 < UNRELAXED_TOLERANCES["guided_filter_flat_noise_sd_ratio_iso50_max"]
    assert sd_r800 < UNRELAXED_TOLERANCES["guided_filter_flat_noise_sd_ratio_iso800_max"]

    manifest["suites"]["guided_filter_edge_and_noise"] = {
        "description": "128x128 synthetic step-edge and ISO 50/800 flat-noise luminance patches for Guided-Filter microcontrast parity (size=4032, amount=0.22, r_lo=2, r_hi=18).",
        "parameters": {"amount": 0.22, "reference_size": 4032, "sigma_lo": 2.0, "sigma_hi": 18.0},
        "measured_step_overshoot": overshoot,
        "measured_step_undershoot": undershoot,
        "measured_flat_noise_sd_ratio_iso50": round(sd_r50, 6),
        "measured_flat_noise_sd_ratio_iso800": round(sd_r800, 6),
        "step_edge_in_y": _write_f32_bin(out_dir / "s6_step_edge_128x128_in_y.bin", edge_y),
        "step_edge_out_y": _write_f32_bin(out_dir / "s6_step_edge_128x128_out_y.bin", edge_mc),
        "flat_noise_iso50_in_y": _write_f32_bin(out_dir / "s6_noise_iso50_128x128_in_y.bin", noise50),
        "flat_noise_iso50_out_y": _write_f32_bin(out_dir / "s6_noise_iso50_128x128_out_y.bin", noise50_mc),
        "flat_noise_iso800_in_y": _write_f32_bin(out_dir / "s6_noise_iso800_128x128_in_y.bin", noise800),
        "flat_noise_iso800_out_y": _write_f32_bin(out_dir / "s6_noise_iso800_128x128_out_y.bin", noise800_mc),
    }

    # -------------------------------------------------------------------------
    # Suite 7: Tile-boundary (crosses row 256) & image-border 2D image (320×96×3)
    # -------------------------------------------------------------------------
    yy, xx = np.mgrid[0:320, 0:96].astype(np.float32)
    tile_img = np.zeros((320, 96, 3), dtype=np.float32)
    tile_img[..., 0] = 0.04 + 0.55 * (yy / 319.0) + 0.12 * np.sin(xx * 0.25) * np.cos(yy * 0.12)
    tile_img[..., 1] = 0.06 + 0.45 * (xx / 95.0) + 0.08 * np.cos(yy * 0.18)
    tile_img[..., 2] = 0.03 + 0.35 * ((319.0 - yy) / 319.0) + 0.10 * np.sin((xx + yy) * 0.15)
    # Put a sharp high-contrast step directly across the 256-row tile boundary and near borders
    tile_img[248:264, 12:84, :] += np.float32(0.45)
    tile_img[:4, :, :] = np.float32(0.02)
    tile_img[-4:, :, :] = np.float32(0.95)
    tile_img[:, :3, :] = np.float32(0.18)
    tile_img[:, -3:, :] = np.float32(0.65)
    tile_img = np.clip(tile_img, np.float32(0.002), np.float32(4.0))

    s7_meta: dict[str, Any] = {
        "description": "320x96x3 synthetic 2D linear Rec.2020 image with sharp structure crossing row-256 tile seam and border strips (ISO 100).",
        "tile_rows": 256,
        "iso": 100.0,
        "input": _write_f32_bin(out_dir / "s7_tile_border_320x96_in_rec2020.bin", tile_img),
        "profiles": {},
    }
    for pid in TARGET_PROFILE_IDS:
        tag = pid.split(".")[-1]
        spec = FROZEN_PROFILES_BY_ID[pid]
        if spec.family == "g3_1":
            full_srgb = g3.render_g3_srgb(tile_img, raw_cands[spec.source_key], dtype=np.float32, tile=320, iso=100.0, orientation=1)
            tiled_srgb = g3.render_g3_srgb(tile_img, raw_cands[spec.source_key], dtype=np.float32, tile=256, iso=100.0, orientation=1)
            tile_err = float(np.max(np.abs(full_srgb - tiled_srgb)))
            assert tile_err < UNRELAXED_TOLERANCES["tile_vs_fullframe_err_mc_on_with_halo"], f"{pid} tile_err={tile_err}"
            mc = raw_cands[spec.source_key]["microcontrast"]
            prep_full = g3.prepare_g3(tile_img, dtype=np.float32, micro_amount=float(mc["amount"]), micro_sigma_lo=float(mc["sigma_lo"]), micro_sigma_hi=float(mc["sigma_hi"]), long_edge=320, iso=100.0)
            full_lin = g3.develop_g3(prep_full, raw_cands[spec.source_key], full_shape=(320, 96), row_start=0)
        else:
            full_res = render_v2_rec2020(tile_img, v2_profs["PureRAW Neutral"], tile_rows=320, dtype=np.float32, return_display_linear=True)
            tiled_res = render_v2_rec2020(tile_img, v2_profs["PureRAW Neutral"], tile_rows=256, dtype=np.float32, return_display_linear=True)
            full_lin = full_res.display_linear
            tile_err = float(np.max(np.abs(full_lin - tiled_res.display_linear)))
            assert tile_err == 0.0
            full_srgb = full_res.srgb
        s7_meta["profiles"][pid] = {
            "measured_tile256_vs_fullframe_max_err": tile_err,
            "linear_srgb": _write_f32_bin(out_dir / f"s7_{tag}_linear_srgb.bin", full_lin),
            "srgb": _write_f32_bin(out_dir / f"s7_{tag}_srgb.bin", full_srgb),
        }
    manifest["suites"]["tile_boundary_and_border"] = s7_meta

    manifest_path = out_dir / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True, allow_nan=False), encoding="utf-8")
    return manifest


if __name__ == "__main__":
    out = Path(__file__).resolve().parents[2] / "fixtures" / "g3_1_parity"
    m = generate_g31_parity_fixtures(out)
    bins = sorted(out.glob("*.bin"))
    total_mb = sum(p.stat().st_size for p in bins) / (1024 * 1024)
    print(f"Generated {len(bins)} portable float32 fixtures ({total_mb:.2f} MB) + manifest.json -> {out}")
