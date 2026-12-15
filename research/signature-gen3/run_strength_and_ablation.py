"""PureRAW Signature Gen 3 — Stage 1: Controlled Creative-Strength (0x..4x), Component Ablations (A..E),
and Native-Resolution Natural Microcontrast Evaluation on 5 Development Captures (#07, #08, #11, #15, #16).

Strictly uses ONLY the 5 specified development captures (zero reserved captures accessed).
Uses PureRAW-decoder-v2-r2 at consistent 0.00 user EV across all comparisons.
"""

from __future__ import annotations

import copy
import json
import sys
import time
from pathlib import Path
from typing import Any

import numpy as np

REPO_ROOT = Path(r"C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW")
LAB_ROOT = REPO_ROOT / "lab"
GEN2_DIR = Path(r"C:\Users\Samiul\.codex\worktrees\pureraw-signature-gen2\PureRAW\research\signature-gen2")
sys.path.insert(0, str(LAB_ROOT))
sys.path.insert(0, str(REPO_ROOT / "research" / "signature-gen3"))

from pureraw_lab.comparison import extract_100_percent_crop
from pureraw_lab.dataset import discover_captures
from pureraw_lab.decoder_v2 import DECODER_POLICY_V2_R2, decode_v2_dng
from pureraw_lab.engine_v2 import oklab_v2, resolve_effective_orientation
from pureraw_lab.export import build_labelled_contact_sheet, export_jpeg
from pureraw_lab.ingestion import inspect_raw_file
from pureraw_lab.pipeline import downsample_linear

import signature_g3 as g3

ORIGINALS_DIR = LAB_ROOT / "workspace" / "originals"
OUT_DIR = LAB_ROOT / "workspace" / "outputs" / "signature-gen3"
ABL_DIR = OUT_DIR / "ablations"
MC_DIR = OUT_DIR / "microcontrast_100pct"

# Five specified representative development captures ONLY
PILOT_5 = [
    ("13EEC31C", "07", "Direct-sun portrait", "Auto (EXIF)", 0.48, 0.44),
    ("A2C44898", "08", "Soft-light portrait", "Auto (EXIF)", 0.47, 0.36),
    ("8F744337", "11", "Backlit street/shop", "Auto (EXIF)", 0.32, 0.48),
    ("5CFC3785", "15", "Vegetable market", "Auto (EXIF)", 0.46, 0.56),
    ("CD8604C0", "16", "Leafy vegetation", "Auto (EXIF)", 0.50, 0.48),
]


def _oklab_dist_vs_neutral(srgb_a: np.ndarray, srgb_n: np.ndarray) -> tuple[float, float]:
    la = np.where(srgb_a <= 0.04045, srgb_a / 12.92, ((srgb_a + 0.055) / 1.055) ** 2.4).astype(np.float64)
    ln = np.where(srgb_n <= 0.04045, srgb_n / 12.92, ((srgb_n + 0.055) / 1.055) ** 2.4).astype(np.float64)
    d = np.linalg.norm(oklab_v2(la, dtype=np.float64) - oklab_v2(ln, dtype=np.float64), axis=-1)
    return round(float(np.mean(d)), 5), round(float(np.percentile(d, 95)), 5)


def main() -> None:
    t0 = time.perf_counter()
    ABL_DIR.mkdir(parents=True, exist_ok=True)
    MC_DIR.mkdir(parents=True, exist_ok=True)

    # Load Astra's Gen 2.1 Classic candidate as the controlled 1x baseline
    gen2_doc = json.loads((GEN2_DIR / "signature_candidates.json").read_text(encoding="utf-8"))
    classic_1x = copy.deepcopy(gen2_doc["candidates"]["B"])
    classic_1x["tone"]["black_anchor"] = 0.0
    classic_1x["vignette_stops"] = 0.0
    classic_1x["microcontrast"] = {"amount": 0.0, "sigma_lo": 2.5, "sigma_hi": 11.0}
    classic_1x["split_tone"] = {"shadow_a": 0.0, "shadow_b": 0.0, "highlight_a": 0.0, "highlight_b": 0.0}

    inv = discover_captures(ORIGINALS_DIR)
    by_short = {c.capture_id[:8]: c for c in inv.unique_captures}

    strength_rows: list[dict[str, Any]] = []
    strength_overview_panels: list[tuple[np.ndarray, str]] = []
    ablation_overview_panels: list[tuple[np.ndarray, str]] = []

    for short_id, num, desc, ori_ov, cx, cy in PILOT_5:
        cap = by_short[short_id]
        insp = inspect_raw_file(cap.dng_path, sidecar_json_path=cap.json_path)
        iso = float(insp.iso or cap.iso or 100.0)
        dec = decode_v2_dng(cap.dng_path, source_sha256=cap.sha256, policy=DECODER_POLICY_V2_R2)
        eff_ori = resolve_effective_orientation(dec.exif_orientation, ori_ov)

        # Downsampled 1000px preview for fast strength & component ablation experiments
        rec_prev = downsample_linear(dec.linear_rec2020, 1000)

        # 0x Neutral baseline
        p_0x = g3.scale_profile_strength(classic_1x, 0.0)
        srgb_0x = g3.render_g3_srgb(rec_prev, p_0x, iso=iso, orientation=eff_ori, gating_mode="g3")

        # 1. Strength Sweep: 0x (Neutral), 1x (G2.1 gating), 1x (G3 gating), 2x, 3x, 4x (G3 gating)
        s_panels: list[tuple[np.ndarray, str]] = [(srgb_0x, f"#{num} 0x Neutral")]
        srgb_1x_g2 = g3.render_g3_srgb(rec_prev, classic_1x, iso=iso, orientation=eff_ori, gating_mode="g2")
        d1g2, p95_1g2 = _oklab_dist_vs_neutral(srgb_1x_g2, srgb_0x)
        s_panels.append((srgb_1x_g2, f"1x G2.1 Classic (ΔE {d1g2:.3f})"))

        row_metrics: dict[str, Any] = {"scene": f"#{num} {desc}", "iso": iso, "1x_g2_classic": {"mean_de": d1g2, "p95_de": p95_1g2}}
        srgb_by_mult = {}
        for mult in (1.0, 2.0, 3.0, 4.0):
            pm = g3.scale_profile_strength(classic_1x, mult)
            sm = g3.render_g3_srgb(rec_prev, pm, iso=iso, orientation=eff_ori, gating_mode="g3")
            dm, p95m = _oklab_dist_vs_neutral(sm, srgb_0x)
            s_panels.append((sm, f"{mult:.0f}x G3 Classic (ΔE {dm:.3f})"))
            row_metrics[f"{int(mult)}x_g3_classic"] = {"mean_de": dm, "p95_de": p95m}
            srgb_by_mult[mult] = sm

        # Export per-scene strength sheet
        sh_str = build_labelled_contact_sheet(s_panels, cols=3, tile_max_edge=600, title=f"Creative Strength Sweep (0x–4x) — #{num} {desc} (v2-r2, 0 EV)")
        export_jpeg(sh_str, ABL_DIR / f"strength_{num}_{short_id}.jpg", quality=92, protected_source=cap.dng_path)
        strength_overview_panels.extend([s_panels[0], s_panels[1], s_panels[3], s_panels[4], s_panels[5]])  # 0x, 1xG2, 2x, 3x, 4x

        # 2. Isolated Component Ablations at 2.5x expressive strength (A: Tone, B: Hue, C: Chroma+Density, D: Microcontrast, E: Combined)
        p_25 = g3.scale_profile_strength(classic_1x, 2.5)
        p_25["tone"]["black_anchor"] = 0.0020
        p_25["microcontrast"] = {"amount": 0.14, "sigma_lo": 2.5, "sigma_hi": 11.0}

        # A: Tone only
        p_A = copy.deepcopy(p_0x)
        p_A["tone"] = copy.deepcopy(p_25["tone"])
        s_A = g3.render_g3_srgb(rec_prev, p_A, iso=iso, orientation=eff_ori)

        # B: Selective Hue only
        p_B = copy.deepcopy(p_0x)
        p_B["hue_degrees"] = copy.deepcopy(p_25["hue_degrees"])
        s_B = g3.render_g3_srgb(rec_prev, p_B, iso=iso, orientation=eff_ori)

        # C: Selective Chroma + Colour Density only
        p_C = copy.deepcopy(p_0x)
        p_C["chroma_delta"] = copy.deepcopy(p_25["chroma_delta"])
        p_C["density_stops"] = copy.deepcopy(p_25["density_stops"])
        p_C["shadow_fade"] = p_25["shadow_fade"]
        p_C["highlight_fade"] = p_25["highlight_fade"]
        s_C = g3.render_g3_srgb(rec_prev, p_C, iso=iso, orientation=eff_ori)

        # D: Natural Microcontrast only (amount=0.14)
        p_D = copy.deepcopy(p_0x)
        p_D["microcontrast"] = copy.deepcopy(p_25["microcontrast"])
        s_D = g3.render_g3_srgb(rec_prev, p_D, iso=iso, orientation=eff_ori)

        # E: Combined (Tone + Hue + Chroma/Density + Microcontrast)
        s_E = g3.render_g3_srgb(rec_prev, p_25, iso=iso, orientation=eff_ori)

        abl_panels = [
            (srgb_0x, f"#{num} Neutral (0x)"),
            (s_A, f"A: Tone Only (ΔE {_oklab_dist_vs_neutral(s_A, srgb_0x)[0]:.3f})"),
            (s_B, f"B: Hue Only (ΔE {_oklab_dist_vs_neutral(s_B, srgb_0x)[0]:.3f})"),
            (s_C, f"C: Chroma+Density (ΔE {_oklab_dist_vs_neutral(s_C, srgb_0x)[0]:.3f})"),
            (s_D, f"D: Microcontrast (ΔE {_oklab_dist_vs_neutral(s_D, srgb_0x)[0]:.3f})"),
            (s_E, f"E: Combined 2.5x (ΔE {_oklab_dist_vs_neutral(s_E, srgb_0x)[0]:.3f})"),
        ]
        sh_abl = build_labelled_contact_sheet(abl_panels, cols=3, tile_max_edge=600, title=f"Isolated Component Ablation (A–E) — #{num} {desc}")
        export_jpeg(sh_abl, ABL_DIR / f"ablation_{num}_{short_id}.jpg", quality=92, protected_source=cap.dng_path)
        ablation_overview_panels.extend(abl_panels)

        # 3. Native-Resolution 100% Microcontrast Evaluation on FULL 12MP (cropped to 512x512 native px!)
        # Render a padded 768x768 native patch around (cx, cy) with full-image scale (4032) so blur radii match 12MP exactly!
        from pureraw_lab.engine_v2 import apply_exif_orientation
        rec_ori = apply_exif_orientation(dec.linear_rec2020, eff_ori)
        full_long_edge = max(rec_ori.shape[0], rec_ori.shape[1])
        patch_rec, _ = extract_100_percent_crop(rec_ori, cx, cy, crop_size=768)

        mc_panels: list[tuple[np.ndarray, str]] = []
        for amt, lbl in [
            (0.0, "Microcontrast OFF (0.00)"),
            (0.08, "Restrained (0.08)"),
            (0.14, "Natural (0.14)"),
            (0.22, "Expressive (0.22)"),
            (0.30, "Strong (0.30)"),
        ]:
            # Evaluate on Tone-only base (so microcontrast is judged at realistic contrast) using exact 4032px scale
            prep_mc = g3.prepare_g3(
                patch_rec,
                dtype=np.float32,
                micro_amount=amt,
                micro_sigma_lo=2.5,
                micro_sigma_hi=11.0,
                long_edge=full_long_edge,
                iso=iso,
            )
            lin_mc = g3.develop_g3(prep_mc, p_A)
            srgb_mc = g3.v2.srgb_encode_v2(lin_mc, dtype=np.float32)
            # Extract inner 512x512 (128px halo margin discarded on every side -> exact full-frame equivalence!)
            inner = srgb_mc[128:640, 128:640]
            mc_panels.append((inner, lbl))

        sh_mc = build_labelled_contact_sheet(
            mc_panels, cols=5, tile_max_edge=512,
            title=f"100% Native Microcontrast Sweep (σ=2.5→11px @ 12MP) — #{num} {desc} (ISO {int(iso)})",
        )
        export_jpeg(sh_mc, MC_DIR / f"micro_100pct_{num}_{short_id}.jpg", quality=94, protected_source=cap.dng_path)

        strength_rows.append(row_metrics)
        print(
            f"[#{num} {desc:20s}] 1xG2={d1g2:.4f} | 1xG3={row_metrics['1x_g3_classic']['mean_de']:.4f} | "
            f"2xG3={row_metrics['2x_g3_classic']['mean_de']:.4f} | 3xG3={row_metrics['3x_g3_classic']['mean_de']:.4f} | "
            f"4xG3={row_metrics['4x_g3_classic']['mean_de']:.4f}"
        )

    # Master overview contact sheets for rapid visual inspection
    export_jpeg(
        build_labelled_contact_sheet(
            strength_overview_panels, cols=5, tile_max_edge=460,
            title="Creative-Strength Sweep Across All 5 Pilot Scenes (0x Neutral | 1x G2.1 | 2x G3 | 3x G3 | 4x G3)",
        ),
        OUT_DIR / "01_strength_sweep_0x_to_4x_overview.jpg",
        quality=92,
    )
    export_jpeg(
        build_labelled_contact_sheet(
            ablation_overview_panels, cols=6, tile_max_edge=420,
            title="Isolated Component Ablations Across All 5 Pilot Scenes (Neutral | A Tone | B Hue | C Chroma+Density | D Micro | E Combined)",
        ),
        OUT_DIR / "02_component_ablation_A_to_E_overview.jpg",
        quality=92,
    )
    (OUT_DIR / "strength_and_ablation_metrics.json").write_text(json.dumps(strength_rows, indent=2), encoding="utf-8")
    print(f"Stage 1 strength, ablation & 100% microcontrast experiments complete in {time.perf_counter()-t0:.1f}s -> {OUT_DIR}")


if __name__ == "__main__":
    main()
