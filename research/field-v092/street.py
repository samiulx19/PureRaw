"""Bake the G5 Street transform. Scene-linear Rec.2020 D65 to linear sRGB."""
from pathlib import Path
import hashlib
import sys

import numpy as np
from scipy.interpolate import PchipInterpolator

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "research/signature-gen4"))
import signature_g4 as g
from authentic_v2 import lookup

PATH = ROOT / "Core/G5Assets/G5_Street.g5lut"
# Shape-preserving spline. Keep contrast across diffuse surfaces and leave
# room above reference white for sunlit surfaces and coloured highlights.
TONE = PchipInterpolator(
    [0, .003, .010, .020, .050, .090, .18, .36, .50, .72, 1, 1.5, 2, 4],
    [0, .0017, .0054, .0105, .032, .076, .204, .399, .499, .598, .689, .781, .844, .967])


def point(scene):
    y = scene @ g.Y
    t = TONE(y).astype("f")
    lab = g.v2.oklab_v2(scene @ g.v2.REC_TO_SRGB_32.T)
    light, a, b = np.moveaxis(lab, -1, 0)
    rel = np.hypot(a, b) / np.maximum(light, .03)
    hue = np.degrees(np.arctan2(b, a))
    # Gate hue decisions on chroma. A warm-hue guard protects low-chroma
    # complexions without requiring a face mask or affecting neutral whites.
    visible = g.ramp(rel, .012, .083) * (1 - g.ramp(t, .68, .96))
    warm = g.sector(hue, 48, 29) * (1 - g.ramp(rel, .16, .28))
    red = g.sector(hue, 26, 23) * (1 - warm)
    green = g.sector(hue, 132, 25)
    blue = g.sector(hue, 247, 27)
    # Express dye density as an offset to log odds, preserving both endpoints.
    density = visible * (.40 * red + .33 * green + .41 * blue)
    t /= 1 + (1 - t/g.LIMIT) * np.expm1(np.log(2.) * density)
    turn = np.radians(visible * (5 * green + 2 * red - 2 * warm +
                                3 * blue * np.tanh((252 - hue % 360)/18)))
    gain = 1 + visible * (.25 - .15 * warm + .085 * red + .11 * blue + .02 * green)
    gain *= (.76 + .24 * g.ramp(y, .001, .031)) * (1 - .24 * g.ramp(t, .70, .97))
    cs, sn = np.cos(turn), np.sin(turn)
    moved = np.stack((light, (a*cs-b*sn)*gain, (a*sn+b*cs)*gain), axis=-1)
    lms = moved @ g.INV_LAB.T
    rgb = (lms*lms*lms) @ g.INV_LMS.T
    raw = rgb @ g.v2.Y_WEIGHTS_32
    delta = (rgb-raw[..., None]) * (t/np.maximum(raw, .00001))[..., None]
    return g.LIMIT * g.v2.gamut_v2((t[..., None]+delta)/g.LIMIT, t/g.LIMIT, .86)


def cube():
    axis = np.expm1(np.linspace(0, np.log1p(256), 33, dtype="f")) / 64
    return point(np.stack(np.meshgrid(axis, axis, axis, indexing="ij"), axis=-1)).astype("<f4")


def trim_ev(baseline, mean_y):
    """Mirror StreetExposure.trimEV before recipe EV, for decoded DNGs only."""
    if not np.isfinite([baseline, mean_y]).all() or baseline <= .20 or mean_y <= .24:
        return 0.
    return -min(1.10, baseline - .20, .76 * np.log2(mean_y / .24))


def check(table):
    assert table.shape == (33, 33, 33, 3) and table.dtype == "<f4"
    assert np.isfinite(table).all() and table.min() >= 0 and table.max() <= 1
    ramp = np.linspace(0, 4, 4097, dtype="f")[:, None] * np.ones(3, "f")
    neutral = lookup(ramp, table)
    assert np.all(neutral[0] == 0) and np.all(np.diff(neutral, axis=0) > 0)
    assert np.max(np.ptp(neutral, axis=-1)) < 1e-5
    assert .20 < neutral[184, 1] < .22
    assert neutral[-1, 1] - neutral[2048, 1] > .10


if __name__ == "__main__":
    lut = cube()
    check(lut)
    if "--write" in sys.argv:
        PATH.write_bytes(lut.tobytes())
    saved = np.fromfile(PATH, "<f4").reshape(lut.shape)
    check(saved)
    np.testing.assert_allclose(saved, lut, atol=2e-6, rtol=0)
    print(hashlib.sha256(PATH.read_bytes()).hexdigest())
