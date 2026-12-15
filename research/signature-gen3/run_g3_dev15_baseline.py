"""PureRAW Signature G3.1 — Stage 1: Full 15-Scene G3.0 Development Baseline Evaluation.

Renders ALL 15 development captures (strictly asserting zero reserved captures accessed) using:
  - PureRAW Engine 1.0 JPEG (where available)
  - V2 Neutral (v2-r2, 0.00 EV)
  - Old V2 Signature (v2-r2, 0.00 EV)
  - G3.0 Documentary
  - G3.0 Classic
  - G3.0 Character

Verifies #07 source sensor clipping explicitly and builds two readable multi-scene overview
contact sheets (scenes 01-09 and 11-21) for direct visual audit before any G3.1 parameter changes.
"""

from __future__ import annotations

import json
import sys
import time
from pathlib import Path
from typing import Any

import numpy as np

REPO_ROOT = Path(r"C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW")
LAB_ROOT = REPO_ROOT / "lab"
sys.path.insert(0, str(LAB_ROOT))
sys.path.insert(0, str(REPO_ROOT / "research" / "signature-gen3"))

from pureraw_lab.dataset import discover_captures
from pureraw_lab.decoder_v2 import DECODER_POLICY_V2_R2, decode_v2_dng
from pureraw_lab.engine_v2 import (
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
G30_TECH_DIR = OUT_DIR / "g30_baseline_15"

ORIENTATION_OVERRIDES = {
    "52BF5C8E-B79E-44A3-BF82-37C2853C7DAE": "0° (Sensor / Orient 1)",
    "F5820F8F-0E0F-4F3C-A863-7679DF947FA2": "0° (Sensor / Orient 1)",
    "EB07B88A-05FD-41E0-B856-96D93C735CC2": "0° (Sensor / Orient 1)",
    "49AE229D-71A9-4EF6-AFF0-D8DA16D8756D": "180° (Orient 3)",
}

RESERVED_INDICES = {5, 10, 12, 13, 14, 18}


def _srgb_stats(srgb: np.ndarray) -> dict[str, float]:
    luma = 0.2126 * srgb[..., 0] + 0.7152 * srgb[..., 1] + 0.0722 * srgb[..., 2]
    return {
        "mean_luma": round(float(np.mean(luma)), 4),
        "p05_luma": round(float(np.percentile(luma, 5)), 4),
        "p95_luma": round(float(np.percentile(luma, 95)), 4),
        "shadow_le_4_255_pct": round(float(np.mean(np.max(srgb, axis=-1) <= (4.0 / 255.0)) * 100.0), 3),
        "highlight_ge_099_pct": round(float(np.mean(np.all(srgb >= 0.99, axis=-1)) * 100.0), 3),
    }


def _oklab_de(a: np.ndarray, b: np.ndarray) -> float:
    la = np.where(a <= 0.04045, a / 12.92, ((a + 0.055) / 1.055) ** 2.4).astype(np.float64)
    lb = np.where(b <= 0.04045, b / 12.92, ((b + 0.055) / 1.055) ** 2.4).astype(np.float64)
    return round(float(np.mean(np.linalg.norm(oklab_v2(la, dtype=np.float64) - oklab_v2(lb, dtype=np.float64), axis=-1))), 5)


def main() -> None:
    t0 = time.perf_counter()
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    G30_TECH_DIR.mkdir(parents=True, exist_ok=True)

    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    dev_entries = manifest["development"] + manifest["unpaired_baseline"]
    assert len(dev_entries) == 15
    assert all(e["index"] not in RESERVED_INDICES for e in dev_entries), "Reserved capture leakage detected!"

    g30_doc = json.loads((REPO_ROOT / "research" / "signature-gen3" / "signature_g3_candidates.json").read_text(encoding="utf-8"))
    g30_cands = g30_doc["candidates"]
    v2_old = load_v2_experimental_profiles()

    inv = discover_captures(ORIGINALS_DIR)
    by_id = {c.capture_id: c for c in inv.unique_captures}

    rows: list[dict[str, Any]] = []
    overview_part1: list[tuple[np.ndarray, str]] = []
    overview_part2: list[tuple[np.ndarray, str]] = []

    for pos, entry in enumerate(dev_entries):
        idx = int(entry["index"])
        cid = entry["capture_id"]
        cap = by_id[cid]
        insp = inspect_raw_file(cap.dng_path, sidecar_json_path=cap.json_path)
        iso = float(insp.iso or cap.iso or 100.0)
        dec = decode_v2_dng(cap.dng_path, source_sha256=cap.sha256, policy=DECODER_POLICY_V2_R2)
        ori_ov = ORIENTATION_OVERRIDES.get(cid, "Auto (EXIF)")
        eff_ori = resolve_effective_orientation(dec.exif_orientation, ori_ov)

        rec_prev = downsample_linear(dec.linear_rec2020, 960)

        orig_prev = None
        if cap.jpeg_path is not None:
            orig_arr, _ = load_reference_image(cap.jpeg_path)
            if ori_ov == "0° (Sensor / Orient 1)":
                orig_arr = np.rot90(orig_arr, 1).copy()
            orig_prev = downsample_linear(orig_arr, 960)

        s_neut = render_v2_rec2020(rec_prev, v2_old["PureRAW Neutral"], dtype=np.float32, orientation=eff_ori).srgb
        s_olds = render_v2_rec2020(rec_prev, v2_old["PureRAW Signature"], dtype=np.float32, orientation=eff_ori).srgb
        s_doc = g3.render_g3_srgb(rec_prev, g30_cands["Documentary"], iso=iso, orientation=eff_ori)
        s_cls = g3.render_g3_srgb(rec_prev, g30_cands["Classic"], iso=iso, orientation=eff_ori)
        s_chr = g3.render_g3_srgb(rec_prev, g30_cands["Character"], iso=iso, orientation=eff_ori)

        de_doc = _oklab_de(s_doc, s_neut)
        de_cls = _oklab_de(s_cls, s_neut)
        de_chr = _oklab_de(s_chr, s_neut)

        tag = f"#{idx:02d} {cid[:8]} ({entry['lens_name']}, ISO {int(iso)})"
        row_panels: list[tuple[np.ndarray, str]] = [
            (orig_prev if orig_prev is not None else np.zeros_like(s_neut), f"#{idx:02d} Engine 1.0" if orig_prev is not None else f"#{idx:02d} No V1.0 JPEG"),
            (s_neut, f"#{idx:02d} V2 Neutral"),
            (s_olds, f"#{idx:02d} Old V2 Sig"),
            (s_doc, f"#{idx:02d} G3.0 Doc (Δ {de_doc:.3f})"),
            (s_cls, f"#{idx:02d} G3.0 Cls (Δ {de_cls:.3f})"),
            (s_chr, f"#{idx:02d} G3.0 Chr (Δ {de_chr:.3f})"),
        ]
        if pos < 8:
            overview_part1.extend(row_panels)
        else:
            overview_part2.extend(row_panels)

        row_info = {
            "index": idx,
            "capture_id": cid,
            "lens": entry["lens_name"],
            "scene_group": entry["scene_group"],
            "lighting": entry["lighting_regime"],
            "iso": iso,
            "norm_ev": round(dec.total_decoder_normalization_ev, 4),
            "sensor_clipping_pct": dec.sensor_clipping_pct,
            "decoder_rails_pct": dec.decoder_rails.to_dict(),
            "de_vs_neutral": {"Documentary": de_doc, "Classic": de_cls, "Character": de_chr},
            "stats": {
                "Neutral": _srgb_stats(s_neut),
                "OldSignature": _srgb_stats(s_olds),
                "Documentary": _srgb_stats(s_doc),
                "Classic": _srgb_stats(s_cls),
                "Character": _srgb_stats(s_chr),
            },
        }
        rows.append(row_info)
        print(
            f"[#{idx:02d} {cid[:8]} {entry['lens_name']:9s} ISO {int(iso):3d}] "
            f"sensClip={max(dec.sensor_clipping_pct.values()):5.2f}% | "
            f"sh% N={row_info['stats']['Neutral']['shadow_le_4_255_pct']:.2f} "
            f"Doc={row_info['stats']['Documentary']['shadow_le_4_255_pct']:.2f} "
            f"Cls={row_info['stats']['Classic']['shadow_le_4_255_pct']:.2f} "
            f"Chr={row_info['stats']['Character']['shadow_le_4_255_pct']:.2f} | "
            f"luma N={row_info['stats']['Neutral']['mean_luma']:.3f} "
            f"Doc={row_info['stats']['Documentary']['mean_luma']:.3f} "
            f"Cls={row_info['stats']['Classic']['mean_luma']:.3f} "
            f"Chr={row_info['stats']['Character']['mean_luma']:.3f}"
        )

    export_jpeg(
        build_labelled_contact_sheet(
            overview_part1, cols=6, tile_max_edge=380,
            title="G3.0 Full Development Audit (Part 1: Scenes #01–#09) — V1.0 | Neutral | Old Sig | G3.0 Doc | G3.0 Cls | G3.0 Chr",
        ),
        G30_TECH_DIR / "g30_dev15_overview_part1_01_to_09.jpg",
        quality=90,
    )
    export_jpeg(
        build_labelled_contact_sheet(
            overview_part2, cols=6, tile_max_edge=380,
            title="G3.0 Full Development Audit (Part 2: Scenes #11–#21) — V1.0 | Neutral | Old Sig | G3.0 Doc | G3.0 Cls | G3.0 Chr",
        ),
        G30_TECH_DIR / "g30_dev15_overview_part2_11_to_21.jpg",
        quality=90,
    )
    (G30_TECH_DIR / "g30_dev15_metrics.json").write_text(json.dumps(rows, indent=2), encoding="utf-8")
    print(f"Stage 1 (all 15 G3.0 dev captures) complete in {time.perf_counter()-t0:.1f}s -> {G30_TECH_DIR}")


if __name__ == "__main__":
    main()
