"""Native resolution renders, matched sample metrics and full-frame rail counts."""
from itertools import combinations
import csv
import json
import cv2
import numpy as np
from prepare import CACHE, OUT, ROT, REF, verify_frozen_manifest
import signature_g4 as g

SAMPLE = np.s_[2::5, 2::5]
NAMES = [REF, *g.LOOKS]


def distance(a, b):
    return np.linalg.norm(a-b, axis=-1)


def analyze(scene, outputs, key, name, linear, lut_error):
    src = scene[SAMPLE]
    y = src @ g.Y
    rgb = linear[SAMPLE]
    lab = g.v2.oklab_v2(rgb)
    outputs[name] = lab
    ref = outputs[REF]
    mid = (y >= .09) & (y <= .36)
    shadows = (y > 0) & (y < .10)
    c = np.hypot(lab[..., 1], lab[..., 2])
    c0 = np.hypot(ref[..., 1], ref[..., 2])
    colored = (c0 > .025) & (c > .015)
    def hue(a):
        return np.degrees(np.arctan2(a[..., 2], a[..., 1]))
    turns = (hue(lab)-hue(ref)+180) % 360-180
    slope = np.polyfit(np.log2(y[mid]), np.log2((rgb @ g.v2.Y_WEIGHTS_32)[mid]), 1)[0]
    assert np.isfinite(linear).all() and linear.min() >= 0 and linear.max() <= 1
    encoded = np.rint(255*g.v2.srgb_encode_v2(linear)).astype('uint8')
    hits = int((encoded.max(axis=2) == 255).sum())
    if name != REF:
        assert hits == 0
    if key == "11BC26F1":  # roofline confirms upside-down portrait despite EXIF 6
        encoded = encoded[::-1, ::-1]
    path = OUT/"renders"/f"{key}_{name}.png"
    if not cv2.imwrite(str(path), encoded[..., ::-1], [cv2.IMWRITE_PNG_COMPRESSION, 1]):
        raise OSError(f"Could not write {path.name}")
    return dict(capture=key, profile=name, mid_slope=slope,
                shadow_C=c[shadows].mean(), hue_abs_deg=np.abs(turns[colored]).mean(),
                headroom_pct=100*(1-np.percentile(rgb.max(axis=2), 99.9)),
                mean_dE_OK=distance(lab, ref).mean(), lut_p99_dE_OK=lut_error,
                peak=float(linear.max()), white_pixels=hits,
                black_pixels=int((encoded.max(axis=2)==0).sum()), pixels=encoded.shape[0]*encoded.shape[1],
                mid_n=int(mid.sum()), shadow_n=int(shadows.sum()), hue_n=int(colored.sum()))


def run(key, luts):
    meta = json.loads((CACHE/f"{key}.json").read_text())
    assert meta["presentation"] == ROT[key]
    meta["output_orientation"] = 8 if key == "11BC26F1" else ROT[key]
    scene = np.load(CACHE/f"{key}.npy", mmap_mode="r")
    ref = np.load(CACHE/f"{key}_ref.npy", mmap_mode="r")
    assert ref.shape == scene.shape
    outputs = {}
    rows = [analyze(scene, outputs, key, REF, ref, None)]
    bands = g.detail(scene, meta["iso"])
    rgb = np.empty_like(scene)
    for name, p in g.LOOKS.items():
        for start in range(0, len(scene), 192):
            s = slice(start, start+192)
            tile = g.adjusted(scene[s], [b[s] for b in bands], p)
            rgb[s] = g.lookup(tile, luts[name])
        direct = g.point(g.adjusted(scene[SAMPLE], [b[SAMPLE] for b in bands], p), p)
        error = distance(g.v2.oklab_v2(direct), g.v2.oklab_v2(rgb[SAMPLE]))
        rows.append(analyze(scene, outputs, key, name, rgb, np.percentile(error, 99)))
        print(key, name, rows[-1]["mean_dE_OK"], "LUT p99", rows[-1]["lut_p99_dE_OK"], flush=True)
    pairs = [dict(capture=key, first=a, second=b, mean_dE_OK=distance(outputs[a], outputs[b]).mean())
             for a, b in combinations(outputs, 2)]
    for row in rows:
        for field in ["mid_slope", "shadow_C", "headroom_pct"]:
            row["delta_"+field] = row[field]-rows[0][field]
    return rows, pairs, meta


def save(name, rows):
    with (OUT/name).open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    assert len(verify_frozen_manifest()) == 8
    (OUT/"renders").mkdir(exist_ok=True)
    luts = {name:g.cube(p) for name, p in g.LOOKS.items()}
    np.savez(OUT/"lut33.npz", **luts)
    rows, pairs, meta = [], [], []
    for key in ROT:
        a, b, m = run(key, luts)
        rows.extend(a)
        pairs.extend(b)
        meta.append(m)
        save("metrics.csv", rows)
        save("pairwise.csv", pairs)
        (OUT/"sources.json").write_text(json.dumps(meta, indent=2))
