"""PureRAW Signature Generation 3 (`PureRAW-Signature-G3.0`) experimental colour engine.

Builds directly on Astra's Gen 2.1 mathematical architecture (`PureRAW-decoder-v2-r2` linear Rec.2020/D65 input,
homogeneity-normalized Oklab at Y=0.18, C^2 12-node periodic cubic B-spline colour field, odds-based density,
exact-Y neutral-ray gamut compression, and guarded log-luminance microcontrast), with targeted extensions
motivated by the Gen 2.1 creative diagnosis:
  1. Un-choked chroma/luminance gating that still protects pure neutrals (C < 0.006) and clipped whites.
  2. Expanded validated artistic parameter bounds (maintaining strict hue monotonicity & tone monotonicity).
  3. Optional subtle shadow/highlight tonal balance (bounded Oklab shift, 0 at black & white, OFF by default).
  4. Optional natural wide-radius optical falloff / lens vignette in scene-linear Y (OFF by default).
  5. Tunable natural medium-scale microcontrast (OFF baseline preserved; range-guarded against halos).
"""

from __future__ import annotations

import copy
import math
import sys
from pathlib import Path
from typing import Any

import cv2
import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "lab"))
from pureraw_lab import engine_v2 as v2

VERSION = "PureRAW-Signature-G3.0"
DECODER_POLICY_ID = "PureRAW-decoder-v2-r2"

INV_LAB_64 = np.linalg.inv(v2.LAB_64)
INV_LMS_64 = np.linalg.inv(v2.LMS_64)
REC_LMS_64 = v2.LMS_64 @ v2.REC_TO_SRGB_64

NEUTRAL_TONE = {"grey": 0.18, "slope": 1.0, "toe": 1.15, "shoulder": 1.5}


def ramp(x: np.ndarray, a: float, b: float) -> np.ndarray:
    dt = x.dtype
    t = np.clip((x - dt.type(a)) / dt.type(b - a), dt.type(0.0), dt.type(1.0))
    return (t * t * (dt.type(3.0) - dt.type(2.0) * t)).astype(dt)


def tone_g3(
    y: np.ndarray,
    *,
    grey: float,
    slope: float,
    toe: float,
    shoulder: float,
    black_anchor: float = 0.0,
    dtype: Any = np.float32,
) -> np.ndarray:
    """C^1 photographic tone curve with expanded safe photographic bounds and optional smooth black anchor."""
    if not (0.14 <= grey <= 0.25 and 0.85 <= slope <= 1.85 and 1.00 <= toe <= 2.15 and 0.60 <= shoulder <= 2.60):
        raise ValueError(f"G3 tone parameters out of safe bounds: grey={grey}, slope={slope}, toe={toe}, shoulder={shoulder}")
    if not (0.0 <= black_anchor <= 0.008):
        raise ValueError(f"G3 black_anchor out of safe bounds [0, 0.008]: {black_anchor}")

    dt = np.dtype(dtype)
    y_arr = np.maximum(np.asarray(y, dtype=dt), dt.type(0.0))
    if black_anchor > 0.0:
        # Smooth, C^1, strictly increasing shadow toe sink (0 -> 0, preserves highlights > 0.10 virtually untouched)
        ba = dt.type(black_anchor)
        y_eff = y_arr * (y_arr / (y_arr + ba))
    else:
        y_eff = y_arr

    g = dt.type(grey)
    s = dt.type(slope)
    p = dt.type(toe)
    h = dt.type(shoulder)
    zero = dt.type(0.0)
    one = dt.type(1.0)
    r = y_eff / dt.type(0.18)
    u = np.power(np.minimum(r, one), p)
    a = s / p
    low = g * u / (a + (one - a) * u)
    b = (g * s) / ((one - g) * h)
    high = g - (one - g) * np.expm1(-h * np.log1p(b * np.maximum(zero, r - one)))
    return np.where(r <= one, low, high).astype(dt)


def validate_g3_profile(p: dict[str, Any]) -> np.ndarray:
    """Validate G3 profile bounds, ensuring non-folding hue warp, finite values, and monotonic tone."""
    table = np.asarray([p[k] for k in ("hue_degrees", "chroma_delta", "density_stops")], dtype=np.float64).T
    if table.shape != (12, 3) or not np.all(np.isfinite(table)):
        raise ValueError("Invalid 12-sector spline table (must be finite 12x3)")
    if not np.all(np.abs(table) <= [20.0, 0.60, 0.70]):
        raise ValueError(f"12-sector control exceeds safe G3 bounds (|D|<=20, |U|<=0.60, |J|<=0.70): max={np.max(np.abs(table), axis=0)}")
    # Adjacent cyclic hue jump <= 20 deg guarantees worst-case spline derivative >= 1 - 20/30 = 0.333 > 0 (strictly non-folding!)
    max_hue_jump = float(np.max(np.abs(table[:, 0] - np.roll(table[:, 0], 1))))
    if max_hue_jump > 20.0:
        raise ValueError(f"Cyclic hue step too steep ({max_hue_jump:.2f} deg > 20 deg); risks hue folding")

    t = p["tone"]
    tone_g3(
        np.array([0.18], dtype=np.float64),
        grey=float(t["grey"]),
        slope=float(t["slope"]),
        toe=float(t["toe"]),
        shoulder=float(t["shoulder"]),
        black_anchor=float(t.get("black_anchor", 0.0)),
        dtype=np.float64,
    )
    if not (0.72 <= float(p["knee"]) <= 0.95 and 0.0 <= float(p["shadow_fade"]) <= 0.45 and 0.0 <= float(p["highlight_fade"]) <= 0.50):
        raise ValueError("Invalid knee / shadow_fade / highlight_fade")

    mc = p.get("microcontrast", {})
    mc_amt = float(mc.get("amount", 0.0)) if isinstance(mc, dict) else float(mc)
    if not (0.0 <= mc_amt <= 0.45):
        raise ValueError(f"microcontrast amount out of safe range [0, 0.45]: {mc_amt}")

    vig = float(p.get("vignette_stops", 0.0))
    if not (0.0 <= vig <= 0.75):
        raise ValueError(f"vignette_stops out of safe range [0, 0.75]: {vig}")

    split = p.get("split_tone", {})
    for key in ("shadow_a", "shadow_b", "highlight_a", "highlight_b"):
        val = float(split.get(key, 0.0))
        if not (-0.025 <= val <= 0.025):
            raise ValueError(f"split_tone.{key}={val} out of safe range [-0.025, 0.025]")

    return table


def bspline_field(h: np.ndarray, table: np.ndarray) -> np.ndarray:
    """C^2 uniform periodic cubic B-spline on 12 sectors (30 deg spacing)."""
    x = np.remainder(h / h.dtype.type(30.0), h.dtype.type(12.0))
    j = np.floor(x).astype(np.int32)
    f = (x - j.astype(h.dtype))[..., None]
    a, b, c, d = (np.roll(table, k, axis=0) for k in (1, 0, -1, -2))
    coefs = [(a + 4 * b + c) / 6.0, (c - a) / 2.0, (a - 2 * b + c) / 2.0, (d - a + 3 * (b - c)) / 6.0]
    q = [u.astype(h.dtype, copy=False) for u in coefs]
    idx = j % 12
    return q[0][idx] + f * (q[1][idx] + f * (q[2][idx] + f * q[3][idx]))


def _guided_filter_gray(src: np.ndarray, radius: int, eps: float) -> np.ndarray:
    """Fast O(1) edge-preserving Guided Filter (He, Sun & Tang 2010) on float32 single-channel array."""
    k = 2 * max(1, int(radius)) + 1
    mean_i = cv2.boxFilter(src, cv2.CV_32F, (k, k), borderType=cv2.BORDER_REFLECT_101)
    mean_ii = cv2.boxFilter(src * src, cv2.CV_32F, (k, k), borderType=cv2.BORDER_REFLECT_101)
    var_i = np.maximum(mean_ii - mean_i * mean_i, np.float32(0.0))
    a = var_i / (var_i + np.float32(eps))
    b = mean_i - a * mean_i
    mean_a = cv2.boxFilter(a, cv2.CV_32F, (k, k), borderType=cv2.BORDER_REFLECT_101)
    mean_b = cv2.boxFilter(b, cv2.CV_32F, (k, k), borderType=cv2.BORDER_REFLECT_101)
    return mean_a * src + mean_b


def micro_luminance(
    y: np.ndarray,
    amount: float,
    long_edge: int,
    iso: float,
    *,
    sigma_lo: float = 2.0,
    sigma_hi: float = 18.0,
) -> np.ndarray:
    """Edge-preserving Guided-Filter medium-scale local contrast in log2 luminance.

    Unlike unguided DoG + tight 5x5 morphological clamping (which suppresses ~90% of medium-scale
    structure), decomposing log2(Y) with two resolution-scaled Guided Filters separates genuine
    optical medium-scale relief (leaf veins, fabric weave, skin form, stone) from both fine pixel
    noise (below sigma_lo) and hard step edges (preserved by the guided filter -> zero halos!).
    Exact bypass when amount == 0.
    """
    if amount <= 0.0:
        return y
    if not (0.0 < amount <= 0.45) or not (0.0 < iso <= 1e6):
        raise ValueError(f"Invalid micro_luminance args: amount={amount}, iso={iso}")

    dt = y.dtype
    y32 = y.astype(np.float32, copy=False)
    z = np.log2(np.maximum(y32, 0.0) + np.float32(0.005))
    scale = float(long_edge) / 4032.0

    # Fine noise rejection (small guided blur) minus medium-scale edge-preserving base (broad guided blur)
    r_lo = max(1, int(round(scale * sigma_lo)))
    r_hi = max(3, int(round(scale * sigma_hi)))
    # Fine eps=0.015 smooths tiny ISO noise (~0.12 EV) while preserving fine real detail;
    # Broad eps=0.18 preserves strong high-contrast silhouettes (>0.4 EV steps -> zero halos!) while smoothing local texture
    z_fine = _guided_filter_gray(z, r_lo, eps=0.012)
    z_base = _guided_filter_gray(z, r_hi, eps=0.18)
    band = z_fine - z_base

    iso_atten = min(1.0, (160.0 / float(iso)) ** 0.5)
    gain = np.float32(amount * iso_atten)

    # Deadband suppresses tiny flat-surface noise; upper gate protects extreme high-contrast edges;
    # luminance gate protects deep shadow noise and bright clipped highlights
    ab = np.abs(band)
    gate = ramp(ab, 0.012, 0.055) * (np.float32(1.0) - ramp(ab, 0.45, 0.95))
    lum_gate = ramp(y32, 0.008, 0.045) * (np.float32(1.0) - ramp(y32, 0.65, 1.25))
    delta = np.clip(gain * gate * band * lum_gate, np.float32(-0.35), np.float32(0.35))
    # Range-clamp against broad support window (r_hi) so hard step edges have EXACT zero overshoot/undershoot
    # while medium-scale organic relief (leaf veins, folds, contours) retains full contrast!
    k_rng = 2 * r_hi + 1
    rng_kernel = np.ones((k_rng, k_rng), np.uint8)
    delta = np.clip(delta, cv2.erode(z, rng_kernel) - z, cv2.dilate(z, rng_kernel) - z)

    out = np.where(delta == 0.0, y32, np.maximum(np.exp2(z + delta) - np.float32(0.005), np.float32(0.0)))
    return out.astype(dt, copy=False)


def apply_optical_falloff(y: np.ndarray, vignette_stops: float, *, full_shape: tuple[int, int] | None = None, row_start: int = 0) -> np.ndarray:
    """Optional subtle natural wide-radius optical falloff in scene-linear Y (0 stops = exact bypass)."""
    if vignette_stops <= 0.0:
        return y
    dt = y.dtype
    h_tile, w = y.shape
    H, W = full_shape if full_shape is not None else (h_tile, w)
    ys = ((np.arange(row_start, row_start + h_tile, dtype=np.float32) + 0.5) / float(H) - 0.5) * 2.0
    xs = ((np.arange(w, dtype=np.float32) + 0.5) / float(W) - 0.5) * 2.0
    # Normalized radial distance r=0 at center, r=1 at extreme corner
    r2 = (ys[:, None] ** 2 + xs[None, :] ** 2) * np.float32(0.5)
    # Wide natural optical falloff (gentle in center 60%, smooth rolloff toward corners)
    falloff_stops = np.float32(-vignette_stops) * np.power(np.clip(r2, 0.0, 1.0), np.float32(1.35))
    return (y * np.exp2(falloff_stops).astype(dt)).astype(dt, copy=False)


def prepare_g3(
    rec: np.ndarray,
    *,
    dtype: Any = np.float32,
    micro_amount: float = 0.0,
    micro_sigma_lo: float = 2.5,
    micro_sigma_hi: float = 11.0,
    long_edge: int | None = None,
    iso: float = 100.0,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Extract linear luminance (optionally microcontrast-enhanced) and Y=0.18 normalized Oklab hue/chroma."""
    x = np.asarray(rec, dtype=dtype)
    if x.shape[-1:] != (3,) or not np.all(np.isfinite(x)) or np.any(x < 0) or np.any(x > 65536):
        raise ValueError("Expected finite nonnegative linear Rec.2020/D65 input (<= 65536)")
    dt = np.dtype(dtype)
    y = (x @ v2.REC_XYZ_64[1].astype(dt)).astype(dt)
    le = int(long_edge) if long_edge is not None else max(x.shape[0], x.shape[1]) if x.ndim == 3 else 4032
    y_mc = micro_luminance(y, micro_amount, le, iso, sigma_lo=micro_sigma_lo, sigma_hi=micro_sigma_hi)

    lms = x @ REC_LMS_64.astype(dt).T
    lab = np.cbrt(lms * (dt.type(0.18) / np.maximum(y, dt.type(1e-12)))[..., None]) @ v2.LAB_64.astype(dt).T
    _, a, b = np.moveaxis(lab, -1, 0)
    c = np.hypot(a, b)
    h = np.rad2deg(np.arctan2(b, a))
    return y_mc, lab, h, c


def develop_g3(
    prepared: tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray],
    p: dict[str, Any],
    *,
    full_shape: tuple[int, int] | None = None,
    row_start: int = 0,
    gating_mode: str = "g3",
) -> np.ndarray:
    """Develop prepared Oklab + luminance into gamut-mapped linear SDR sRGB [0, 1]."""
    y, lab, hue, c = prepared
    dt = y.dtype
    table = validate_g3_profile(p)

    # Optional subtle optical falloff in scene-linear luminance before tone mapping
    vig = float(p.get("vignette_stops", 0.0))
    y_lit = apply_optical_falloff(y, vig, full_shape=full_shape, row_start=row_start) if (vig > 0.0 and y.ndim == 2) else y

    t_cfg = p["tone"]
    base = tone_g3(
        y_lit,
        grey=float(t_cfg["grey"]),
        slope=float(t_cfg["slope"]),
        toe=float(t_cfg["toe"]),
        shoulder=float(t_cfg["shoulder"]),
        black_anchor=float(t_cfg.get("black_anchor", 0.0)),
        dtype=dt,
    )

    angle, chroma, density = np.moveaxis(bspline_field(hue, table), -1, 0)

    if gating_mode == "g2":
        # Exact Astra G2.1 gating for side-by-side ablation verification
        lit = ramp(base, 0.003, 0.055) * (dt.type(1.0) - ramp(base, 0.47, 0.87))
        mask = lit * ramp(c, 0.008, 0.043)
        protect = dt.type(1.0) - ramp(c, 0.10, 0.22)
        theta = np.deg2rad(angle * mask * (dt.type(0.40) + dt.type(0.60) * protect))
        gain = dt.type(1.0) + mask * chroma * protect
        gain *= dt.type(1.0) - dt.type(p["shadow_fade"]) * (dt.type(1.0) - ramp(base, 0.003, 0.065))
        gain *= dt.type(1.0) - dt.type(p["highlight_fade"]) * ramp(base, 0.50, 0.91)
        gain *= dt.type(1.0) - dt.type(0.62) * ramp(base, 0.52, 0.78) * (dt.type(1.0) - ramp(c, 0.018, 0.06))
        odds = np.exp2(mask * density)
    else:
        # Gen 3 un-choked gating: preserves pure neutral grays (c < 0.006) & specular whites,
        # while allowing muted warm/green materials and rich saturated produce to express their true identity!
        lit = ramp(base, 0.003, 0.045) * (dt.type(1.0) - ramp(base, 0.62, 0.94))
        c_gate = ramp(c, 0.006, 0.028)
        mask = lit * c_gate
        # Gentle high-chroma taper only above C=0.14 (caps at 0.35 floor rather than choking to 0!)
        protect = dt.type(1.0) - dt.type(0.65) * ramp(c, 0.14, 0.28)
        theta = np.deg2rad(angle * mask * (dt.type(0.55) + dt.type(0.45) * protect))
        gain = dt.type(1.0) + mask * chroma * protect
        gain *= dt.type(1.0) - dt.type(p["shadow_fade"]) * (dt.type(1.0) - ramp(base, 0.003, 0.060))
        gain *= dt.type(1.0) - dt.type(p["highlight_fade"]) * ramp(base, 0.58, 0.94)
        # Keep Astra's weak-tint suppression strictly on near-white clipped highlights (base > 0.65, c < 0.045)
        gain *= dt.type(1.0) - dt.type(0.55) * ramp(base, 0.65, 0.88) * (dt.type(1.0) - ramp(c, 0.015, 0.048))
        odds = np.exp2(mask * density)

    t = base / (base + (dt.type(1.0) - base) * odds)
    L, a, b = np.moveaxis(lab, -1, 0)
    co, si = np.cos(theta), np.sin(theta)
    a_new = gain * (co * a - si * b)
    b_new = gain * (si * a + co * b)

    # Optional subtle bounded shadow/highlight tonal balance (strictly 0 at pure black & clipped white!)
    split = p.get("split_tone")
    if isinstance(split, dict):
        sa = float(split.get("shadow_a", 0.0))
        sb = float(split.get("shadow_b", 0.0))
        ha = float(split.get("highlight_a", 0.0))
        hb = float(split.get("highlight_b", 0.0))
        if sa or sb or ha or hb:
            w_sh = ramp(t, 0.004, 0.035) * (dt.type(1.0) - ramp(t, 0.08, 0.28))
            w_hi = ramp(t, 0.24, 0.52) * (dt.type(1.0) - ramp(t, 0.78, 0.97))
            a_new = a_new + dt.type(sa) * w_sh + dt.type(ha) * w_hi
            b_new = b_new + dt.type(sb) * w_sh + dt.type(hb) * w_hi

    moved = np.stack((L, a_new, b_new), axis=-1)
    lms = moved @ INV_LAB_64.astype(dt).T
    rgb = (lms * lms * lms) @ INV_LMS_64.astype(dt).T
    raw_y = rgb @ v2.Y_WEIGHTS_64.astype(dt)
    d = (rgb - raw_y[..., None]) * (t / np.maximum(raw_y, dt.type(0.01)))[..., None]
    return v2.gamut_v2(t[..., None] + d, t, float(p["knee"]), dtype=dt)


def render_g3_srgb(
    rec: np.ndarray,
    p: dict[str, Any],
    *,
    dtype: Any = np.float32,
    tile: int = 256,
    iso: float = 100.0,
    orientation: int = 1,
    gating_mode: str = "g3",
) -> np.ndarray:
    """Tiled render from decoder v2-r2 Rec.2020/D65 to display sRGB [0, 1] with single orientation pass."""
    height, width, channels = rec.shape
    if not height or not width or channels != 3 or tile < 1:
        raise ValueError("Invalid RGB dimensions or tile")
    mc = p.get("microcontrast", {})
    mc_amt = float(mc.get("amount", 0.0)) if isinstance(mc, dict) else float(mc)
    mc_lo = float(mc.get("sigma_lo", 2.0)) if isinstance(mc, dict) else 2.0
    mc_hi = float(mc.get("sigma_hi", 18.0)) if isinstance(mc, dict) else 18.0

    size = max(height, width)
    halo = int(math.ceil(max(6.0, 2.5 * mc_hi * size / 4032.0))) if mc_amt > 0.0 else 0
    dt = np.dtype(dtype)
    lin_out = np.empty(rec.shape, dtype=dt)
    for start in range(0, height, tile):
        stop = min(height, start + tile)
        lo, hi = max(0, start - halo), min(height, stop + halo)
        prep = prepare_g3(
            rec[lo:hi],
            dtype=dt,
            micro_amount=mc_amt,
            micro_sigma_lo=mc_lo,
            micro_sigma_hi=mc_hi,
            long_edge=size,
            iso=iso,
        )
        part = develop_g3(prep, p, full_shape=(height, width), row_start=lo, gating_mode=gating_mode)
        lin_out[start:stop] = part[start - lo : stop - lo]

    srgb = v2.srgb_encode_v2(lin_out, dtype=dt)
    if orientation != 1:
        srgb = v2.apply_exif_orientation(srgb, orientation)
    return srgb.astype(np.float32, copy=False)


def scale_profile_strength(base_profile: dict[str, Any], mult: float) -> dict[str, Any]:
    """Bounded strength interpolation relative to Neutral (0x = Neutral, 1x = base, 2x..4x = expressive within safe bounds)."""
    out = copy.deepcopy(base_profile)
    m = float(mult)
    if m <= 0.0:
        out["tone"] = dict(NEUTRAL_TONE, black_anchor=0.0)
        out["hue_degrees"] = [0.0] * 12
        out["chroma_delta"] = [0.0] * 12
        out["density_stops"] = [0.0] * 12
        out["shadow_fade"] = 0.0
        out["highlight_fade"] = 0.0
        out["knee"] = 0.88
        out["vignette_stops"] = 0.0
        out["microcontrast"] = {"amount": 0.0, "sigma_lo": 2.5, "sigma_hi": 11.0}
        out["split_tone"] = {"shadow_a": 0.0, "shadow_b": 0.0, "highlight_a": 0.0, "highlight_b": 0.0}
        return out

    # Bounded nonlinear scaling for tone curve so 3x/4x stay inside valid C^1 bounds without crushing or clipping
    t0 = base_profile["tone"]
    # Grey moves gently downward for deeper photographic weight at higher strength when base is near 0.18-0.19,
    # or scales its delta relative to 0.18 safely within [0.15, 0.22]
    slope_delta = float(t0["slope"]) - NEUTRAL_TONE["slope"]
    toe_delta = float(t0["toe"]) - NEUTRAL_TONE["toe"]
    sh_delta = float(t0["shoulder"]) - NEUTRAL_TONE["shoulder"]
    grey_delta = float(t0["grey"]) - NEUTRAL_TONE["grey"]
    ba0 = float(t0.get("black_anchor", 0.0))

    # Sublinear damping on extreme multipliers for tone so 4x stays mathematically clean & photographic
    tone_m = m if m <= 1.5 else (1.5 + 0.65 * (m - 1.5))
    out["tone"] = {
        "grey": round(float(np.clip(NEUTRAL_TONE["grey"] + grey_delta * tone_m, 0.155, 0.215)), 4),
        "slope": round(float(np.clip(NEUTRAL_TONE["slope"] + slope_delta * tone_m, 0.90, 1.80)), 4),
        "toe": round(float(np.clip(NEUTRAL_TONE["toe"] + toe_delta * tone_m, 1.05, 2.05)), 4),
        "shoulder": round(float(np.clip(NEUTRAL_TONE["shoulder"] + sh_delta * tone_m, 0.70, 2.50)), 4),
        "black_anchor": round(float(np.clip(ba0 * tone_m, 0.0, 0.007)), 5),
    }

    # Hue scales linearly up to safe cyclic jump bound (|D| <= 20, max cyclic step <= 20)
    raw_h = np.asarray(base_profile["hue_degrees"], dtype=np.float64) * m
    max_abs_h = float(np.max(np.abs(raw_h)))
    if max_abs_h > 19.5:
        raw_h = raw_h * (19.5 / max_abs_h)
    max_step = float(np.max(np.abs(raw_h - np.roll(raw_h, 1))))
    if max_step > 19.5:
        raw_h = raw_h * (19.5 / max_step)
    out["hue_degrees"] = [round(float(v), 2) for v in raw_h]

    # Chroma delta bounded smoothly via tanh ceiling at 0.58 so 3x/4x never turn neon
    raw_c = np.asarray(base_profile["chroma_delta"], dtype=np.float64) * m
    bounded_c = 0.58 * np.tanh(raw_c / 0.58)
    out["chroma_delta"] = [round(float(v), 4) for v in bounded_c]

    # Density stops bounded smoothly via tanh ceiling at 0.68 stops
    raw_d = np.asarray(base_profile["density_stops"], dtype=np.float64) * m
    bounded_d = 0.68 * np.tanh(raw_d / 0.68)
    out["density_stops"] = [round(float(v), 4) for v in bounded_d]

    out["shadow_fade"] = round(float(np.clip(float(base_profile["shadow_fade"]) * min(m, 2.0), 0.0, 0.40)), 4)
    out["highlight_fade"] = round(float(np.clip(float(base_profile["highlight_fade"]) * min(m, 1.8), 0.0, 0.45)), 4)
    out["knee"] = round(float(np.clip(0.88 + (float(base_profile["knee"]) - 0.88) * min(m, 2.0), 0.78, 0.94)), 4)
    return out
