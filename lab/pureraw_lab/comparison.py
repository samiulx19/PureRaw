"""Comparison workspace utilities: aligned metrics, histograms, ROI stats, 100% crop, and blind A/B."""

from __future__ import annotations

import json
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import numpy as np


@dataclass
class ROIStats:
    x0: int
    y0: int
    x1: int
    y1: int
    width: int
    height: int
    mean_rgb: list[float]
    std_rgb: list[float]
    mean_luma: float
    std_luma: float

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class AlignmentComparison:
    comparable: bool
    warnings: list[str]
    mae: float | None = None
    rmse: float | None = None
    max_abs_diff: float | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def compute_histograms(srgb: np.ndarray, bins: int = 128) -> dict[str, np.ndarray]:
    arr = np.clip(np.asarray(srgb, dtype=np.float32), 0.0, 1.0)
    luma = 0.2126 * arr[..., 0] + 0.7152 * arr[..., 1] + 0.0722 * arr[..., 2]
    r_hist, _ = np.histogram(arr[..., 0], bins=bins, range=(0.0, 1.0))
    g_hist, _ = np.histogram(arr[..., 1], bins=bins, range=(0.0, 1.0))
    b_hist, _ = np.histogram(arr[..., 2], bins=bins, range=(0.0, 1.0))
    y_hist, _ = np.histogram(luma, bins=bins, range=(0.0, 1.0))
    return {"luma": y_hist, "red": r_hist, "green": g_hist, "blue": b_hist}


def extract_100_percent_crop(
    img: np.ndarray,
    center_x_norm: float,
    center_y_norm: float,
    crop_size: int = 384,
) -> tuple[np.ndarray, tuple[int, int, int, int]]:
    """Extract a 1:1 native pixel crop centered at normalized (cx, cy) in [0, 1]."""
    h, w = img.shape[:2]
    cw = min(w, max(8, int(crop_size)))
    ch = min(h, max(8, int(crop_size)))
    cx = int(round(np.clip(center_x_norm, 0.0, 1.0) * w))
    cy = int(round(np.clip(center_y_norm, 0.0, 1.0) * h))
    x0 = max(0, min(w - cw, cx - cw // 2))
    y0 = max(0, min(h - ch, cy - ch // 2))
    x1 = x0 + cw
    y1 = y0 + ch
    return img[y0:y1, x0:x1], (x0, y0, x1, y1)


def sample_pixel(srgb: np.ndarray, x: int, y: int) -> dict[str, Any]:
    h, w = srgb.shape[:2]
    xi = int(np.clip(x, 0, max(0, w - 1)))
    yi = int(np.clip(y, 0, max(0, h - 1)))
    rgb = srgb[yi, xi]
    luma = float(0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2])
    return {
        "x": xi,
        "y": yi,
        "rgb_float": [round(float(rgb[0]), 5), round(float(rgb[1]), 5), round(float(rgb[2]), 5)],
        "rgb_u8": [int(round(float(np.clip(c, 0.0, 1.0)) * 255)) for c in rgb],
        "luma": round(luma, 5),
    }


def compute_roi_stats(srgb: np.ndarray, x0: int, y0: int, x1: int, y1: int) -> ROIStats:
    h, w = srgb.shape[:2]
    ax0, ax1 = sorted([int(np.clip(x0, 0, w)), int(np.clip(x1, 0, w))])
    ay0, ay1 = sorted([int(np.clip(y0, 0, h)), int(np.clip(y1, 0, h))])
    if ax1 <= ax0:
        ax1 = min(w, ax0 + 1)
    if ay1 <= ay0:
        ay1 = min(h, ay0 + 1)
    patch = np.clip(srgb[ay0:ay1, ax0:ax1], 0.0, 1.0)
    luma = 0.2126 * patch[..., 0] + 0.7152 * patch[..., 1] + 0.0722 * patch[..., 2]
    return ROIStats(
        x0=ax0,
        y0=ay0,
        x1=ax1,
        y1=ay1,
        width=ax1 - ax0,
        height=ay1 - ay0,
        mean_rgb=[round(float(np.mean(patch[..., c])), 5) for c in range(3)],
        std_rgb=[round(float(np.std(patch[..., c])), 5) for c in range(3)],
        mean_luma=round(float(np.mean(luma)), 5),
        std_luma=round(float(np.std(luma)), 5),
    )


def compare_aligned_images(
    img_a: np.ndarray,
    img_b: np.ndarray,
    same_exposure: bool = True,
    same_perspective: bool = True,
) -> AlignmentComparison:
    """Only compute numerical pixel differences when images are verified aligned and same resolution."""
    warnings: list[str] = []
    if img_a.shape != img_b.shape:
        warnings.append(
            f"Resolution/shape mismatch ({img_a.shape[1]}x{img_a.shape[0]} vs {img_b.shape[1]}x{img_b.shape[0]}). "
            "Pixel-wise comparison disabled."
        )
    if not same_exposure:
        warnings.append("Different exposures flagged — pixel-wise numeric comparison is not valid.")
    if not same_perspective:
        warnings.append("Different camera perspective or crop flagged — pixel-wise numeric comparison is not valid.")

    if warnings:
        return AlignmentComparison(comparable=False, warnings=warnings)

    diff = np.abs(img_a.astype(np.float32) - img_b.astype(np.float32))
    mae = float(np.mean(diff))
    rmse = float(np.sqrt(np.mean(diff * diff)))
    max_diff = float(np.max(diff))
    return AlignmentComparison(
        comparable=True,
        warnings=[],
        mae=round(mae, 6),
        rmse=round(rmse, 6),
        max_abs_diff=round(max_diff, 6),
    )


def create_blind_ab_assignment(seed: int) -> dict[str, str]:
    """Randomize which candidate (Reference vs Experimental) appears on Left vs Right."""
    rng = np.random.Generator(np.random.PCG64(int(seed)))
    swapped = bool(rng.integers(0, 2) == 1)
    if swapped:
        return {"A": "experimental", "B": "reference"}
    return {"A": "reference", "B": "experimental"}


def save_preference_note(
    notes_dir: Path,
    source_name: str,
    source_sha256: str | None,
    assignment: dict[str, str],
    preferred_slot: str,
    recipe_name: str,
    notes: str,
) -> Path:
    notes_dir.mkdir(parents=True, exist_ok=True)
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out_path = notes_dir / f"preference-{ts}.json"
    record = {
        "recorded_at_utc": datetime.now(timezone.utc).isoformat(),
        "source_name": source_name,
        "source_sha256": source_sha256,
        "blind_assignment": assignment,
        "preferred_slot": preferred_slot,
        "preferred_actual": assignment.get(preferred_slot, "tie_or_none"),
        "recipe_name": recipe_name,
        "notes": notes,
    }
    out_path.write_text(json.dumps(record, indent=2, sort_keys=True), encoding="utf-8")
    return out_path
