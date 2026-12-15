"""Lab-only Signature G4. Scene-linear Rec.2020 D65 in, display-linear sRGB out."""
from dataclasses import dataclass
from pathlib import Path
import sys
import cv2
import numpy as np
from scipy.ndimage import map_coordinates

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lab"))
from pureraw_lab import engine_v2 as v2

Y = v2.REC_XYZ_64[1].astype("f")
INV_LAB = np.linalg.inv(v2.LAB_64).astype("f")
INV_LMS = np.linalg.inv(v2.LMS_64).astype("f")
LIMIT = 0.992  # reserve one sRGB code even after rounding
GRAY = 0.18


@dataclass(frozen=True)
class Look:
    gray: float
    slope: float
    toe: float
    shoulder: float
    shadow_fade: float
    green_turn: float
    red_boost: float
    saturation: float
    density_ev: float
    warmth: float
    medium: float
    fine: float


LOOKS = {
    "G4_Natural":   Look(.212, 1.36, 1.08, 1.55, .32,  6, .09, 1.03, .10, .000, .12, .022),
    "G4_Authentic": Look(.198, 1.72, 1.39, 1.80, .54, 15, .28, 1.17, .34, .001, .29, .042),
    "G4_Cinema":    Look(.158, 1.48, 1.01,  .85, .44,  9, .19,  .91, .24, .022, .16, .014),
}


def ramp(x, a, b):
    q = np.clip((x-a)/(b-a), 0, 1)
    return q*q*(3-2*q)


def tone(y, p):
    """Matched value and derivative at middle gray. Logarithmic exposure above gray."""
    r = y / GRAY
    u = np.minimum(r, 1)**p.toe
    a = p.slope / p.toe
    low = p.gray * u / (a + (1-a)*u)
    span = LIMIT - p.gray
    k = p.gray * p.slope / (span * p.shoulder)
    log_light = np.log1p(k * np.maximum(r-1, 0))
    high = p.gray - span * np.expm1(-p.shoulder * log_light)
    return np.where(r <= 1, low, high)


def sector(hue, center, width):
    return np.exp(-.5 * (((hue-center+180) % 360-180)/width)**2)


def point(scene, p):
    """Stateless color transform. No neighborhood or frame statistics."""
    y = scene @ Y
    lab = v2.oklab_v2(scene @ v2.REC_TO_SRGB_32.T)
    light, a, b = np.moveaxis(lab, -1, 0)
    h = np.degrees(np.arctan2(b, a))
    c = np.hypot(a, b)
    rel = c / np.maximum(light, .03)
    t = tone(y, p)
    # Low/moderate chroma warm hues get a broad skin guard, independent of face detection.
    skin = sector(h, 52, 24) * (1-ramp(rel, .19, .37))
    mask = ramp(rel, .025, .12) * (1-ramp(t, .55, .94)) * (1-skin)
    leaf = sector(h, 126, 23) * mask
    brick = sector(h, 26, 22) * mask
    theta = np.deg2rad(p.green_turn*leaf - 4*brick)
    fade = 1 - p.shadow_fade*(1-ramp(y, 0, .10))
    gain = fade * (1+(p.saturation-1)*mask + p.red_boost*brick - .10*leaf)
    gain *= 1-.38*ramp(t, .55, .96)
    # Odds-domain density fixes both endpoints and keeps texture in saturated materials.
    t /= 1 + (1-t/LIMIT)*np.expm1(.69314718*p.density_ev*(leaf+.9*brick))
    warm = p.warmth * ramp(t, .20, .72) * (1-ramp(t, .79, .99)) * (1-.8*skin)
    cs, sn = np.cos(theta), np.sin(theta)
    lab[..., 1], lab[..., 2] = (a*cs-b*sn)*gain + .36*warm, (a*sn+b*cs)*gain + warm
    lms = lab @ INV_LAB.T
    rgb = (lms*lms*lms) @ INV_LMS.T
    raw = rgb @ v2.Y_WEIGHTS_32
    delta = (rgb-raw[..., None]) * (t/np.maximum(raw, .00001))[..., None]
    # Compress toward neutral before any encoding. No channel-wise hard white cut.
    return LIMIT * v2.gamut_v2((t[..., None]+delta)/LIMIT, t/LIMIT, .84)


def guided(x, radius, eps):
    def box(z):
        return cv2.blur(z, (2*radius+1,)*2, borderType=cv2.BORDER_REFLECT_101)
    mean = box(x)
    var = np.maximum(box(x*x)-mean*mean, 0)
    weight = var/(var+eps)
    return box(weight)*x + box((1-weight)*mean)


def detail(scene, iso):
    """Shared log-luma bands with a local-extrema limiter and an ISO gate."""
    y = scene @ Y
    x = np.log2(y + .002)
    radius = max(3, round(14 * max(y.shape)/4032))
    near = guided(x, 2, .045**2)
    wide = guided(x, radius, .22**2)
    lo, hi = cv2.erode(x, None), cv2.dilate(x, None)
    gate = ramp(y, .008, .065)*(1-ramp(y, .48, 1.4))*(1-ramp(hi-lo, .38, 1.15))
    gate *= np.float32(min(1, (160/max(iso, 1))**.5))
    return (near-wide)*gate, (x-near)*gate, lo-x, hi-x


def adjusted(tile, bands, p):
    mid, fine, low, high = bands
    stops = .09*np.tanh((p.medium*mid+p.fine*fine)/.09)
    return tile*np.exp2(np.clip(stops, low, high))[..., None]


def render(scene, bands, p):
    output = np.empty_like(scene)
    for start in range(0, len(scene), 128):
        s = slice(start, start+128)
        output[s] = point(adjusted(scene[s], [b[s] for b in bands], p), p)
    return output


# 33^3 LUT feasibility test. Texture axes R,G,B in that order, values linear sRGB.
DOMAIN = 4.0
SHAPE = 64.0


def cube(p):
    grid = np.expm1(np.linspace(0, np.log1p(SHAPE*DOMAIN), 33, dtype="f"))/SHAPE
    return point(np.stack(np.meshgrid(grid, grid, grid, indexing="ij"), axis=-1), p)


def lookup(scene, lut):
    if np.min(scene) < 0 or np.max(scene) > DOMAIN:
        raise ValueError("outside LUT domain, use analytic transform")
    coords = np.log1p(scene*SHAPE) * np.float32(32/np.log1p(SHAPE*DOMAIN))
    return np.stack([map_coordinates(channel, np.moveaxis(coords, -1, 0), order=1, mode="nearest")
                     for channel in np.moveaxis(lut, -1, 0)], axis=-1)
