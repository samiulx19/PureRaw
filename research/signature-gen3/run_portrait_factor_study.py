"""PureRAW Signature G3.1 — Controlled Portrait Factor Study (#08 Soft-Light & #09 ISO 500 Mirror).

Separately varies four portrait factors around G3.0 Documentary baseline:
  1. Skin-sector Hue (-3 deg cooler/pinker vs 0 deg vs +3 deg warmer/golden)
  2. Skin-sector Chroma (-0.08 subdued vs +0.06 baseline vs +0.18 richer)
  3. Skin-sector Luminance/Density (-0.16 luminous vs +0.03 baseline vs +0.22 dense)
  4. Midtone Tonal Contrast (lifted luminous grey=0.196/slope=1.34/toe=1.24 vs baseline vs deeper grey=0.180/slope=1.42/toe=1.40)

Strictly uses development portraits #08 and #09 only (zero reserved captures).
"""

from __future__ import annotations

import copy
import json
import sys
from pathlib import Path

import numpy as np

REPO_ROOT = Path(r"C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW")
LAB_ROOT = REPO_ROOT / "lab"
sys.path.insert(0, str(LAB_ROOT))
sys.path.insert(0, str(REPO_ROOT / "research" / "signature-gen3"))

from pureraw_lab.dataset import discover_captures
from pureraw_lab.decoder_v2 import DECODER_POLICY_V2_R2, decode_v2_dng
from pureraw_lab.engine_v2 import resolve_effective_orientation
from pureraw_lab.export import build_labelled_contact_sheet, export_jpeg
from pureraw_lab.ingestion import inspect_raw_file
from pureraw_lab.pipeline import downsample_linear

import signature_g3 as g3

ORIGINALS_DIR = LAB_ROOT / "workspace" / "originals"
OUT_DIR = LAB_ROOT / "workspace" / "outputs" / "signature-gen3.1" / "portrait_study"


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    g30_doc = json.loads((REPO_ROOT / "research" / "signature-gen3" / "signature_g3_candidates.json").read_text(encoding="utf-8"))
    base = copy.deepcopy(g30_doc["candidates"]["Documentary"])

    inv = discover_captures(ORIGINALS_DIR)
    by_short = {c.capture_id[:8]: c for c in inv.unique_captures}

    for short_id, num, desc in [("A2C44898", "08", "Soft-light portrait"), ("7DC59C91", "09", "Low-light mirror portrait (ISO 500)")]:
        cap = by_short[short_id]
        insp = inspect_raw_file(cap.dng_path, sidecar_json_path=cap.json_path)
        iso = float(insp.iso or cap.iso or 100.0)
        dec = decode_v2_dng(cap.dng_path, source_sha256=cap.sha256, policy=DECODER_POLICY_V2_R2)
        eff_ori = resolve_effective_orientation(dec.exif_orientation, "Auto (EXIF)")
        rec_prev = downsample_linear(dec.linear_rec2020, 800)

        def _mk(mod_fn):
            p = copy.deepcopy(base)
            mod_fn(p)
            return g3.render_g3_srgb(rec_prev, p, iso=iso, orientation=eff_ori)

        # Row 1: Hue (sector 1-2 skin/orange)
        r_h_cool = _mk(lambda p: (p["hue_degrees"].__setitem__(1, -4.0), p["hue_degrees"].__setitem__(2, -3.0)))
        r_h_base = _mk(lambda p: None)
        r_h_warm = _mk(lambda p: (p["hue_degrees"].__setitem__(1, 2.0), p["hue_degrees"].__setitem__(2, 3.5)))

        # Row 2: Chroma (sector 2 skin)
        r_c_low = _mk(lambda p: p["chroma_delta"].__setitem__(2, -0.08))
        r_c_mid = _mk(lambda p: p["chroma_delta"].__setitem__(2, 0.06))
        r_c_hi = _mk(lambda p: p["chroma_delta"].__setitem__(2, 0.20))

        # Row 3: Skin Luminance / Density (sector 2)
        r_l_bright = _mk(lambda p: p["density_stops"].__setitem__(2, -0.18))
        r_l_base = _mk(lambda p: p["density_stops"].__setitem__(2, 0.03))
        r_l_dense = _mk(lambda p: p["density_stops"].__setitem__(2, 0.24))

        # Row 4: Tonal Contrast
        r_t_luminous = _mk(lambda p: p["tone"].update({"grey": 0.198, "slope": 1.34, "toe": 1.24, "shoulder": 1.62, "black_anchor": 0.0005}))
        r_t_base = _mk(lambda p: None)
        r_t_sculpted = _mk(lambda p: p["tone"].update({"grey": 0.192, "slope": 1.44, "toe": 1.36, "shoulder": 1.56, "black_anchor": 0.0010}))

        panels = [
            (r_h_cool, "1a. Hue -3° (Cool/Ruddy)"), (r_h_base, "1b. Hue Base (0.5°)"), (r_h_warm, "1c. Hue +3.5° (Golden)"),
            (r_c_low, "2a. Chroma -0.08 (Muted)"), (r_c_mid, "2b. Chroma Base (+0.06)"), (r_c_hi, "2c. Chroma +0.20 (Rich)"),
            (r_l_bright, "3a. Density -0.18 (Luminous Skin)"), (r_l_base, "3b. Density Base (+0.03)"), (r_l_dense, "3c. Density +0.24 (Darker Skin)"),
            (r_t_luminous, "4a. Tone Luminous (g.198 s1.34 t1.24)"), (r_t_base, "4b. Tone Base (g.186 s1.24 t1.32)"), (r_t_sculpted, "4c. Tone Sculpted (g.192 s1.44 t1.36)"),
        ]
        export_jpeg(
            build_labelled_contact_sheet(panels, cols=3, tile_max_edge=540, title=f"Portrait Factor Decomposition — #{num} {desc}"),
            OUT_DIR / f"portrait_factors_{num}_{short_id}.jpg",
            quality=93,
            protected_source=cap.dng_path,
        )
        print(f"Saved portrait factor study for #{num}")


if __name__ == "__main__":
    main()
