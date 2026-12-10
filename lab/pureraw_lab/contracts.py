"""Explicit processing contracts for each modular imaging stage.

Designed so every stage can be audited mathematically in Python/NumPy now and
ported cleanly to C++ / Metal / Vulkan in future milestones without ambiguity.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass
from typing import Any


@dataclass(frozen=True)
class StageContract:
    stage_name: str
    input_color_space: str
    output_color_space: str
    transfer_function: str
    numeric_range: str
    precision: str
    matrix_convention: str
    clipping_behavior: str
    notes: str = ""

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


STAGE_CONTRACTS: list[StageContract] = [
    StageContract(
        stage_name="1_raw_ingestion",
        input_color_space="Sensor Native CFA Mosaic (Bayer RGGB/BGGR/GRBG/GBRG)",
        output_color_space="Sensor Native CFA Mosaic (read-only)",
        transfer_function="Linear optical sensor counts",
        numeric_range="[0, 2^container_bits - 1] unsigned integer",
        precision="uint16",
        matrix_convention="N/A (metadata read-only: ColorMatrix1/2, AsShotNeutral)",
        clipping_behavior="No modification; reports per-channel sensor white-level saturation.",
        notes="Strictly separated from developed RGB; never modifies original files.",
    ),
    StageContract(
        stage_name="2_reference_decode",
        input_color_space="Sensor Native CFA Mosaic",
        output_color_space="Linear sRGB (Rec.709 primaries, D65)",
        transfer_function="Linear (gamma=1.0, output_bps=16, no_auto_bright=True)",
        numeric_range="[0.0, 1.0] normalized float32 (from uint16 / 65535.0)",
        precision="uint16 decode -> float32 working array",
        matrix_convention="LibRaw camera->XYZ->linear sRGB applied once inside decoder",
        clipping_behavior="LibRaw clips highlights > 1.0 unless highlight mode preserves; measured and logged.",
        notes="Explicit demosaic algorithm, no LibRaw NR, no auto-brightening, single WB application.",
    ),
    StageContract(
        stage_name="3_exposure",
        input_color_space="Linear sRGB",
        output_color_space="Linear sRGB",
        transfer_function="Linear (scene-referred scalar multiplier 2^EV)",
        numeric_range="[0.0, +inf) unbounded float32",
        precision="float32",
        matrix_convention="Scalar multiply",
        clipping_behavior="No hard clipping; preserves highlight headroom for tone shoulder.",
    ),
    StageContract(
        stage_name="4_creative_color",
        input_color_space="Linear sRGB",
        output_color_space="Linear sRGB",
        transfer_function="Linear for WB/gains/3x3 matrix; Rec.709 luma for saturation/HSL",
        numeric_range="[0.0, +inf) float32 (clamped >= 0.0 after matrix)",
        precision="float32",
        matrix_convention="Row-vector right-multiply: RGB_out = RGB_in @ M.T (standard 3x3 row-major M * col_vec)",
        clipping_behavior="Negative out-of-gamut excursions clamped at 0.0; highlights > 1.0 preserved.",
        notes="Creative transforms only; sensor calibration matrix is NOT re-applied here.",
    ),
    StageContract(
        stage_name="5_tone_mapping",
        input_color_space="Linear sRGB",
        output_color_space="Display-referred sRGB-encoded [0, 1] (or linear before sRGB OETF)",
        transfer_function="Linear-to-sRGB OETF -> monotonic photographic curve (black/white/shadows/contrast/shoulder)",
        numeric_range="[0.0, 1.0] float32",
        precision="float32",
        matrix_convention="Piecewise monotonic PCHIP / analytical highlight shoulder",
        clipping_behavior="Smooth highlight compression shoulder into [0.0, 1.0]; clipping map recorded.",
    ),
    StageContract(
        stage_name="6_detail_processing",
        input_color_space="Display-referred sRGB [0, 1]",
        output_color_space="Display-referred sRGB [0, 1]",
        transfer_function="sRGB OETF",
        numeric_range="[0.0, 1.0] float32",
        precision="float32",
        matrix_convention="YCbCr Rec.709 separation for luminance sharpening, luma/chroma NR, deterministic grain",
        clipping_behavior="Clamped cleanly to [0.0, 1.0] after sharpening/grain.",
    ),
    StageContract(
        stage_name="7_output_encoding",
        input_color_space="Display-referred sRGB [0, 1]",
        output_color_space="sRGB IEC61966-2.1 (8-bit JPEG/PNG or 16-bit TIFF)",
        transfer_function="sRGB OETF (already applied once in Stage 5; NO double gamma)",
        numeric_range="uint8 [0, 255] or uint16 [0, 65535]",
        precision="uint8 / uint16",
        matrix_convention="N/A",
        clipping_behavior="Rounding + saturation to output integer bounds; embeds sRGB ICC profile.",
    ),
]
