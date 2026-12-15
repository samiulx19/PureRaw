"""Stages 3a & 5: Scene-referred exposure and mathematically monotonic photographic tone mapping.

Design invariants:
- Exposure operates strictly in linear space (`linear * 2^EV`) without premature highlight clipping.
- Highlight compression uses a C^1-continuous analytical hyperbolic shoulder that smoothly rolls
  linear headroom `[0, +inf)` into `[0, 1]` before / during perceptual tone shaping.
- Tone curve shaping uses PCHIP (Piecewise Cubic Hermite Interpolating Polynomial) on strictly
  increasing control points, mathematically guaranteeing monotonicity (`dy/dx >= 0`) with zero
  ringing or tonal inversion.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass
from typing import Any

import numpy as np
from scipy.interpolate import PchipInterpolator

from .color import linear_to_srgb
from .recipes import ToneParams


@dataclass
class ClippingStats:
    highlight_clipped_pct: float
    shadow_clipped_pct: float
    channel_highlight_pct: dict[str, float]
    channel_shadow_pct: dict[str, float]

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def apply_exposure_linear(linear_rgb: np.ndarray, exposure_ev: float) -> np.ndarray:
    """Apply scene-referred exposure compensation in linear space (2^EV)."""
    ev = float(np.clip(exposure_ev, -4.0, 4.0))
    if abs(ev) < 1e-6:
        return np.asarray(linear_rgb, dtype=np.float32)
    gain = np.float32(2.0 ** ev)
    return (np.asarray(linear_rgb, dtype=np.float32) * gain).astype(np.float32)


def apply_highlight_shoulder_linear(linear_rgb: np.ndarray, compression: float, shoulder_srgb: float) -> np.ndarray:
    """C^1-continuous analytical highlight shoulder compressing unbounded linear values into [0, 1].

    For `x <= knee`, output is exact identity (`y = x`).
    For `x > knee`, `y = knee + (1 - knee) * tanh_like((x - knee) / scale)` which smoothly
    approaches 1.0 monotonically with derivative 1.0 at `x = knee`.
    """
    x = np.maximum(np.asarray(linear_rgb, dtype=np.float32), np.float32(0.0))
    comp = float(np.clip(compression, 0.0, 1.0))
    # Map perceptual shoulder_srgb [0.55, 0.95] to linear knee roughly in [0.26, 0.89]
    s = float(np.clip(shoulder_srgb, 0.55, 0.95))
    linear_knee = float(((s + 0.055) / 1.055) ** 2.4)
    # Stronger compression lowers the knee slightly and widens roll-off
    knee = np.float32(np.clip(linear_knee * (1.0 - 0.35 * comp), 0.15, 0.92))
    headroom = np.float32(1.0 - float(knee))
    if comp <= 1e-5:
        # Even at 0 compression, apply gentle safety roll-off only above 0.92 for >1.0 exposure headroom
        knee = np.float32(0.92)
        headroom = np.float32(0.08)

    above = np.maximum(x - knee, np.float32(0.0))
    # Rational C^1 knee: y = knee + headroom * (above / (above + headroom))
    # Derivative at above=0 is exactly 1.0; strictly increasing; asymptote = 1.0!
    compressed = knee + headroom * (above / (above + headroom))
    return np.where(x <= knee, x, compressed).astype(np.float32)


def build_tone_curve_control_points(params: ToneParams) -> tuple[np.ndarray, np.ndarray]:
    """Build 5 strictly monotonic control points in perceptual sRGB [0, 1] space."""
    bp = float(np.clip(params.black_point, 0.0, 0.15))
    wp = float(np.clip(params.white_point, max(0.85, bp + 0.2), 1.0))
    shadows = float(np.clip(params.shadows, -0.5, 0.5))
    contrast = float(np.clip(params.midtone_contrast, -0.5, 0.5))
    scurve = float(np.clip(params.s_curve_strength, 0.0, 0.5))
    comp = float(np.clip(params.highlight_compression, 0.0, 1.0))

    # Normalized anchor x positions
    xs = np.array([0.0, 0.25, 0.50, 0.75, 1.0], dtype=np.float64)

    # Shadow (x=0.25): shadows lift/deepen, contrast & S-curve pull shadows gently
    y1 = 0.25 + shadows * 0.14 - (contrast * 0.08 + scurve * 0.10)
    y1 = min(0.44, max(0.06, y1))

    # Midtone (x=0.50): mild shadow influence, anchored cleanly
    y2 = 0.50 + shadows * 0.04
    y2 = min(0.68, max(y1 + 0.07, y2))

    # Highlight (x=0.75): contrast & S-curve lift upper mids while compression restrains highlights
    y3 = 0.75 + (contrast * 0.08 + scurve * 0.09) - comp * 0.07
    y3 = min(0.94, max(y2 + 0.07, y3))

    # White anchor gently reflects highlight compression cap without abrupt clipping
    y4 = 1.0 - comp * 0.012
    y4 = min(1.0, max(y3 + 0.03, y4))

    ys = np.array([0.0, y1, y2, y3, y4], dtype=np.float64)

    # Apply black_point / white_point mapping to input x domain via normalized ramp evaluation
    # (kept as [0, 1] -> [0, 1] spline; bp/wp applied before spline in evaluate_tone_curve)
    return xs, ys


def evaluate_tone_curve_srgb(x_srgb: np.ndarray, params: ToneParams) -> np.ndarray:
    """Evaluate the monotonic photographic tone curve on perceptual sRGB values in [0, 1]."""
    x = np.clip(np.asarray(x_srgb, dtype=np.float32), 0.0, 1.0)
    bp = np.float32(np.clip(params.black_point, 0.0, 0.15))
    wp = np.float32(np.clip(params.white_point, max(0.85, float(bp) + 0.2), 1.0))

    # Linearly remap [bp, wp] -> [0, 1]
    span = np.maximum(wp - bp, np.float32(0.05))
    remapped = np.clip((x - bp) / span, 0.0, 1.0)

    xs, ys = build_tone_curve_control_points(params)
    pchip = PchipInterpolator(xs, ys)
    # Build fast 4096-entry LUT for O(N) vectorized evaluation with <0.0002 error
    lut_x = np.linspace(0.0, 1.0, 4096, dtype=np.float64)
    lut_y = np.clip(pchip(lut_x), 0.0, 1.0).astype(np.float32)

    idx_f = remapped * np.float32(4095.0)
    idx0 = np.floor(idx_f).astype(np.int32)
    idx1 = np.minimum(idx0 + 1, 4095)
    frac = idx_f - idx0
    out = lut_y[idx0] * (1.0 - frac) + lut_y[idx1] * frac
    return np.clip(out, 0.0, 1.0).astype(np.float32)


def sample_curve_for_plot(params: ToneParams, num_points: int = 256) -> tuple[np.ndarray, np.ndarray]:
    """Return (x, y) arrays for tone-curve visualization and monotonicity tests."""
    ramp = np.linspace(0.0, 1.0, num_points, dtype=np.float32)
    y = evaluate_tone_curve_srgb(ramp, params)
    return ramp, y


def apply_tone_stage(linear_rgb: np.ndarray, params: ToneParams) -> np.ndarray:
    """Stage 5: Linear highlight shoulder -> sRGB OETF (once!) -> monotonic photographic curve."""
    compressed_linear = apply_highlight_shoulder_linear(
        linear_rgb,
        compression=params.highlight_compression,
        shoulder_srgb=params.highlight_shoulder,
    )
    srgb = linear_to_srgb(compressed_linear)
    return evaluate_tone_curve_srgb(srgb, params)


def compute_clipping_stats(srgb: np.ndarray, high_thresh: float = 0.996, low_thresh: float = 0.004) -> ClippingStats:
    """Measure highlight and shadow clipping on display-referred sRGB [0, 1]."""
    arr = np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0)
    total = float(arr.shape[0] * arr.shape[1]) if arr.size > 0 else 1.0
    hi_any = float(np.count_nonzero(np.any(arr >= high_thresh, axis=2))) / total * 100.0
    lo_all = float(np.count_nonzero(np.all(arr <= low_thresh, axis=2))) / total * 100.0

    names = ("R", "G", "B")
    ch_hi = {names[i]: round(float(np.count_nonzero(arr[..., i] >= high_thresh)) / total * 100.0, 4) for i in range(3)}
    ch_lo = {names[i]: round(float(np.count_nonzero(arr[..., i] <= low_thresh)) / total * 100.0, 4) for i in range(3)}
    return ClippingStats(
        highlight_clipped_pct=round(hi_any, 4),
        shadow_clipped_pct=round(lo_all, 4),
        channel_highlight_pct=ch_hi,
        channel_shadow_pct=ch_lo,
    )


def render_clipping_overlay(srgb: np.ndarray, high_thresh: float = 0.996, low_thresh: float = 0.004) -> np.ndarray:
    """Visualize highlight clipping in red and crushed shadow clipping in blue."""
    vis = np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0).copy()
    hi = np.any(vis >= high_thresh, axis=2)
    lo = np.all(vis <= low_thresh, axis=2)
    vis[hi] = np.array([1.0, 0.15, 0.15], dtype=np.float32)
    vis[lo] = np.array([0.15, 0.45, 1.0], dtype=np.float32)
    return vis
