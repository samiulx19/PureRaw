"""Verify six private packets. Cache the shared linear input and exact frozen oracle locally."""
from pathlib import Path
import sys
import json
import numpy as np
import tifffile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "lab"))
from inspect_phase2a import verify
from pureraw_lab.decoder_v2 import decode_v2_dng, DECODER_POLICY_V2_R2
from pureraw_lab.signature_g31 import verify_frozen_manifest, FrozenG31Recipe, render_frozen_g31
from pureraw_lab.engine_v2 import apply_exif_orientation

OUT = ROOT / "diagnostics/gen4_preview"
CACHE = OUT / "cache"
# Presentation overrides in sensor coordinates, chosen from the archived preview evidence.
ROT = {"11BC26F1": 6, "428601AE": 6, "556F6109": 1, "6B028B79": 1, "CDC47F4B": 1, "CE0B0E0C": 6}
REF = "G3.1 Character"


def prepare(key, folder):
    manifest, _ = verify(folder)
    assert manifest["captureID"].upper().startswith(key)
    raw = folder / "original.dng"
    with tifffile.TiffFile(raw) as t:
        iso = int(t.pages[0].tags["ExifTag"].value["ISOSpeedRatings"])
    dec = decode_v2_dng(raw, policy=DECODER_POLICY_V2_R2)
    # Engine 2.0 ordinary shot: no measured card, k=1. No histogram re-metering.
    scene = np.ascontiguousarray(apply_exif_orientation(dec.linear_rec2020, ROT[key]))
    assert scene.dtype == np.float32 and np.isfinite(scene).all() and scene.min() >= 0
    meta = dict(capture=key, iso=iso, sha256=dec.source_sha256, exif=dec.exif_orientation,
                presentation=ROT[key], decoder=dec.decoder_policy_id, wb=dec.wb_headroom_scale_applied,
                baseline_ev=dec.baseline_exposure_ev_applied, gray_gain=1, anchor="unanchored",
                scene_peak=float(scene.max()), sensor_clip_percent=dec.sensor_clipping_pct)
    del dec
    print(key, meta, flush=True)
    np.save(CACHE / (key + ".npy"), scene)
    ref = render_frozen_g31(scene, FrozenG31Recipe(profile_id="pureraw.g3_1.character", iso=iso))
    np.save(CACHE / (key + "_ref.npy"), ref.linear_display)
    (CACHE / (key + ".json")).write_text(json.dumps(meta, indent=2))


if __name__ == "__main__":
    assert len(verify_frozen_manifest()) == 8
    CACHE.mkdir(exist_ok=True, parents=True)
    packets = [p.parent for p in (ROOT / "diagnostics/extracted").rglob("observation.json")
               if "__MACOSX" not in p.parts and p.parent.name[:8] in ROT]
    for key in ROT:
        folder, = [d for d in packets if d.name.startswith(key)]
        prepare(key, folder)
