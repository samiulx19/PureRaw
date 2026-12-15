"""Re-decode each DNG, check equality to v1, reuse that run's three control PNGs."""
from itertools import combinations
import hashlib
import json
import shutil

import cv2
import numpy as np

from anchors_v2 import OUT, describe, crop, save
import authentic_v2 as v
from prepare import (ROOT, CACHE, REF, ROT, OUT as OLD, verify, verify_frozen_manifest,
                     DECODER_POLICY_V2_R2, decode_v2_dng, apply_exif_orientation)
from render import SAMPLE, distance
import signature_g4 as g

V1 = "G4_Authentic"
NAMES = [REF, V1, v.NAME, "G4_Natural"]
REGIONS = {
    "428601AE": {"shaded_cheek": (.34,.446,.406,.492), "lit_cheek": (.55,.45,.605,.49),
                 "forehead": (.416,.32,.55,.365)},
    "11BC26F1": {"sunlit_wall": (.029,.369,.101,.404)},
    "CE0B0E0C": {"wall": (.204,.205,.317,.265)},
    "556F6109": {"shaded_facade": (.08,.44,.29,.65)},
    "CDC47F4B": {"shaded_facade": (.29,.43,.43,.66)},
    "6B028B79": {"red_bedspread": (.152,.616,.262,.692)},
}


def load_scene(meta):
    key = meta["capture"]
    raw, = [p for p in (ROOT/"diagnostics/extracted").rglob(key+"*/original.dng")
            if "__MACOSX" not in p.parts]
    verify(raw.parent)
    dec = decode_v2_dng(raw, policy=DECODER_POLICY_V2_R2)
    scene = np.ascontiguousarray(apply_exif_orientation(dec.linear_rec2020, ROT[key]))
    assert dec.source_sha256 == meta["sha256"] and meta["gray_gain"] == 1
    assert np.array_equal(scene, np.load(CACHE/(key+".npy"), mmap_mode="r"))
    return scene


def render(scene, bands, lut):
    out = np.empty_like(scene)
    for start in range(0,len(scene),192):
        s = slice(start,start+192)
        out[s] = v.lookup(v.adjusted(scene[s], [b[s] for b in bands]), lut)
    if not np.isfinite(out).all() or out.min() < 0 or out.max() > g.LIMIT+1e-6:
        raise ValueError("invalid linear output")
    return out


def display(key, name, out):
    path = OUT/"renders"/f"{key}_{name}.png"
    if name == v.NAME:
        u8 = np.rint(255*g.v2.srgb_encode_v2(out)).astype("uint8")
        if not cv2.imwrite(str(path), u8[...,::-1], [cv2.IMWRITE_PNG_COMPRESSION,1]):
            raise OSError(path)
    else:
        original = OLD/"renders"/path.name
        if key == "11BC26F1":
            # The archived extra 180-degree turn put the roofline at the bottom.
            upright = cv2.imread(str(original))[::-1,::-1]
            if not cv2.imwrite(str(path), upright, [cv2.IMWRITE_PNG_COMPRESSION,1]):
                raise OSError(path)
            assert np.array_equal(cv2.imread(str(path)), upright)
        else:
            shutil.copyfile(original,path)
            assert hashlib.sha256(original.read_bytes()).digest() == hashlib.sha256(path.read_bytes()).digest()
    bgr = cv2.imread(str(path))
    return bgr[...,::-1]


def run(meta, lut, rows, regions, pairs):
    key = meta["capture"]
    meta["output_orientation"] = ROT[key]
    scene = load_scene(meta)
    bands = g.detail(scene, meta["iso"])
    out = render(scene, bands, lut)
    src = scene[SAMPLE]
    small = [b[SAMPLE] for b in bands]
    direct = v.point(v.adjusted(src, small))
    err = distance(g.v2.oklab_v2(direct),g.v2.oklab_v2(out[SAMPLE]))
    y = src @ g.Y
    mid = (y>=.18)&(y<=.50)
    slope_mask = (y>=.09)&(y<=.36)
    labs = {}
    for name in NAMES:
        encoded = display(key,name,out)
        if name == REF:
            rgb = np.load(CACHE/f"{key}_ref.npy",mmap_mode="r")[SAMPLE]
        elif name == v.NAME:
            rgb = out[SAMPLE]
        else:
            p = g.LOOKS[name]
            rgb = g.lookup(g.adjusted(src,small,p),g.cube(p))
        assert np.array_equal(np.rint(255*g.v2.srgb_encode_v2(rgb)),encoded[SAMPLE])
        peak = encoded.max(axis=-1)
        black, white = int((peak==0).sum()),int((peak==255).sum())
        lab = g.v2.oklab_v2(rgb)
        labs[name] = lab
        ref = labs[REF]
        t = rgb @ g.v2.Y_WEIGHTS_32
        c = np.linalg.norm(lab[...,1:],axis=-1)
        valid = (np.linalg.norm(ref[...,1:],axis=-1)>.025)&(c>.015)
        def hue(a):
            return np.degrees(np.arctan2(a[...,2],a[...,1]))
        turns = (hue(lab)-hue(ref)+180)%360-180
        slope = np.polyfit(np.log2(y[slope_mask]),np.log2(t[slope_mask]),1)[0]
        row = dict(capture=key,profile=name,mid_Y=t[mid].mean(),mid_n=int(mid.sum()),
                   mid_slope=slope,deep_Y=np.median(t[(y>0)&(y<.05)]),
                   shadow_C=c[(y>0)&(y<.10)].mean(), hue_abs_deg=np.abs(turns[valid]).mean(),
                   headroom_pct=100*(1-np.percentile(rgb.max(axis=2),99.9)),
                   mean_dE_OK=distance(lab,ref).mean(),lut_p99_dE_OK=np.percentile(err,99) if name==v.NAME else None,
                   white_pixels=white,black_pixels=black,pixels=peak.size,black_pct=100*black/peak.size)
        if name == v.NAME:
            print(key,"mid",row["mid_Y"],"black %",row["black_pct"],"white",white, flush=True)
            if white or row["black_pct"]>=.15:
                raise ValueError("rail guard failed")
        rows.append(row)
        for label, box in REGIONS[key].items():
            sample = crop(rgb, box)
            sy = crop(y, box)
            regions.append(dict(capture=key,profile=name,region=label,scene_Y=np.median(sy),**describe(sample)))
    for a,b in combinations(NAMES,2):
        pairs.append(dict(capture=key,first=a,second=b,mean_dE_OK=distance(labs[a],labs[b]).mean()))


if __name__ == "__main__":
    assert len(verify_frozen_manifest()) == 8
    (OUT/"renders").mkdir(parents=True,exist_ok=True)
    l = v.cube()
    np.save(OUT/"G4_Authentic_v2_33.npy",l)
    sources = json.loads((OLD/"sources.json").read_text())
    assert [m["capture"] for m in sources] == list(ROT)
    rows,regions,pairs = [],[],[]
    for m in sources:
        run(m,l,rows,regions,pairs)
        save("metrics.csv",rows)
        save("regions.csv",regions)
        save("pairwise.csv",pairs)
    (OUT/"sources.json").write_text(json.dumps(sources,indent=2))
