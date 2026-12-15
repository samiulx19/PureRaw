"""PureRAW Imaging Engine 2.0 (`PureRAW-engine-2.0-r1`) production renderer & validator.

Faithfully implements the approved equations from `research/engine-v2/ENGINE_SPEC.md`
and `research/engine-v2/reference_engine.py`, adding strict production-boundary input
validation, float32 tiled rendering (default 256 rows/tile), and optional §5 texture
experiments (disabled by default).

The research oracle (`research/engine-v2/reference_engine.py`) remains untouched and is
used as the float64 numerical ground truth in automated acceptance tests.
"""

from __future__ import annotations

import copy
import json
import math
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

import cv2
import numpy as np

ENGINE_V2_SCHEMA = "PureRAW-engine-2.0-r1"
SUPPORTED_V2_SCHEMAS = (ENGINE_V2_SCHEMA,)

# Published W3C CSS Color 4 D65 primary matrices (XYZ Y of white = 1.0)
REC_XYZ_64 = np.array(
    [
        [0.6369580483012914, 0.14461690358620832, 0.1688809751641721],
        [0.2627002120112671, 0.6779980715188708, 0.05930171646986196],
        [0.0, 0.028072693049087428, 1.060985057710791],
    ],
    dtype=np.float64,
)
SRGB_XYZ_64 = np.array(
    [
        [0.4123907992659595, 0.35758433938387796, 0.1804807884018343],
        [0.21263900587151036, 0.7151686787677559, 0.07219231536073371],
        [0.01933081871559185, 0.11919477979462599, 0.9505321522496607],
    ],
    dtype=np.float64,
)
Y_WEIGHTS_64 = SRGB_XYZ_64[1]
REC_TO_SRGB_64 = np.linalg.solve(SRGB_XYZ_64, REC_XYZ_64)

# Published Ottosson Oklab matrices
LMS_64 = np.array(
    [
        [0.4122214708, 0.5363325363, 0.0514459929],
        [0.2119034982, 0.6806995451, 0.1073969566],
        [0.0883024619, 0.2817188376, 0.6299787005],
    ],
    dtype=np.float64,
)
LAB_64 = np.array(
    [
        [0.2104542553, 0.7936177850, -0.0040720468],
        [1.9779984951, -2.4285922050, 0.4505937099],
        [0.0259040371, 0.7827717662, -0.8086757660],
    ],
    dtype=np.float64,
)

# Float32 precomputed working constants
Y_WEIGHTS_32 = Y_WEIGHTS_64.astype(np.float32)
REC_TO_SRGB_32 = REC_TO_SRGB_64.astype(np.float32)
LMS_32 = LMS_64.astype(np.float32)
LAB_32 = LAB_64.astype(np.float32)

LOBE_CENTERS_DEG = (30.0, 60.0, 110.0, 145.0, 255.0)
LOBE_CENTERS_RAD_64 = tuple(float(np.deg2rad(c)) for c in LOBE_CENTERS_DEG)
LOBE_CENTERS_RAD_32 = tuple(np.float32(np.deg2rad(c)) for c in LOBE_CENTERS_DEG)

# Authoritative parameter bounds from ENGINE_SPEC.md
TONE_BOUNDS = {
    "grey": (0.14, 0.22),
    "slope": (0.85, 1.45),
    "toe": (1.05, 1.90),
    "shoulder": (0.60, 2.50),
}
SAT_BOUNDS_COLOR = (0.85, 1.10)
LOBE_BOUNDS = (-0.08, 0.08)
SHADOW_FADE_BOUNDS = (0.0, 0.35)
HIGHLIGHT_FADE_BOUNDS = (0.0, 0.55)
KNEE_BOUNDS = (0.65, 0.95)
EV_BOUNDS = (-4.0, 4.0)

# Defensible engineering anchor-quality policy (NOT a scientifically calibrated universal sensor threshold).
# Prevents extreme/noise-dominated or clipped exposure multipliers on malformed or dark cards.
DEFAULT_MIN_ANCHOR_Y = 1e-3
DEFAULT_MAX_ANCHOR_Y = 0.95
DEFAULT_MIN_ANCHOR_SNR = 10.0
DEFAULT_MAX_CLIPPED_FRACTION = 0.01
DEFAULT_MAX_EXPOSURE_SCALE = 256.0
DEFAULT_MIN_EXPOSURE_SCALE = 1.0 / 256.0
MAX_ABS_SCENE_CHANNEL = 65536.0


class V2ValidationError(ValueError):
    """Actionable production-boundary validation error for Engine 2.0 inputs and recipes."""


def _require_finite_float(value: Any, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float, np.floating, np.integer)):
        raise V2ValidationError(f"Parameter '{name}' must be a finite number, got {type(value).__name__}.")
    f = float(value)
    if not math.isfinite(f):
        raise V2ValidationError(f"Parameter '{name}' must be finite (got {value}).")
    return f


def _require_in_range(value: Any, name: str, lo: float, hi: float) -> float:
    f = _require_finite_float(value, name)
    if not (lo <= f <= hi):
        raise V2ValidationError(f"Parameter '{name}'={f} is outside allowed range [{lo}, {hi}].")
    return f


@dataclass
class ToneV2Params:
    grey: float = 0.18
    slope: float = 1.05
    toe: float = 1.15
    shoulder: float = 1.55

    def validate(self) -> None:
        _require_in_range(self.grey, "tone.grey", *TONE_BOUNDS["grey"])
        _require_in_range(self.slope, "tone.slope", *TONE_BOUNDS["slope"])
        _require_in_range(self.toe, "tone.toe", *TONE_BOUNDS["toe"])
        _require_in_range(self.shoulder, "tone.shoulder", *TONE_BOUNDS["shoulder"])


@dataclass
class ExposureAnchorConfig:
    """Explicit exposure anchor metadata and provenance."""

    measured_y: float | None = None
    reference_y: float = 0.18
    ev: float = 0.0
    provenance: str = "unanchored (k=1.0)"
    noise_sd: float | None = None
    clipped_fraction: float | None = None


@dataclass
class OptionalTextureV2Params:
    """Optional §5 texture experiments — disabled by default for all profiles and fitting."""

    flat_chroma_nr_enabled: bool = False
    subtle_sharpen_enabled: bool = False


@dataclass
class EngineV2Recipe:
    """Versioned PureRAW Engine 2.0 recipe (`PureRAW-engine-2.0-r1`)."""

    schema: str = ENGINE_V2_SCHEMA
    profile_name: str = "PureRAW Neutral"
    calibration_status: str = "Uncalibrated experimental profile. No measured camera or vendor-derived coefficients."
    calibration_id: str = "identity-unqualified"
    mono: bool = False
    mono_weights: list[float] = field(default_factory=lambda: [0.25, 0.68, 0.07])
    tone: ToneV2Params = field(default_factory=ToneV2Params)
    sat: float = 1.0
    lobes: list[float] = field(default_factory=lambda: [0.0, 0.0, 0.0, 0.0, 0.0])
    shadow_fade: float = 0.10
    highlight_fade: float = 0.20
    knee: float = 0.90
    exposure: ExposureAnchorConfig = field(default_factory=ExposureAnchorConfig)
    residual_correction: list[list[float]] = field(
        default_factory=lambda: [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
    )
    optional_texture: OptionalTextureV2Params = field(default_factory=OptionalTextureV2Params)

    def validate(self) -> None:
        if self.schema not in SUPPORTED_V2_SCHEMAS:
            raise V2ValidationError(
                f"Unsupported V2 recipe schema '{self.schema}'. Supported: {list(SUPPORTED_V2_SCHEMAS)}."
            )
        if not isinstance(self.mono, bool):
            raise V2ValidationError(f"Parameter 'mono' must be a bool, got {type(self.mono).__name__}.")

        # Validate 3 positive finite monochrome weights summing to 1.0
        if not isinstance(self.mono_weights, (list, tuple)) or len(self.mono_weights) != 3:
            raise V2ValidationError("Parameter 'mono_weights' must contain exactly 3 positive finite weights.")
        w_vals = [_require_finite_float(v, f"mono_weights[{i}]") for i, v in enumerate(self.mono_weights)]
        if any(v <= 0.0 for v in w_vals):
            raise V2ValidationError(f"All 'mono_weights' must be strictly positive (got {w_vals}).")
        if abs(sum(w_vals) - 1.0) > 1e-6:
            raise V2ValidationError(f"'mono_weights' must sum to 1.0 (got sum={sum(w_vals):.8f}).")

        self.tone.validate()

        # Saturation: [0.85, 1.10] for colour profiles; 0.0 (or [0, 1.10]) allowed when mono=True
        if self.mono:
            _require_in_range(self.sat, "sat", 0.0, SAT_BOUNDS_COLOR[1])
        else:
            _require_in_range(self.sat, "sat", *SAT_BOUNDS_COLOR)

        # Exactly 5 finite chroma lobe amplitudes in [-0.08, +0.08]
        if not isinstance(self.lobes, (list, tuple)) or len(self.lobes) != 5:
            raise V2ValidationError(
                f"Parameter 'lobes' must contain exactly 5 finite amplitudes (got {len(self.lobes) if isinstance(self.lobes, (list, tuple)) else type(self.lobes).__name__})."
            )
        for i, amp in enumerate(self.lobes):
            _require_in_range(amp, f"lobes[{i}]", *LOBE_BOUNDS)

        _require_in_range(self.shadow_fade, "shadow_fade", *SHADOW_FADE_BOUNDS)
        _require_in_range(self.highlight_fade, "highlight_fade", *HIGHLIGHT_FADE_BOUNDS)
        _require_in_range(self.knee, "knee", *KNEE_BOUNDS)

        validate_exposure_anchor(
            measured_y=self.exposure.measured_y,
            reference_y=self.exposure.reference_y,
            ev=self.exposure.ev,
            noise_sd=self.exposure.noise_sd,
            clipped_fraction=self.exposure.clipped_fraction,
        )
        validate_residual_matrix(self.residual_correction)

    def to_oracle_profile_dict(self) -> dict[str, Any]:
        """Convert to the exact dictionary layout expected by `reference_engine.py`."""
        return {
            "mono": bool(self.mono),
            "mono_weights": [float(v) for v in self.mono_weights],
            "tone": {
                "grey": float(self.tone.grey),
                "slope": float(self.tone.slope),
                "toe": float(self.tone.toe),
                "shoulder": float(self.tone.shoulder),
            },
            "sat": float(self.sat),
            "lobes": [float(v) for v in self.lobes],
            "shadow_fade": float(self.shadow_fade),
            "highlight_fade": float(self.highlight_fade),
            "knee": float(self.knee),
        }

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, sort_keys=True, allow_nan=False)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> EngineV2Recipe:
        if not isinstance(data, dict):
            raise V2ValidationError("Recipe JSON root must be an object.")
        schema = data.get("schema")
        if schema not in SUPPORTED_V2_SCHEMAS:
            raise V2ValidationError(
                f"Unsupported or missing V2 recipe schema '{schema}'. Expected '{ENGINE_V2_SCHEMA}'."
            )
        tone_raw = data.get("tone")
        if not isinstance(tone_raw, dict):
            raise V2ValidationError("Recipe is missing required 'tone' object.")
        required_tone_keys = ("grey", "slope", "toe", "shoulder")
        for k in required_tone_keys:
            if k not in tone_raw:
                raise V2ValidationError(f"Recipe 'tone' is missing required key '{k}'.")
        tone = ToneV2Params(
            grey=tone_raw["grey"],
            slope=tone_raw["slope"],
            toe=tone_raw["toe"],
            shoulder=tone_raw["shoulder"],
        )

        exp_raw = data.get("exposure", {})
        if not isinstance(exp_raw, dict):
            raise V2ValidationError("Recipe 'exposure' must be an object.")
        exposure = ExposureAnchorConfig(
            measured_y=exp_raw.get("measured_y"),
            reference_y=exp_raw.get("reference_y", 0.18),
            ev=exp_raw.get("ev", 0.0),
            provenance=str(exp_raw.get("provenance", "unanchored (k=1.0)")),
            noise_sd=exp_raw.get("noise_sd"),
            clipped_fraction=exp_raw.get("clipped_fraction"),
        )

        tex_raw = data.get("optional_texture", {})
        if not isinstance(tex_raw, dict):
            raise V2ValidationError("Recipe 'optional_texture' must be an object.")
        optional_texture = OptionalTextureV2Params(
            flat_chroma_nr_enabled=bool(tex_raw.get("flat_chroma_nr_enabled", False)),
            subtle_sharpen_enabled=bool(tex_raw.get("subtle_sharpen_enabled", False)),
        )

        recipe = cls(
            schema=str(schema),
            profile_name=str(data.get("profile_name", "Custom V2")),
            calibration_status=str(
                data.get(
                    "calibration_status",
                    "Uncalibrated experimental profile. No measured camera or vendor-derived coefficients.",
                )
            ),
            calibration_id=str(data.get("calibration_id", "identity-unqualified")),
            mono=data.get("mono", False),
            mono_weights=data.get("mono_weights", [0.25, 0.68, 0.07]),
            tone=tone,
            sat=data.get("sat", 1.0),
            lobes=data.get("lobes", [0.0, 0.0, 0.0, 0.0, 0.0]),
            shadow_fade=data.get("shadow_fade", 0.10),
            highlight_fade=data.get("highlight_fade", 0.20),
            knee=data.get("knee", 0.90),
            exposure=exposure,
            residual_correction=data.get(
                "residual_correction", [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
            ),
            optional_texture=optional_texture,
        )
        recipe.validate()
        return recipe

    @classmethod
    def from_json(cls, text: str) -> EngineV2Recipe:
        try:
            data = json.loads(text)
        except json.JSONDecodeError as exc:
            raise V2ValidationError(f"Malformed recipe JSON: {exc}") from exc
        return cls.from_dict(data)

    def save(self, path: Path) -> None:
        self.validate()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(self.to_json(), encoding="utf-8")

    @classmethod
    def load(cls, path: Path) -> EngineV2Recipe:
        return cls.from_json(path.read_text(encoding="utf-8"))


def _repo_profiles_path() -> Path:
    return Path(__file__).resolve().parents[2] / "research" / "engine-v2" / "experimental_profiles.json"


# Authoritative exact profile parameters copied verbatim from research/engine-v2/experimental_profiles.json
_EMBEDDED_EXPERIMENTAL_PROFILES: dict[str, dict[str, Any]] = {
    "PureRAW Neutral": {
        "mono": False,
        "mono_weights": [0.25, 0.68, 0.07],
        "tone": {"grey": 0.18, "slope": 1.05, "toe": 1.15, "shoulder": 1.55},
        "sat": 1.0,
        "lobes": [0.0, 0.0, 0.0, 0.0, 0.0],
        "shadow_fade": 0.1,
        "highlight_fade": 0.2,
        "knee": 0.9,
    },
    "PureRAW Signature": {
        "mono": False,
        "mono_weights": [0.25, 0.68, 0.07],
        "tone": {"grey": 0.175, "slope": 1.2, "toe": 1.38, "shoulder": 1.35},
        "sat": 0.97,
        "lobes": [-0.04, 0.035, -0.02, -0.055, -0.035],
        "shadow_fade": 0.2,
        "highlight_fade": 0.34,
        "knee": 0.84,
    },
    "PureRAW Monochrome": {
        "mono": True,
        "mono_weights": [0.25, 0.68, 0.07],
        "tone": {"grey": 0.18, "slope": 1.27, "toe": 1.48, "shoulder": 1.6},
        "sat": 0.0,
        "lobes": [0.0, 0.0, 0.0, 0.0, 0.0],
        "shadow_fade": 0.0,
        "highlight_fade": 0.0,
        "knee": 0.9,
    },
}


def load_v2_experimental_profiles() -> dict[str, EngineV2Recipe]:
    """Load the three exact Astra experimental profiles (from research JSON if present, else exact embedded copy)."""
    raw_profiles = _EMBEDDED_EXPERIMENTAL_PROFILES
    cal_status = "Uncalibrated experimental profiles. No measured camera or vendor-derived coefficients."
    p_path = _repo_profiles_path()
    if p_path.is_file():
        doc = json.loads(p_path.read_text(encoding="utf-8"))
        if doc.get("schema") != ENGINE_V2_SCHEMA:
            raise V2ValidationError(f"Unexpected experimental_profiles.json schema: {doc.get('schema')}")
        raw_profiles = doc["profiles"]
        cal_status = str(doc.get("calibration_status", cal_status))

    out: dict[str, EngineV2Recipe] = {}
    for name, body in raw_profiles.items():
        recipe = EngineV2Recipe(
            schema=ENGINE_V2_SCHEMA,
            profile_name=name,
            calibration_status=cal_status,
            mono=bool(body["mono"]),
            mono_weights=list(body["mono_weights"]),
            tone=ToneV2Params(**body["tone"]),
            sat=float(body["sat"]),
            lobes=list(body["lobes"]),
            shadow_fade=float(body["shadow_fade"]),
            highlight_fade=float(body["highlight_fade"]),
            knee=float(body["knee"]),
        )
        recipe.validate()
        out[name] = recipe
    return out


# =============================================================================
# Production-Boundary Validators
# =============================================================================


def validate_residual_matrix(matrix: Any, max_condition_number: float = 3.0) -> np.ndarray:
    """Validate 3x3 finite, neutral-preserving (row-sum=1), well-conditioned residual matrix."""
    try:
        m = np.asarray(matrix, dtype=np.float64)
    except Exception as exc:
        raise V2ValidationError(f"Residual correction matrix could not be converted to float array: {exc}") from exc
    if m.shape != (3, 3):
        raise V2ValidationError(f"Residual correction matrix must have shape (3, 3), got {m.shape}.")
    if not np.all(np.isfinite(m)):
        raise V2ValidationError("Residual correction matrix contains non-finite values (NaN/Inf).")
    row_sums = m.sum(axis=1)
    if not np.allclose(row_sums, 1.0, atol=1e-6, rtol=0.0):
        raise V2ValidationError(
            f"Residual correction matrix must preserve neutral white (row sums must equal 1.0; got {row_sums.tolist()})."
        )
    cond = float(np.linalg.cond(m))
    if not math.isfinite(cond) or cond > max_condition_number:
        raise V2ValidationError(
            f"Residual correction matrix is singular or ill-conditioned (cond={cond:.3f} > {max_condition_number})."
        )
    return m


def validate_exposure_anchor(
    measured_y: float | None = None,
    reference_y: float = 0.18,
    ev: float = 0.0,
    noise_sd: float | None = None,
    clipped_fraction: float | None = None,
    min_anchor_y: float = DEFAULT_MIN_ANCHOR_Y,
    max_anchor_y: float = DEFAULT_MAX_ANCHOR_Y,
    min_snr: float = DEFAULT_MIN_ANCHOR_SNR,
    max_clipped_fraction: float = DEFAULT_MAX_CLIPPED_FRACTION,
    max_scale: float = DEFAULT_MAX_EXPOSURE_SCALE,
    min_scale: float = DEFAULT_MIN_EXPOSURE_SCALE,
) -> float:
    """Compute and validate single exposure scale with a defensible anchor-quality policy.

    Policy note: `min_anchor_y`, `max_anchor_y`, `min_snr`, and `max_scale` are explicit
    engineering safety guardrails preventing noise-dominated or clipped card multipliers —
    they are NOT a scientifically calibrated universal sensor threshold.
    """
    ev_f = _require_in_range(ev, "exposure.ev", *EV_BOUNDS)
    ref_f = _require_finite_float(reference_y, "exposure.reference_y")
    if not (0.0 < ref_f <= 1.0):
        raise V2ValidationError(f"Parameter 'exposure.reference_y'={ref_f} must be in (0, 1].")

    k = 1.0
    if measured_y is not None:
        meas_f = _require_finite_float(measured_y, "exposure.measured_y")
        if meas_f <= 0.0:
            raise V2ValidationError(f"Exposure anchor 'measured_y'={meas_f} must be strictly positive.")
        if meas_f < min_anchor_y:
            raise V2ValidationError(
                f"Exposure anchor 'measured_y'={meas_f:.6g} is below minimum usable signal floor ({min_anchor_y}). "
                "Card is too dark / noise-dominated for reliable anchoring."
            )
        if meas_f >= max_anchor_y:
            raise V2ValidationError(
                f"Exposure anchor 'measured_y'={meas_f:.4f} is at or above clipping ceiling ({max_anchor_y})."
            )
        if clipped_fraction is not None:
            cf = _require_finite_float(clipped_fraction, "exposure.clipped_fraction")
            if cf < 0.0 or cf > max_clipped_fraction:
                raise V2ValidationError(
                    f"Exposure anchor has clipped_fraction={cf:.4f} exceeding policy limit ({max_clipped_fraction})."
                )
        if noise_sd is not None:
            ns = _require_finite_float(noise_sd, "exposure.noise_sd")
            if ns < 0.0:
                raise V2ValidationError("Parameter 'exposure.noise_sd' cannot be negative.")
            if ns > 0.0 and (meas_f / ns) < min_snr:
                raise V2ValidationError(
                    f"Exposure anchor SNR={meas_f / ns:.2f} is below policy floor ({min_snr}); anchor is noise-dominated."
                )
        k = ref_f / meas_f

    scale = k * (2.0 ** ev_f)
    if not math.isfinite(scale) or scale <= 0.0 or scale > max_scale or scale < min_scale:
        raise V2ValidationError(
            f"Resulting exposure scale {scale:.6g} exceeds safe bounds [{min_scale:.6g}, {max_scale:.6g}]."
        )
    return float(scale)


def validate_rgb_array(arr: Any, name: str = "rgb", check_magnitude: bool = True) -> np.ndarray:
    a = np.asarray(arr)
    if a.ndim < 1 or a.shape[-1] != 3 or a.size == 0:
        raise V2ValidationError(f"Array '{name}' must be non-empty with last dimension 3 (got shape {a.shape}).")
    if not np.issubdtype(a.dtype, np.number):
        raise V2ValidationError(f"Array '{name}' must be numeric (got dtype {a.dtype}).")
    if not np.all(np.isfinite(a)):
        raise V2ValidationError(f"Array '{name}' contains NaN or Inf values.")
    if check_magnitude and float(np.max(np.abs(a))) > MAX_ABS_SCENE_CHANNEL:
        raise V2ValidationError(
            f"Array '{name}' exceeds practical photographic magnitude contract (max abs > {MAX_ABS_SCENE_CHANNEL})."
        )
    return a


# =============================================================================
# Core Normative Mathematical Stages (float32 production / float64 oracle mode)
# =============================================================================


def tone_v2(
    y: np.ndarray,
    grey: float,
    slope: float,
    toe: float,
    shoulder: float,
    dtype: Any = np.float32,
) -> np.ndarray:
    """Approved C^1 photographic tone curve (`ENGINE_SPEC.md §3`)."""
    ToneV2Params(grey=grey, slope=slope, toe=toe, shoulder=shoulder).validate()
    dt = np.dtype(dtype)
    y_arr = np.asarray(y, dtype=dt)
    g = dt.type(grey)
    s = dt.type(slope)
    p = dt.type(toe)
    h = dt.type(shoulder)
    zero = dt.type(0.0)
    one = dt.type(1.0)
    r = np.maximum(zero, y_arr) / dt.type(0.18)
    u = np.power(np.minimum(r, one), p)
    a = s / p
    low = g * u / (a + (one - a) * u)
    b = (g * s) / ((one - g) * h)
    # Upper branch uses log1p/expm1 to preserve precision near the grey join
    high = g - (one - g) * np.expm1(-h * np.log1p(b * np.maximum(zero, r - one)))
    return np.where(r <= one, low, high).astype(dt)


def smoothstep_v2(x: np.ndarray, lo: float, hi: float, dtype: Any = np.float32) -> np.ndarray:
    dt = np.dtype(dtype)
    lo_t, hi_t = dt.type(lo), dt.type(hi)
    t = np.clip((x - lo_t) / (hi_t - lo_t), dt.type(0.0), dt.type(1.0))
    return (t * t * (dt.type(3.0) - dt.type(2.0) * t)).astype(dt)


def gamut_v2(rgb: np.ndarray, y: np.ndarray, knee: float, dtype: Any = np.float32) -> np.ndarray:
    """Neutral-ray C^1 gamut compressor preserving exact target luminance Y (`ENGINE_SPEC.md §4`)."""
    _require_in_range(knee, "knee", *KNEE_BOUNDS)
    dt = np.dtype(dtype)
    zero = dt.type(0.0)
    one = dt.type(1.0)
    floor = dt.type(1e-15 if dt == np.float64 else 1e-12)
    k = dt.type(knee)

    y_col = np.asarray(y, dtype=dt)[..., None]
    d = np.asarray(rgb, dtype=dt) - y_col
    pos = np.maximum(d.max(axis=-1, keepdims=True), zero)
    neg = np.maximum(-d.min(axis=-1, keepdims=True), zero)
    q = np.maximum(pos / np.maximum(one - y_col, floor), neg / np.maximum(y_col, floor))
    excess = np.maximum(q - k, zero)
    mapped = k + (one - k) * excess / (excess + (one - k))
    ratio = np.where(q > k, mapped / np.maximum(q, floor), one)
    out = np.where((y_col <= zero) | (y_col >= one), y_col, y_col + d * ratio)
    return np.clip(out, zero, one).astype(dt)


def oklab_v2(linear_srgb: np.ndarray, dtype: Any = np.float32) -> np.ndarray:
    dt = np.dtype(dtype)
    lms_m = LMS_64 if dt == np.float64 else LMS_32
    lab_m = LAB_64 if dt == np.float64 else LAB_32
    return (np.cbrt(np.asarray(linear_srgb, dtype=dt) @ lms_m.T) @ lab_m.T).astype(dt)


def srgb_encode_v2(x: np.ndarray, dtype: Any = np.float32) -> np.ndarray:
    """Single final IEC 61966-2-1 sRGB OETF on gamut-mapped [0, 1] linear display RGB."""
    dt = np.dtype(dtype)
    arr = np.asarray(x, dtype=dt)
    if not np.all(np.isfinite(arr)) or np.any(arr < -1e-6) or np.any(arr > 1.0 + 1e-6):
        raise V2ValidationError("srgb_encode_v2 expects finite gamut-mapped linear display RGB in [0, 1].")
    arr = np.clip(arr, dt.type(0.0), dt.type(1.0))
    thresh = dt.type(0.0031308)
    return np.where(
        arr <= thresh,
        dt.type(12.92) * arr,
        dt.type(1.055) * np.power(np.maximum(arr, thresh), dt.type(1.0 / 2.4)) - dt.type(0.055),
    ).astype(dt)


def display_linear_v2(scene_srgb: np.ndarray, recipe: EngineV2Recipe, dtype: Any = np.float32) -> np.ndarray:
    """Exposure-normalized extended linear sRGB -> gamut-mapped linear SDR sRGB."""
    recipe.validate()
    dt = np.dtype(dtype)
    rgb = validate_rgb_array(scene_srgb, name="scene_srgb", check_magnitude=True).astype(dt, copy=False)

    w_y = np.asarray(recipe.mono_weights, dtype=dt) if recipe.mono else (Y_WEIGHTS_64 if dt == np.float64 else Y_WEIGHTS_32)
    y = (rgb @ w_y).astype(dt)
    t = tone_v2(
        y,
        grey=recipe.tone.grey,
        slope=recipe.tone.slope,
        toe=recipe.tone.toe,
        shoulder=recipe.tone.shoulder,
        dtype=dt,
    )
    if recipe.mono:
        return np.repeat(t[..., None], 3, axis=-1).astype(dt)

    floor_y = dt.type(1e-12)
    d = (rgb - y[..., None]) * (t / np.maximum(y, floor_y))[..., None]
    proxy = gamut_v2(t[..., None] + d, t, recipe.knee, dtype=dt)
    lab = oklab_v2(proxy, dtype=dt)
    h = np.arctan2(lab[..., 2], lab[..., 1])
    chroma = np.hypot(lab[..., 1], lab[..., 2])

    centers = LOBE_CENTERS_RAD_64 if dt == np.float64 else LOBE_CENTERS_RAD_32
    offset = np.zeros_like(t, dtype=dt)
    eight = dt.type(8.0)
    one = dt.type(1.0)
    for center_rad, amp in zip(centers, recipe.lobes, strict=True):
        if amp != 0.0:
            offset = offset + dt.type(amp) * np.exp(eight * (np.cos(h - center_rad) - one))

    gain = dt.type(recipe.sat) + smoothstep_v2(chroma, 0.012, 0.055, dtype=dt) * offset
    gain = gain * (one - dt.type(recipe.shadow_fade) * (one - smoothstep_v2(t, 0.005, 0.07, dtype=dt)))
    gain = gain * (one - dt.type(recipe.highlight_fade) * smoothstep_v2(t, 0.48, 0.95, dtype=dt))
    return gamut_v2(t[..., None] + (gain[..., None] * d), t, recipe.knee, dtype=dt)


def apply_optional_v2_texture(srgb: np.ndarray, params: OptionalTextureV2Params) -> np.ndarray:
    """Optional §5 high-ISO flat-region chroma NR and/or subtle edge sharpening (OFF by default)."""
    if not params.flat_chroma_nr_enabled and not params.subtle_sharpen_enabled:
        return srgb

    img = np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0)
    w_r, w_g, w_b = np.float32(0.2126), np.float32(0.7152), np.float32(0.0722)
    y_p = w_r * img[..., 0] + w_g * img[..., 1] + w_b * img[..., 2]

    if params.flat_chroma_nr_enabled:
        dr = img[..., 0] - y_p
        db = img[..., 2] - y_p
        dr_blur = cv2.GaussianBlur(dr, (3, 3), sigmaX=0.7, borderType=cv2.BORDER_REFLECT)
        db_blur = cv2.GaussianBlur(db, (3, 3), sigmaX=0.7, borderType=cv2.BORDER_REFLECT)
        kernel = np.ones((3, 3), dtype=np.uint8)
        y_max = cv2.dilate(y_p, kernel, borderType=cv2.BORDER_REFLECT)
        y_min = cv2.erode(y_p, kernel, borderType=cv2.BORDER_REFLECT)
        local_range = y_max - y_min
        weight = np.float32(0.10) * (np.float32(1.0) - smoothstep_v2(local_range, 0.02, 0.08, dtype=np.float32))
        dr_new = dr + weight * (dr_blur - dr)
        db_new = db + weight * (db_blur - db)
        # Reconstruct G' from unchanged Y'
        dg_new = -(w_r * dr_new + w_b * db_new) / w_g
        # Reduce residuals by largest common factor <= 1 keeping R'G'B' in [0, 1]
        res = np.stack([dr_new, dg_new, db_new], axis=-1)
        pos_lim = np.where(res > 1e-7, (1.0 - y_p[..., None]) / np.maximum(res, 1e-7), 1.0)
        neg_lim = np.where(res < -1e-7, (-y_p[..., None]) / np.minimum(res, -1e-7), 1.0)
        factor = np.minimum(1.0, np.minimum(pos_lim, neg_lim).min(axis=-1, keepdims=True))
        factor = np.maximum(0.0, factor)
        img = np.clip(y_p[..., None] + res * factor, 0.0, 1.0).astype(np.float32)

    if params.subtle_sharpen_enabled:
        y_p = w_r * img[..., 0] + w_g * img[..., 1] + w_b * img[..., 2]
        y_blur = cv2.GaussianBlur(y_p, (0, 0), sigmaX=0.65, borderType=cv2.BORDER_REFLECT)
        delta = np.float32(0.08) * (y_p - y_blur)
        lim = np.float32(1.0 / 255.0)
        delta = np.clip(delta, -lim, lim)
        # Headroom in all channels, zero in shadows Y' < 0.10
        head_up = np.min(1.0 - img, axis=-1)
        head_dn = np.min(img, axis=-1)
        delta = np.where(delta >= 0.0, np.minimum(delta, head_up), -np.minimum(-delta, head_dn))
        delta = np.where(y_p < 0.10, np.float32(0.0), delta)
        img = np.clip(img + delta[..., None], 0.0, 1.0).astype(np.float32)

    return img


ORIENTATION_OVERRIDE_OPTIONS: tuple[str, ...] = (
    "Auto (EXIF)",
    "0° (Sensor / Orient 1)",
    "90° CW (Orient 6)",
    "180° (Orient 3)",
    "90° CCW (Orient 8)",
)


def resolve_effective_orientation(exif_orientation: int | None, override: str = "Auto (EXIF)") -> int:
    """Resolve final EXIF orientation code (1..8) from file metadata or non-destructive manual override."""
    mapping = {
        "0° (Sensor / Orient 1)": 1,
        "90° CW (Orient 6)": 6,
        "180° (Orient 3)": 3,
        "90° CCW (Orient 8)": 8,
    }
    if override in mapping:
        return mapping[override]
    return int(exif_orientation) if exif_orientation in range(1, 9) else 1


@dataclass
class LinearExposureStats:
    percentiles_y: dict[str, float]
    mean_y: float
    shadow_le_001_pct: float
    shadow_le_002_pct: float
    shadow_le_005_pct: float
    headroom_stops_p99: float
    headroom_stops_p999: float

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class ExposureRecommendation:
    recommended_ev: float
    bounded_range_ev: tuple[float, float]
    baseline_exposure_ev: float | None
    stats: LinearExposureStats
    rationale: str

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def analyze_linear_rec2020_exposure(linear_rec2020: np.ndarray) -> LinearExposureStats:
    """Measure luminance percentiles, shadow density, and highlight headroom on decoded Rec.2020 RGB."""
    arr = np.asarray(linear_rec2020, dtype=np.float32)
    y = arr @ REC_XYZ_64[1].astype(np.float32)
    pct_keys = [0, 1, 5, 10, 25, 50, 75, 90, 95, 99, 99.9, 100]
    vals = np.percentile(y, pct_keys)
    pct_map = {f"p{k}": round(float(v), 6) for k, v in zip(pct_keys, vals)}
    p99 = max(float(vals[9]), 1e-6)
    p999 = max(float(vals[10]), 1e-6)
    return LinearExposureStats(
        percentiles_y=pct_map,
        mean_y=round(float(np.mean(y)), 6),
        shadow_le_001_pct=round(float(np.mean(y <= 0.01) * 100.0), 3),
        shadow_le_002_pct=round(float(np.mean(y <= 0.02) * 100.0), 3),
        shadow_le_005_pct=round(float(np.mean(y <= 0.05) * 100.0), 3),
        headroom_stops_p99=round(float(np.log2(1.0 / p99)), 3),
        headroom_stops_p999=round(float(np.log2(1.0 / p999)), 3),
    )


def recommend_global_exposure_ev(
    linear_rec2020: np.ndarray,
    baseline_exposure_ev: float | None = None,
    *,
    decoder_normalized: bool = False,
    target_median_y: float = 0.11,
    min_ev: float = -1.5,
    max_ev: float = 2.0,
) -> ExposureRecommendation:
    """Optional experimental global exposure recommendation with bounded EV and highlight protection.

    Does NOT modify the fixed reference path and is never auto-applied without user action.
    - When `decoder_normalized=False` (legacy `PureRAW-decoder-v2-r1` without WB/BE rescaling),
      estimates a conservative global lift toward `target_median_y` capped by p99 highlight headroom.
    - When `decoder_normalized=True` (`PureRAW-decoder-v2-r2` already applied verified WB-headroom
      and single DNG BaselineExposure normalization), uses a restrained, deadband-guarded nudge
      in [-0.50, +0.50 EV] that respects intentional dark scenes and backlit ratios; 0.00 EV
      remains the recommended scientific reference default.
    """
    stats = analyze_linear_rec2020_exposure(linear_rec2020)
    p50 = max(stats.percentiles_y["p50"], 1e-4)
    p90 = max(stats.percentiles_y["p90"], 1e-4)
    p99 = max(stats.percentiles_y["p99"], 1e-4)

    if decoder_normalized:
        # Restrained policy after deterministic WB+BE normalization: protect intentional dark scenes via p90
        eff_min, eff_max = max(min_ev, -0.50), min(max_ev, 0.50)
        ev_p50 = float(np.log2(0.10 / p50))
        ev_p90 = float(np.log2(0.45 / p90))
        # Do not force dark scenes with normal bright areas up to mid-grey, and respect highlight shoulder
        hl_ceiling = float(np.log2(1.25 / p99))
        raw_ev = min(ev_p50, ev_p90, hl_ceiling)
        if abs(raw_ev) < 0.15:
            rounded = 0.0
        else:
            bounded = float(np.clip(raw_ev * 0.55, eff_min, eff_max))
            rounded = round(bounded * 20.0) / 20.0
        rationale = (
            f"Restrained optional EV suggestion on v2-r2 normalized linear input (0.00 EV fixed reference "
            f"already includes WB-headroom + DNG BaselineExposure): p50={p50:.4f}, p90={p90:.4f}, p99={p99:.4f} "
            f"-> restrained suggestion {rounded:+.2f} EV (not auto-applied; preserves intentional scene darkness)."
        )
        return ExposureRecommendation(
            recommended_ev=rounded,
            bounded_range_ev=(eff_min, eff_max),
            baseline_exposure_ev=baseline_exposure_ev,
            stats=stats,
            rationale=rationale,
        )

    midtone_candidate = float(np.log2(target_median_y / p50))
    # Protect upper highlights: allow V2 C^1 shoulder up to ~0.5 EV above 0.95 at p99
    highlight_ceiling = float(np.log2(0.95 / p99)) + 0.50

    raw_ev = min(midtone_candidate, highlight_ceiling)
    bounded = float(np.clip(raw_ev, min_ev, max_ev))
    rounded = round(bounded * 20.0) / 20.0  # 0.05 EV steps

    rationale = (
        f"Experimental global EV suggestion (not auto-applied): median Y={p50:.4f} suggests "
        f"{midtone_candidate:+.2f} EV toward Y={target_median_y:.2f}; p99 Y={p99:.4f} caps "
        f"highlight-safe lift at {highlight_ceiling:+.2f} EV -> bounded {rounded:+.2f} EV"
        + (f" (DNG BaselineExposure tag={baseline_exposure_ev:+.3f} EV, unapplied by LibRaw)." if baseline_exposure_ev is not None else ".")
    )
    return ExposureRecommendation(
        recommended_ev=rounded,
        bounded_range_ev=(min_ev, max_ev),
        baseline_exposure_ev=baseline_exposure_ev,
        stats=stats,
        rationale=rationale,
    )


def apply_exif_orientation(arr: np.ndarray, orientation: int | None) -> np.ndarray:
    """Apply EXIF orientation (1..8) ONCE on the completed rendered pixel array."""
    if orientation is None or orientation == 1:
        return arr
    if orientation == 2:
        return np.fliplr(arr).copy()
    if orientation == 3:
        return np.rot90(arr, 2).copy()
    if orientation == 4:
        return np.flipud(arr).copy()
    if orientation == 5:
        return np.transpose(arr, (1, 0, 2)).copy()
    if orientation == 6:
        return np.rot90(arr, -1).copy()  # 90 CW
    if orientation == 7:
        return np.rot90(np.fliplr(arr), -1).copy()
    if orientation == 8:
        return np.rot90(arr, 1).copy()   # 90 CCW
    return arr


@dataclass
class V2RenderResult:
    srgb: np.ndarray                       # float32 [0, 1], oriented for display/export
    display_linear: np.ndarray | None      # optional un-encoded linear SDR sRGB (for unit/oracle checks)
    render_time_ms: float
    output_width: int
    output_height: int
    tile_rows: int
    nonpositive_y_count: int
    orientation_applied: int
    exposure_scale_applied: float
    dtype_used: str
    decoder_info: dict[str, Any] = field(default_factory=dict)

    def diagnostics_dict(
        self,
        source_sha256: str | None,
        recipe: EngineV2Recipe,
        sensor_clipping: dict[str, float] | None = None,
    ) -> dict[str, Any]:
        return {
            "source_sha256": source_sha256,
            "engine_version": ENGINE_V2_SCHEMA,
            "profile_name": recipe.profile_name,
            "calibration_status": recipe.calibration_status,
            "calibration_id": recipe.calibration_id,
            "exposure_provenance": recipe.exposure.provenance,
            "exposure_scale_applied": round(self.exposure_scale_applied, 8),
            "decoder": self.decoder_info,
            "sensor_clipping_per_cfa_plane_pct": sensor_clipping or {},
            "output_width": self.output_width,
            "output_height": self.output_height,
            "orientation_applied": self.orientation_applied,
            "exported_exif_orientation": 1,
            "tile_rows": self.tile_rows,
            "dtype_used": self.dtype_used,
            "nonpositive_y_pixel_count": self.nonpositive_y_count,
            "render_time_ms": round(self.render_time_ms, 2),
            "recipe": recipe.to_dict(),
        }


def render_v2_rec2020(
    rec2020: np.ndarray,
    recipe: EngineV2Recipe,
    *,
    tile_rows: int = 256,
    dtype: Any = np.float32,
    orientation: int | None = 1,
    return_display_linear: bool = False,
    decoder_info: dict[str, Any] | None = None,
) -> V2RenderResult:
    """Render linear Rec.2020/D65 RGB through PureRAW-engine-2.0-r1 using bounded spatial tiling."""
    t0 = time.perf_counter()
    recipe.validate()
    arr = validate_rgb_array(rec2020, name="rec2020", check_magnitude=False)
    dt = np.dtype(dtype)

    scale = validate_exposure_anchor(
        measured_y=recipe.exposure.measured_y,
        reference_y=recipe.exposure.reference_y,
        ev=recipe.exposure.ev,
        noise_sd=recipe.exposure.noise_sd,
        clipped_fraction=recipe.exposure.clipped_fraction,
    )
    corr_64 = validate_residual_matrix(recipe.residual_correction)
    # Pre-compose M and REC_TO_SRGB in float64 before casting once to working dtype
    combined_mat = (REC_TO_SRGB_64 @ corr_64).astype(dt)
    scale_t = dt.type(scale)
    w_y = np.asarray(recipe.mono_weights, dtype=dt) if recipe.mono else (Y_WEIGHTS_64 if dt == np.float64 else Y_WEIGHTS_32)

    if arr.ndim == 3:
        h, w, _ = arr.shape
        out_srgb = np.empty((h, w, 3), dtype=dt)
        out_lin = np.empty((h, w, 3), dtype=dt) if return_display_linear else None
        step = max(1, int(tile_rows))
        nonpos_count = 0
        for r0 in range(0, h, step):
            r1 = min(h, r0 + step)
            tile_rec = np.asarray(arr[r0:r1], dtype=dt)
            tile_scene = (tile_rec @ combined_mat.T) * scale_t
            nonpos_count += int(np.count_nonzero((tile_scene @ w_y) <= 0))
            tile_lin = display_linear_v2(tile_scene, recipe, dtype=dt)
            if out_lin is not None:
                out_lin[r0:r1] = tile_lin
            out_srgb[r0:r1] = srgb_encode_v2(tile_lin, dtype=dt)
    else:
        scene = (np.asarray(arr, dtype=dt) @ combined_mat.T) * scale_t
        nonpos_count = int(np.count_nonzero((scene @ w_y) <= 0))
        out_lin = display_linear_v2(scene, recipe, dtype=dt)
        out_srgb = srgb_encode_v2(out_lin, dtype=dt)
        if not return_display_linear:
            out_lin = None

    # Optional §5 spatial texture processing (only on 2D images, disabled by default)
    if out_srgb.ndim == 3 and (
        recipe.optional_texture.flat_chroma_nr_enabled or recipe.optional_texture.subtle_sharpen_enabled
    ):
        out_srgb = apply_optional_v2_texture(out_srgb.astype(np.float32), recipe.optional_texture).astype(dt)

    # Orient ONCE on completed 2D image
    eff_orientation = int(orientation) if orientation in range(1, 9) else 1
    if out_srgb.ndim == 3 and eff_orientation != 1:
        out_srgb = apply_exif_orientation(out_srgb, eff_orientation)
        if out_lin is not None:
            out_lin = apply_exif_orientation(out_lin, eff_orientation)

    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    out_h = int(out_srgb.shape[0]) if out_srgb.ndim == 3 else 1
    out_w = int(out_srgb.shape[1]) if out_srgb.ndim == 3 else int(out_srgb.shape[0])

    return V2RenderResult(
        srgb=out_srgb.astype(np.float32) if dt == np.float32 else out_srgb,
        display_linear=out_lin,
        render_time_ms=elapsed_ms,
        output_width=out_w,
        output_height=out_h,
        tile_rows=int(tile_rows),
        nonpositive_y_count=nonpos_count,
        orientation_applied=eff_orientation,
        exposure_scale_applied=scale,
        dtype_used=dt.name,
        decoder_info=decoder_info or {},
    )
