"""Stage 1: Read-only RAW DNG ingestion, metadata inspection, and mosaic clipping analysis.

Strictly separates untouched RAW mosaic inspection from developed RGB inspection.
Never modifies imported original DNG files.
"""

from __future__ import annotations

import hashlib
import json
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

import numpy as np
import rawpy
import tifffile
from PIL import Image

try:
    import pillow_heif

    pillow_heif.register_heif_opener()
    HEIF_AVAILABLE = True
except Exception:
    HEIF_AVAILABLE = False


@dataclass
class RawInspectionReport:
    file_name: str
    file_path: str
    file_size_bytes: int
    sha256: str
    make: str | None = None
    model: str | None = None
    lens_model: str | None = None
    image_width: int = 0
    image_height: int = 0
    raw_width: int = 0
    raw_height: int = 0
    cfa_pattern: str = "Unknown"
    black_levels_per_channel: list[int] = field(default_factory=list)
    white_level: int | None = None
    white_levels_per_channel: list[int] = field(default_factory=list)
    container_bit_depth: int | None = None
    precision_note: str = (
        "Container bit depth describes integer storage width in the DNG/LibRaw buffer, "
        "not effective optical sensor dynamic range or ADC precision."
    )
    iso: float | None = None
    exposure_seconds: float | None = None
    f_number: float | None = None
    focal_length_mm: float | None = None
    orientation: int | None = None
    camera_wb_multipliers: list[float] = field(default_factory=list)
    daylight_wb_multipliers: list[float] = field(default_factory=list)
    rgb_xyz_matrix: list[list[float]] = field(default_factory=list)
    color_matrix_1: list[float] | None = None
    color_matrix_2: list[float] | None = None
    dng_version: str | None = None
    baseline_exposure_ev: float | None = None
    as_shot_neutral: list[float] | None = None
    raw_clipping_per_channel_pct: dict[str, float] = field(default_factory=dict)
    raw_min_max_counts: tuple[int, int] | None = None
    sidecar_json: dict[str, Any] | None = None
    warnings: list[str] = field(default_factory=list)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, sort_keys=True)


def compute_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _safe_rational(val: Any) -> float | None:
    try:
        if isinstance(val, tuple) and len(val) == 2:
            num, den = val
            return float(num) / float(den) if den else None
        if isinstance(val, (list, np.ndarray)) and len(val) == 1:
            return _safe_rational(val[0])
        f = float(val)
        return f if np.isfinite(f) else None
    except Exception:
        return None


def _parse_rational_list(val: Any) -> list[float] | None:
    try:
        if val is None:
            return None
        if isinstance(val, (list, tuple)):
            if len(val) >= 2 and all(isinstance(x, (int, float)) for x in val) and len(val) % 2 == 0 and isinstance(val[0], int):
                # Some TIFF tags store flat (num, den, num, den, ...)
                if len(val) in (6, 18):
                    out = []
                    for i in range(0, len(val), 2):
                        den = val[i + 1]
                        out.append(float(val[i]) / float(den) if den else 0.0)
                    return out
            parsed = []
            for item in val:
                r = _safe_rational(item)
                if r is not None:
                    parsed.append(r)
            return parsed if parsed else None
        if isinstance(val, np.ndarray):
            return [float(x) for x in val.flatten()]
        return None
    except Exception:
        return None


def _read_tiff_dng_tags(path: Path) -> dict[str, Any]:
    """Read TIFF/EXIF/DNG tags directly from the DNG container without decoding embedded JPEG previews."""
    info: dict[str, Any] = {}
    try:
        with tifffile.TiffFile(str(path)) as tif:
            tags_merged: dict[str, Any] = {}
            for page in tif.pages:
                for tag in page.tags.values():
                    if tag.name not in tags_merged:
                        tags_merged[tag.name] = tag.value
                # Inspect EXIF IFD if present
                exif_tag = page.tags.get("ExifTag")
                if exif_tag is not None and isinstance(exif_tag.value, dict):
                    for k, v in exif_tag.value.items():
                        if k not in tags_merged:
                            tags_merged[k] = v

            if "Make" in tags_merged:
                info["make"] = str(tags_merged["Make"]).strip("\x00 ").strip()
            if "Model" in tags_merged:
                info["model"] = str(tags_merged["Model"]).strip("\x00 ").strip()
            for lens_key in ("LensModel", "Lens", "UniqueCameraModel"):
                if lens_key in tags_merged and "lens_model" not in info:
                    info["lens_model"] = str(tags_merged[lens_key]).strip("\x00 ").strip()
            if "Orientation" in tags_merged:
                try:
                    info["orientation"] = int(tags_merged["Orientation"])
                except Exception:
                    pass
            if "ISOSpeedRatings" in tags_merged:
                iso_val = tags_merged["ISOSpeedRatings"]
                info["iso"] = _safe_rational(iso_val[0] if isinstance(iso_val, (list, tuple)) else iso_val)
            elif "PhotographicSensitivity" in tags_merged:
                info["iso"] = _safe_rational(tags_merged["PhotographicSensitivity"])
            if "ExposureTime" in tags_merged:
                info["exposure_seconds"] = _safe_rational(tags_merged["ExposureTime"])
            if "FNumber" in tags_merged:
                info["f_number"] = _safe_rational(tags_merged["FNumber"])
            if "FocalLength" in tags_merged:
                info["focal_length_mm"] = _safe_rational(tags_merged["FocalLength"])
            if "DNGVersion" in tags_merged:
                dv = tags_merged["DNGVersion"]
                if isinstance(dv, (bytes, bytearray, tuple, list)):
                    info["dng_version"] = ".".join(str(int(x)) for x in dv)
                else:
                    info["dng_version"] = str(dv)
            if "BaselineExposure" in tags_merged:
                info["baseline_exposure_ev"] = _safe_rational(tags_merged["BaselineExposure"])
            if "ColorMatrix1" in tags_merged:
                info["color_matrix_1"] = _parse_rational_list(tags_merged["ColorMatrix1"])
            if "ColorMatrix2" in tags_merged:
                info["color_matrix_2"] = _parse_rational_list(tags_merged["ColorMatrix2"])
            if "AsShotNeutral" in tags_merged:
                info["as_shot_neutral"] = _parse_rational_list(tags_merged["AsShotNeutral"])
            # Find highest BitsPerSample among CFA / full-res pages
            for page in tif.pages:
                photometric = page.tags.get("PhotometricInterpretation")
                if photometric is not None and int(photometric.value) == 32803:  # CFA
                    bps = page.tags.get("BitsPerSample")
                    if bps is not None:
                        val = bps.value[0] if isinstance(bps.value, (list, tuple)) else bps.value
                        info["container_bit_depth"] = int(val)
                    break
    except Exception as exc:
        info["tiff_warning"] = f"TIFF/DNG tag inspection incomplete: {exc}"
    return info


def estimate_raw_mosaic_clipping(
    raw_visible: np.ndarray,
    raw_colors_visible: np.ndarray,
    color_desc: bytes,
    white_level: int,
    white_levels_per_channel: list[int] | None = None,
) -> dict[str, float]:
    """Estimate per-channel Bayer mosaic saturation directly on untouched RAW sensor counts."""
    if raw_visible.size == 0 or raw_colors_visible.shape != raw_visible.shape:
        return {}
    desc = color_desc.decode("ascii", errors="replace")
    channel_names = [desc[i] if i < len(desc) else f"C{i}" for i in range(4)]
    # Disambiguate G / G2 for Bayer RGGB
    seen: dict[str, int] = {}
    unique_names: list[str] = []
    for ch in channel_names:
        count = seen.get(ch, 0) + 1
        seen[ch] = count
        unique_names.append(ch if count == 1 else f"{ch}{count}")

    result: dict[str, float] = {}
    for ch_idx in range(4):
        mask = raw_colors_visible == ch_idx
        total = int(np.count_nonzero(mask))
        if total == 0:
            continue
        wl = white_level
        if white_levels_per_channel and ch_idx < len(white_levels_per_channel) and white_levels_per_channel[ch_idx] > 0:
            wl = white_levels_per_channel[ch_idx]
        if wl <= 0:
            continue
        # Count counts >= 99.5% of white level as saturated at sensor level
        sat_threshold = max(1, int(round(wl * 0.995)))
        clipped = int(np.count_nonzero(raw_visible[mask] >= sat_threshold))
        result[unique_names[ch_idx]] = round((clipped / total) * 100.0, 4)
    return result


def inspect_raw_file(path: Path, sidecar_json_path: Path | None = None) -> RawInspectionReport:
    """Inspect an original DNG/RAW file read-only without modifying it."""
    path = Path(path)
    if not path.is_file():
        raise FileNotFoundError(f"RAW file not found: {path}")

    sha = compute_sha256(path)
    report = RawInspectionReport(
        file_name=path.name,
        file_path=str(path.resolve()),
        file_size_bytes=path.stat().st_size,
        sha256=sha,
    )

    tiff_info = _read_tiff_dng_tags(path)
    if "tiff_warning" in tiff_info:
        report.warnings.append(str(tiff_info["tiff_warning"]))
    report.make = tiff_info.get("make")
    report.model = tiff_info.get("model")
    report.lens_model = tiff_info.get("lens_model")
    report.orientation = tiff_info.get("orientation")
    report.iso = tiff_info.get("iso")
    report.exposure_seconds = tiff_info.get("exposure_seconds")
    report.f_number = tiff_info.get("f_number")
    report.focal_length_mm = tiff_info.get("focal_length_mm")
    report.dng_version = tiff_info.get("dng_version")
    report.baseline_exposure_ev = tiff_info.get("baseline_exposure_ev")
    report.color_matrix_1 = tiff_info.get("color_matrix_1")
    report.color_matrix_2 = tiff_info.get("color_matrix_2")
    report.as_shot_neutral = tiff_info.get("as_shot_neutral")
    report.container_bit_depth = tiff_info.get("container_bit_depth")

    with rawpy.imread(str(path)) as raw:
        sizes = raw.sizes
        report.raw_width = int(sizes.raw_width)
        report.raw_height = int(sizes.raw_height)
        report.image_width = int(sizes.iwidth)
        report.image_height = int(sizes.iheight)

        desc = raw.color_desc.decode("ascii", errors="replace")
        pattern = raw.raw_pattern
        if pattern is not None and pattern.shape == (2, 2):
            report.cfa_pattern = "".join(
                desc[int(pattern[r, c])] if int(pattern[r, c]) < len(desc) else "?"
                for r in range(2)
                for c in range(2)
            )
        else:
            report.cfa_pattern = desc or "Unknown"

        report.black_levels_per_channel = [int(x) for x in raw.black_level_per_channel]
        report.white_level = int(raw.white_level)
        try:
            report.white_levels_per_channel = [int(x) for x in raw.camera_white_level_per_channel]
        except Exception:
            report.white_levels_per_channel = []

        if report.container_bit_depth is None and report.white_level:
            # Infer container bit width strictly as container width, not effective precision
            report.container_bit_depth = int(np.ceil(np.log2(max(2, report.white_level + 1))))

        report.camera_wb_multipliers = [round(float(x), 6) for x in raw.camera_whitebalance]
        report.daylight_wb_multipliers = [round(float(x), 6) for x in raw.daylight_whitebalance]
        try:
            report.rgb_xyz_matrix = [[round(float(v), 6) for v in row] for row in raw.rgb_xyz_matrix]
        except Exception:
            report.rgb_xyz_matrix = []

        raw_vis = raw.raw_image_visible
        colors_vis = raw.raw_colors_visible
        if raw_vis is not None and raw_vis.size > 0:
            report.raw_min_max_counts = (int(raw_vis.min()), int(raw_vis.max()))
            report.raw_clipping_per_channel_pct = estimate_raw_mosaic_clipping(
                raw_vis,
                colors_vis,
                raw.color_desc,
                report.white_level or 65535,
                report.white_levels_per_channel,
            )

    # Load optional PureRAW / companion JSON diagnostics
    candidate_json = sidecar_json_path
    if candidate_json is None:
        auto_json = path.with_suffix(".json")
        if auto_json.is_file():
            candidate_json = auto_json
    if candidate_json is not None and candidate_json.is_file():
        try:
            report.sidecar_json = json.loads(candidate_json.read_text(encoding="utf-8"))
        except Exception as exc:
            report.warnings.append(f"Could not parse sidecar JSON ({candidate_json.name}): {exc}")

    return report


def load_reference_image(path: Path) -> tuple[np.ndarray, dict[str, Any]]:
    """Load an optional reference JPEG, PNG, TIFF, or HEIC image as sRGB float32 [0, 1]."""
    path = Path(path)
    if path.suffix.lower() in (".heic", ".heif") and not HEIF_AVAILABLE:
        raise RuntimeError("HEIC decoding requires pillow-heif, which is not installed in this environment.")
    with Image.open(path) as img:
        from PIL import ImageOps

        oriented = ImageOps.exif_transpose(img).convert("RGB")
        arr = np.asarray(oriented, dtype=np.float32) / 255.0
        meta = {
            "file_name": path.name,
            "width": oriented.width,
            "height": oriented.height,
            "mode": img.mode,
            "format": img.format,
        }
        return arr, meta
