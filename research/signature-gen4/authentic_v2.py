"""Prototype 02. Pure functions for shaped LUT baking and pre-LUT detail."""
import numpy as np
import signature_g4 as g

NAME = "G4_Authentic_v2"
LOOK = g.Look(gray=.245, slope=1.59, toe=1.20, shoulder=1.70, shadow_fade=.32,
              green_turn=8, red_boost=.15, saturation=1.08, density_ev=.27,
              warmth=.0018, medium=.29, fine=.042)


def fade(y, warm):
    """Protect warm hues even in low light. No shadow fade above 6% scene Y."""
    return 1-LOOK.shadow_fade*(1-g.ramp(y, 0, .06))*(1-.85*warm)


def point(scene):
    y = scene @ g.Y
    t = g.tone(y, LOOK)
    lab = g.v2.oklab_v2(scene @ g.v2.REC_TO_SRGB_32.T)
    light, a, b = np.moveaxis(lab, -1, 0)
    h = np.degrees(np.arctan2(b, a))
    rel = np.hypot(a,b) / np.maximum(light, .03)
    # Hue is undefined on the neutral axis. Never let roundoff pick a skin tint.
    warm = g.sector(h, 45, 30)*g.ramp(rel,.008,.046)
    skin = warm * (1-g.ramp(rel, .16, .285))
    # Protect near-neutrals. Allow color in diffuse highlights, then taper for speculars.
    visible = g.ramp(rel, .025, .11) * (1-g.ramp(t, .64, .955))
    leaf = g.sector(h, 124, 22)*visible
    sky = g.sector(h, 248, 23)*visible
    red = g.sector(h, 33, 21)*visible*(1-skin)
    # Pull gently toward anchor hue families, keeping local hue order continuous.
    def pull(target):
        return np.tanh(((target-h+180) % 360-180)/18)
    turn = (LOOK.green_turn*leaf*pull(137) + 5*sky*pull(251)
            + 4*red*pull(37) + 3*skin*visible*pull(37))
    gain = fade(y, warm)*(1 + (LOOK.saturation-1)*visible*(1-skin)
                           + LOOK.red_boost*red + .085*sky - .055*leaf
                           + .145*skin*visible*g.ramp(y, .008, .06))
    gain *= 1-.33*g.ramp(t, .65, .975)
    density = LOOK.density_ev*(.92*leaf + .86*red + .78*sky)
    t = t/(1+(1-t/g.LIMIT)*np.expm1(.69314718*density))
    tint = LOOK.warmth*g.ramp(t,.2,.72)*(1-g.ramp(t,.79,.99))*(1-.8*skin)
    cs, sn = np.cos(np.radians(turn)), np.sin(np.radians(turn))
    moved = np.stack((light, (a*cs-b*sn)*gain+.36*tint, (a*sn+b*cs)*gain+tint), axis=-1)
    lms = moved @ g.INV_LAB.T
    rgb = (lms*lms*lms) @ g.INV_LMS.T
    raw = rgb @ g.v2.Y_WEIGHTS_32
    delta = (rgb-raw[...,None])*(t/np.maximum(raw, .00001))[...,None]
    return g.LIMIT*g.v2.gamut_v2((t[...,None]+delta)/g.LIMIT, t/g.LIMIT, .84)


def cube():
    grid = np.expm1(np.linspace(0, np.log1p(g.SHAPE*g.DOMAIN), 33, dtype="f"))/g.SHAPE
    return point(np.stack(np.meshgrid(grid, grid, grid, indexing="ij"), axis=-1))


def lookup(scene, lut):
    """Tetrahedral interpolation follows the gray diagonal through each LUT cell."""
    if np.min(scene)<0 or np.max(scene)>g.DOMAIN:
        raise ValueError("outside LUT domain")
    uvw = np.log1p(scene*g.SHAPE)*np.float32(32/np.log1p(g.SHAPE*g.DOMAIN))
    base = np.minimum(uvw.astype(np.int32),31)
    f = uvw-base.astype("f")
    # Flatten the R,G,B cube. The simplex path advances the largest fraction first.
    stride = np.array([1089,33,1],dtype=np.int32)
    start = base @ stride
    order = np.argsort(-f,axis=-1,kind="stable")
    first,second,last = np.moveaxis(np.take_along_axis(f,order,axis=-1),-1,0)
    table = lut.reshape(-1,3)
    end = start+1123
    return (table[start]*(1-first)[...,None] +
            table[start+stride[order[...,0]]]*(first-second)[...,None] +
            table[end-stride[order[...,2]]]*(second-last)[...,None] +
            table[end]*last[...,None])


def adjusted(tile, bands):
    y = tile @ g.Y
    mid, fine, low, high = bands
    window = g.ramp(y,.065,.18)*(1-g.ramp(y,.50,.78))
    # Boost only medium spatial frequencies. Keep the v1 edge, ISO and extrema gates.
    return g.adjusted(tile, (mid*(1+.55*window), fine, low, high), LOOK)
