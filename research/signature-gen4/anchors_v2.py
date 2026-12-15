"""Read-only output-referred anchor analysis. Never fit scene exposure from JPEGs."""
import csv
import hashlib
from io import BytesIO
import numpy as np
from PIL import Image, ImageOps, ImageCms
from prepare import ROOT
import signature_g4 as g

OUT = ROOT / "diagnostics/gen4_preview_v2"
# Normalized rectangles on upright frames. Separate materials from overall lighting.
REGIONS = {
    "4482341109": {"lit_cheek": (.72,.49,.80,.59), "shaded_cheek": (.531,.454,.561,.535),
                   "bokeh": (.30,0,.58,.097)},
    "4680905668": {"dark_brick": (.338,.316,.421,.444), "lit_brick": (.427,.665,.49,.737),
                   "red_lamp": (.456,.015,.574,.19), "cyan_lamp": (.635,.257,.706,.373)},
    "5492705556": {"siding": (.568,.32,.602,.432), "sky": (.539,.01,.674,.154),
                   "leaves": (.852,.382,.973,.601)},
    "IMG_20250319_094240": {"terracotta": (.875,.428,.956,.49),
                             "chrome": (.691,.434,.769,.575), "red_dash": (.71,.262,.914,.356)},
}
P3_XYZ = np.array([[.48657095,.26566769,.19821729],[.22897456,.69173852,.07928691],
                   [0,.04511338,1.04394437]])
P3_TO_RGB = np.linalg.solve(g.v2.SRGB_XYZ_64, P3_XYZ).astype("f")


def save(name, rows):
    OUT.mkdir(exist_ok=True, parents=True)
    with (OUT/name).open("w", newline="", encoding="utf8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)


def linear(encoded):
    x = encoded.astype("f")/255
    return np.where(x <= .04045, x/12.92, ((x+.055)/1.055)**2.4)


def crop(im, box):
    h, w = im.shape[:2]
    a,b,c,d = box
    return im[round(h*b):round(h*d), round(w*a):round(w*c)]


def describe(rgb):
    y = rgb @ g.v2.Y_WEIGHTS_32
    lab = g.v2.oklab_v2(rgb)
    a,b = lab[...,1], lab[...,2]
    c = np.hypot(a,b)
    angle = np.degrees(np.arctan2(np.mean(b), np.mean(a))) % 360
    low, med, high, peak = np.percentile(y,[10,50,90,99])
    mid = (y >= .18) & (y <= .50)
    hi = y >= .5
    return dict(n=y.size, p10_Y=low, median_Y=med, p90_Y=high, p99_Y=peak,
                p10_to_p50_ev=np.log2(med/low) if low>0 else None,
                mid_pct=100*mid.mean(), mid_Y=np.median(y[mid]) if mid.any() else None,
                bright_pct=100*hi.mean(), bright_p90_C=np.percentile(c[hi],90) if hi.any() else None,
                median_C=np.median(c), median_C_over_L=np.median(c/np.maximum(.01,lab[...,0])),
                hue_deg=angle, median_a=np.median(a), median_b=np.median(b))


def measure():
    rows = []
    for stem, regions in REGIONS.items():
        source = ROOT/"research/gen4_anchors"/(stem+".jpg")
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        with Image.open(source) as im:
            icc = im.info.get("icc_profile")
            tag = ImageCms.getProfileName(ImageCms.ImageCmsProfile(BytesIO(icc))).strip() if icc else "assumed sRGB"
            # Known files use the sRGB EOTF, including the Display P3 car interior.
            if "srgb" not in tag.lower():
                raise ValueError(tag)
            rgb = linear(np.asarray(ImageOps.exif_transpose(im))[2::5,2::5])
            if "P3" in tag:
                rgb = rgb @ P3_TO_RGB.T  # keep extended RGB until after Oklab conversion
        for name, box in {"frame":(0,0,1,1), **regions}.items():
            row = describe(crop(rgb, box))
            rows.append(dict(anchor=stem, region=name, profile=tag, sha256=digest, **row))
            print(stem, name, *(f"{k}={v:.4f}" for k,v in row.items()
                  if v is not None and k in ["median_Y","p10_to_p50_ev","mid_pct","mid_Y",
                                              "bright_p90_C","median_C","hue_deg"]))
    save("anchors.csv",rows)


if __name__ == "__main__":
    measure()
