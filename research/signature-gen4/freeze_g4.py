"""G4 release. Verify private shoulder targets before writing portable float tables."""
import hashlib
import json
import numpy as np
import cv2
from prepare import CACHE, ROOT, verify_frozen_manifest
from render import SAMPLE
import authentic_v2 as v
import signature_g4 as g

PROFILES = {"Natural":g.LOOKS["G4_Natural"],"Authentic":v.LOOK,"Cinema":g.LOOKS["G4_Cinema"]}
ASSETS = ROOT/"Core/G4Assets"


def shoulder():
    lut = v.cube()
    q = np.expm1(np.linspace(0,np.log1p(g.SHAPE*g.DOMAIN),33,dtype="f"))/g.SHAPE
    # Minimum corner of every cell touching this vertex. Protect the entire
    # 0..35% range even at the spatial pass's maximum +0.09 stop adjustment.
    low = np.stack(np.meshgrid(*([np.r_[0,q[:-1]]]*3),indexing="ij"),-1)@g.Y
    gate = g.ramp(low,.374,.46)
    m = lut.max(-1)
    d = np.maximum(m-.89,0)
    scale = 1-gate*d*d/((.024+d)*np.maximum(m,1e-6))
    return lut*scale[...,None]


def develop(scene,iso,name,lut, *, pre_lut=None):
    bands = g.detail(scene,iso)
    result = np.empty_like(scene)
    for start in range(0,len(scene),160):
        s = slice(start,start+160)
        patch = [b[s] for b in bands]
        x = v.adjusted(scene[s],patch) if name=="Authentic" else g.adjusted(scene[s],patch,PROFILES[name])
        result[s] = v.lookup(x if pre_lut is None else pre_lut(x),lut)
    return result


def verify(lut):
    dest = ROOT/"diagnostics/gen4_preview_v21"
    dest.mkdir(exist_ok=True)
    rows = []
    for key in ["556F6109","11BC26F1"]:
        scene = np.load(CACHE/(key+".npy"),mmap_mode="r")
        meta = json.loads((CACHE/(key+".json")).read_text())
        result = develop(scene,meta["iso"],"Authentic",lut)
        peak = result[SAMPLE].max(-1)
        room = float(100*(1-np.percentile(peak,99.9)))
        encoded = np.rint(g.v2.srgb_encode_v2(result)*255).astype("uint8")
        path = ROOT/"diagnostics/gen4_preview_v2/renders"/(key+"_G4_Authentic_v2.png")
        ref = cv2.imread(str(path))[...,::-1]
        mask = scene@g.Y <= .35
        assert np.array_equal(ref[mask],encoded[mask])
        black = float(100*np.mean(encoded.max(-1)==0))
        print(key,room,black,flush=True)
        assert 10<=room<=12 and encoded.max()<255 and black<.15
        if not cv2.imwrite(str(dest/(key+".png")),encoded[...,::-1],[cv2.IMWRITE_PNG_COMPRESSION,1]):
            raise OSError(key)
        rows.append(dict(capture=key,room=room,black=black,unchanged=int(mask.sum())))
    (dest/"verification.json").write_text(json.dumps(rows,indent=2))


if __name__=="__main__":
    assert len(verify_frozen_manifest())==8
    lut=shoulder()
    verify(lut)
    ASSETS.mkdir(exist_ok=True)
    hashes={}
    for name,p in PROFILES.items():
        a=lut if name=="Authentic" else g.cube(p)
        data=a.astype("<f4").tobytes()
        (ASSETS/(name+".g4lut")).write_bytes(data)
        hashes[name]=hashlib.sha256(data).hexdigest()
    print(hashes)
    (ROOT/"research/signature-gen4/frozen.json").write_text(json.dumps(hashes,indent=2)+"\n")
