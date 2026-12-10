"""Scientific calibration foundation using colour-science (CIE Lab, CIEDE2000, 3x3 CCM fitting).

Design principles:
- Uses documented D65 illuminant (CIE 1931 2-degree standard observer) and sRGB reference space.
- Requires explicitly supplied known reference patch values before computing calibration errors
  or fitting camera colour matrices.
- Never fabricates calibrated iPhone 12 Pro or OPPO Find X8 Pro sensor profiles.
- Separates objective colorimetric error (Delta E 2000) from subjective creative styling.
"""

from __future__ import annotations

import json
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import colour
import numpy as np
from scipy.optimize import least_squares

from .color import apply_matrix_3x3, linear_to_srgb, srgb_to_linear


ILLUMINANT_D65_XY = np.array([0.3127, 0.3290], dtype=np.float64)


@dataclass
class ChartPatchSpec:
    name: str
    reference_linear_srgb: list[float]  # Known measured reference patch in linear sRGB D65
    is_neutral: bool = False


@dataclass
class PatchErrorRecord:
    name: str
    measured_srgb: list[float]
    corrected_srgb: list[float]
    reference_srgb: list[float]
    delta_e_before: float
    delta_e_after: float


@dataclass
class CalibrationReport:
    created_at_utc: str
    illuminant: str
    reference_color_space: str
    camera_model: str | None
    source_sha256: str | None
    wb_neutral_gains: list[float]
    fitted_matrix_3x3: list[list[float]]
    mean_delta_e2000_before: float
    max_delta_e2000_before: float
    mean_delta_e2000_after: float
    max_delta_e2000_after: float
    patch_errors: list[PatchErrorRecord] = field(default_factory=list)
    notes: str = (
        "Scientific calibration evaluation only. Full dual-illuminant sensor profiling "
        "and validated camera profiles belong to V0.7."
    )

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, sort_keys=True)


def linear_srgb_to_lab_d65(linear_rgb: np.ndarray) -> np.ndarray:
    """Convert linear sRGB [0, 1] (shape (..., 3)) to CIE Lab under D65 using colour-science."""
    arr = np.clip(np.asarray(linear_rgb, dtype=np.float64), 0.0, 1.0)
    # colour.RGB_to_XYZ expects display sRGB when apply_cctf_decoding=True, or linear when False
    xyz = colour.RGB_to_XYZ(
        arr,
        colourspace=colour.RGB_COLOURSPACES["sRGB"],
        illuminant=ILLUMINANT_D65_XY,
        apply_cctf_decoding=False,
    )
    return colour.XYZ_to_Lab(xyz, illuminant=ILLUMINANT_D65_XY)


def compute_ciede2000(linear_a: np.ndarray, linear_b: np.ndarray) -> np.ndarray:
    """Compute CIEDE2000 colour difference between two linear sRGB D65 arrays of shape (N, 3)."""
    lab_a = linear_srgb_to_lab_d65(linear_a)
    lab_b = linear_srgb_to_lab_d65(linear_b)
    return np.asarray(colour.delta_E(lab_a, lab_b, method="CIE 2000"), dtype=np.float64)


def load_reference_chart_json(path: Path) -> list[ChartPatchSpec]:
    """Load known reference colour-chart patches from a JSON file.

    Expected JSON schema:
    {
      "illuminant": "D65",
      "patches": [
        {"name": "Dark Skin", "srgb": [0.45, 0.32, 0.27], "is_neutral": false},
        ...
      ]
    }
    Either `linear_srgb` or display `srgb` (0..1) may be provided per patch.
    """
    raw = json.loads(path.read_text(encoding="utf-8"))
    patches_raw = raw.get("patches")
    if not isinstance(patches_raw, list) or len(patches_raw) < 4:
        raise ValueError("Reference chart JSON must contain a 'patches' list with at least 4 patches.")

    specs: list[ChartPatchSpec] = []
    for idx, p in enumerate(patches_raw):
        name = str(p.get("name", f"Patch {idx + 1}"))
        is_neutral = bool(p.get("is_neutral", False))
        if "linear_srgb" in p:
            lin = [float(x) for x in p["linear_srgb"][:3]]
        elif "srgb" in p:
            srgb_arr = np.array(p["srgb"][:3], dtype=np.float32)
            lin = [float(x) for x in srgb_to_linear(srgb_arr)]
        else:
            raise ValueError(f"Patch '{name}' is missing 'linear_srgb' or 'srgb'.")
        specs.append(ChartPatchSpec(name=name, reference_linear_srgb=lin, is_neutral=is_neutral))
    return specs


def sample_grid_patches(
    linear_rgb: np.ndarray,
    grid_rect_norm: tuple[float, float, float, float],
    rows: int = 4,
    cols: int = 6,
    inner_margin: float = 0.25,
) -> np.ndarray:
    """Sample mean linear RGB of a regular rows x cols colour chart within normalized (x0, y0, x1, y1)."""
    h, w = linear_rgb.shape[:2]
    x0, y0, x1, y1 = grid_rect_norm
    px0, px1 = int(round(min(x0, x1) * w)), int(round(max(x0, x1) * w))
    py0, py1 = int(round(min(y0, y1) * h)), int(round(max(y0, y1) * h))
    cell_w = max(2.0, (px1 - px0) / float(cols))
    cell_h = max(2.0, (py1 - py0) / float(rows))

    samples = np.zeros((rows * cols, 3), dtype=np.float32)
    idx = 0
    for r in range(rows):
        for c in range(cols):
            cx0 = int(round(px0 + (c + inner_margin) * cell_w))
            cx1 = int(round(px0 + (c + 1.0 - inner_margin) * cell_w))
            cy0 = int(round(py0 + (r + inner_margin) * cell_h))
            cy1 = int(round(py0 + (r + 1.0 - inner_margin) * cell_h))
            cx0, cx1 = max(0, min(w - 1, cx0)), max(1, min(w, max(cx0 + 1, cx1)))
            cy0, cy1 = max(0, min(h - 1, cy0)), max(1, min(h, max(cy0 + 1, cy1)))
            samples[idx] = np.mean(linear_rgb[cy0:cy1, cx0:cx1], axis=(0, 1))
            idx += 1
    return samples


def evaluate_neutral_white_balance(
    measured_linear: np.ndarray,
    neutral_indices: list[int],
) -> np.ndarray:
    """Compute green-normalized WB gains from selected neutral gray patches."""
    if not neutral_indices:
        return np.array([1.0, 1.0, 1.0], dtype=np.float64)
    neutral = np.asarray(measured_linear[neutral_indices], dtype=np.float64)
    # Exclude clipped or near-black neutral patches
    valid = np.all((neutral > 0.02) & (neutral < 0.95), axis=1)
    if np.any(valid):
        neutral = neutral[valid]
    means = np.mean(neutral, axis=0)
    if np.any(means <= 1e-6):
        return np.array([1.0, 1.0, 1.0], dtype=np.float64)
    gains = means[1] / means
    return gains


def fit_color_matrix_3x3(
    measured_linear: np.ndarray,
    reference_linear: np.ndarray,
    preserve_neutrals: bool = True,
) -> np.ndarray:
    """Fit a row-major 3x3 colour correction matrix minimizing CIEDE2000 error in CIE Lab (D65).

    When `preserve_neutrals=True`, constrains each row sum to 1.0 so neutral grays remain neutral
    (6 free off-diagonal parameters, diagonal = 1 - sum(off-diag)).
    """
    src = np.clip(np.asarray(measured_linear, dtype=np.float64), 0.0, 1.0)
    ref = np.clip(np.asarray(reference_linear, dtype=np.float64), 0.0, 1.0)
    if src.shape != ref.shape or src.ndim != 2 or src.shape[1] != 3 or src.shape[0] < 4:
        raise ValueError("Need at least 4 matched (N, 3) patches to fit a 3x3 colour matrix.")

    if preserve_neutrals:
        def unpack(p: np.ndarray) -> np.ndarray:
            r01, r02, r10, r12, r20, r21 = p
            return np.array(
                [
                    [1.0 - r01 - r02, r01, r02],
                    [r10, 1.0 - r10 - r12, r12],
                    [r20, r21, 1.0 - r20 - r21],
                ],
                dtype=np.float64,
            )

        p0 = np.zeros(6, dtype=np.float64)
        bounds = (-1.5, 1.5)
    else:
        def unpack(p: np.ndarray) -> np.ndarray:
            return p.reshape((3, 3))

        p0 = np.eye(3, dtype=np.float64).ravel()
        bounds = (-2.0, 3.0)

    def residuals(p: np.ndarray) -> np.ndarray:
        m = unpack(p)
        pred = np.clip(src @ m.T, 0.0, 1.0)
        return compute_ciede2000(pred, ref)

    res = least_squares(residuals, p0, bounds=bounds, max_nfev=300)
    return unpack(res.x).astype(np.float64)


def run_calibration_evaluation(
    measured_linear: np.ndarray,
    reference_patches: list[ChartPatchSpec],
    camera_model: str | None = None,
    source_sha256: str | None = None,
) -> CalibrationReport:
    """Evaluate WB, fit a neutral-preserving 3x3 CCM, and report CIEDE2000 before/after."""
    n = min(len(measured_linear), len(reference_patches))
    if n < 4:
        raise ValueError("At least 4 matched reference patches are required for calibration.")

    src = np.clip(np.asarray(measured_linear[:n], dtype=np.float64), 0.0, 1.0)
    ref = np.clip(np.array([p.reference_linear_srgb for p in reference_patches[:n]], dtype=np.float64), 0.0, 1.0)
    neutral_idx = [i for i, p in enumerate(reference_patches[:n]) if p.is_neutral]

    wb_gains = evaluate_neutral_white_balance(src, neutral_idx)
    src_wb = np.clip(src * wb_gains[None, :], 0.0, 1.0)

    de_before = compute_ciede2000(src_wb, ref)
    matrix = fit_color_matrix_3x3(src_wb, ref, preserve_neutrals=True)
    corrected = np.clip(apply_matrix_3x3(src_wb.astype(np.float32), matrix.astype(np.float32)), 0.0, 1.0).astype(np.float64)
    de_after = compute_ciede2000(corrected, ref)

    src_srgb = linear_to_srgb(src_wb.astype(np.float32))
    cor_srgb = linear_to_srgb(corrected.astype(np.float32))
    ref_srgb = linear_to_srgb(ref.astype(np.float32))

    patch_records = [
        PatchErrorRecord(
            name=reference_patches[i].name,
            measured_srgb=[round(float(v), 4) for v in src_srgb[i]],
            corrected_srgb=[round(float(v), 4) for v in cor_srgb[i]],
            reference_srgb=[round(float(v), 4) for v in ref_srgb[i]],
            delta_e_before=round(float(de_before[i]), 3),
            delta_e_after=round(float(de_after[i]), 3),
        )
        for i in range(n)
    ]

    return CalibrationReport(
        created_at_utc=datetime.now(timezone.utc).isoformat(),
        illuminant="D65 (CIE 1931 2-deg)",
        reference_color_space="sRGB (IEC 61966-2-1)",
        camera_model=camera_model,
        source_sha256=source_sha256,
        wb_neutral_gains=[round(float(g), 6) for g in wb_gains],
        fitted_matrix_3x3=[[round(float(v), 6) for v in row] for row in matrix],
        mean_delta_e2000_before=round(float(np.mean(de_before)), 3),
        max_delta_e2000_before=round(float(np.max(de_before)), 3),
        mean_delta_e2000_after=round(float(np.mean(de_after)), 3),
        max_delta_e2000_after=round(float(np.max(de_after)), 3),
        patch_errors=patch_records,
    )
