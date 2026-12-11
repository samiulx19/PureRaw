"""PureRAW Engine 2.0 versioned Rec.2020 decoder policies (`v2-r1` & qualified `v2-r2`) and bounded cache.

Preserves `PureRAW-decoder-v2-r1` verbatim for research reproducibility alongside the V0.7.2
empirically qualified `PureRAW-decoder-v2-r2` policy:
- `PureRAW-decoder-v2-r1`: LibRaw `highlight_mode=1` (Unclip), `uint16 / 65535.0`, no WB-headroom or
  DNG `BaselineExposure` rescaling.
- `PureRAW-decoder-v2-r2`: LibRaw `highlight_mode=2` (Blend — eliminates magenta cast on partial & full
  sensor saturation while preserving unclipped control colours), followed in float32 by:
  (1) single verified WB-headroom rescaling `max(wb[:3]) / min(wb[:3])`, undoing LibRaw's integer-packing
      attenuation while preserving float32 headroom > 1.0 into Engine 2.0's C^1 tone shoulder; and
  (2) single explicit DNG `BaselineExposure` (`2^BE`) application (verified never applied by LibRaw under
      `no_auto_bright=True, adjust_maximum_thr=0.0, bright=1.0, exp_shift=None`).

Invariants shared by all V2 policies:
- Strict 2x2 Bayer (1B, 2G, 1R) validation — rejects Linear DNG, ProRAW, and non-Bayer layouts.
- Strict as-shot camera WB validation — rejects missing/invalid multipliers (no silent fallback).
- Single orientation pass (always decodes in sensor coords `user_flip=0`).
- Separated sensor-domain CFA clipping (G & G2 preserved) and raw uint16 decoder rail diagnostics.
- Cache key hashes source SHA-256, decoder build, decoder policy ID, and full effective settings.
"""

from __future__ import annotations

import json
import math
import time
from collections import OrderedDict
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import numpy as np
import rawpy

from . import DECODER_V2_R1_POLICY_ID, DECODER_V2_R2_POLICY_ID
from .decoder import libraw_version_string
from .engine_v2 import ENGINE_V2_SCHEMA, V2ValidationError
from .ingestion import _read_tiff_dng_tags, compute_sha256, estimate_raw_mosaic_clipping

MAX_ABS_BASELINE_EXPOSURE_EV = 4.0


@dataclass(frozen=True)
class DecoderPolicyV2:
    policy_id: str
    highlight_mode: int
    apply_wb_headroom_normalization: bool
    apply_baseline_exposure: bool
    description: str

    def effective_settings_dict(self) -> dict[str, Any]:
        return {
            "decoder_policy_id": self.policy_id,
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
            "highlight_mode": int(self.highlight_mode),
            "apply_wb_headroom_normalization": bool(self.apply_wb_headroom_normalization),
            "apply_baseline_exposure": bool(self.apply_baseline_exposure),
            "half_size": False,
            "four_color_rgb": False,
            "fbdd_noise_reduction": "Off",
            "median_filter_passes": 0,
            "noise_thr": None,
            "exp_shift": None,
            "orientation_policy": "decode_sensor_coords_orient_once_after_render",
        }


DECODER_POLICY_V2_R1 = DecoderPolicyV2(
    policy_id=DECODER_V2_R1_POLICY_ID,
    highlight_mode=1,
    apply_wb_headroom_normalization=False,
    apply_baseline_exposure=False,
    description=(
        "Original V0.7 research baseline: LibRaw highlight_mode=1 (Unclip), "
        "raw uint16/65535 without WB-headroom or DNG BaselineExposure rescaling."
    ),
)

DECODER_POLICY_V2_R2 = DecoderPolicyV2(
    policy_id=DECODER_V2_R2_POLICY_ID,
    highlight_mode=2,
    apply_wb_headroom_normalization=True,
    apply_baseline_exposure=True,
    description=(
        "Qualified V0.7.2 default: LibRaw highlight_mode=2 (Blend), single verified WB-headroom "
        "rescaling max(wb)/min(wb) in float32, and single DNG BaselineExposure application."
    ),
)

DECODER_POLICIES_V2: dict[str, DecoderPolicyV2] = {
    DECODER_POLICY_V2_R2.policy_id: DECODER_POLICY_V2_R2,
    DECODER_POLICY_V2_R1.policy_id: DECODER_POLICY_V2_R1,
}

DEFAULT_DECODER_POLICY_V2: DecoderPolicyV2 = DECODER_POLICY_V2_R2

# Backwards-compatible alias referencing the original v2-r1 settings dictionary
V2_DECODER_EFFECTIVE_SETTINGS: dict[str, Any] = DECODER_POLICY_V2_R1.effective_settings_dict()


def resolve_decoder_policy(policy: DecoderPolicyV2 | str | None = None) -> DecoderPolicyV2:
    if policy is None:
        return DEFAULT_DECODER_POLICY_V2
    if isinstance(policy, DecoderPolicyV2):
        return policy
    if isinstance(policy, str) and policy in DECODER_POLICIES_V2:
        return DECODER_POLICIES_V2[policy]
    raise V2ValidationError(
        f"Unknown V2 decoder policy '{policy}'. Supported policies: {list(DECODER_POLICIES_V2.keys())}."
    )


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
    decoder_policy_id: str = DECODER_V2_R2_POLICY_ID
    baseline_exposure_ev_tag: float | None = None
    baseline_exposure_ev_applied: float = 0.0
    wb_headroom_scale_applied: float = 1.0
    total_decoder_normalization_scale: float = 1.0
    total_decoder_normalization_ev: float = 0.0

    def diagnostics_dict(self) -> dict[str, Any]:
        headroom_note = (
            "Decoded with PureRAW-decoder-v2-r2: float32 Rec.2020/D65 preserves blended highlight "
            "values above 1.0 after single WB-headroom and DNG BaselineExposure rescaling; "
            "already-saturated sensor sites are NOT optically recovered."
            if self.decoder_policy_id == DECODER_V2_R2_POLICY_ID
            else "Decoded RGB is a bounded, decoder-relative Rec.2020/D65 reference (uint16 / 65535); "
            "it does NOT provide unbounded sensor headroom."
        )
        return {
            "schema": ENGINE_V2_SCHEMA,
            "decoder_policy_id": self.decoder_policy_id,
            "source_sha256": self.source_sha256,
            "width_sensor_coords": self.width,
            "height_sensor_coords": self.height,
            "exif_orientation": self.exif_orientation,
            "cfa_pattern": self.cfa_pattern,
            "camera_wb_multipliers": self.camera_wb_multipliers,
            "baseline_exposure_ev_tag": round(self.baseline_exposure_ev_tag, 4) if self.baseline_exposure_ev_tag is not None else None,
            "baseline_exposure_ev_applied": round(self.baseline_exposure_ev_applied, 4),
            "wb_headroom_scale_applied": round(self.wb_headroom_scale_applied, 6),
            "total_decoder_normalization_scale": round(self.total_decoder_normalization_scale, 6),
            "total_decoder_normalization_ev": round(self.total_decoder_normalization_ev, 4),
            "rawpy_version": self.rawpy_version,
            "libraw_version": self.libraw_version,
            "working_color_space": "linear_rec2020_d65_float32_decoder_relative",
            "decode_duration_ms": round(self.decode_duration_ms, 2),
            "sensor_clipping_per_cfa_plane_pct": self.sensor_clipping_pct,
            "decoder_rgb_rails": self.decoder_rails.to_dict(),
            "effective_settings": self.effective_settings,
            "cache_key": self.cache_key,
            "headroom_note": headroom_note,
        }


def build_v2_decode_cache_key(
    source_sha256: str,
    rawpy_version: str | None = None,
    libraw_version: str | None = None,
    settings: dict[str, Any] | None = None,
    policy: DecoderPolicyV2 | str | None = None,
) -> str:
    pol = resolve_decoder_policy(policy)
    eff_settings = settings if settings is not None else pol.effective_settings_dict()
    payload = {
        "schema": ENGINE_V2_SCHEMA,
        "decoder_policy_id": eff_settings.get("decoder_policy_id", pol.policy_id),
        "source_sha256": source_sha256,
        "rawpy_version": rawpy_version or str(getattr(rawpy, "__version__", "unknown")),
        "libraw_version": libraw_version or libraw_version_string(),
        "settings": eff_settings,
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


def decode_v2_dng(
    path: Path,
    source_sha256: str | None = None,
    *,
    policy: DecoderPolicyV2 | str | None = None,
) -> DecodedRec2020V2:
    """Decode a verified 2x2 Bayer DNG into a linear Rec.2020/D65 float32 reference under the chosen policy."""
    path = Path(path)
    if not path.is_file():
        raise FileNotFoundError(f"DNG file not found: {path}")

    pol = resolve_decoder_policy(policy)
    sha = source_sha256 or compute_sha256(path)
    tiff_meta = _read_tiff_dng_tags(path)
    orientation = int(tiff_meta.get("orientation") or 1)
    if orientation not in range(1, 9):
        orientation = 1

    raw_be_tag = tiff_meta.get("baseline_exposure_ev")
    be_tag_float: float | None = None
    if raw_be_tag is not None:
        try:
            f_be = float(raw_be_tag)
            if math.isfinite(f_be):
                be_tag_float = f_be
        except Exception:
            be_tag_float = None

    rawpy_ver = str(getattr(rawpy, "__version__", "unknown"))
    libraw_ver = libraw_version_string()
    settings = pol.effective_settings_dict()
    cache_key = build_v2_decode_cache_key(sha, rawpy_ver, libraw_ver, settings, policy=pol)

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

        # Explicit LibRaw postprocess call with policy highlight_mode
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
            highlight_mode=int(pol.highlight_mode),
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

    # Deterministic decoder-boundary exposure normalization (v2-r2 only; v2-r1 keeps scale=1.0)
    wb_scale = 1.0
    if pol.apply_wb_headroom_normalization and int(pol.highlight_mode) != 0:
        wb3 = wb[:3]
        wb_scale = float(np.max(wb3) / np.min(wb3))

    be_applied = 0.0
    if pol.apply_baseline_exposure and be_tag_float is not None:
        be_applied = float(np.clip(be_tag_float, -MAX_ABS_BASELINE_EXPOSURE_EV, MAX_ABS_BASELINE_EXPOSURE_EV))

    total_scale = float(wb_scale * (2.0 ** be_applied))
    total_ev = float(math.log2(max(total_scale, 1e-12)))
    if abs(total_scale - 1.0) > 1e-7:
        linear_rec2020 = (linear_rec2020 * np.float32(total_scale)).astype(np.float32, copy=False)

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
        decoder_policy_id=pol.policy_id,
        baseline_exposure_ev_tag=be_tag_float,
        baseline_exposure_ev_applied=be_applied,
        wb_headroom_scale_applied=wb_scale,
        total_decoder_normalization_scale=total_scale,
        total_decoder_normalization_ev=total_ev,
    )


class BoundedV2DecodeCache:
    """Bounded LRU cache keyed by source SHA-256, decoder build, policy ID, effective settings & orientation policy."""

    def __init__(self, max_entries: int = 3) -> None:
        self._max_entries = max(1, int(max_entries))
        self._cache: OrderedDict[str, DecodedRec2020V2] = OrderedDict()
        self.hits: int = 0
        self.misses: int = 0

    def get_or_decode(
        self,
        path: Path,
        source_sha256: str | None = None,
        *,
        policy: DecoderPolicyV2 | str | None = None,
    ) -> DecodedRec2020V2:
        pol = resolve_decoder_policy(policy)
        sha = source_sha256 or compute_sha256(path)
        key = build_v2_decode_cache_key(sha, policy=pol)
        existing = self._cache.get(key)
        if existing is not None:
            self.hits += 1
            self._cache.move_to_end(key)
            return existing
        self.misses += 1
        decoded = decode_v2_dng(path, source_sha256=sha, policy=pol)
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
