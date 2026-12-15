"""Modular pipeline orchestrator with bounded decode LRU caching and stage timing diagnostics."""

from __future__ import annotations

import time
from collections import OrderedDict
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import cv2
import numpy as np

from .color import apply_creative_color_linear, apply_selective_color_srgb, linear_to_srgb
from .decoder import DecodedReference, decode_reference_dng
from .detail import apply_detail_stage
from .recipes import DecoderAssumptions, LabRecipe
from .tone import ClippingStats, apply_exposure_linear, apply_tone_stage, compute_clipping_stats


@dataclass
class RenderResult:
    srgb: np.ndarray                 # float32 [0, 1], shape (H, W, 3)
    reference_srgb: np.ndarray       # float32 [0, 1] linear->sRGB baseline (no creative edits)
    clipping: ClippingStats
    stage_timings_ms: dict[str, float]
    total_duration_ms: float
    output_width: int
    output_height: int
    is_preview: bool
    decoder_info: dict[str, Any]

    def diagnostics_dict(self, source_sha256: str | None, recipe: LabRecipe) -> dict[str, Any]:
        return {
            "source_sha256": source_sha256,
            "recipe_schema_version": recipe.schema_version,
            "engine_version": recipe.engine_version,
            "profile_name": recipe.profile_name,
            "decoder": self.decoder_info,
            "output_width": self.output_width,
            "output_height": self.output_height,
            "is_preview": self.is_preview,
            "total_duration_ms": round(self.total_duration_ms, 2),
            "stage_timings_ms": {k: round(v, 2) for k, v in self.stage_timings_ms.items()},
            "clipping": self.clipping.to_dict(),
            "recipe": recipe.to_dict(),
        }


class BoundedDecodeCache:
    """Bounded LRU cache for decoded linear float32 arrays to prevent RAM bloat on Windows laptops."""

    def __init__(self, max_entries: int = 3) -> None:
        self._max_entries = max(1, int(max_entries))
        self._cache: OrderedDict[tuple[Any, ...], DecodedReference] = OrderedDict()

    def get(self, key: tuple[Any, ...]) -> DecodedReference | None:
        val = self._cache.get(key)
        if val is not None:
            self._cache.move_to_end(key)
        return val

    def put(self, key: tuple[Any, ...], value: DecodedReference) -> None:
        if key in self._cache:
            self._cache.move_to_end(key)
        self._cache[key] = value
        while len(self._cache) > self._max_entries:
            self._cache.popitem(last=False)

    def clear(self) -> None:
        self._cache.clear()

    def __len__(self) -> int:
        return len(self._cache)


def downsample_linear(linear_rgb: np.ndarray, max_long_edge: int) -> np.ndarray:
    """Area-downsample a linear float32 array for interactive preview adjustments."""
    h, w = linear_rgb.shape[:2]
    long_edge = max(h, w)
    if max_long_edge <= 0 or long_edge <= max_long_edge:
        return linear_rgb
    scale = float(max_long_edge) / float(long_edge)
    new_w = max(1, int(round(w * scale)))
    new_h = max(1, int(round(h * scale)))
    return cv2.resize(linear_rgb, (new_w, new_h), interpolation=cv2.INTER_AREA).astype(np.float32)


class LabPipeline:
    """Runs PureRAW Lab's modular development pipeline with bounded decode caching."""

    def __init__(self, max_cached_decodes: int = 3) -> None:
        self.decode_cache = BoundedDecodeCache(max_entries=max_cached_decodes)

    def get_decoded(
        self,
        dng_path: Path,
        assumptions: DecoderAssumptions,
        half_size: bool = False,
        custom_wb: list[float] | None = None,
    ) -> DecodedReference:
        stat = dng_path.stat()
        key = (
            str(dng_path.resolve()),
            stat.st_mtime_ns,
            stat.st_size,
            assumptions.demosaic_algorithm.upper(),
            assumptions.white_balance_mode,
            assumptions.no_auto_bright,
            assumptions.highlight_mode,
            assumptions.disable_libraw_nr,
            half_size,
            tuple(custom_wb) if custom_wb else None,
        )
        cached = self.decode_cache.get(key)
        if cached is not None:
            return cached
        decoded = decode_reference_dng(dng_path, assumptions=assumptions, custom_wb=custom_wb, half_size=half_size)
        self.decode_cache.put(key, decoded)
        return decoded

    def process_linear_array(
        self,
        linear_rgb: np.ndarray,
        recipe: LabRecipe,
        decoder_info: dict[str, Any] | None = None,
        preview_max_edge: int | None = None,
    ) -> RenderResult:
        """Process a linear sRGB float32 array through Stages 3 -> 6 cleanly."""
        r = recipe.clamped()
        t_total = time.perf_counter()
        timings: dict[str, float] = {}

        t0 = time.perf_counter()
        working = downsample_linear(linear_rgb, preview_max_edge) if preview_max_edge else linear_rgb
        is_preview = preview_max_edge is not None and working.shape[:2] != linear_rgb.shape[:2]
        reference_srgb = linear_to_srgb(working)
        timings["prepare_ms"] = (time.perf_counter() - t0) * 1000.0

        # Stage 3: Exposure
        t0 = time.perf_counter()
        img = apply_exposure_linear(working, r.exposure.exposure_ev)
        timings["exposure_ms"] = (time.perf_counter() - t0) * 1000.0

        # Stage 4a: Linear creative colour (WB shift, gains, 3x3 matrix, mono/sat/vibrance)
        t0 = time.perf_counter()
        img = apply_creative_color_linear(img, r.color)
        timings["color_linear_ms"] = (time.perf_counter() - t0) * 1000.0

        # Stage 5: Highlight shoulder + sRGB OETF + monotonic photographic tone curve
        t0 = time.perf_counter()
        srgb = apply_tone_stage(img, r.tone)
        timings["tone_ms"] = (time.perf_counter() - t0) * 1000.0

        # Stage 4b: Selective HSL (perceptual sRGB space)
        t0 = time.perf_counter()
        srgb = apply_selective_color_srgb(srgb, r.color)
        timings["selective_hsl_ms"] = (time.perf_counter() - t0) * 1000.0

        # Stage 6: Detail processing (chroma NR, luma NR, sharpening, deterministic grain)
        t0 = time.perf_counter()
        srgb = apply_detail_stage(srgb, r.detail)
        timings["detail_ms"] = (time.perf_counter() - t0) * 1000.0

        clipping = compute_clipping_stats(srgb)
        total_ms = (time.perf_counter() - t_total) * 1000.0

        return RenderResult(
            srgb=srgb,
            reference_srgb=reference_srgb,
            clipping=clipping,
            stage_timings_ms=timings,
            total_duration_ms=total_ms,
            output_width=int(srgb.shape[1]),
            output_height=int(srgb.shape[0]),
            is_preview=is_preview,
            decoder_info=decoder_info or {"decoder_version": "synthetic/direct-linear"},
        )

    def render_dng(
        self,
        dng_path: Path,
        recipe: LabRecipe,
        preview_max_edge: int | None = None,
        custom_wb: list[float] | None = None,
    ) -> RenderResult:
        """Decode (cached) and render a DNG file at preview or full native resolution."""
        # Use full demosaic when full-res requested; half_size optional only if desired (we keep full demosaic cached cleanly for 100% crop accuracy!)
        decoded = self.get_decoded(dng_path, assumptions=recipe.decoder, half_size=False, custom_wb=custom_wb)
        return self.process_linear_array(
            decoded.linear_rgb,
            recipe=recipe,
            decoder_info=decoded.diagnostics_dict(),
            preview_max_edge=preview_max_edge,
        )
