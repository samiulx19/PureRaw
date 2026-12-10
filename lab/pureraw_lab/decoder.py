"""Stage 2: Explicit, repeatable reference RAW development via rawpy/LibRaw.

Explicitly documents what LibRaw performs (black subtraction, WB, demosaic,
camera-to-linear-sRGB conversion) and measures decoder-level highlight clipping.
Does NOT claim LibRaw output is untouched Bayer data or identical to Apple CIRAWFilter.
"""

from __future__ import annotations

import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import numpy as np
import rawpy

from .recipes import DecoderAssumptions


DEMOSAIC_ALGORITHMS: dict[str, rawpy.DemosaicAlgorithm] = {
    "AHD": rawpy.DemosaicAlgorithm.AHD,
    "DCB": rawpy.DemosaicAlgorithm.DCB,
    "DHT": rawpy.DemosaicAlgorithm.DHT,
    "PPG": rawpy.DemosaicAlgorithm.PPG,
    "VNG": rawpy.DemosaicAlgorithm.VNG,
    "LINEAR": rawpy.DemosaicAlgorithm.LINEAR,
}


@dataclass
class DecodedReference:
    linear_rgb: np.ndarray          # float32, shape (H, W, 3), linear sRGB [0, 1]
    width: int
    height: int
    decoder_version: str
    demosaic_algorithm: str
    white_balance_mode: str
    working_color_space: str
    decode_duration_ms: float
    clipped_pixels_pct: float       # % of pixels reaching >= 0.9999 in any channel after LibRaw decode
    zero_pixels_pct: float          # % of pixels clamped to 0.0 in all channels
    half_size: bool

    def diagnostics_dict(self) -> dict[str, Any]:
        return {
            "width": self.width,
            "height": self.height,
            "decoder_version": self.decoder_version,
            "demosaic_algorithm": self.demosaic_algorithm,
            "white_balance_mode": self.white_balance_mode,
            "working_color_space": self.working_color_space,
            "decode_duration_ms": round(self.decode_duration_ms, 2),
            "decoder_clipped_pixels_pct": round(self.clipped_pixels_pct, 4),
            "decoder_zero_pixels_pct": round(self.zero_pixels_pct, 4),
            "half_size": self.half_size,
        }


def libraw_version_string() -> str:
    try:
        v = rawpy.libraw_version
        if isinstance(v, tuple):
            return "LibRaw " + ".".join(str(x) for x in v)
        return f"LibRaw {v}"
    except Exception:
        return f"rawpy {getattr(rawpy, '__version__', 'unknown')}"


def decode_reference_dng(
    path: Path,
    assumptions: DecoderAssumptions | None = None,
    custom_wb: list[float] | None = None,
    half_size: bool = False,
) -> DecodedReference:
    """Decode a Bayer DNG into a documented linear 16-bit -> float32 sRGB reference image."""
    cfg = assumptions or DecoderAssumptions()
    t0 = time.perf_counter()

    algo = DEMOSAIC_ALGORITHMS.get(cfg.demosaic_algorithm.upper(), rawpy.DemosaicAlgorithm.AHD)

    wb_kwargs: dict[str, Any] = {}
    if cfg.white_balance_mode == "camera":
        wb_kwargs["use_camera_wb"] = True
        wb_kwargs["use_auto_wb"] = False
    elif cfg.white_balance_mode == "auto":
        wb_kwargs["use_camera_wb"] = False
        wb_kwargs["use_auto_wb"] = True
    elif cfg.white_balance_mode == "custom" and custom_wb and len(custom_wb) == 4:
        wb_kwargs["user_wb"] = list(custom_wb)
        wb_kwargs["use_camera_wb"] = False
        wb_kwargs["use_auto_wb"] = False
    else:
        # Daylight / neutral LibRaw fallback
        wb_kwargs["use_camera_wb"] = False
        wb_kwargs["use_auto_wb"] = False

    with rawpy.imread(str(path)) as raw:
        rgb16 = raw.postprocess(
            demosaic_algorithm=algo,
            half_size=half_size,
            output_color=rawpy.ColorSpace.sRGB,
            gamma=(1.0, 1.0),  # Strictly linear output; sRGB OETF applied once in Stage 5
            output_bps=16,
            no_auto_bright=cfg.no_auto_bright,
            fbdd_noise_reduction=rawpy.FBDDNoiseReductionMode.Off if cfg.disable_libraw_nr else rawpy.FBDDNoiseReductionMode.Light,
            highlight_mode=cfg.highlight_mode,
            **wb_kwargs,
        )

    linear_rgb = np.asarray(rgb16, dtype=np.float32) / 65535.0
    del rgb16

    clipped_mask = np.any(linear_rgb >= 0.9999, axis=2)
    zero_mask = np.all(linear_rgb <= 1e-6, axis=2)
    total = float(linear_rgb.shape[0] * linear_rgb.shape[1]) if linear_rgb.size > 0 else 1.0
    elapsed_ms = (time.perf_counter() - t0) * 1000.0

    return DecodedReference(
        linear_rgb=linear_rgb,
        width=int(linear_rgb.shape[1]),
        height=int(linear_rgb.shape[0]),
        decoder_version=f"rawpy {getattr(rawpy, '__version__', '?')} / {libraw_version_string()}",
        demosaic_algorithm=cfg.demosaic_algorithm.upper(),
        white_balance_mode=cfg.white_balance_mode,
        working_color_space="linear_srgb_float32",
        decode_duration_ms=elapsed_ms,
        clipped_pixels_pct=(float(np.count_nonzero(clipped_mask)) / total) * 100.0,
        zero_pixels_pct=(float(np.count_nonzero(zero_mask)) / total) * 100.0,
        half_size=half_size,
    )


def normalize_raw_bayer_counts(
    raw_counts: np.ndarray,
    black_level: float,
    white_level: float,
) -> np.ndarray:
    """Deterministic linear normalization helper for synthetic/sensor black- & white-level tests."""
    if white_level <= black_level:
        raise ValueError("white_level must be strictly greater than black_level")
    norm = (raw_counts.astype(np.float32) - np.float32(black_level)) / np.float32(white_level - black_level)
    return np.clip(norm, 0.0, 1.0)
