"""Stage 7: Colour-managed image & research export (sRGB JPEG, 16-bit TIFF, PNG, JSON, test vectors).

Safety invariants:
- Never overwrites original DNG files.
- Always embeds sRGB ICC profile and sets Orientation=1 on rendered pixel outputs to prevent double rotation.
- Records source SHA-256, recipe version, decoder version, output dimensions, and render duration.
"""

from __future__ import annotations

import functools
import json
from pathlib import Path
from typing import Any

import numpy as np
import tifffile
from PIL import Image, ImageCms, ImageDraw, ImageFont

from . import ENGINE_VERSION, RECIPE_SCHEMA_VERSION, __version__
from .color import apply_creative_color_linear, linear_to_srgb, srgb_to_linear
from .detail import generate_deterministic_grain
from .pipeline import RenderResult
from .recipes import LabRecipe, preset_authentic_inspired, preset_monochrome, preset_neutral
from .tone import apply_exposure_linear, apply_tone_stage


@functools.lru_cache(maxsize=1)
def srgb_icc_bytes() -> bytes:
    profile = ImageCms.createProfile("sRGB")
    return ImageCms.ImageCmsProfile(profile).tobytes()


def _guard_not_overwriting_dng(output_path: Path, protected_source: Path | None = None) -> None:
    if output_path.suffix.lower() == ".dng":
        raise ValueError("Refusing to write rendered output with a .dng extension.")
    if protected_source is not None and output_path.resolve() == protected_source.resolve():
        raise ValueError("Refusing to overwrite the original source file.")


def srgb_float_to_uint8(srgb: np.ndarray) -> np.ndarray:
    return np.round(np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0) * 255.0).astype(np.uint8)


def srgb_float_to_uint16(srgb: np.ndarray) -> np.ndarray:
    return np.round(np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0) * 65535.0).astype(np.uint16)


def export_jpeg(
    srgb: np.ndarray,
    output_path: Path,
    quality: int = 95,
    protected_source: Path | None = None,
) -> Path:
    """Export colour-managed 8-bit sRGB JPEG with embedded ICC profile and Orientation=1."""
    output_path = Path(output_path)
    _guard_not_overwriting_dng(output_path, protected_source)
    output_path.parent.mkdir(parents=True, exist_ok=True)

    img = Image.fromarray(srgb_float_to_uint8(srgb), mode="RGB")
    exif = Image.Exif()
    exif[0x0112] = 1  # Orientation = Normal (pixels already oriented by LibRaw)
    exif[0x0131] = f"PureRAW Lab {__version__}"  # Software
    exif[0xA001] = 1  # ColorSpace = sRGB

    img.save(
        output_path,
        format="JPEG",
        quality=int(np.clip(quality, 60, 100)),
        subsampling=0,
        icc_profile=srgb_icc_bytes(),
        exif=exif.tobytes(),
    )
    return output_path


def export_png(
    srgb: np.ndarray,
    output_path: Path,
    protected_source: Path | None = None,
) -> Path:
    """Export lossless 8-bit colour-managed sRGB PNG with embedded ICC profile."""
    output_path = Path(output_path)
    _guard_not_overwriting_dng(output_path, protected_source)
    output_path.parent.mkdir(parents=True, exist_ok=True)

    img = Image.fromarray(srgb_float_to_uint8(srgb), mode="RGB")
    img.save(output_path, format="PNG", icc_profile=srgb_icc_bytes())
    return output_path


def export_tiff_16bit(
    srgb: np.ndarray,
    output_path: Path,
    protected_source: Path | None = None,
) -> Path:
    """Export lossless 16-bit sRGB TIFF with embedded sRGB ICC profile and Orientation=1."""
    output_path = Path(output_path)
    _guard_not_overwriting_dng(output_path, protected_source)
    output_path.parent.mkdir(parents=True, exist_ok=True)

    arr16 = srgb_float_to_uint16(srgb)
    icc = srgb_icc_bytes()
    tifffile.imwrite(
        str(output_path),
        arr16,
        photometric="rgb",
        compression="deflate",
        software=f"PureRAW Lab {__version__}",
        extratags=[
            (34675, "B", len(icc), icc, False),  # ICCProfile tag (0x8773)
        ],
        metadata={"ColorSpace": "sRGB IEC61966-2.1", "Orientation": 1},
    )
    return output_path


def export_render_diagnostics(
    result: RenderResult,
    recipe: LabRecipe,
    source_sha256: str | None,
    output_path: Path,
) -> Path:
    output_path = Path(output_path)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    payload = result.diagnostics_dict(source_sha256=source_sha256, recipe=recipe)
    output_path.write_text(json.dumps(payload, indent=2, sort_keys=True), encoding="utf-8")
    return output_path


def export_v2_render_diagnostics(
    result: Any,
    recipe: Any,
    source_sha256: str | None,
    output_path: Path,
    sensor_clipping: dict[str, float] | None = None,
) -> Path:
    """Write full PureRAW-engine-2.0-r1 provenance & render diagnostics JSON."""
    output_path = Path(output_path)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    payload = result.diagnostics_dict(
        source_sha256=source_sha256,
        recipe=recipe,
        sensor_clipping=sensor_clipping,
    )
    output_path.write_text(json.dumps(payload, indent=2, sort_keys=True, allow_nan=False), encoding="utf-8")
    return output_path


def build_labelled_contact_sheet(
    panels: list[tuple[np.ndarray, str]],
    *,
    cols: int = 3,
    tile_max_edge: int = 960,
    title: str = "PureRAW Lab Comparison Contact Sheet",
) -> np.ndarray:
    """Assemble a clean dark-theme labelled contact sheet (sRGB float32 [0, 1]) for visual evaluation."""
    if not panels:
        raise ValueError("Contact sheet requires at least one (image, label) panel.")

    cols = max(1, min(int(cols), len(panels)))
    rows = (len(panels) + cols - 1) // cols

    pil_tiles: list[tuple[Image.Image, str]] = []
    max_w, max_h = 0, 0
    for arr, label in panels:
        im = Image.fromarray(srgb_float_to_uint8(arr), mode="RGB")
        im.thumbnail((tile_max_edge, tile_max_edge), Image.Resampling.LANCZOS)
        max_w = max(max_w, im.width)
        max_h = max(max_h, im.height)
        pil_tiles.append((im, str(label)))

    pad = 16
    caption_h = 34
    header_h = 46 if title else 0
    cell_w = max_w
    cell_h = max_h + caption_h
    canvas_w = pad + cols * (cell_w + pad)
    canvas_h = header_h + pad + rows * (cell_h + pad)

    canvas = Image.new("RGB", (canvas_w, canvas_h), color=(14, 15, 18))
    draw = ImageDraw.Draw(canvas)
    try:
        font_header = ImageFont.truetype("arial.ttf", 20)
        font_caption = ImageFont.truetype("arial.ttf", 16)
    except Exception:
        font_header = ImageFont.load_default()
        font_caption = ImageFont.load_default()

    if title:
        draw.rectangle([0, 0, canvas_w, header_h], fill=(22, 24, 28))
        draw.text((pad, 12), title, fill=(224, 184, 112), font=font_header)

    for idx, (im, label) in enumerate(pil_tiles):
        r, c = divmod(idx, cols)
        x0 = pad + c * (cell_w + pad)
        y0 = header_h + pad + r * (cell_h + pad)
        # Center image inside cell if aspect differs slightly
        ox = x0 + (cell_w - im.width) // 2
        oy = y0 + (max_h - im.height) // 2
        canvas.paste(im, (ox, oy))
        draw.rectangle([x0, y0 + max_h, x0 + cell_w, y0 + cell_h], fill=(24, 26, 30))
        draw.text((x0 + 8, y0 + max_h + 8), label, fill=(240, 242, 245), font=font_caption)

    return np.asarray(canvas, dtype=np.float32) / 255.0


def generate_portable_test_vectors() -> dict[str, Any]:
    """Generate deterministic numeric reference vectors for future Swift and C++ engine parity."""
    sample_linear = np.array(
        [
            [[0.0, 0.0, 0.0], [0.01, 0.02, 0.03], [0.18, 0.18, 0.18], [0.50, 0.25, 0.10]],
            [[0.10, 0.45, 0.20], [0.15, 0.25, 0.65], [0.85, 0.85, 0.85], [1.40, 1.10, 0.90]],
        ],
        dtype=np.float32,
    )

    presets = {
        "neutral": preset_neutral(),
        "authentic_inspired": preset_authentic_inspired(),
        "monochrome": preset_monochrome(),
    }

    vectors: dict[str, Any] = {
        "schema_version": RECIPE_SCHEMA_VERSION,
        "engine_version": ENGINE_VERSION,
        "working_color_space": "linear_srgb_float32",
        "matrix_convention": "row_major_right_multiply_transpose (RGB_out = RGB_in @ M.T)",
        "input_linear_rgb_2x4": np.round(sample_linear, 6).tolist(),
        "srgb_oetf_reference": np.round(linear_to_srgb(np.clip(sample_linear, 0.0, 1.0)), 6).tolist(),
        "srgb_roundtrip_error_max": float(
            np.max(np.abs(srgb_to_linear(linear_to_srgb(np.clip(sample_linear, 0.0, 1.0))) - np.clip(sample_linear, 0.0, 1.0)))
        ),
        "preset_outputs_before_detail": {},
        "deterministic_grain_4x4_seed1337_amt020": np.round(
            generate_deterministic_grain(4, 4, amount=0.20, seed=1337), 6
        ).tolist(),
    }

    for name, recipe in presets.items():
        r = recipe.clamped()
        x = apply_exposure_linear(sample_linear, r.exposure.exposure_ev)
        x = apply_creative_color_linear(x, r.color)
        y = apply_tone_stage(x, r.tone)
        vectors["preset_outputs_before_detail"][name] = {
            "recipe": r.to_dict(),
            "output_srgb_2x4": np.round(y, 6).tolist(),
        }

    return vectors
