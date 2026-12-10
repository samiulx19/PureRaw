"""Versioned portable JSON recipe format for PureRAW Lab and future Swift/C++ engines.

Compatibility note with Swift `Core/Imaging.swift` `ProcessingRecipe` (schemaVersion 1):
- Swift V0.3/V0.5 `ProcessingRecipe` is a flat 10-field struct (`profile`, `exposure`,
  `contrast`, `saturation`, `shadows`, `highlights`, `sharpness`, `noiseReduction`,
  `grain`, `warmth`) designed for Core Image (`CIRAWFilter` + `CIToneCurve`).
- PureRAW Lab `LabRecipe` (schemaVersion 1, engineVersion "lab-1.0") uses structured
  sub-objects (`exposure`, `color`, `tone`, `detail`, `decoder`, `calibration_ref`)
  so sensor calibration, creative 3x3 matrices, HSL adjustments, and analytical tone
  shoulders remain portable across Python, Swift, and future C++/Metal/Vulkan engines.
- `to_swift_compatible_summary()` provides an explicit best-effort projection for
  inspecting parameter correspondence without silently mutating iOS profiles.
"""

from __future__ import annotations

import copy
import json
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

from . import ENGINE_VERSION, RECIPE_SCHEMA_VERSION


IDENTITY_MATRIX_3X3: list[list[float]] = [
    [1.0, 0.0, 0.0],
    [0.0, 1.0, 0.0],
    [0.0, 0.0, 1.0],
]

# Six selective colour bands (degrees around HSL wheel): Red, Orange, Yellow, Green, Blue, Purple
HSL_BANDS: tuple[str, ...] = ("red", "orange", "yellow", "green", "blue", "purple")


@dataclass
class DecoderAssumptions:
    backend: str = "rawpy/LibRaw"
    demosaic_algorithm: str = "AHD"
    white_balance_mode: str = "camera"  # "camera", "auto", "daylight", "custom"
    no_auto_bright: bool = True
    output_color_space: str = "linear_srgb"
    output_bps: int = 16
    highlight_mode: int = 0  # 0=clip, 1=unclip, 2=blend, 3+=rebuild
    disable_libraw_nr: bool = True


@dataclass
class ExposureParams:
    exposure_ev: float = 0.0  # -4.0 ... +4.0 EV


@dataclass
class SelectiveHSLBand:
    hue_shift_deg: float = 0.0  # -30 ... +30 deg
    saturation: float = 0.0     # -1.0 ... +1.0
    luminance: float = 0.0      # -0.5 ... +0.5


@dataclass
class ColorParams:
    temperature_shift: float = 0.0   # -1.0 (cooler) ... +1.0 (warmer), applied as relative WB multiplier
    tint_shift: float = 0.0          # -1.0 (green) ... +1.0 (magenta)
    rgb_gains: list[float] = field(default_factory=lambda: [1.0, 1.0, 1.0])
    creative_matrix: list[list[float]] = field(default_factory=lambda: copy.deepcopy(IDENTITY_MATRIX_3X3))
    monochrome: bool = False
    monochrome_weights: list[float] = field(default_factory=lambda: [0.30, 0.59, 0.11])
    saturation: float = 0.0          # -1.0 ... +1.0 (delta around 1.0)
    vibrance: float = 0.0            # -1.0 ... +1.0 (luminance/saturation-aware boost)
    selective_hsl: dict[str, SelectiveHSLBand] = field(
        default_factory=lambda: {band: SelectiveHSLBand() for band in HSL_BANDS}
    )


@dataclass
class ToneParams:
    black_point: float = 0.0           # 0.0 ... 0.15
    white_point: float = 1.0           # 0.85 ... 1.0
    midtone_contrast: float = 0.0      # -0.5 ... +0.5
    shadows: float = 0.0               # -0.5 ... +0.5
    highlight_compression: float = 0.0 # 0.0 ... 1.0
    highlight_shoulder: float = 0.78   # 0.55 ... 0.95 (knee start in sRGB space)
    s_curve_strength: float = 0.0      # 0.0 ... 0.5


@dataclass
class DetailParams:
    sharpening_amount: float = 0.0     # 0.0 ... 1.0 (minimal by default)
    sharpening_radius: float = 1.0     # 0.5 ... 2.5 px
    luminance_nr: float = 0.0          # 0.0 ... 1.0
    chroma_nr: float = 0.0             # 0.0 ... 1.0
    grain_amount: float = 0.0          # 0.0 ... 1.0
    grain_seed: int = 1337             # deterministic PRNG seed


@dataclass
class CalibrationReference:
    calibration_id: str | None = None
    camera_model: str | None = None
    illuminant: str = "D65"
    notes: str = "Uncalibrated laboratory starting point"


@dataclass
class LabRecipe:
    schema_version: int = RECIPE_SCHEMA_VERSION
    engine_version: str = ENGINE_VERSION
    profile_name: str = "Neutral (Lab)"
    working_color_space: str = "linear_srgb_float32"
    description: str = "Experimental laboratory starting point — not a validated production profile."
    decoder: DecoderAssumptions = field(default_factory=DecoderAssumptions)
    exposure: ExposureParams = field(default_factory=ExposureParams)
    color: ColorParams = field(default_factory=ColorParams)
    tone: ToneParams = field(default_factory=ToneParams)
    detail: DetailParams = field(default_factory=DetailParams)
    calibration_ref: CalibrationReference = field(default_factory=CalibrationReference)

    def clamped(self) -> LabRecipe:
        r = copy.deepcopy(self)

        def clamp(v: float, lo: float, hi: float) -> float:
            try:
                f = float(v)
            except (TypeError, ValueError):
                return lo
            if f != f or f == float("inf") or f == float("-inf"):
                return 0.0 if lo <= 0.0 <= hi else lo
            return min(hi, max(lo, f))

        r.exposure.exposure_ev = clamp(r.exposure.exposure_ev, -4.0, 4.0)
        r.color.temperature_shift = clamp(r.color.temperature_shift, -1.0, 1.0)
        r.color.tint_shift = clamp(r.color.tint_shift, -1.0, 1.0)
        r.color.rgb_gains = [clamp(g, 0.25, 4.0) for g in (r.color.rgb_gains + [1.0, 1.0, 1.0])[:3]]
        r.color.saturation = -1.0 if r.color.monochrome else clamp(r.color.saturation, -1.0, 1.0)
        r.color.vibrance = 0.0 if r.color.monochrome else clamp(r.color.vibrance, -1.0, 1.0)

        sanitized_matrix: list[list[float]] = []
        for row_idx in range(3):
            row = r.color.creative_matrix[row_idx] if row_idx < len(r.color.creative_matrix) else IDENTITY_MATRIX_3X3[row_idx]
            sanitized_matrix.append([clamp(row[c] if c < len(row) else (1.0 if c == row_idx else 0.0), -2.0, 3.0) for c in range(3)])
        r.color.creative_matrix = sanitized_matrix

        for band in HSL_BANDS:
            b = r.color.selective_hsl.get(band, SelectiveHSLBand())
            r.color.selective_hsl[band] = SelectiveHSLBand(
                hue_shift_deg=clamp(b.hue_shift_deg, -30.0, 30.0),
                saturation=clamp(b.saturation, -1.0, 1.0),
                luminance=clamp(b.luminance, -0.5, 0.5),
            )

        r.tone.black_point = clamp(r.tone.black_point, 0.0, 0.15)
        r.tone.white_point = clamp(r.tone.white_point, max(0.85, r.tone.black_point + 0.2), 1.0)
        r.tone.midtone_contrast = clamp(r.tone.midtone_contrast, -0.5, 0.5)
        r.tone.shadows = clamp(r.tone.shadows, -0.5, 0.5)
        r.tone.highlight_compression = clamp(r.tone.highlight_compression, 0.0, 1.0)
        r.tone.highlight_shoulder = clamp(r.tone.highlight_shoulder, 0.55, 0.95)
        r.tone.s_curve_strength = clamp(r.tone.s_curve_strength, 0.0, 0.5)

        r.detail.sharpening_amount = clamp(r.detail.sharpening_amount, 0.0, 1.0)
        r.detail.sharpening_radius = clamp(r.detail.sharpening_radius, 0.5, 2.5)
        r.detail.luminance_nr = clamp(r.detail.luminance_nr, 0.0, 1.0)
        r.detail.chroma_nr = clamp(r.detail.chroma_nr, 0.0, 1.0)
        r.detail.grain_amount = clamp(r.detail.grain_amount, 0.0, 1.0)
        r.detail.grain_seed = int(r.detail.grain_seed)
        return r

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, sort_keys=True)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> LabRecipe:
        color_raw = dict(data.get("color", {}))
        hsl_raw = color_raw.pop("selective_hsl", {})
        hsl_map = {
            band: SelectiveHSLBand(**hsl_raw[band]) if band in hsl_raw and isinstance(hsl_raw[band], dict) else SelectiveHSLBand()
            for band in HSL_BANDS
        }
        return cls(
            schema_version=int(data.get("schema_version", RECIPE_SCHEMA_VERSION)),
            engine_version=str(data.get("engine_version", ENGINE_VERSION)),
            profile_name=str(data.get("profile_name", "Custom (Lab)")),
            working_color_space=str(data.get("working_color_space", "linear_srgb_float32")),
            description=str(data.get("description", "")),
            decoder=DecoderAssumptions(**data.get("decoder", {})),
            exposure=ExposureParams(**data.get("exposure", {})),
            color=ColorParams(**color_raw, selective_hsl=hsl_map),
            tone=ToneParams(**data.get("tone", {})),
            detail=DetailParams(**data.get("detail", {})),
            calibration_ref=CalibrationReference(**data.get("calibration_ref", {})),
        ).clamped()

    @classmethod
    def from_json(cls, text: str) -> LabRecipe:
        return cls.from_dict(json.loads(text))

    def save(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(self.to_json(), encoding="utf-8")

    @classmethod
    def load(cls, path: Path) -> LabRecipe:
        return cls.from_json(path.read_text(encoding="utf-8"))

    def duplicate(self, new_name: str) -> LabRecipe:
        cloned = copy.deepcopy(self)
        cloned.profile_name = new_name
        return cloned

    def to_swift_compatible_summary(self) -> dict[str, Any]:
        """Advisory mapping to Swift V0.3/V0.5 `ProcessingRecipe` fields (read-only reference)."""
        r = self.clamped()
        swift_profile = "Monochrome" if r.color.monochrome else (
            "Authentic" if "authentic" in r.profile_name.lower() else "Neutral"
        )
        return {
            "swiftSchemaVersion": 1,
            "profile": swift_profile,
            "exposure": round(max(-2.0, min(2.0, r.exposure.exposure_ev)), 4),
            "contrast": round(r.tone.midtone_contrast, 4),
            "saturation": -1.0 if r.color.monochrome else round(max(-1.0, min(0.5, r.color.saturation)), 4),
            "shadows": round(r.tone.shadows, 4),
            "highlights": round(r.tone.highlight_compression, 4),
            "sharpness": round(r.detail.sharpening_amount, 4),
            "noiseReduction": round(max(r.detail.luminance_nr, r.detail.chroma_nr), 4),
            "grain": round(r.detail.grain_amount, 4),
            "warmth": round(max(-0.5, min(0.5, r.color.temperature_shift * 0.5)), 4),
            "note": "Advisory summary only; Lab 3x3 creative matrices, selective HSL, and analytical shoulder are richer than Swift V0.3 ProcessingRecipe.",
        }


def preset_neutral() -> LabRecipe:
    return LabRecipe(
        profile_name="Neutral (Lab)",
        description="Experimental laboratory neutral starting point — identity matrix, gentle highlight roll-off, no sharpening or grain.",
        tone=ToneParams(highlight_compression=0.15, highlight_shoulder=0.82),
    )


def preset_authentic_inspired() -> LabRecipe:
    return LabRecipe(
        profile_name="Authentic-Inspired (Lab)",
        description="Experimental laboratory starting point inspired by traditional photographic rendering (not calibrated; not a reproduction of proprietary Leica profiles).",
        color=ColorParams(
            temperature_shift=0.06,
            creative_matrix=[
                [0.96, 0.03, 0.01],
                [0.02, 0.96, 0.02],
                [0.01, 0.04, 0.95],
            ],
            saturation=-0.08,
            vibrance=0.05,
        ),
        tone=ToneParams(
            midtone_contrast=0.10,
            shadows=-0.05,
            highlight_compression=0.35,
            highlight_shoulder=0.76,
            s_curve_strength=0.08,
        ),
        detail=DetailParams(
            sharpening_amount=0.10,
            sharpening_radius=1.0,
            chroma_nr=0.08,
            grain_amount=0.10,
        ),
    )


def preset_monochrome() -> LabRecipe:
    return LabRecipe(
        profile_name="Monochrome (Lab)",
        description="Experimental laboratory panchromatic black-and-white starting point with photographic contrast and subtle deterministic grain.",
        color=ColorParams(
            monochrome=True,
            monochrome_weights=[0.30, 0.59, 0.11],
            saturation=-1.0,
        ),
        tone=ToneParams(
            midtone_contrast=0.18,
            shadows=-0.08,
            highlight_compression=0.30,
            highlight_shoulder=0.78,
            s_curve_strength=0.14,
        ),
        detail=DetailParams(
            sharpening_amount=0.12,
            sharpening_radius=1.0,
            grain_amount=0.16,
        ),
    )


LAB_PRESETS: dict[str, callable] = {
    "Neutral (Lab)": preset_neutral,
    "Authentic-Inspired (Lab)": preset_authentic_inspired,
    "Monochrome (Lab)": preset_monochrome,
}
