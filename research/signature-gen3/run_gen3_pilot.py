"""PureRAW Signature Gen 3 — Stage 2:
1. Guided-Filter Natural Microcontrast Sweep at 100% Native 12MP Resolution (#07, #08, #11, #15, #16).
2. Render all 3 Gen 3 Candidates (Documentary, Classic, Character) + Neutral + Old Signature + Engine 1.0 JPEG
   across the 5 representative pilot captures (strictly zero reserved captures touched!).
3. Generate:
   - Labelled technical comparison sheets (overview + per-scene)
   - Anonymous randomized blind comparison sheets + scorecard + separated reveal key
   - Native 100% texture crops (Neutral, Documentary, Classic MC-OFF, Classic MC-ON, Character)
   - Pairwise Oklab ΔE differentiation matrix proving genuine visual separation.
"""

from __future__ import annotations

import copy
import itertools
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
OUT_DIR = LAB_ROOT / "workspace" / "outputs" / "signature-gen3"
TECH_DIR = OUT_DIR / "candidates_technical"
BLIND_DIR = OUT_DIR / "blind_review"
KEY_DIR = OUT_DIR / "blind_key_open_last"
CROP_DIR = OUT_DIR / "crops_100pct"
MC_GUIDED_DIR = OUT_DIR / "microcontrast_guided_100pct"

PILOT_5 = [
    ("13EEC31C", "07", "Direct-sun portrait", "Auto (EXIF)", 0.48, 0.44),
    ("A2C44898", "08", "Soft-light portrait", "Auto (EXIF)", 0.47, 0.36),
    ("8F744337", "11", "Backlit street/shop", "Auto (EXIF)", 0.32, 0.48),
    ("5CFC3785", "15", "Vegetable market", "Auto (EXIF)", 0.46, 0.56),
    ("CD8604C0", "16", "Leafy vegetation", "Auto (EXIF)", 0.50, 0.48),
]


def _srgb_to_oklab(srgb: np.ndarray) -> np.ndarray:
    lin = np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4).astype(np.float64)
    return oklab_v2(lin, dtype=np.float64)


def _oklab_de(a: np.ndarray, b: np.ndarray) -> tuple[float, float]:
    d = np.linalg.norm(_srgb_to_oklab(a) - _srgb_to_oklab(b), axis=-1)
    return round(float(np.mean(d)), 5), round(float(np.percentile(d, 95)), 5)


def _srgb_stats(srgb: np.ndarray) -> dict[str, float]:
    luma = 0.2126 * srgb[..., 0] + 0.7152 * srgb[..., 1] + 0.0722 * srgb[..., 2]
    return {
        "mean_luma": round(float(np.mean(luma)), 4),
        "shadow_le_4_255_pct": round(float(np.mean(np.max(srgb, axis=-1) <= (4.0 / 255.0)) * 100.0), 3),
        "highlight_ge_099_pct": round(float(np.mean(np.all(srgb >= 0.99, axis=-1)) * 100.0), 3),
    }


def main() -> None:
    t0 = time.perf_counter()
    for d in (TECH_DIR, BLIND_DIR, KEY_DIR, CROP_DIR, MC_GUIDED_DIR):
        d.mkdir(parents=True, exist_ok=True)

    doc = json.loads((REPO_ROOT / "research" / "signature-gen3" / "signature_g3_candidates.json").read_text(encoding="utf-8"))
    cands = doc["candidates"]
    for p in cands.values():
        g3.validate_g3_profile(p)

    v2_old = load_v2_experimental_profiles()
    inv = discover_captures(ORIGINALS_DIR)
    by_short = {c.capture_id[:8]: c for c in inv.unique_captures}

    # Deterministic balanced random ordering for the 5 anonymous blind comparisons
    rng = random.Random(20261211)
    perms = list(itertools.permutations(["Documentary", "Classic", "Character"]))
    rng.shuffle(perms)
    blind_orders = {num: perms[i % len(perms)] for i, (_, num, _, _, _, _) in enumerate(PILOT_5)}

    overview_panels: list[tuple[np.ndarray, str]] = []
    pairwise_accum: dict[str, list[float]] = {}
    per_scene_metrics: list[dict[str, Any]] = []

    for short_id, num, desc, ori_ov, cx, cy in PILOT_5:
        cap = by_short[short_id]
        insp = inspect_raw_file(cap.dng_path, sidecar_json_path=cap.json_path)
        iso = float(insp.iso or cap.iso or 100.0)
        dec = decode_v2_dng(cap.dng_path, source_sha256=cap.sha256, policy=DECODER_POLICY_V2_R2)
        eff_ori = resolve_effective_orientation(dec.exif_orientation, ori_ov)

        # Matched PureRAW Engine 1.0 JPEG
        orig_full, _ = load_reference_image(cap.jpeg_path)
        orig_prev = downsample_linear(orig_full, 1000)

        # Downsampled 1000px preview for fast multi-candidate evaluation
        rec_prev = downsample_linear(dec.linear_rec2020, 1000)

        srgb_neut = render_v2_rec2020(rec_prev, v2_old["PureRAW Neutral"], dtype=np.float32, orientation=eff_ori).srgb
        srgb_old_sig = render_v2_rec2020(rec_prev, v2_old["PureRAW Signature"], dtype=np.float32, orientation=eff_ori).srgb
        srgb_doc = g3.render_g3_srgb(rec_prev, cands["Documentary"], iso=iso, orientation=eff_ori)
        srgb_cls = g3.render_g3_srgb(rec_prev, cands["Classic"], iso=iso, orientation=eff_ori)
        srgb_chr = g3.render_g3_srgb(rec_prev, cands["Character"], iso=iso, orientation=eff_ori)

        # Classic with Microcontrast OFF for clean ablation reference
        cls_off = copy.deepcopy(cands["Classic"])
        cls_off["microcontrast"]["amount"] = 0.0
        srgb_cls_off = g3.render_g3_srgb(rec_prev, cls_off, iso=iso, orientation=eff_ori)

        renders = {
            "Neutral": srgb_neut,
            "OldSignature": srgb_old_sig,
            "Documentary": srgb_doc,
            "Classic": srgb_cls,
            "Character": srgb_chr,
        }

        # Compute all pairwise Oklab ΔE distances
        pair_dict: dict[str, Any] = {}
        names = list(renders.keys())
        for i_n in range(len(names)):
            for j_n in range(i_n + 1, len(names)):
                na, nb = names[i_n], names[j_n]
                de_m, de_p95 = _oklab_de(renders[na], renders[nb])
                key = f"{na}_vs_{nb}"
                pair_dict[key] = {"mean": de_m, "p95": de_p95}
                pairwise_accum.setdefault(key, []).append(de_m)

        # 1. Technical 6-up comparison sheet per scene
        tech_panels = [
            (orig_prev, "Engine 1.0 (iOS Authentic)"),
            (srgb_neut, "V2 Neutral (0 EV, v2-r2)"),
            (srgb_old_sig, f"Old V2 Signature (ΔN {pair_dict['Neutral_vs_OldSignature']['mean']:.3f})"),
            (srgb_doc, f"Gen3 Documentary (ΔN {pair_dict['Neutral_vs_Documentary']['mean']:.3f})"),
            (srgb_cls, f"Gen3 Classic (ΔN {pair_dict['Neutral_vs_Classic']['mean']:.3f})"),
            (srgb_chr, f"Gen3 Character (ΔN {pair_dict['Neutral_vs_Character']['mean']:.3f})"),
        ]
        export_jpeg(
            build_labelled_contact_sheet(
                tech_panels, cols=3, tile_max_edge=680,
                title=f"Gen 3 Candidate Comparison — #{num} {desc} (v2-r2, 0.00 EV, ISO {int(iso)})",
            ),
            TECH_DIR / f"tech_{num}_{short_id}.jpg",
            quality=93,
            protected_source=cap.dng_path,
        )
        overview_panels.extend([tech_panels[1], tech_panels[2], tech_panels[3], tech_panels[4], tech_panels[5]])

        # 2. Anonymous 3-up blind sheet (Documentary / Classic / Character in randomized order!)
        order = blind_orders[num]
        blind_panels = [
            (renders[order[0]], "Left"),
            (renders[order[1]], "Middle"),
            (renders[order[2]], "Right"),
        ]
        export_jpeg(
            build_labelled_contact_sheet(
                blind_panels, cols=3, tile_max_edge=840,
                title=f"Anonymous Blind Review — Frame #{num} ({desc}) | Record Left / Middle / Right / Tie / None",
            ),
            BLIND_DIR / f"blind_{num}.jpg",
            quality=94,
            protected_source=cap.dng_path,
        )

        # 3. Native-Resolution 100% Texture Crops (512x512 native 12MP pixels!)
        rec_ori = apply_exif_orientation(dec.linear_rec2020, eff_ori)
        full_long_edge = max(rec_ori.shape[0], rec_ori.shape[1])
        patch_rec, _ = extract_100_percent_crop(rec_ori, cx, cy, crop_size=768)

        def _render_native_crop(prof: dict[str, Any]) -> np.ndarray:
            mc = prof.get("microcontrast", {})
            prep = g3.prepare_g3(
                patch_rec,
                dtype=np.float32,
                micro_amount=float(mc.get("amount", 0.0)),
                micro_sigma_lo=float(mc.get("sigma_lo", 2.0)),
                micro_sigma_hi=float(mc.get("sigma_hi", 18.0)),
                long_edge=full_long_edge,
                iso=iso,
            )
            # Note: vignette off on local crop center to isolate pure tone/colour/texture cleanly
            p_novig = copy.deepcopy(prof)
            p_novig["vignette_stops"] = 0.0
            lin = g3.develop_g3(prep, p_novig)
            s = g3.v2.srgb_encode_v2(lin, dtype=np.float32)
            return s[128:640, 128:640]

        crop_neut = render_v2_rec2020(patch_rec, v2_old["PureRAW Neutral"], dtype=np.float32, orientation=1).srgb[128:640, 128:640]
        crop_doc = _render_native_crop(cands["Documentary"])
        crop_cls_off = _render_native_crop(cls_off)
        crop_cls_on = _render_native_crop(cands["Classic"])
        crop_chr = _render_native_crop(cands["Character"])

        export_jpeg(
            build_labelled_contact_sheet(
                [
                    (crop_neut, "V2 Neutral (100%)"),
                    (crop_doc, "Gen3 Documentary (MC 0.12)"),
                    (crop_cls_off, "Gen3 Classic (MC OFF)"),
                    (crop_cls_on, "Gen3 Classic (MC 0.24)"),
                    (crop_chr, "Gen3 Character (MC 0.18)"),
                ],
                cols=5,
                tile_max_edge=512,
                title=f"100% Native 12MP Texture Crops — #{num} {desc} (ISO {int(iso)})",
            ),
            CROP_DIR / f"crop_candidates_{num}_{short_id}.jpg",
            quality=95,
            protected_source=cap.dng_path,
        )

        # 4. Guided-Filter Microcontrast Sweep at 100% Native Resolution (0.00, 0.10, 0.18, 0.26, 0.36)
        mc_panels = []
        for amt, mlbl in [
            (0.00, "OFF (0.00)"),
            (0.10, "Subtle (0.10)"),
            (0.18, "Natural (0.18)"),
            (0.26, "Crisp (0.26)"),
            (0.36, "Strong (0.36)"),
        ]:
            pt = copy.deepcopy(cls_off)
            pt["microcontrast"] = {"amount": amt, "sigma_lo": 2.0, "sigma_hi": 18.0}
            mc_panels.append((_render_native_crop(pt), mlbl))
        export_jpeg(
            build_labelled_contact_sheet(
                mc_panels, cols=5, tile_max_edge=512,
                title=f"Guided-Filter Natural Microcontrast Sweep (100% Native 12MP) — #{num} {desc} (ISO {int(iso)})",
            ),
            MC_GUIDED_DIR / f"guided_mc_{num}_{short_id}.jpg",
            quality=95,
            protected_source=cap.dng_path,
        )

        per_scene_metrics.append({
            "scene": f"#{num} {desc}",
            "capture_id": cap.capture_id,
            "iso": iso,
            "stats": {k: _srgb_stats(v) for k, v in renders.items()},
            "pairwise_oklab_de": pair_dict,
        })
        print(
            f"[#{num} {desc:20s}] ΔN: OldS={pair_dict['Neutral_vs_OldSignature']['mean']:.4f} "
            f"Doc={pair_dict['Neutral_vs_Documentary']['mean']:.4f} "
            f"Cls={pair_dict['Neutral_vs_Classic']['mean']:.4f} "
            f"Chr={pair_dict['Neutral_vs_Character']['mean']:.4f} | "
            f"Doc↔Cls={pair_dict['Documentary_vs_Classic']['mean']:.4f} "
            f"Doc↔Chr={pair_dict['Documentary_vs_Character']['mean']:.4f} "
            f"Cls↔Chr={pair_dict['Classic_vs_Character']['mean']:.4f}"
        )

    # Master technical overview across all 5 pilot captures
    export_jpeg(
        build_labelled_contact_sheet(
            overview_panels, cols=5, tile_max_edge=480,
            title="Gen 3 Pilot Overview: V2 Neutral | Old V2 Sig | Gen3 Documentary | Gen3 Classic | Gen3 Character",
        ),
        OUT_DIR / "03_gen3_candidates_overview.jpg",
        quality=93,
    )

    # Blind scorecard & separated reveal key
    scorecard_lines = [
        "PureRAW Signature Generation 3 — Anonymous Pilot Scorecard (5 Representative Development Scenes)",
        "",
        "Instructions:",
        "1. Open blind_review/blind_07.jpg .. blind_16.jpg on one display at fixed brightness.",
        "2. Record which rendering has the strongest natural photographic character (Left / Middle / Right / Tie / None).",
        "3. Note any skin, shadow, green, highlight, or texture defects.",
        "4. Inspect candidates_technical/ and crops_100pct/ afterward, and open blind_key_open_last/99_Reveal_Key.txt LAST.",
        "",
        "Frame   Scene                    Preference (L/M/R/Tie/None)    Notes / Defects",
    ]
    key_lines = ["Frame   Scene                    Left           Middle         Right"]
    for _, num, desc, _, _, _ in PILOT_5:
        scorecard_lines.append(f"#{num}     {desc:22s}   ___________________________    _________________________")
        o = blind_orders[num]
        key_lines.append(f"#{num}     {desc:22s}   {o[0]:14s} {o[1]:14s} {o[2]:14s}")
    (BLIND_DIR / "00_Scorecard.txt").write_text("\n".join(scorecard_lines) + "\n", encoding="utf-8")
    (KEY_DIR / "99_Reveal_Key.txt").write_text("\n".join(key_lines) + "\n", encoding="utf-8")

    # Summary JSON
    mean_pairwise = {k: round(float(np.mean(v)), 5) for k, v in pairwise_accum.items()}
    summary = {
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "version": g3.VERSION,
        "decoder_policy": g3.DECODER_POLICY_ID,
        "pilot_scenes": len(PILOT_5),
        "reserved_scenes_accessed": 0,
        "mean_pairwise_oklab_de": mean_pairwise,
        "per_scene": per_scene_metrics,
    }
    (OUT_DIR / "gen3_pilot_metrics.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print("\n=== MEAN PAIRWISE OKLAB ΔE ACROSS 5 PILOT SCENES ===")
    for k, v in mean_pairwise.items():
        print(f"  {k:32s}: {v:.5f}")
    print(f"\nStage 2 complete in {time.perf_counter()-t0:.1f}s -> {OUT_DIR}")


if __name__ == "__main__":
    main()
