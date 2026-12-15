"""Production Desktop Lab interface to the frozen PureRAW Signature G3.1 renderer.

Authoritative-reference invariant:
- Never re-implements or drifts from the frozen mathematics in
  `research/signature-gen3/signature_g3.py`, `research/signature-gen3/signature_g3_1_candidates.json`,
  `research/engine-v2/experimental_profiles.json`, or `lab/pureraw_lab/engine_v2.py`.
- Loads the frozen reference module directly and verifies the 8-artifact SHA-256 lock
  recorded in `research/signature-gen3/FROZEN_MANIFEST_G3_1.json`.
- Exposes the four frozen selectable profiles (`G3.1 Documentary` as provisional default,
  `G3.1 Classic`, `G3.1 Character`, `V2 Neutral`) plus `V2 Monochrome` as an optional
  black-and-white companion.
"""

from __future__ import annotations

import copy
import functools
import hashlib
import importlib.util
import json
import math
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from types import ModuleType
from typing import Any

import numpy as np

from .decoder_v2 import DECODER_POLICY_V2_R2
from .engine_v2 import (
    EV_BOUNDS,
    REC_XYZ_64,
    EngineV2Recipe,
    V2ValidationError,
    apply_exif_orientation,
    load_v2_experimental_profiles,
    render_v2_rec2020,
    srgb_encode_v2,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
GEN3_DIR = REPO_ROOT / "research" / "signature-gen3"
FROZEN_MANIFEST_PATH = GEN3_DIR / "FROZEN_MANIFEST_G3_1.json"
FROZEN_G31_CANDIDATES_PATH = GEN3_DIR / "signature_g3_1_candidates.json"
FROZEN_SIGNATURE_G3_PATH = GEN3_DIR / "signature_g3.py"

G31_PROD_SCHEMA = "PureRAW-Signature-G3.1-prod-r1"
G31_ENGINE_VERSION = "PureRAW-Signature-G3.1"
DEFAULT_FROZEN_PROFILE_ID = "pureraw.g3_1.documentary"

ISO_BOUNDS = (16.0, 25600.0)


@dataclass(frozen=True)
class FrozenProfileSpec:
    profile_id: str
    display_name: str
    family: str  # "g3_1" or "v2_reference"
    source_key: str  # key in signature_g3_1_candidates.json or experimental_profiles.json
    is_provisional_default: bool
    role_summary: str
    source_file: str


FROZEN_PROFILE_SPECS: tuple[FrozenProfileSpec, ...] = (
    FrozenProfileSpec(
        profile_id="pureraw.g3_1.documentary",
        display_name="G3.1 Documentary",
        family="g3_1",
        source_key="Documentary",
        is_provisional_default=True,
        role_summary="Provisional default: natural skin tones, faithful greens, crisp Guided-Filter microcontrast, zero neutral tint.",
        source_file="research/signature-gen3/signature_g3_1_candidates.json",
    ),
    FrozenProfileSpec(
        profile_id="pureraw.g3_1.classic",
        display_name="G3.1 Classic",
        family="g3_1",
        source_key="Classic",
        is_provisional_default=False,
        role_summary="Richer colour density, deeper photographic tonal anchor, subtle optical falloff, zero neutral tint.",
        source_file="research/signature-gen3/signature_g3_1_candidates.json",
    ),
    FrozenProfileSpec(
        profile_id="pureraw.g3_1.character",
        display_name="G3.1 Character",
        family="g3_1",
        source_key="Character",
        is_provisional_default=False,
        role_summary="Open highlight roll-off, warm luminous skin, subtle atmospheric olive shift and bounded split-tone.",
        source_file="research/signature-gen3/signature_g3_1_candidates.json",
    ),
    FrozenProfileSpec(
        profile_id="pureraw.v2.neutral",
        display_name="V2 Neutral",
        family="v2_reference",
        source_key="PureRAW Neutral",
        is_provisional_default=False,
        role_summary="Scientific / editing neutral baseline: zero hue shift, zero colour density bias, zero microcontrast.",
        source_file="research/engine-v2/experimental_profiles.json",
    ),
    FrozenProfileSpec(
        profile_id="pureraw.v2.monochrome",
        display_name="V2 Monochrome",
        family="v2_reference",
        source_key="PureRAW Monochrome",
        is_provisional_default=False,
        role_summary="Optional black-and-white companion: unit-sum linear luminance filter with V2 C1 tone curve.",
        source_file="research/engine-v2/experimental_profiles.json",
    ),
)

FROZEN_PROFILES_BY_ID: dict[str, FrozenProfileSpec] = {s.profile_id: s for s in FROZEN_PROFILE_SPECS}
FROZEN_PROFILES_BY_NAME: dict[str, FrozenProfileSpec] = {s.display_name: s for s in FROZEN_PROFILE_SPECS}


@functools.lru_cache(maxsize=1)
def load_frozen_manifest() -> dict[str, Any]:
    if not FROZEN_MANIFEST_PATH.exists():
        raise FileNotFoundError(f"Frozen manifest not found: {FROZEN_MANIFEST_PATH}")
    return json.loads(FROZEN_MANIFEST_PATH.read_text(encoding="utf-8"))


def verify_frozen_manifest() -> dict[str, str]:
    """Verify all 8 frozen artifact SHA-256 hashes against FROZEN_MANIFEST_G3_1.json."""
    manifest = load_frozen_manifest()
    actual: dict[str, str] = {}
    for rel, expected_sha in manifest["artifact_sha256"].items():
        path = REPO_ROOT / rel
        if not path.exists():
            raise FileNotFoundError(f"Frozen artifact missing: {rel}")
        got = hashlib.sha256(path.read_bytes()).hexdigest()
        actual[rel] = got
        if got != expected_sha:
            raise RuntimeError(f"Frozen artifact SHA-256 mismatch for {rel}: expected {expected_sha}, got {got}")
    return actual


def frozen_manifest_sha256() -> str:
    return hashlib.sha256(FROZEN_MANIFEST_PATH.read_bytes()).hexdigest()


@functools.lru_cache(maxsize=1)
def _load_frozen_signature_g3_module() -> ModuleType:
    """Import the authoritative frozen research/signature-gen3/signature_g3.py module without duplicating code."""
    verify_frozen_manifest()
    gen3_str = str(GEN3_DIR)
    if gen3_str not in sys.path:
        sys.path.insert(0, gen3_str)
    spec = importlib.util.spec_from_file_location("_pureraw_frozen_signature_g3", FROZEN_SIGNATURE_G3_PATH)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load frozen signature_g3 module from {FROZEN_SIGNATURE_G3_PATH}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@functools.lru_cache(maxsize=1)
def _load_frozen_g31_raw_candidates() -> dict[str, dict[str, Any]]:
    verify_frozen_manifest()
    raw = json.loads(FROZEN_G31_CANDIDATES_PATH.read_text(encoding="utf-8"))
    return raw["candidates"]


def get_frozen_profile_parameters(profile_id: str) -> dict[str, Any]:
    """Return a defensive deep copy of the frozen profile parameter dictionary."""
    if profile_id not in FROZEN_PROFILES_BY_ID:
        raise V2ValidationError(f"Unknown frozen profile_id '{profile_id}'. Expected one of {list(FROZEN_PROFILES_BY_ID)}")
    spec = FROZEN_PROFILES_BY_ID[profile_id]
    if spec.family == "g3_1":
        return copy.deepcopy(_load_frozen_g31_raw_candidates()[spec.source_key])
    v2_profs = load_v2_experimental_profiles()
    return v2_profs[spec.source_key].to_dict()


def profile_parameters_sha256(profile_id: str) -> str:
    params = get_frozen_profile_parameters(profile_id)
    canonical = json.dumps(params, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(canonical).hexdigest()


@dataclass
class FrozenG31Recipe:
    """Versioned, reproducible production recipe targeting a frozen PureRAW profile."""

    profile_id: str = DEFAULT_FROZEN_PROFILE_ID
    ev: float = 0.0
    iso: float = 100.0
    decoder_policy_id: str = DECODER_POLICY_V2_R2.policy_id
    orientation_override: str = "Auto (EXIF)"
    exposure_provenance: str = "manual_ev"
    schema_version: str = G31_PROD_SCHEMA

    def validate(self) -> None:
        if self.schema_version != G31_PROD_SCHEMA:
            raise V2ValidationError(
                f"Unsupported G3.1 production recipe schema '{self.schema_version}'. Expected '{G31_PROD_SCHEMA}'."
            )
        if self.profile_id not in FROZEN_PROFILES_BY_ID:
            raise V2ValidationError(
                f"Unknown frozen profile_id '{self.profile_id}'. Valid profiles: {list(FROZEN_PROFILES_BY_ID)}."
            )
        if not math.isfinite(float(self.ev)):
            raise V2ValidationError(f"ev must be finite, got {self.ev!r}")
        if not (EV_BOUNDS[0] <= float(self.ev) <= EV_BOUNDS[1]):
            raise V2ValidationError(f"ev={self.ev} outside bounds {EV_BOUNDS}")
        if not math.isfinite(float(self.iso)):
            raise V2ValidationError(f"iso must be finite, got {self.iso!r}")
        if not (ISO_BOUNDS[0] <= float(self.iso) <= ISO_BOUNDS[1]):
            raise V2ValidationError(f"iso={self.iso} outside bounds {ISO_BOUNDS}")

    @property
    def spec(self) -> FrozenProfileSpec:
        self.validate()
        return FROZEN_PROFILES_BY_ID[self.profile_id]

    @property
    def display_name(self) -> str:
        return self.spec.display_name

    def to_dict(self) -> dict[str, Any]:
        self.validate()
        spec = self.spec
        return {
            "schema_version": self.schema_version,
            "engine_version": G31_ENGINE_VERSION,
            "profile_id": self.profile_id,
            "profile_name": spec.display_name,
            "profile_family": spec.family,
            "is_provisional_default": spec.is_provisional_default,
            "calibration_status": "frozen_uncalibrated_experimental_approved_for_integration",
            "ev": float(self.ev),
            "iso": float(self.iso),
            "decoder_policy_id": self.decoder_policy_id,
            "orientation_override": self.orientation_override,
            "exposure_provenance": self.exposure_provenance,
            "frozen_manifest_sha256": frozen_manifest_sha256(),
            "profile_parameters_sha256": profile_parameters_sha256(self.profile_id),
            "frozen_parameters": get_frozen_profile_parameters(self.profile_id),
        }

    def to_json(self) -> str:
        return json.dumps(self.to_dict(), indent=2, sort_keys=True, allow_nan=False)

    def save(self, path: Path) -> Path:
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(self.to_json(), encoding="utf-8")
        return path

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "FrozenG31Recipe":
        if not isinstance(data, dict):
            raise V2ValidationError("Frozen G3.1 recipe JSON must be an object.")
        schema = str(data.get("schema_version", ""))
        if schema != G31_PROD_SCHEMA:
            raise V2ValidationError(
                f"Unsupported schema_version '{schema}' for FrozenG31Recipe (expected '{G31_PROD_SCHEMA}')."
            )
        pid = str(data.get("profile_id", ""))
        if pid not in FROZEN_PROFILES_BY_ID:
            raise V2ValidationError(f"Unknown frozen profile_id '{pid}'.")

        expected_hash = data.get("profile_parameters_sha256")
        actual_hash = profile_parameters_sha256(pid)
        if expected_hash is not None and str(expected_hash) != actual_hash:
            raise V2ValidationError(
                f"Frozen profile parameter hash mismatch for '{pid}': file has {expected_hash}, "
                f"frozen reference has {actual_hash}. Frozen profile parameters cannot be mutated."
            )

        rec = cls(
            profile_id=pid,
            ev=float(data.get("ev", 0.0)),
            iso=float(data.get("iso", 100.0)),
            decoder_policy_id=str(data.get("decoder_policy_id", DECODER_POLICY_V2_R2.policy_id)),
            orientation_override=str(data.get("orientation_override", "Auto (EXIF)")),
            exposure_provenance=str(data.get("exposure_provenance", "manual_ev")),
            schema_version=schema,
        )
        rec.validate()
        return rec

    @classmethod
    def from_json(cls, raw_json: str) -> "FrozenG31Recipe":
        try:
            data = json.loads(raw_json)
        except json.JSONDecodeError as exc:
            raise V2ValidationError(f"Malformed Frozen G3.1 recipe JSON: {exc}") from exc
        return cls.from_dict(data)


@dataclass
class FrozenG31RenderResult:
    srgb: np.ndarray
    linear_display: np.ndarray
    render_time_ms: float
    output_width: int
    output_height: int
    profile_id: str
    profile_name: str
    engine_version: str
    ev: float
    iso: float
    orientation_applied: int
    decoder_info: dict[str, Any]
    frozen_artifact_hashes: dict[str, str]
    clipping_telemetry: dict[str, float]

    def diagnostics_dict(
        self,
        source_sha256: str | None,
        recipe: FrozenG31Recipe,
        sensor_clipping: dict[str, float] | None = None,
    ) -> dict[str, Any]:
        return {
            "engine_version": self.engine_version,
            "profile_id": self.profile_id,
            "profile_name": self.profile_name,
            "calibration_status": "frozen_uncalibrated_experimental_approved_for_integration",
            "source_sha256": source_sha256,
            "decoder_info": self.decoder_info,
            "sensor_clipping_pct": sensor_clipping,
            "clipping_telemetry": self.clipping_telemetry,
            "exposure_ev": self.ev,
            "iso_used_for_microcontrast": self.iso,
            "orientation_applied": self.orientation_applied,
            "output_dimensions": {"width": self.output_width, "height": self.output_height},
            "output_color_space": "sRGB IEC 61966-2-1 D65",
            "render_time_ms": round(self.render_time_ms, 2),
            "frozen_manifest_sha256": frozen_manifest_sha256(),
            "frozen_artifact_sha256": self.frozen_artifact_hashes,
            "recipe": recipe.to_dict(),
        }


def _compute_output_telemetry(srgb: np.ndarray, linear_rec2020_ev: np.ndarray) -> dict[str, float]:
    y_in = linear_rec2020_ev @ REC_XYZ_64[1].astype(np.float32)
    luma = 0.2126 * srgb[..., 0] + 0.7152 * srgb[..., 1] + 0.0722 * srgb[..., 2]
    return {
        "linear_input_y_gt_1_pct": round(float(np.mean(y_in > 1.0) * 100.0), 4),
        "linear_input_nonpositive_y_pct": round(float(np.mean(y_in <= 0.0) * 100.0), 4),
        "output_mean_luma": round(float(np.mean(luma)), 4),
        "output_p05_luma": round(float(np.percentile(luma, 5)), 4),
        "output_p95_luma": round(float(np.percentile(luma, 95)), 4),
        "output_shadow_le_4_255_pct": round(float(np.mean(np.max(srgb, axis=-1) <= (4.0 / 255.0)) * 100.0), 4),
        "output_highlight_all_ge_099_pct": round(float(np.mean(np.all(srgb >= 0.99, axis=-1)) * 100.0), 4),
        "output_highlight_any_ge_099_pct": round(float(np.mean(np.any(srgb >= 0.99, axis=-1)) * 100.0), 4),
    }


def render_frozen_g31(
    linear_rec2020: np.ndarray,
    recipe: FrozenG31Recipe,
    *,
    tile_rows: int = 256,
    orientation: int = 1,
    decoder_info: dict[str, Any] | None = None,
) -> FrozenG31RenderResult:
    """Render linear Rec.2020/D65 float32 input through the exact frozen G3.1 / V2 Neutral reference.

    Delegates directly to `research/signature-gen3/signature_g3.py` (for G3.1 Documentary,
    Classic, Character) or `lab/pureraw_lab/engine_v2.py` (for V2 Neutral, V2 Monochrome)
    so production Desktop Lab output is bit-for-bit identical to the frozen oracle.
    """
    recipe.validate()
    if linear_rec2020.ndim != 3 or linear_rec2020.shape[-1] != 3:
        raise V2ValidationError(f"Expected HxWx3 linear Rec.2020 array, got shape {linear_rec2020.shape}")
    if not np.all(np.isfinite(linear_rec2020)):
        raise V2ValidationError("Input linear Rec.2020 array contains NaN or Inf.")

    frozen_hashes = verify_frozen_manifest()
    spec = recipe.spec
    t0 = time.perf_counter()

    arr = np.asarray(linear_rec2020, dtype=np.float32)
    if abs(float(recipe.ev)) > 0.0:
        arr_ev = (arr * np.float32(2.0 ** float(recipe.ev))).astype(np.float32)
    else:
        arr_ev = arr

    if spec.family == "g3_1":
        g3_mod = _load_frozen_signature_g3_module()
        raw_profile = _load_frozen_g31_raw_candidates()[spec.source_key]
        arr_nonneg = np.maximum(arr_ev, np.float32(0.0))
        srgb = g3_mod.render_g3_srgb(
            arr_nonneg,
            raw_profile,
            dtype=np.float32,
            tile=int(tile_rows),
            iso=float(recipe.iso),
            orientation=orientation,
        )
        lin_disp = np.where(
            srgb <= np.float32(0.04045),
            srgb / np.float32(12.92),
            np.power((srgb + np.float32(0.055)) / np.float32(1.055), np.float32(2.4)),
        ).astype(np.float32)
    else:
        v2_profs = load_v2_experimental_profiles()
        v2_rec: EngineV2Recipe = copy.deepcopy(v2_profs[spec.source_key])
        v2_rec.exposure.ev = float(recipe.ev)
        v2_rec.exposure.provenance = recipe.exposure_provenance
        v2_res = render_v2_rec2020(
            arr,
            v2_rec,
            tile_rows=int(tile_rows),
            dtype=np.float32,
            orientation=orientation,
            return_display_linear=True,
            decoder_info=decoder_info,
        )
        lin_disp = v2_res.display_linear
        srgb = v2_res.srgb

    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    h, w = srgb.shape[:2]
    telemetry = _compute_output_telemetry(srgb, arr_ev)

    return FrozenG31RenderResult(
        srgb=srgb,
        linear_display=lin_disp,
        render_time_ms=elapsed_ms,
        output_width=w,
        output_height=h,
        profile_id=spec.profile_id,
        profile_name=spec.display_name,
        engine_version=G31_ENGINE_VERSION,
        ev=float(recipe.ev),
        iso=float(recipe.iso),
        orientation_applied=int(orientation),
        decoder_info=decoder_info or {},
        frozen_artifact_hashes=frozen_hashes,
        clipping_telemetry=telemetry,
    )


def sample_g31_tone_curve(profile_id: str, stops: np.ndarray | None = None) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Sample frozen tone curve (stops, display_linear, display_srgb) for UI visualization."""
    if stops is None:
        stops = np.linspace(-6.0, 5.0, 256, dtype=np.float64)
    y_in = 0.18 * (2.0 ** stops)
    spec = FROZEN_PROFILES_BY_ID[profile_id]
    if spec.family == "g3_1":
        g3_mod = _load_frozen_signature_g3_module()
        t_cfg = _load_frozen_g31_raw_candidates()[spec.source_key]["tone"]
        t_lin = g3_mod.tone_g3(
            y_in,
            grey=t_cfg["grey"],
            slope=t_cfg["slope"],
            toe=t_cfg["toe"],
            shoulder=t_cfg["shoulder"],
            black_anchor=t_cfg.get("black_anchor", 0.0),
            dtype=np.float64,
        )
    else:
        v2_rec = load_v2_experimental_profiles()[spec.source_key]
        from .engine_v2 import tone_v2

        t_lin = tone_v2(
            y_in,
            grey=v2_rec.tone.grey,
            slope=v2_rec.tone.slope,
            toe=v2_rec.tone.toe,
            shoulder=v2_rec.tone.shoulder,
            dtype=np.float64,
        )
    t_srgb = srgb_encode_v2(t_lin, dtype=np.float64)
    return stops, t_lin, t_srgb
