"""Stage 6: Restrained texture processing — luminance sharpening, luma/chroma NR, deterministic grain.

All operations separate luminance (Y) from chroma (Cb, Cr) using Rec.709 coefficients
so sharpening does not introduce chromatic fringing and chroma NR preserves fine luminance detail.
"""

from __future__ import annotations

import cv2
import numpy as np

from .recipes import DetailParams


def _srgb_to_ycbcr(srgb: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    r, g, b = srgb[..., 0], srgb[..., 1], srgb[..., 2]
    y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    cb = (b - y) / 1.8556
    cr = (r - y) / 1.5748
    return y.astype(np.float32), cb.astype(np.float32), cr.astype(np.float32)


def _ycbcr_to_srgb(y: np.ndarray, cb: np.ndarray, cr: np.ndarray) -> np.ndarray:
    r = y + 1.5748 * cr
    g = y - 0.187324 * cb - 0.468124 * cr
    b = y + 1.8556 * cb
    return np.clip(np.stack([r, g, b], axis=-1), 0.0, 1.0).astype(np.float32)


def generate_deterministic_grain(height: int, width: int, amount: float, seed: int) -> np.ndarray:
    """Generate deterministic, reproducible monochrome photographic grain perturbation."""
    amt = float(np.clip(amount, 0.0, 1.0))
    if amt <= 1e-5 or height <= 0 or width <= 0:
        return np.zeros((height, width), dtype=np.float32)
    rng = np.random.Generator(np.random.PCG64(int(seed)))
    noise = rng.normal(loc=0.0, scale=amt * 0.032, size=(height, width)).astype(np.float32)
    return noise


def apply_detail_stage(srgb: np.ndarray, params: DetailParams) -> np.ndarray:
    """Stage 6: Chroma NR -> edge-preserving Luminance NR -> minimal luminance sharpening -> deterministic grain."""
    has_chroma_nr = params.chroma_nr > 1e-4
    has_luma_nr = params.luminance_nr > 1e-4
    has_sharp = params.sharpening_amount > 1e-4
    has_grain = params.grain_amount > 1e-4

    if not (has_chroma_nr or has_luma_nr or has_sharp or has_grain):
        return np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0)

    img = np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0)
    y, cb, cr = _srgb_to_ycbcr(img)

    # 1. Chroma noise reduction (smooths Cb/Cr without softening fine luminance detail)
    if has_chroma_nr:
        sigma_c = float(0.8 + params.chroma_nr * 3.2)
        cb = cv2.GaussianBlur(cb, (0, 0), sigmaX=sigma_c, borderType=cv2.BORDER_REFLECT)
        cr = cv2.GaussianBlur(cr, (0, 0), sigmaX=sigma_c, borderType=cv2.BORDER_REFLECT)

    # 2. Restrained edge-preserving luminance NR via bilateral filter
    if has_luma_nr:
        sigma_color = float(0.015 + params.luminance_nr * 0.065)
        sigma_space = float(1.5 + params.luminance_nr * 3.5)
        denoised_y = cv2.bilateralFilter(y, d=5, sigmaColor=sigma_color, sigmaSpace=sigma_space)
        blend = np.float32(min(0.85, params.luminance_nr * 0.85))
        y = y * (1.0 - blend) + denoised_y * blend

    # 3. Minimal luminance-only unsharp masking (subtle texture definition, avoids harsh halos)
    if has_sharp:
        radius = float(np.clip(params.sharpening_radius, 0.5, 2.5))
        blurred = cv2.GaussianBlur(y, (0, 0), sigmaX=radius, borderType=cv2.BORDER_REFLECT)
        high_pass = y - blurred
        # Softly limit strong high-contrast halos
        soft_hp = np.tanh(high_pass * np.float32(8.0)) / np.float32(8.0)
        strength = np.float32(params.sharpening_amount * 0.75)
        y = np.clip(y + soft_hp * strength, 0.0, 1.0)

    # 4. Optional deterministic luminance-weighted photographic grain (strongest in midtones)
    if has_grain:
        grain = generate_deterministic_grain(y.shape[0], y.shape[1], params.grain_amount, params.grain_seed)
        midtone_envelope = np.clip(4.0 * y * (1.0 - y), 0.15, 1.0).astype(np.float32)
        y = np.clip(y + grain * midtone_envelope, 0.0, 1.0)

    return _ycbcr_to_srgb(y, cb, cr)
