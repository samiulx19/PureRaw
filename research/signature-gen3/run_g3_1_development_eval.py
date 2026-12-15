"""PureRAW Signature G3.1 — Complete Development Evaluation Suite.

Strictly operates ONLY on the 15 development captures (asserting zero reserved captures accessed!).
Generates all required G3.1 review deliverables into `lab/workspace/outputs/signature-gen3.1/`:
  1. Full 15-scene G3.1 development overviews (Part 1: #01-#09, Part 2: #11-#21) + 15 per-scene 6-up technical sheets.
  2. Randomized anonymous G3.0 vs G3.1 paired comparison sheets + scorecard + separated reveal key.
  3. Exposure robustness sweep (-1.0, -0.5, 0.0, +0.5, +1.0 EV) on #07, #08, #11, #15 with separated
     4-stage clipping telemetry (sensor RAW CFA vs decoder uint16 rails vs creative pre-gamut vs final sRGB).
  4. Native 100% 12MP texture crops (#02, #07, #08, #09, #15, #16).
  5. Individual full-resolution 12MP JPEGs (q95, 4:4:4, sRGB ICC) for #08, #11, #15, #19 across all 3 G3.1 profiles.
"""

from __future__ import annotations

import copy
import json
import random
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import numpy as np

REPO_ROOT = Path(r"C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW")
LAB_ROOT = REPO_ROOT / "lab"
sys.path.insert(0, str(LAB_ROOT))
sys.path.insert(0, str(REPO_ROOT / "research" / "signature-gen3"))

from pureraw_lab.comparison import extract_100_percent_crop
from pureraw_lab.dataset import discover_captures
from pureraw_lab.decoder_v2 import DECODER_POLICY_V2_R2, decode_v2_dng
from pureraw_lab.engine_v2 import (
    apply_exif_orientation,
    load_v2_experimental_profiles,
    oklab_v2,
    render_v2_rec2020,
    resolve_effective_orientation,
)
from pureraw_lab.export import build_labelled_contact_sheet, export_jpeg
from pureraw_lab.ingestion import inspect_raw_file, load_reference_image
from pureraw_lab.pipeline import downsample_linear

import signature_g3 as g3

ORIGINALS_DIR = LAB_ROOT / "workspace" / "originals"
MANIFEST_PATH = LAB_ROOT / "workspace" / "outputs" / "evaluation-r1" / "dataset_split_manifest.json"
OUT_DIR = LAB_ROOT / "workspace" / "outputs" / "signature-gen3.1"
TECH_DIR = OUT_DIR / "technical_15"
BLIND_DIR = OUT_DIR / "blind_g30_vs_g31"
KEY_DIR = OUT_DIR / "blind_key_open_last"
EV_DIR = OUT_DIR / "exposure_robustness"
CROP_DIR = OUT_DIR / "crops_100pct"
FULLRES_DIR = OUT_DIR / "full_res_jpegs"

RESERVED_INDICES = {5, 10, 12, 13, 14, 18}

ORIENTATION_OVERRIDES = {
    "52BF5C8E-B79E-44A3-BF82-37C2853C7DAE": "0° (Sensor / Orient 1)",
    "F5820F8F-0E0F-4F3C-A863-7679DF947FA2": "0° (Sensor / Orient 1)",
    "EB07B88A-05FD-41E0-B856-96D93C735CC2": "0° (Sensor / Orient 1)",
    "49AE229D-71A9-4EF6-AFF0-D8DA16D8756D": "180° (Orient 3)",
}

BLIND_AB_SCENES = {4, 8, 9, 11, 15, 16}
EV_ROBUST_SCENES = {7, 8, 11, 15}
CROP_SPECS = {
    2: (0.54, 0.50, "Telephoto weathered facade"),
    7: (0.48, 0.44, "Direct-sun portrait stress test"),
    8: (0.47, 0.36, "Soft-light portrait"),
    9: (0.46, 0.40, "Low-light mirror portrait (ISO 500)"),
    15: (0.46, 0.56, "Vegetable market produce"),
    16: (0.50, 0.48, "Leafy vegetation"),
}
FULLRES_SCENES = {8, 11, 15, 19}


def _srgb_stats(srgb: np.ndarray) -> dict[str, float]:
    luma = 0.2126 * srgb[..., 0] + 0.7152 * srgb[..., 1] + 0.0722 * srgb[..., 2]
    return {
        "mean_luma": round(float(np.mean(luma)), 4),
        "shadow_le_4_255_pct": round(float(np.mean(np.max(srgb, axis=-1) <= (4.0 / 255.0)) * 100.0), 3),
        "highlight_ge_099_pct": round(float(np.mean(np.all(srgb >= 0.99, axis=-1)) * 100.0), 3),
        "any_ch_ge_099_pct": round(float(np.mean(np.any(srgb >= 0.99, axis=-1)) * 100.0), 3),
    }


def _oklab_de(a: np.ndarray, b: np.ndarray) -> float:
    la = np.where(a <= 0.04045, a / 12.92, ((a + 0.055) / 1.055) ** 2.4).astype(np.float64)
    lb = np.where(b <= 0.04045, b / 12.92, ((b + 0.055) / 1.055) ** 2.4).astype(np.float64)
    return round(float(np.mean(np.linalg.norm(oklab_v2(la, dtype=np.float64) - oklab_v2(lb, dtype=np.float64), axis=-1))), 5)


def main() -> None:
    t0 = time.perf_counter()
    for d in (TECH_DIR, BLIND_DIR, KEY_DIR, EV_DIR, CROP_DIR, FULLRES_DIR):
        d.mkdir(parents=True, exist_ok=True)

    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    dev_entries = manifest["development"] + manifest["unpaired_baseline"]
    assert len(dev_entries) == 15
    assert all(e["index"] not in RESERVED_INDICES for e in dev_entries), "Reserved capture access forbidden!"

    g30_cands = json.loads((REPO_ROOT / "research" / "signature-gen3" / "signature_g3_candidates.json").read_text(encoding="utf-8"))["candidates"]
    g31_cands = json.loads((REPO_ROOT / "research" / "signature-gen3" / "signature_g3_1_candidates.json").read_text(encoding="utf-8"))["candidates"]
    v2_old = load_v2_experimental_profiles()

    inv = discover_captures(ORIGINALS_DIR)
    by_id = {c.capture_id: c for c in inv.unique_captures}

    rng = random.Random(2026121131)
    blind_key_rows: list[str] = ["Sheet                         Profile       Left    Right"]
    scorecard_rows: list[str] = [
        "PureRAW Signature G3.0 vs G3.1 — Anonymous Paired Comparison Scorecard",
        "",
        "Instructions:",
        "1. Open blind_g30_vs_g31/*.jpg at fixed display brightness.",
        "2. For each paired comparison, record Left / Right / Tie and note shadows, skin, greens, or atmosphere.",
        "3. Open blind_key_open_last/99_G30_vs_G31_Reveal_Key.txt ONLY AFTER scoring.",
        "",
        "Sheet                         Profile       Preference (Left/Right/Tie)    Notes",
    ]

    overview_part1: list[tuple[np.ndarray, str]] = []
    overview_part2: list[tuple[np.ndarray, str]] = []
    dev15_metrics: list[dict[str, Any]] = []
    ev_robust_metrics: list[dict[str, Any]] = []
    pairwise_accum: dict[str, list[float]] = {}

    for pos, entry in enumerate(dev_entries):
        idx = int(entry["index"])
        cid = entry["capture_id"]
        cap = by_id[cid]
        insp = inspect_raw_file(cap.dng_path, sidecar_json_path=cap.json_path)
        iso = float(insp.iso or cap.iso or 100.0)
        dec = decode_v2_dng(cap.dng_path, source_sha256=cap.sha256, policy=DECODER_POLICY_V2_R2)
        ori_ov = ORIENTATION_OVERRIDES.get(cid, "Auto (EXIF)")
        eff_ori = resolve_effective_orientation(dec.exif_orientation, ori_ov)

        rec_prev = downsample_linear(dec.linear_rec2020, 1000)

        orig_prev = None
        if cap.jpeg_path is not None:
            orig_arr, _ = load_reference_image(cap.jpeg_path)
            if ori_ov == "0° (Sensor / Orient 1)":
                orig_arr = np.rot90(orig_arr, 1).copy()
            orig_prev = downsample_linear(orig_arr, 1000)

        s_neut = render_v2_rec2020(rec_prev, v2_old["PureRAW Neutral"], dtype=np.float32, orientation=eff_ori).srgb
        s_olds = render_v2_rec2020(rec_prev, v2_old["PureRAW Signature"], dtype=np.float32, orientation=eff_ori).srgb

        g31_renders = {
            name: g3.render_g3_srgb(rec_prev, prof, iso=iso, orientation=eff_ori)
            for name, prof in g31_cands.items()
        }

        de_doc = _oklab_de(g31_renders["Documentary"], s_neut)
        de_cls = _oklab_de(g31_renders["Classic"], s_neut)
        de_chr = _oklab_de(g31_renders["Character"], s_neut)
        de_dc = _oklab_de(g31_renders["Documentary"], g31_renders["Classic"])
        de_dr = _oklab_de(g31_renders["Documentary"], g31_renders["Character"])
        de_cr = _oklab_de(g31_renders["Classic"], g31_renders["Character"])
        for k, v in [
            ("Neutral_vs_G31_Doc", de_doc), ("Neutral_vs_G31_Cls", de_cls), ("Neutral_vs_G31_Chr", de_chr),
            ("G31_Doc_vs_Cls", de_dc), ("G31_Doc_vs_Chr", de_dr), ("G31_Cls_vs_Chr", de_cr),
        ]:
            pairwise_accum.setdefault(k, []).append(v)

        # 1. Per-scene 6-up technical sheet & overview accumulation
        tech_panels = [
            (orig_prev if orig_prev is not None else np.zeros_like(s_neut), "Engine 1.0 (iOS Authentic)" if orig_prev is not None else "No paired V1.0 JPEG"),
            (s_neut, "V2 Neutral (0 EV, v2-r2)"),
            (s_olds, "Old V2 Signature"),
            (g31_renders["Documentary"], f"G3.1 Documentary (ΔN {de_doc:.3f})"),
            (g31_renders["Classic"], f"G3.1 Classic (ΔN {de_cls:.3f})"),
            (g31_renders["Character"], f"G3.1 Character (ΔN {de_chr:.3f})"),
        ]
        export_jpeg(
            build_labelled_contact_sheet(
                tech_panels, cols=3, tile_max_edge=660,
                title=f"G3.1 Technical Comparison — #{idx:02d} {cid[:8]} ({entry['lens_name']}, ISO {int(iso)}, {entry['scene_group']})",
            ),
            TECH_DIR / f"tech_{idx:02d}_{cid[:8]}.jpg",
            quality=92,
            protected_source=cap.dng_path,
        )
        ov_panels = [
            (tech_panels[0][0], f"#{idx:02d} Engine 1.0" if orig_prev is not None else f"#{idx:02d} No V1.0"),
            (s_neut, f"#{idx:02d} V2 Neutral"),
            (s_olds, f"#{idx:02d} Old V2 Sig"),
            (g31_renders["Documentary"], f"#{idx:02d} G3.1 Doc (Δ {de_doc:.3f})"),
            (g31_renders["Classic"], f"#{idx:02d} G3.1 Cls (Δ {de_cls:.3f})"),
            (g31_renders["Character"], f"#{idx:02d} G3.1 Chr (Δ {de_chr:.3f})"),
        ]
        if pos < 8:
            overview_part1.extend(ov_panels)
        else:
            overview_part2.extend(ov_panels)

        # 2. Anonymous randomized G3.0 vs G3.1 paired comparisons
        if idx in BLIND_AB_SCENES:
            for pname in ("Documentary", "Classic", "Character"):
                s_g30 = g3.render_g3_srgb(rec_prev, g30_cands[pname], iso=iso, orientation=eff_ori)
                s_g31 = g31_renders[pname]
                flip = bool(rng.randint(0, 1))
                left_img, right_img = (s_g31, s_g30) if flip else (s_g30, s_g31)
                left_lbl, right_lbl = ("G3.1", "G3.0") if flip else ("G3.0", "G3.1")
                sname = f"ab_{idx:02d}_{pname.lower()}.jpg"
                export_jpeg(
                    build_labelled_contact_sheet(
                        [(left_img, "Left"), (right_img, "Right")],
                        cols=2, tile_max_edge=840,
                        title=f"Anonymous G3.0 vs G3.1 ({pname}) — Scene #{idx:02d} ({entry['scene_group']})",
                    ),
                    BLIND_DIR / sname,
                    quality=93,
                    protected_source=cap.dng_path,
                )
                blind_key_rows.append(f"{sname:30s}{pname:14s}{left_lbl:8s}{right_lbl}")
                scorecard_rows.append(f"{sname:30s}{pname:14s}___________________________    _________________________")

        # 3. Exposure Robustness (-1.0, -0.5, 0.0, +0.5, +1.0 EV) with 4-stage separated clipping
        if idx in EV_ROBUST_SCENES:
            ev_list = [-1.0, -0.5, 0.0, 0.5, 1.0]
            ev_panels_all: list[tuple[np.ndarray, str]] = []
            ev_scene_rec: dict[str, Any] = {
                "scene": f"#{idx:02d} {cid[:8]} ({entry['scene_group']})",
                "iso": iso,
                "stage1_sensor_raw_cfa_clip_pct": dec.sensor_clipping_pct,
                "stage2_decoder_uint16_rails_pct": dec.decoder_rails.to_dict(),
                "profiles": {},
            }
            for pname in ("Documentary", "Classic", "Character"):
                prof = g31_cands[pname]
                ev_scene_rec["profiles"][pname] = {}
                for ev in ev_list:
                    scaled_rec = (rec_prev * np.float32(2.0 ** ev)).astype(np.float32)
                    # Stage 3: creative pre-gamut linear highlight demand > 1.0 (measured on scaled scene luminance)
                    y_scaled = scaled_rec @ g3.v2.REC_XYZ_64[1].astype(np.float32)
                    creative_above_1_pct = round(float(np.mean(y_scaled > 1.0) * 100.0), 3)
                    s_ev = g3.render_g3_srgb(scaled_rec, prof, iso=iso, orientation=eff_ori)
                    st_ev = _srgb_stats(s_ev)
                    ev_scene_rec["profiles"][pname][f"{ev:+.1f}EV"] = {
                        "stage3_creative_linear_y_gt_1_pct": creative_above_1_pct,
                        "stage4_final_srgb_output": st_ev,
                    }
                    ev_panels_all.append((s_ev, f"G3.1 {pname} | {ev:+.1f} EV"))
            export_jpeg(
                build_labelled_contact_sheet(
                    ev_panels_all, cols=5, tile_max_edge=440,
                    title=f"Exposure Robustness (-1 to +1 EV) — #{idx:02d} {cid[:8]} (Sensor max clip {max(dec.sensor_clipping_pct.values()):.2f}%)",
                ),
                EV_DIR / f"ev_robust_{idx:02d}_{cid[:8]}.jpg",
                quality=91,
                protected_source=cap.dng_path,
            )
            ev_robust_metrics.append(ev_scene_rec)

        # 4. Native 100% 12MP Texture Crops
        if idx in CROP_SPECS:
            cx, cy, cdesc = CROP_SPECS[idx]
            rec_ori = apply_exif_orientation(dec.linear_rec2020, eff_ori)
            full_le = max(rec_ori.shape[0], rec_ori.shape[1])
            patch_rec, _ = extract_100_percent_crop(rec_ori, cx, cy, crop_size=768)

            def _crop_g31(prof: dict[str, Any], mc_override: float | None = None) -> np.ndarray:
                p_use = copy.deepcopy(prof)
                p_use["vignette_stops"] = 0.0
                mc = p_use["microcontrast"]
                amt = float(mc["amount"]) if mc_override is None else mc_override
                prep = g3.prepare_g3(patch_rec, dtype=np.float32, micro_amount=amt, micro_sigma_lo=mc["sigma_lo"], micro_sigma_hi=mc["sigma_hi"], long_edge=full_le, iso=iso)
                lin = g3.develop_g3(prep, p_use)
                return g3.v2.srgb_encode_v2(lin, dtype=np.float32)[128:640, 128:640]

            c_neut = render_v2_rec2020(patch_rec, v2_old["PureRAW Neutral"], dtype=np.float32, orientation=1).srgb[128:640, 128:640]
            export_jpeg(
                build_labelled_contact_sheet(
                    [
                        (c_neut, "V2 Neutral (100%)"),
                        (_crop_g31(g31_cands["Documentary"]), "G3.1 Documentary (MC 0.14)"),
                        (_crop_g31(g31_cands["Classic"], mc_override=0.0), "G3.1 Classic (MC OFF)"),
                        (_crop_g31(g31_cands["Classic"]), "G3.1 Classic (MC 0.22)"),
                        (_crop_g31(g31_cands["Character"]), "G3.1 Character (MC 0.18)"),
                    ],
                    cols=5, tile_max_edge=512,
                    title=f"100% Native 12MP Texture Crop — #{idx:02d} {cdesc} (ISO {int(iso)})",
                ),
                CROP_DIR / f"crop_g31_{idx:02d}_{cid[:8]}.jpg",
                quality=95,
                protected_source=cap.dng_path,
            )

        # 5. Full-Resolution 12MP JPEGs (q95, 4:4:4, sRGB ICC) for 4 representative scenes
        if idx in FULLRES_SCENES:
            for pname in ("Documentary", "Classic", "Character"):
                full_srgb = g3.render_g3_srgb(dec.linear_rec2020, g31_cands[pname], tile=256, iso=iso, orientation=eff_ori)
                export_jpeg(
                    full_srgb,
                    FULLRES_DIR / f"scene_{idx:02d}_{cid[:8]}_G31_{pname}.jpg",
                    quality=95,
                    protected_source=cap.dng_path,
                )

        row_m = {
            "index": idx,
            "capture_id": cid,
            "lens": entry["lens_name"],
            "scene_group": entry["scene_group"],
            "iso": iso,
            "sensor_clipping_pct": dec.sensor_clipping_pct,
            "de_vs_neutral": {"Documentary": de_doc, "Classic": de_cls, "Character": de_chr},
            "stats": {
                "Neutral": _srgb_stats(s_neut),
                "Documentary": _srgb_stats(g31_renders["Documentary"]),
                "Classic": _srgb_stats(g31_renders["Classic"]),
                "Character": _srgb_stats(g31_renders["Character"]),
            },
        }
        dev15_metrics.append(row_m)
        print(
            f"[#{idx:02d} {cid[:8]} {entry['lens_name']:9s}] "
            f"sh% N={row_m['stats']['Neutral']['shadow_le_4_255_pct']:.2f} "
            f"Doc={row_m['stats']['Documentary']['shadow_le_4_255_pct']:.2f} "
            f"Cls={row_m['stats']['Classic']['shadow_le_4_255_pct']:.2f} "
            f"Chr={row_m['stats']['Character']['shadow_le_4_255_pct']:.2f} | "
            f"luma N={row_m['stats']['Neutral']['mean_luma']:.3f} "
            f"Doc={row_m['stats']['Documentary']['mean_luma']:.3f} "
            f"Cls={row_m['stats']['Classic']['mean_luma']:.3f} "
            f"Chr={row_m['stats']['Character']['mean_luma']:.3f}"
        )

    export_jpeg(
        build_labelled_contact_sheet(
            overview_part1, cols=6, tile_max_edge=380,
            title="G3.1 Full Development Overview (Part 1: Scenes #01–#09) — V1.0 | Neutral | Old Sig | G3.1 Doc | G3.1 Cls | G3.1 Chr",
        ),
        OUT_DIR / "01_g31_dev15_overview_part1_01_to_09.jpg",
        quality=90,
    )
    export_jpeg(
        build_labelled_contact_sheet(
            overview_part2, cols=6, tile_max_edge=380,
            title="G3.1 Full Development Overview (Part 2: Scenes #11–#21) — V1.0 | Neutral | Old Sig | G3.1 Doc | G3.1 Cls | G3.1 Chr",
        ),
        OUT_DIR / "02_g31_dev15_overview_part2_11_to_21.jpg",
        quality=90,
    )
    (BLIND_DIR / "00_G30_vs_G31_Scorecard.txt").write_text("\n".join(scorecard_rows) + "\n", encoding="utf-8")
    (KEY_DIR / "99_G30_vs_G31_Reveal_Key.txt").write_text("\n".join(blind_key_rows) + "\n", encoding="utf-8")

    mean_pw = {k: round(float(np.mean(v)), 5) for k, v in pairwise_accum.items()}
    (OUT_DIR / "g31_dev15_metrics.json").write_text(
        json.dumps(
            {
                "generated_at_utc": datetime.now(timezone.utc).isoformat(),
                "version": "PureRAW-Signature-G3.1",
                "decoder_policy": DECODER_POLICY_V2_R2.policy_id,
                "development_scenes": len(dev15_metrics),
                "reserved_scenes_accessed": 0,
                "mean_pairwise_oklab_de": mean_pw,
                "per_scene": dev15_metrics,
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    (EV_DIR / "exposure_robustness_metrics.json").write_text(json.dumps(ev_robust_metrics, indent=2), encoding="utf-8")

    print("\n=== G3.1 MEAN PAIRWISE OKLAB ΔE (ALL 15 DEV SCENES) ===")
    for k, v in mean_pw.items():
        print(f"  {k:24s}: {v:.5f}")
    print(f"Stage 3 complete in {time.perf_counter()-t0:.1f}s -> {OUT_DIR}")


if __name__ == "__main__":
    main()
