"""Stage F: Decoder-relative Rec.2020 residual calibration & paired-reference fitting (V2).

Implements ENGINE_SPEC.md §2 and REFERENCE_FITTING.md:
- Separates training chart fitting from independent held-out chart validation.
- Explicitly distinguishes decoder-relative residual colour correction from sensor-space
  calibration, training vs held-out error, and creative photographic preference.
- Keeps identity residual correction enabled by default until a correction passes the
  explicit qualification gate (mean ΔE00 improves >= 0.5, p95 regresses <= 0.5,
  no neutral worsens > 1.0 ΔE00, cond(M) <= 3.0).
- Integrates `fit_pairs` (supporting tone-only and tone+colour modes), dataset manifests,
  pair admission/rejection logs, exclusion masks, and reproducible fitted-profile export.
"""

from __future__ import annotations

import copy
import json
import math
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import colour
import numpy as np
from scipy.optimize import least_squares

from .engine_v2 import (
    ENGINE_V2_SCHEMA,
    REC_XYZ_64,
    Y_WEIGHTS_64,
    EngineV2Recipe,
    V2ValidationError,
    display_linear_v2,
    oklab_v2,
    tone_v2,
    validate_residual_matrix,
)

ILLUMINANT_D65_XY = np.array([0.3127, 0.3290], dtype=np.float64)


# =============================================================================
# 1. Decoder-Relative Residual 3x3 Matrix Calibration (Rec.2020/D65, float64)
# =============================================================================


@dataclass
class ChartSplitMetrics:
    split_name: str
    patch_count: int
    mean_de00: float
    median_de00: float
    p95_de00: float
    max_neutral_de00: float | None
    max_neutral_duv: float | None
    exposure_error_ev: float | None
    nonphysical_xyz_count: int

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class ResidualCalibrationResult:
    created_at_utc: str
    calibration_type: str
    camera_model: str | None
    lens_id: str | None
    illuminant: str
    decoder_signature: str
    exposure_scalar_k: float
    fitted_matrix_rec2020: list[list[float]]
    condition_number: float
    hit_parameter_bound: bool
    train_identity: ChartSplitMetrics
    train_fitted: ChartSplitMetrics
    heldout_identity: ChartSplitMetrics
    heldout_fitted: ChartSplitMetrics
    qualified_for_activation: bool
    qualification_notes: list[str]
    active_matrix_recommendation: str

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, sort_keys=True, allow_nan=False)


def _rec2020_to_xyz_d65(rgb: np.ndarray) -> np.ndarray:
    return np.asarray(rgb, dtype=np.float64) @ REC_XYZ_64.T


def _xyz_to_uv_prime(xyz: np.ndarray) -> np.ndarray:
    denom = xyz[..., 0] + 15.0 * xyz[..., 1] + 3.0 * xyz[..., 2]
    valid = denom > 1e-12
    u = np.where(valid, 4.0 * xyz[..., 0] / np.where(valid, denom, 1.0), np.nan)
    v = np.where(valid, 9.0 * xyz[..., 1] / np.where(valid, denom, 1.0), np.nan)
    return np.stack([u, v], axis=-1)


def score_rec2020_chart(
    predicted_rec2020: np.ndarray,
    target_rec2020: np.ndarray,
    neutral_mask: np.ndarray | None,
    split_name: str,
) -> ChartSplitMetrics:
    """Score signed unclipped Rec.2020 predictions in D65 XYZ/Lab without silently clipping."""
    pred_xyz = _rec2020_to_xyz_d65(predicted_rec2020)
    tgt_xyz = _rec2020_to_xyz_d65(target_rec2020)
    nonphysical = int(np.count_nonzero(np.any(pred_xyz < 0.0, axis=-1)))

    # Flag nonphysical XYZ explicitly while computing Lab on positive-clamped copy only for finite metric reporting
    pred_lab = colour.XYZ_to_Lab(np.maximum(pred_xyz, 0.0), illuminant=ILLUMINANT_D65_XY)
    tgt_lab = colour.XYZ_to_Lab(np.maximum(tgt_xyz, 0.0), illuminant=ILLUMINANT_D65_XY)
    de00 = np.asarray(colour.delta_E(pred_lab, tgt_lab, method="CIE 2000"), dtype=np.float64)

    max_neut_de = None
    max_neut_duv = None
    exp_err_ev = None
    if neutral_mask is not None and np.any(neutral_mask):
        nm = np.asarray(neutral_mask, dtype=bool)
        max_neut_de = round(float(np.max(de00[nm])), 4)
        pred_uv = _xyz_to_uv_prime(pred_xyz[nm])
        tgt_uv = _xyz_to_uv_prime(tgt_xyz[nm])
        duv = np.linalg.norm(pred_uv - tgt_uv, axis=-1)
        valid_duv = duv[np.isfinite(duv)]
        if valid_duv.size > 0:
            max_neut_duv = round(float(np.max(valid_duv)), 6)
        py = np.maximum(pred_xyz[nm, 1], 1e-9)
        ty = np.maximum(tgt_xyz[nm, 1], 1e-9)
        exp_err_ev = round(float(np.median(np.log2(py / ty))), 4)

    return ChartSplitMetrics(
        split_name=split_name,
        patch_count=int(len(de00)),
        mean_de00=round(float(np.mean(de00)), 4),
        median_de00=round(float(np.median(de00)), 4),
        p95_de00=round(float(np.percentile(de00, 95)), 4),
        max_neutral_de00=max_neut_de,
        max_neutral_duv=max_neut_duv,
        exposure_error_ev=exp_err_ev,
        nonphysical_xyz_count=nonphysical,
    )


def fit_residual_matrix_rec2020(
    train_measured_rec2020: np.ndarray,
    train_target_rec2020: np.ndarray,
    heldout_measured_rec2020: np.ndarray,
    heldout_target_rec2020: np.ndarray,
    *,
    train_neutral_mask: np.ndarray | None = None,
    heldout_neutral_mask: np.ndarray | None = None,
    exposure_scalar_k: float | None = None,
    camera_model: str | None = None,
    lens_id: str | None = None,
    illuminant: str = "D65 (characterized)",
    decoder_signature: str = ENGINE_V2_SCHEMA,
) -> ResidualCalibrationResult:
    """Fit M = I + D (row sums of D = 0, free off-diagonals in [-0.15, +0.15]) per ENGINE_SPEC.md §2.

    Objective: mean over patches of sum of componentwise Huber(x_i @ M.T - r_i, delta=0.02)
    plus 0.001 * ||D||_F^2, evaluated on signed unclipped predictions in float64.
    """
    x_tr = np.asarray(train_measured_rec2020, dtype=np.float64)
    r_tr = np.asarray(train_target_rec2020, dtype=np.float64)
    x_ho = np.asarray(heldout_measured_rec2020, dtype=np.float64)
    r_ho = np.asarray(heldout_target_rec2020, dtype=np.float64)

    for arr, lbl in ((x_tr, "train_measured"), (r_tr, "train_target"), (x_ho, "heldout_measured"), (r_ho, "heldout_target")):
        if arr.ndim != 2 or arr.shape[1] != 3 or len(arr) < 4 or not np.all(np.isfinite(arr)):
            raise V2ValidationError(f"Invalid calibration array '{lbl}': expected finite (N>=4, 3), got {arr.shape}.")
    if x_tr.shape != r_tr.shape or x_ho.shape != r_ho.shape:
        raise V2ValidationError("Measured and target patch counts must match within train and held-out splits.")
    if np.linalg.matrix_rank(x_tr) < 3:
        raise V2ValidationError("Training chart data is rank-deficient (rank < 3); cannot fit a 3x3 matrix.")

    # Single scalar exposure anchor k from neutral patches (fixed across train and held-out scoring)
    if exposure_scalar_k is None:
        if train_neutral_mask is not None and np.any(train_neutral_mask):
            nm = np.asarray(train_neutral_mask, dtype=bool)
            my = _rec2020_to_xyz_d65(x_tr[nm])[:, 1]
            ty = _rec2020_to_xyz_d65(r_tr[nm])[:, 1]
            valid = (my > 1e-4) & (ty > 1e-4)
            k = float(np.median(ty[valid] / my[valid])) if np.any(valid) else 1.0
        else:
            k = 1.0
    else:
        k = float(exposure_scalar_k)
        if not (math.isfinite(k) and k > 0.0):
            raise V2ValidationError(f"Invalid exposure_scalar_k={k}.")

    x_tr_scaled = x_tr * k
    x_ho_scaled = x_ho * k

    delta = 0.02
    reg_weight = 0.001
    bound = 0.15

    def unpack_d(p: np.ndarray) -> np.ndarray:
        d01, d02, d10, d12, d20, d21 = p
        return np.array(
            [
                [-(d01 + d02), d01, d02],
                [d10, -(d10 + d12), d12],
                [d20, d21, -(d20 + d21)],
            ],
            dtype=np.float64,
        )

    n_patches = float(len(x_tr_scaled))

    def residuals(p: np.ndarray) -> np.ndarray:
        d_mat = unpack_d(p)
        m_mat = np.eye(3, dtype=np.float64) + d_mat
        err = (x_tr_scaled @ m_mat.T) - r_tr
        abs_e = np.abs(err)
        # Pseudo-residual whose squared sum equals 2 * mean_patches(sum Huber(e))
        # Huber(u) = 0.5*u^2 for |u|<=delta else delta*(|u| - 0.5*delta)
        huber_loss = np.where(abs_e <= delta, 0.5 * err * err, delta * (abs_e - 0.5 * delta))
        data_res = np.sqrt(np.maximum(2.0 * huber_loss, 0.0) / n_patches).ravel()
        reg_res = np.sqrt(2.0 * reg_weight) * d_mat.ravel()
        return np.concatenate([data_res, reg_res])

    opt = least_squares(residuals, np.zeros(6, dtype=np.float64), bounds=(-bound, bound), max_nfev=400)
    if not opt.success:
        raise RuntimeError(f"Residual matrix optimization failed: {opt.message}")

    d_fit = unpack_d(opt.x)
    m_fit = np.eye(3, dtype=np.float64) + d_fit
    cond = float(np.linalg.cond(m_fit))
    hit_bound = bool(np.any(np.abs(opt.x) >= bound - 1e-4))

    # Validate matrix conditioning against ENGINE_SPEC §2 (reject cond > 3)
    validate_residual_matrix(m_fit, max_condition_number=3.0)

    train_id = score_rec2020_chart(x_tr_scaled, r_tr, train_neutral_mask, "train_identity")
    train_ft = score_rec2020_chart(x_tr_scaled @ m_fit.T, r_tr, train_neutral_mask, "train_fitted")
    ho_id = score_rec2020_chart(x_ho_scaled, r_ho, heldout_neutral_mask, "heldout_identity")
    ho_ft = score_rec2020_chart(x_ho_scaled @ m_fit.T, r_ho, heldout_neutral_mask, "heldout_fitted")

    # Qualification gate from ANTIGRAVITY_HANDOFF.md
    notes: list[str] = []
    mean_gain = ho_id.mean_de00 - ho_ft.mean_de00
    p95_reg = ho_ft.p95_de00 - ho_id.p95_de00
    neut_reg = 0.0
    if ho_id.max_neutral_de00 is not None and ho_ft.max_neutral_de00 is not None:
        neut_reg = ho_ft.max_neutral_de00 - ho_id.max_neutral_de00

    qualified = True
    if mean_gain < 0.5:
        qualified = False
        notes.append(f"Held-out mean ΔE00 improvement ({mean_gain:+.3f}) is below 0.5 threshold.")
    if p95_reg > 0.5:
        qualified = False
        notes.append(f"Held-out p95 ΔE00 regressed by {p95_reg:+.3f} (> 0.5 limit).")
    if neut_reg > 1.0:
        qualified = False
        notes.append(f"Held-out neutral ΔE00 worsened by {neut_reg:+.3f} (> 1.0 limit).")
    if hit_bound:
        qualified = False
        notes.append("Solution hit ±0.15 off-diagonal bound; investigate WB/lighting before activating.")
    if ho_ft.nonphysical_xyz_count > 0:
        notes.append(f"Warning: {ho_ft.nonphysical_xyz_count} held-out patches produced nonphysical XYZ.")
    if qualified:
        notes.append("Passed provisional held-out qualification gate (requires independent physical verification).")

    return ResidualCalibrationResult(
        created_at_utc=datetime.now(timezone.utc).isoformat(),
        calibration_type="decoder_relative_residual_rec2020 (NOT direct sensor-space calibration)",
        camera_model=camera_model,
        lens_id=lens_id,
        illuminant=illuminant,
        decoder_signature=decoder_signature,
        exposure_scalar_k=round(k, 8),
        fitted_matrix_rec2020=[[round(float(v), 6) for v in row] for row in m_fit],
        condition_number=round(cond, 4),
        hit_parameter_bound=hit_bound,
        train_identity=train_id,
        train_fitted=train_ft,
        heldout_identity=ho_id,
        heldout_fitted=ho_ft,
        qualified_for_activation=qualified,
        qualification_notes=notes,
        active_matrix_recommendation="identity (keep identity until independently qualified)" if not qualified else "candidate_qualified",
    )


# =============================================================================
# 2. Paired-Reference Dataset Manifest, Masks & Solver (`REFERENCE_FITTING.md`)
# =============================================================================


@dataclass
class DatasetPairEntry:
    scene_id: str
    split: str                     # "train", "val", "test" (scene-level split only)
    raw_file: str
    raw_sha256: str
    target_jpeg_file: str
    target_jpeg_sha256: str
    camera_model: str
    lens_id: str
    jpeg_look_label: str
    source_url_or_origin: str
    license_and_permissions: str
    admitted: bool = True
    rejection_reason: str | None = None


@dataclass
class ReferenceDatasetManifest:
    manifest_schema: str = "PureRAW-dataset-manifest-1.0"
    created_at_utc: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())
    cohort_description: str = ""
    decoder_signature: str = ENGINE_V2_SCHEMA
    entries: list[DatasetPairEntry] = field(default_factory=list)

    def validate_scene_splits(self) -> None:
        """Ensure no scene_id leaks across train/val/test splits."""
        seen: dict[str, str] = {}
        for e in self.entries:
            if not e.admitted:
                continue
            if e.split not in ("train", "val", "test"):
                raise V2ValidationError(f"Invalid split '{e.split}' for scene '{e.scene_id}'.")
            if e.scene_id in seen and seen[e.scene_id] != e.split:
                raise V2ValidationError(
                    f"Data leakage detected: scene '{e.scene_id}' appears in both '{seen[e.scene_id]}' and '{e.split}'."
                )
            seen[e.scene_id] = e.split

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(asdict(self), indent=indent, sort_keys=True)


def build_pair_exclusion_mask(
    decoder_rec2020: np.ndarray,
    target_jpeg_u8: np.ndarray,
    *,
    near_black_floor: float = 0.01,
    near_rail_ceiling: float = 0.98,
    jpeg_low_cut: int = 2,
    jpeg_high_cut: int = 253,
) -> np.ndarray:
    """Boolean validity mask (True = usable pixel) excluding clipped, near-black, and rail pixels."""
    valid_dec = np.all((decoder_rec2020 > near_black_floor) & (decoder_rec2020 < near_rail_ceiling), axis=-1)
    valid_jpg = np.all((target_jpeg_u8 > jpeg_low_cut) & (target_jpeg_u8 < jpeg_high_cut), axis=-1)
    return (valid_dec & valid_jpg)


@dataclass
class PairFitReport:
    created_at_utc: str
    mode: str                         # "tone_only" or "tone_and_colour"
    train_samples: int
    heldout_samples: int
    mean_oklab_before: float
    mean_oklab_after: float
    median_oklab_before: float
    median_oklab_after: float
    p95_oklab_before: float
    p95_oklab_after: float
    hit_parameter_bound: bool
    fitted_recipe: dict[str, Any]

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(asdict(self), indent=2, sort_keys=True, allow_nan=False)


def fit_pairs_v2(
    train_scene_rgb: np.ndarray,
    train_target_linear: np.ndarray,
    train_scene_ids: np.ndarray,
    initial: EngineV2Recipe,
    *,
    fit_color: bool = True,
    heldout_scene_rgb: np.ndarray | None = None,
    heldout_target_linear: np.ndarray | None = None,
) -> tuple[EngineV2Recipe, PairFitReport]:
    """Faithful integration of `reference_engine.fit_pairs` supporting tone-only & tone+colour modes."""
    initial.validate()
    if initial.mono:
        raise V2ValidationError("fit_pairs_v2 requires a colour initial recipe (mono=False).")

    x = np.asarray(train_scene_rgb, dtype=np.float64)
    target = np.asarray(train_target_linear, dtype=np.float64)
    ids = np.asarray(train_scene_ids)
    if (
        x.ndim != 2
        or x.shape[1] != 3
        or x.shape != target.shape
        or ids.shape != (len(x),)
        or len(x) == 0
        or not np.isfinite(x).all()
        or not np.all((target >= 0.0) & (target <= 1.0))
    ):
        raise V2ValidationError("Expected finite aligned (N, 3) colour samples and one scene ID per sample.")

    p = copy.deepcopy(initial)
    ty = target @ Y_WEIGHTS_64
    target_lab = oklab_v2(target, dtype=np.float64)
    neutral = np.hypot(target_lab[:, 1], target_lab[:, 2]) < 0.035
    if int(neutral.sum()) < 16 or float(np.ptp(np.log2(np.maximum(ty[neutral], 0.001)))) < 3.0:
        raise V2ValidationError("Need at least 16 low-chroma samples spanning at least 3 stops for tone fitting.")

    def scene_weights(labels: np.ndarray) -> np.ndarray:
        _, index, counts = np.unique(labels, return_inverse=True, return_counts=True)
        return 1.0 / np.sqrt(len(counts) * counts[index])

    def robust(u: np.ndarray) -> np.ndarray:
        return u * np.sqrt(2.0 / (1.0 + np.hypot(1.0, u)))

    # Stage 1: Tone fit on low-chroma tiles
    x0 = np.array([p.tone.grey, p.tone.slope, p.tone.toe, p.tone.shoulder], dtype=np.float64)
    w_tone = scene_weights(ids[neutral])
    sy = x[neutral] @ Y_WEIGHTS_64

    def tone_errors(v: np.ndarray) -> np.ndarray:
        est = tone_v2(sy, float(v[0]), float(v[1]), float(v[2]), float(v[3]), dtype=np.float64)
        err = np.log2((0.005 + est) / (0.005 + ty[neutral])) / 0.10
        return np.r_[w_tone * robust(err), 0.03 * (v - x0) / np.array([0.03, 0.20, 0.30, 0.60])]

    ts = least_squares(tone_errors, x0, bounds=([0.14, 0.85, 1.05, 0.6], [0.22, 1.45, 1.9, 2.5]))
    if not ts.success:
        raise RuntimeError(f"Tone solver failed: {ts.message}")
    p.tone.grey, p.tone.slope, p.tone.toe, p.tone.shoulder = [float(v) for v in ts.x]
    tone_bound_hit = bool(
        np.any(ts.x <= np.array([0.14, 0.85, 1.05, 0.6]) + 1e-5)
        or np.any(ts.x >= np.array([0.22, 1.45, 1.9, 2.5]) - 1e-5)
    )

    color_bound_hit = False
    if fit_color:
        w_col = scene_weights(ids)[:, None]
        start = np.r_[p.sat, p.lobes].astype(np.float64)

        def apply_v(v: np.ndarray) -> None:
            p.sat = float(v[0])
            p.lobes = [float(a) for a in v[1:]]

        def color_errors(v: np.ndarray) -> np.ndarray:
            apply_v(v)
            pred = oklab_v2(display_linear_v2(x, p, dtype=np.float64), dtype=np.float64)
            diff = (pred[:, 1:] - target_lab[:, 1:]) / 0.012
            return np.r_[
                (w_col * robust(diff)).ravel(),
                0.04 * (v - start) / 0.06,
                0.015 * (v[1:] - np.roll(v[1:], 1)) / 0.06,
            ]

        lo_c = np.array([0.85] + [-0.08] * 5)
        hi_c = np.array([1.10] + [0.08] * 5)
        cs = least_squares(color_errors, start, bounds=(lo_c, hi_c))
        if not cs.success:
            raise RuntimeError(f"Colour solver failed: {cs.message}")
        apply_v(cs.x)
        color_bound_hit = bool(np.any(cs.x <= lo_c + 1e-5) or np.any(cs.x >= hi_c - 1e-5))

    p.profile_name = f"{initial.profile_name} (Fitted {'Tone+Colour' if fit_color else 'Tone-Only'})"
    p.validate()

    # Score on held-out split if supplied, else report train split explicitly
    eval_x = np.asarray(heldout_scene_rgb, dtype=np.float64) if heldout_scene_rgb is not None else x
    eval_t = np.asarray(heldout_target_linear, dtype=np.float64) if heldout_target_linear is not None else target
    eval_lab = oklab_v2(eval_t, dtype=np.float64)

    dist_before = np.linalg.norm(oklab_v2(display_linear_v2(eval_x, initial, dtype=np.float64), dtype=np.float64) - eval_lab, axis=1)
    dist_after = np.linalg.norm(oklab_v2(display_linear_v2(eval_x, p, dtype=np.float64), dtype=np.float64) - eval_lab, axis=1)

    report = PairFitReport(
        created_at_utc=datetime.now(timezone.utc).isoformat(),
        mode="tone_and_colour" if fit_color else "tone_only",
        train_samples=int(len(x)),
        heldout_samples=int(len(eval_x)) if heldout_scene_rgb is not None else 0,
        mean_oklab_before=round(float(np.mean(dist_before)), 8),
        mean_oklab_after=round(float(np.mean(dist_after)), 8),
        median_oklab_before=round(float(np.median(dist_before)), 8),
        median_oklab_after=round(float(np.median(dist_after)), 8),
        p95_oklab_before=round(float(np.percentile(dist_before, 95)), 8),
        p95_oklab_after=round(float(np.percentile(dist_after, 95)), 8),
        hit_parameter_bound=tone_bound_hit or color_bound_hit,
        fitted_recipe=p.to_dict(),
    )
    return p, report
