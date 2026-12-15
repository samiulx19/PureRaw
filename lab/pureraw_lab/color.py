"""Stages 3b & 4: Linear transfer functions, white-balance shifts, creative 3x3 matrices,
vibrance, saturation, and selective 6-band HSL adjustments.

Matrix convention (portable across Python, Swift, and C++):
- Matrices are 3x3 row-major `M` such that for a column RGB vector `c`, `c_out = M @ c`.
- For NumPy image arrays of shape (H, W, 3) with RGB along the last axis, this equals
  `rgb @ M.T` (row-vector right-multiply).
- Creative matrices operate AFTER reference LibRaw sensor-to-linear-sRGB conversion;
  sensor calibration matrices are never re-applied in this module.
"""

from __future__ import annotations

import numpy as np

from .recipes import ColorParams, HSL_BANDS

# Rec.709 / sRGB linear luminance weights
LUMA_WEIGHTS = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)

# Hue band centers in degrees [0, 360) and half-widths for smooth cosine falloff
HSL_BAND_CENTERS_DEG: dict[str, tuple[float, float]] = {
    "red": (0.0, 35.0),
    "orange": (30.0, 30.0),
    "yellow": (60.0, 35.0),
    "green": (125.0, 55.0),
    "blue": (220.0, 55.0),
    "purple": (290.0, 45.0),
}


def linear_to_srgb(linear: np.ndarray) -> np.ndarray:
    """Exact IEC 61966-2-1 sRGB OETF (linear [0, 1] -> display sRGB [0, 1])."""
    x = np.clip(np.asarray(linear, dtype=np.float32), 0.0, 1.0)
    return np.where(
        x <= 0.0031308,
        x * np.float32(12.92),
        np.float32(1.055) * np.power(np.maximum(x, np.float32(0.0031308)), np.float32(1.0 / 2.4)) - np.float32(0.055),
    ).astype(np.float32)


def srgb_to_linear(srgb: np.ndarray) -> np.ndarray:
    """Exact IEC 61966-2-1 sRGB EOTF (display sRGB [0, 1] -> linear [0, 1])."""
    x = np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0)
    return np.where(
        x <= 0.04045,
        x / np.float32(12.92),
        np.power((x + np.float32(0.055)) / np.float32(1.055), np.float32(2.4)),
    ).astype(np.float32)


def compute_wb_shift_gains(temperature_shift: float, tint_shift: float, rgb_gains: list[float]) -> np.ndarray:
    """Compute green-normalized linear RGB multipliers for relative temp/tint + manual gains.

    Normalized so neutral gray luminance stays stable when shifting temperature or tint.
    """
    t = float(np.clip(temperature_shift, -1.0, 1.0))
    m = float(np.clip(tint_shift, -1.0, 1.0))
    # Smooth exponential gain curves in linear RGB space
    r_wb = float(np.exp(t * 0.22 + m * 0.10))
    g_wb = float(np.exp(-m * 0.14))
    b_wb = float(np.exp(-t * 0.24 + m * 0.10))
    wb = np.array([r_wb, g_wb, b_wb], dtype=np.float32)
    # Preserve Rec.709 luminance of neutral gray (1, 1, 1)
    luma_scale = float(np.dot(wb, LUMA_WEIGHTS))
    if luma_scale > 1e-6:
        wb = wb / np.float32(luma_scale)
    gains = np.array(rgb_gains[:3], dtype=np.float32)
    return wb * gains


def apply_matrix_3x3(rgb: np.ndarray, matrix: np.ndarray) -> np.ndarray:
    """Apply row-major 3x3 matrix `M` to an (..., 3) float32 array (`rgb @ M.T`)."""
    m = np.asarray(matrix, dtype=np.float32)
    if m.shape != (3, 3):
        raise ValueError(f"Expected 3x3 matrix, got shape {m.shape}")
    return np.matmul(rgb, m.T).astype(np.float32)


def _rgb_to_hsv(rgb: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Vectorized float32 RGB [0, 1] -> HSV (H in [0, 360), S in [0, 1], V in [0, 1])."""
    r, g, b = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    maxc = np.maximum(np.maximum(r, g), b)
    minc = np.minimum(np.minimum(r, g), b)
    delta = maxc - minc

    h = np.zeros_like(maxc)
    nz = delta > 1e-6
    r_max = nz & (maxc == r)
    g_max = nz & (maxc == g) & (~r_max)
    b_max = nz & (~r_max) & (~g_max)

    h[r_max] = (60.0 * (((g[r_max] - b[r_max]) / delta[r_max]) % 6.0))
    h[g_max] = (60.0 * (((b[g_max] - r[g_max]) / delta[g_max]) + 2.0))
    h[b_max] = (60.0 * (((r[b_max] - g[b_max]) / delta[b_max]) + 4.0))
    h = np.mod(h, 360.0)

    s = np.where(maxc > 1e-6, delta / np.maximum(maxc, 1e-6), 0.0)
    return h.astype(np.float32), s.astype(np.float32), maxc.astype(np.float32)


def _hsv_to_rgb(h: np.ndarray, s: np.ndarray, v: np.ndarray) -> np.ndarray:
    """Vectorized float32 HSV (H in [0, 360), S in [0, 1], V in [0, 1]) -> RGB [0, 1]."""
    h = np.mod(h, 360.0) / 60.0
    i = np.floor(h).astype(np.int32)
    f = h - i
    p = v * (1.0 - s)
    q = v * (1.0 - s * f)
    t = v * (1.0 - s * (1.0 - f))

    i_mod = i % 6
    out = np.empty(h.shape + (3,), dtype=np.float32)

    m0 = i_mod == 0
    m1 = i_mod == 1
    m2 = i_mod == 2
    m3 = i_mod == 3
    m4 = i_mod == 4
    m5 = i_mod == 5

    out[m0] = np.stack([v[m0], t[m0], p[m0]], axis=-1)
    out[m1] = np.stack([q[m1], v[m1], p[m1]], axis=-1)
    out[m2] = np.stack([p[m2], v[m2], t[m2]], axis=-1)
    out[m3] = np.stack([p[m3], q[m3], v[m3]], axis=-1)
    out[m4] = np.stack([t[m4], p[m4], v[m4]], axis=-1)
    out[m5] = np.stack([v[m5], p[m5], q[m5]], axis=-1)
    return out


def _apply_selective_hsl(srgb: np.ndarray, params: ColorParams) -> np.ndarray:
    """Apply smooth 6-band selective hue, saturation, and luminance adjustments in perceptual sRGB."""
    active_bands = [
        (name, params.selective_hsl[name])
        for name in HSL_BANDS
        if name in params.selective_hsl
        and (
            abs(params.selective_hsl[name].hue_shift_deg) > 1e-4
            or abs(params.selective_hsl[name].saturation) > 1e-4
            or abs(params.selective_hsl[name].luminance) > 1e-4
        )
    ]
    if not active_bands:
        return srgb

    h, s, v = _rgb_to_hsv(np.clip(srgb, 0.0, 1.0))
    dh = np.zeros_like(h)
    ds = np.zeros_like(s)
    dv = np.zeros_like(v)

    # Suppress hue/lum edits on nearly achromatic neutrals to avoid tinting gray shadows
    chroma_mask = np.clip((s - 0.04) / 0.12, 0.0, 1.0)

    for band_name, band in active_bands:
        center, half_width = HSL_BAND_CENTERS_DEG[band_name]
        dist = np.abs(((h - center + 180.0) % 360.0) - 180.0)
        weight = np.where(
            dist < half_width,
            0.5 * (1.0 + np.cos(np.pi * dist / half_width)),
            0.0,
        ).astype(np.float32) * chroma_mask
        if abs(band.hue_shift_deg) > 1e-4:
            dh += weight * np.float32(band.hue_shift_deg)
        if abs(band.saturation) > 1e-4:
            ds += weight * np.float32(band.saturation)
        if abs(band.luminance) > 1e-4:
            dv += weight * np.float32(band.luminance)

    h_new = np.mod(h + dh, 360.0)
    s_new = np.clip(s * (1.0 + ds), 0.0, 1.0)
    v_new = np.clip(v * (1.0 + dv * 0.5), 0.0, 1.0)
    return _hsv_to_rgb(h_new, s_new, v_new)


def apply_creative_color_linear(linear_rgb: np.ndarray, params: ColorParams) -> np.ndarray:
    """Stage 4 (linear portion): WB shift, RGB gains, creative 3x3 matrix, monochrome/sat/vibrance."""
    img = np.asarray(linear_rgb, dtype=np.float32)

    # 1. Relative WB shift + RGB channel gains
    gains = compute_wb_shift_gains(params.temperature_shift, params.tint_shift, params.rgb_gains)
    if not np.allclose(gains, 1.0, atol=1e-5):
        img = img * gains[None, None, :]

    # 2. Creative 3x3 colour matrix (identity skipped)
    mat = np.asarray(params.creative_matrix, dtype=np.float32)
    if not np.allclose(mat, np.eye(3, dtype=np.float32), atol=1e-5):
        img = apply_matrix_3x3(img, mat)

    # Clamp negative out-of-gamut excursions while preserving highlight headroom (> 1.0)
    img = np.maximum(img, np.float32(0.0))

    # 3. Monochrome luminance conversion OR global saturation + luminance-aware vibrance
    if params.monochrome:
        w = np.asarray(params.monochrome_weights[:3], dtype=np.float32)
        w_sum = float(np.sum(w))
        if w_sum > 1e-6:
            w = w / np.float32(w_sum)
        else:
            w = LUMA_WEIGHTS
        luma = np.tensordot(img, w, axes=([-1], [0]))[..., None]
        return np.repeat(luma, 3, axis=-1).astype(np.float32)

    luma = np.tensordot(img, LUMA_WEIGHTS, axes=([-1], [0]))[..., None]
    if abs(params.saturation) > 1e-4:
        sat_mult = np.float32(max(0.0, 1.0 + params.saturation))
        img = luma + (img - luma) * sat_mult

    if abs(params.vibrance) > 1e-4:
        # Luminance- and saturation-aware vibrance: boosts muted midtones while protecting already-saturated tones
        max_c = np.max(img, axis=-1, keepdims=True)
        min_c = np.min(img, axis=-1, keepdims=True)
        sat_est = (max_c - min_c) / np.maximum(max_c, np.float32(1e-4))
        midtone_mask = np.clip(1.0 - np.abs(np.clip(luma, 0.0, 1.0) - 0.35) * 1.4, 0.15, 1.0)
        vib_weight = (1.0 - np.clip(sat_est, 0.0, 1.0)) * midtone_mask
        vib_mult = np.float32(1.0) + np.float32(params.vibrance * 0.65) * vib_weight
        img = luma + (img - luma) * vib_mult

    return np.maximum(img, np.float32(0.0)).astype(np.float32)


def apply_selective_color_srgb(srgb: np.ndarray, params: ColorParams) -> np.ndarray:
    """Apply selective HSL adjustments in perceptual sRGB space (skipped if monochrome)."""
    if params.monochrome:
        return srgb
    return _apply_selective_hsl(srgb, params)
