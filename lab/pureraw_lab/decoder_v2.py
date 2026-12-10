"""PureRAW Engine 2.0 (`PureRAW-engine-2.0-r1`) versioned Rec.2020 decoder & bounded cache.

Implements P0 & P1 from ANTIGRAVITY_HANDOFF.md and ENGINE_SPEC.md §1:
- Strict 2x2 Bayer (1B, 2G, 1R) validation — rejects unsupported mosaic layouts clearly.
- Camera WB validation — rejects missing/invalid as-shot multipliers (no silent fallback).
- Exact reference_engine.py rawpy/LibRaw parameters: Rec.2020/D65, 16-bit linear, AHD,
  no_auto_bright=True, adjust_maximum_thr=0.0, highlight_mode=1, user_flip=0, no NR.
- Divides uint16 output by 65535 ONCE into float32.
- Separates sensor-domain CFA clipping (preserving G1 & G2) from decoder RGB rail diagnostics.
- Cache key hashes source SHA-256, decoder build, full effective settings, and orientation policy.
"""

from __future__ import annotations

import json
import time
from collections import OrderedDict
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import numpy as np
import rawpy

from .decoder import libraw_version_string
from .engine_v2 import ENGINE_V2_SCHEMA, V2ValidationError
from .ingestion import compute_sha256, estimate_raw_mosaic_clipping, _read_tiff_dng_tags


V2_DECODER_EFFECTIVE_SETTINGS: dict[str, Any] = {
    "demosaic_algorithm": "AHD",
    "output_color": "Rec2020",
    "output_bps": 16,
    "gamma": [1.0, 1.0],
    "use_camera_wb": True,
    "use_auto_wb": False,
    "user_wb": None,
    "user_flip": 0,
    "no_auto_scale": False,
    "no_auto_bright": True,
    "adjust_maximum_thr": 0.0,
    "bright": 1.0,
    "highlight_mode": 1,
    "half_size": False,
    "four_color_rgb": False,
    "fbdd_noise_reduction": "Off",
    "median_filter_passes": 0,
    "noise_thr": None,
    "exp_shift": None,
    "orientation_policy": "decode_sensor_coords_orient_once_after_render",
}


@dataclass
class DecoderRailDiagnostics:
    exact_zero_pct: dict[str, float]
    exact_max_pct: dict[str, float]
    near_rail_pct: dict[str, float]  # >= 0.995 in uint16/65535

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class DecodedRec2020V2:
    linear_rec2020: np.ndarray          # float32, shape (H, W, 3), sensor coords (user_flip=0)
    source_sha256: str
    width: int
    height: int
    exif_orientation: int
    cfa_pattern: str
    camera_wb_multipliers: list[float]
    rawpy_version: str
    libraw_version: str
    decode_duration_ms: float
    sensor_clipping_pct: dict[str, float]
    decoder_rails: DecoderRailDiagnostics
    effective_settings: dict[str, Any]
    cache_key: str

    def diagnostics_dict(self) -> dict[str, Any]:
        return {
            "schema": ENGINE_V2_SCHEMA,
            "source_sha256": self.source_sha256,
            "width_sensor_coords": self.width,
            "height_sensor_coords": self.height,
            "exif_orientation": self.exif_orientation,
            "cfa_pattern": self.cfa_pattern,
            "camera_wb_multipliers": self.camera_wb_multipliers,
            "rawpy_version": self.rawpy_version,
            "libraw_version": self.libraw_version,
            "working_color_space": "linear_rec2020_d65_float32_decoder_relative",
            "decode_duration_ms": round(self.decode_duration_ms, 2),
            "sensor_clipping_per_cfa_plane_pct": self.sensor_clipping_pct,
            "decoder_rgb_rails": self.decoder_rails.to_dict(),
            "effective_settings": self.effective_settings,
            "cache_key": self.cache_key,
            "headroom_note": (
                "Decoded RGB is a bounded, decoder-relative Rec.2020/D65 reference (uint16 / 65535); "
                "it does NOT provide unbounded sensor headroom."
            ),
        }


def build_v2_decode_cache_key(
    source_sha256: str,
    rawpy_version: str | None = None,
    libraw_version: str | None = None,
    settings: dict[str, Any] | None = None,
) -> str:
    payload = {
        "schema": ENGINE_V2_SCHEMA,
        "source_sha256": source_sha256,
        "rawpy_version": rawpy_version or str(getattr(rawpy, "__version__", "unknown")),
        "libraw_version": libraw_version or libraw_version_string(),
        "settings": settings or V2_DECODER_EFFECTIVE_SETTINGS,
    }
    return json.dumps(payload, sort_keys=True, separators=(",", ":"))


def compute_decoder_rail_diagnostics(rgb_u16: np.ndarray) -> DecoderRailDiagnostics:
    total = float(rgb_u16.shape[0] * rgb_u16.shape[1]) if rgb_u16.size > 0 else 1.0
    names = ("R_2020", "G_2020", "B_2020")
    near_thresh = int(round(65535 * 0.995))
    exact_zero = {}
    exact_max = {}
    near_rail = {}
    for idx, ch in enumerate(names):
        plane = rgb_u16[..., idx]
        exact_zero[ch] = round(float(np.count_nonzero(plane == 0)) / total * 100.0, 4)
        exact_max[ch] = round(float(np.count_nonzero(plane == 65535)) / total * 100.0, 4)
        near_rail[ch] = round(float(np.count_nonzero(plane >= near_thresh)) / total * 100.0, 4)
    return DecoderRailDiagnostics(exact_zero_pct=exact_zero, exact_max_pct=exact_max, near_rail_pct=near_rail)


def decode_v2_dng(path: Path, source_sha256: str | None = None) -> DecodedRec2020V2:
    """Decode a verified 2x2 Bayer DNG into a bounded linear Rec.2020/D65 float32 reference."""
    path = Path(path)
    if not path.is_file():
        raise FileNotFoundError(f"DNG file not found: {path}")

    sha = source_sha256 or compute_sha256(path)
    tiff_meta = _read_tiff_dng_tags(path)
    orientation = int(tiff_meta.get("orientation") or 1)
    if orientation not in range(1, 9):
        orientation = 1

    rawpy_ver = str(getattr(rawpy, "__version__", "unknown"))
    libraw_ver = libraw_version_string()
    settings = dict(V2_DECODER_EFFECTIVE_SETTINGS)
    cache_key = build_v2_decode_cache_key(sha, rawpy_ver, libraw_ver, settings)

    t0 = time.perf_counter()
    with rawpy.imread(str(path)) as raw:
        pattern = raw.raw_pattern
        if pattern is None or pattern.shape != (2, 2):
            raise V2ValidationError(
                f"Unsupported mosaic layout in '{path.name}': expected repeating 2x2 Bayer CFA, "
                f"got {None if pattern is None else pattern.shape}. Linear DNG, ProRAW, and non-Bayer layouts are rejected."
            )
        desc = raw.color_desc.decode("ascii", errors="replace")
        sites = [desc[int(i)] if int(i) < len(desc) else "?" for i in pattern.flat]
        if sorted(sites) != list("BGGR"):
            raise V2ValidationError(
                f"Unsupported CFA sites in '{path.name}': expected one B, two G, and one R site, got {''.join(sites)}."
            )
        cfa_str = "".join(sites)

        wb = np.asarray(raw.camera_whitebalance, dtype=np.float64)
        if wb.ndim != 1 or len(wb) < 3 or not np.all(np.isfinite(wb[:3]) & (wb[:3] > 0.0)):
            raise V2ValidationError(
                f"Missing or invalid as-shot camera white balance multipliers in '{path.name}' (got {wb.tolist()})."
            )

        # Sensor-domain clipping per CFA plane (preserving G and G2)
        try:
            wl_per_ch = [int(x) for x in raw.camera_white_level_per_channel]
        except Exception:
            wl_per_ch = []
        sensor_clip = estimate_raw_mosaic_clipping(
            raw.raw_image_visible,
            raw.raw_colors_visible,
            raw.color_desc,
            int(raw.white_level),
            wl_per_ch,
        )

        # Exact approved reference_engine.py rawpy.postprocess call
        rgb_u16 = raw.postprocess(
            demosaic_algorithm=rawpy.DemosaicAlgorithm.AHD,
            output_color=rawpy.ColorSpace.Rec2020,
            output_bps=16,
            gamma=(1.0, 1.0),
            use_camera_wb=True,
            use_auto_wb=False,
            user_wb=None,
            user_flip=0,
            no_auto_scale=False,
            no_auto_bright=True,
            adjust_maximum_thr=0.0,
            bright=1.0,
            highlight_mode=1,
            half_size=False,
            four_color_rgb=False,
            fbdd_noise_reduction=rawpy.FBDDNoiseReductionMode.Off,
            median_filter_passes=0,
            noise_thr=None,
            exp_shift=None,
        )

    rails = compute_decoder_rail_diagnostics(rgb_u16)
    # Divide uint16 by 65535 exactly once into float32
    linear_rec2020 = rgb_u16.astype(np.float32) / np.float32(65535.0)
    del rgb_u16
    elapsed_ms = (time.perf_counter() - t0) * 1000.0

    return DecodedRec2020V2(
        linear_rec2020=linear_rec2020,
        source_sha256=sha,
        width=int(linear_rec2020.shape[1]),
        height=int(linear_rec2020.shape[0]),
        exif_orientation=orientation,
        cfa_pattern=cfa_str,
        camera_wb_multipliers=[round(float(x), 6) for x in wb],
        rawpy_version=rawpy_ver,
        libraw_version=libraw_ver,
        decode_duration_ms=elapsed_ms,
        sensor_clipping_pct=sensor_clip,
        decoder_rails=rails,
        effective_settings=settings,
        cache_key=cache_key,
    )


class BoundedV2DecodeCache:
    """Bounded LRU cache keyed by source SHA-256, decoder build, effective settings & orientation policy."""

    def __init__(self, max_entries: int = 2) -> None:
        self._max_entries = max(1, int(max_entries))
        self._cache: OrderedDict[str, DecodedRec2020V2] = OrderedDict()
        self.hits: int = 0
        self.misses: int = 0

    def get_or_decode(self, path: Path, source_sha256: str | None = None) -> DecodedRec2020V2:
        sha = source_sha256 or compute_sha256(path)
        key = build_v2_decode_cache_key(sha)
        existing = self._cache.get(key)
        if existing is not None:
            self.hits += 1
            self._cache.move_to_end(key)
            return existing
        self.misses += 1
        decoded = decode_v2_dng(path, source_sha256=sha)
        self._cache[decoded.cache_key] = decoded
        while len(self._cache) > self._max_entries:
            self._cache.popitem(last=False)
        return decoded

    def clear(self) -> None:
        self._cache.clear()
        self.hits = 0
        self.misses = 0

    def __len__(self) -> int:
        return len(self._cache)
