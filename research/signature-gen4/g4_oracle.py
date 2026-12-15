"""Portable synthetic 12 MP reference. Sparse OKLab + encoded RGB, including tile boundaries."""
import numpy as np
from freeze_g4 import ASSETS, PROFILES, develop, g

def compress_highlights(rgb):
    # V0.7.3 post-acuity Rec.2020 luminance shoulder. Preserve hue and the
    # unit slope at the join. The frozen tables and their baking stay unchanged.
    y = rgb @ g.Y
    t = np.maximum(y - .65, 0) / .35
    mapped = .65 + .35 * t / np.sqrt(1 + t*t)
    scale = np.divide(mapped, y, out=np.ones_like(y), where=y > .65)
    out = rgb * scale[..., None]
    return out * (g.DOMAIN / np.maximum(g.DOMAIN, out.max(axis=-1, keepdims=True)))


def fixture():
    y,x=np.ogrid[:3024,:4032]
    gain=np.exp2(((x//126)%16-10).astype("f"))
    # Binary fractions give identical CPU and Swift inputs including bright extensions.
    gain=np.minimum(gain,2)
    texture=((x*17+y*29)%41-20)/512
    rgb=np.stack([.125+((x//37+y//71)%32)/32,
                  .125+((x//93+y//23)%32)/32,
                  .125+((x//63+y//47)%32)/32],axis=-1)
    return ((rgb+texture[...,None])*gain[...,None]).astype("f")


def samples():
    xs=sorted(set(range(0,4032,47))|{4031})
    ys=sorted(set(range(0,3024,43))|{3023}|{y+j for y in range(256,3024,256) for j in [-1,0]})
    return np.ix_(ys,xs)


def main():
    scene=fixture()
    for name in PROFILES:
        lut=np.fromfile(ASSETS/(name+".g4lut"),"<f4").reshape(33,33,33,3)
        result=develop(scene,320,name,lut,pre_lut=compress_highlights)[samples()]
        with (ASSETS/(name+".g4ref")).open("wb") as f:
            g.v2.oklab_v2(result).astype("<f4").tofile(f)
            np.rint(g.v2.srgb_encode_v2(result)*255).astype("uint8").tofile(f)
        print(name,result.shape,flush=True)


if __name__=="__main__":
    main()
