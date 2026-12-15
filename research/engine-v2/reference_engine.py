"""PureRAW 2.0-r1 numerical reference. RGB arrays are channels-last; reference math is float64."""
from pathlib import Path
import json

import numpy as np

HERE = Path(__file__).resolve().parent
# W3C CSS Color 4 reference D65 primary matrices. XYZ Y of white = 1.
REC_XYZ = np.array([[.6369580483012914, .14461690358620832, .1688809751641721],
                    [.2627002120112671, .6779980715188708, .05930171646986196],
                    [0., .028072693049087428, 1.060985057710791]])
SRGB_XYZ = np.array([[.4123907992659595, .35758433938387796, .1804807884018343],
                     [.21263900587151036, .7151686787677559, .07219231536073371],
                     [.01933081871559185, .11919477979462599, .9505321522496607]])
Y_WEIGHTS = SRGB_XYZ[1]
REC_TO_SRGB = np.linalg.solve(SRGB_XYZ, REC_XYZ)
LMS = np.array([[.4122214708, .5363325363, .0514459929],
                [.2119034982, .6806995451, .1073969566],
                [.0883024619, .2817188376, .6299787005]])
LAB = np.array([[.2104542553, .7936177850, -.0040720468],
                [1.9779984951, -2.4285922050, .4505937099],
                [.0259040371, .7827717662, -.8086757660]])


def profiles():
    return json.loads((HERE / "experimental_profiles.json").read_text(encoding="utf-8"))["profiles"]


def decode(path):
    """Caller verifies CFA, opcode support, orientation and input qualification."""
    import rawpy
    with rawpy.imread(str(path)) as raw:
        wb = np.asarray(raw.camera_whitebalance, dtype=float)
        pattern = raw.raw_pattern
        if pattern is None or pattern.shape != (2, 2):
            raise ValueError("Expected repeating 2x2 Bayer CFA")
        desc = raw.color_desc.decode("ascii")
        if sorted(desc[i] for i in pattern.flat) != list("BGGR"):
            raise ValueError("Expected one blue, two green and one red site")
        # Some three-colour cameras omit G2 WB; LibRaw reuses the green multiplier.
        if wb.ndim != 1 or len(wb) < 3 or not np.all(np.isfinite(wb[:3]) & (wb[:3] > 0)):
            raise ValueError("Missing as-shot white balance")
        data = raw.postprocess(demosaic_algorithm=rawpy.DemosaicAlgorithm.AHD,
            output_color=rawpy.ColorSpace.Rec2020, output_bps=16, gamma=(1., 1.),
            use_camera_wb=True, use_auto_wb=False, user_wb=None, user_flip=0,
            no_auto_scale=False, no_auto_bright=True, adjust_maximum_thr=0.,
            bright=1., highlight_mode=1, half_size=False, four_color_rgb=False,
            fbdd_noise_reduction=rawpy.FBDDNoiseReductionMode.Off,
            median_filter_passes=0, noise_thr=None, exp_shift=None)
    return data.astype(np.float32) / np.float32(65535)


def exposure_scale(measured_y=None, reference_y=.18, ev=0):
    if not np.isfinite(ev) or abs(ev) > 4:
        raise ValueError("EV outside [-4, 4]")
    k = 1.
    if measured_y is not None:
        if not (np.isfinite(measured_y) and measured_y > 0 and 0 < reference_y <= 1):
            raise ValueError("Invalid grey anchor")
        k = reference_y / measured_y
    return k * 2.**ev


def srgb_encode(x):
    x = np.asarray(x, dtype=float)
    if not np.all((0 <= x) & (x <= 1)):
        raise ValueError("Expected gamut-mapped linear display RGB")
    return np.where(x <= .0031308, 12.92*x, 1.055*x**(1/2.4)-.055)


def srgb_decode(x):
    x = np.asarray(x, dtype=float)
    if not np.all((0 <= x) & (x <= 1)):
        raise ValueError("Expected unit sRGB codes")
    return np.where(x <= .04045, x/12.92, ((x+.055)/1.055)**2.4)


def tone(y, grey, slope, toe, shoulder):
    if not (.14 <= grey <= .22 and .85 <= slope <= 1.45 and
            1.05 <= toe <= 1.9 and .6 <= shoulder <= 2.5):
        raise ValueError("Tone parameters outside contract")
    r = np.maximum(0., np.asarray(y, dtype=float)) / .18
    u = np.minimum(r, 1.)**toe
    a = slope/toe
    low = grey*u/(a+(1-a)*u)
    b = grey*slope/((1-grey)*shoulder)
    # expm1 avoids subtracting two nearly equal values near the join.
    high = grey - (1-grey)*np.expm1(-shoulder*np.log1p(b*np.maximum(0., r-1)))
    return np.where(r <= 1., low, high)


def smooth(x, lo, hi):
    t = np.clip((x-lo)/(hi-lo), 0., 1.)
    return t*t*(3-2*t)


def gamut(rgb, y, knee):
    """Reduce excursions along the neutral-to-colour ray at fixed target Y."""
    if not .65 <= knee <= .95:
        raise ValueError("Invalid chroma knee")
    y = np.asarray(y, dtype=float)[..., None]
    d = np.asarray(rgb, dtype=float) - y
    pos = np.maximum(d.max(axis=-1, keepdims=True), 0.)
    neg = np.maximum(-d.min(axis=-1, keepdims=True), 0.)
    q = np.maximum(pos/np.maximum(1-y, 1e-15), neg/np.maximum(y, 1e-15))
    excess = np.maximum(q-knee, 0.)
    mapped = knee+(1-knee)*excess/(excess+1-knee)
    ratio = np.where(q > knee, mapped/np.maximum(q, 1e-15), 1.)
    out = np.where((y <= 0) | (y >= 1), y, y+d*ratio)
    return np.clip(out, 0., 1.)  # roundoff only


def oklab(linear_srgb):
    return np.cbrt(np.asarray(linear_srgb) @ LMS.T) @ LAB.T


def display_linear(scene, p):
    """Input exposure-normalized extended linear sRGB; output linear SDR sRGB."""
    rgb = np.asarray(scene, dtype=float)
    if rgb.shape[-1:] != (3,) or not np.isfinite(rgb).all() or np.any(abs(rgb) > 65536):
        raise ValueError("Invalid scene RGB")
    y = rgb @ (np.asarray(p["mono_weights"]) if p["mono"] else Y_WEIGHTS)
    t = tone(y, **p["tone"])
    if p["mono"]:
        return np.repeat(t[..., None], 3, axis=-1)
    d = (rgb-y[..., None])*(t/np.maximum(y, 1e-12))[..., None]
    proxy = gamut(t[..., None]+d, t, p["knee"])
    lab = oklab(proxy)
    h = np.arctan2(lab[..., 2], lab[..., 1])
    chroma = np.hypot(lab[..., 1], lab[..., 2])
    # Smooth periodic lobes, suppressed near the neutral axis.
    offset = np.zeros_like(t)
    for center, amplitude in zip([30, 60, 110, 145, 255], p["lobes"], strict=True):
        offset += amplitude*np.exp(8*(np.cos(h-np.deg2rad(center))-1))
    gain = p["sat"] + smooth(chroma, .012, .055)*offset
    gain *= 1-p["shadow_fade"]*(1-smooth(t, .005, .07))
    gain *= 1-p["highlight_fade"]*smooth(t, .48, .95)
    return gamut(t[..., None]+(gain[..., None]*d), t, p["knee"])


def render(rec2020, p, scale=1., correction=None):
    if not (np.isfinite(scale) and scale > 0):
        raise ValueError("Invalid exposure scale")
    m = np.eye(3) if correction is None else np.asarray(correction, dtype=float)
    if m.shape != (3, 3) or not np.allclose(m.sum(axis=1), 1., atol=1e-8, rtol=0):
        raise ValueError("Expected neutral-preserving residual matrix")
    scene = (np.asarray(rec2020, dtype=float) @ m.T) @ REC_TO_SRGB.T
    return srgb_encode(display_linear(scene*scale, p))

def fit_pairs(scene_rgb, target_linear, scene_ids, initial):
    """Fit pre-aligned, masked, exposure-anchored Nx3 samples. Caller splits by scene."""
    from copy import deepcopy
    from scipy.optimize import least_squares
    x, target = np.asarray(scene_rgb, dtype=float), np.asarray(target_linear, dtype=float)
    ids = np.asarray(scene_ids)
    if (x.ndim != 2 or x.shape[1] != 3 or x.shape != target.shape or
            ids.shape != (len(x),) or len(x) == 0 or not np.isfinite(x).all()
            or not np.all((target >= 0) & (target <= 1)) or initial["mono"]):
        raise ValueError("Expected finite aligned colour samples and one scene ID per sample")
    p = deepcopy(initial)
    ty = target @ Y_WEIGHTS
    target_lab = oklab(target)
    neutral = np.hypot(target_lab[:, 1], target_lab[:, 2]) < .035
    if neutral.sum() < 16 or np.ptp(np.log2(np.maximum(ty[neutral], .001))) < 3:
        raise ValueError("Need at least 16 low-chroma samples spanning three stops")

    def weights(labels):
        _, index, counts = np.unique(labels, return_inverse=True, return_counts=True)
        return 1/np.sqrt(len(counts)*counts[index])

    def robust(u):
        # Residual whose square is 2*(sqrt(1+u**2)-1).
        return u*np.sqrt(2/(1+np.hypot(1, u)))

    names = ["grey", "slope", "toe", "shoulder"]
    x0 = np.array([p["tone"][key] for key in names])
    w = weights(ids[neutral])
    sy = x[neutral] @ Y_WEIGHTS

    def tone_errors(v):
        est = tone(sy, *v)
        err = np.log2((.005+est)/(.005+ty[neutral]))/.10
        return np.r_[w*robust(err), .03*(v-x0)/[.03, .20, .30, .60]]

    ts = least_squares(tone_errors, x0, bounds=([.14,.85,1.05,.6],[.22,1.45,1.9,2.5]))
    if not ts.success:
        raise RuntimeError(ts.message)
    p["tone"] = dict(zip(names, ts.x.tolist()))
    w = weights(ids)[:, None]
    start = np.r_[p["sat"], p["lobes"]]

    def update(v):
        p["sat"] = float(v[0])
        p["lobes"] = v[1:].tolist()

    def color_errors(v):
        update(v)
        pred = oklab(display_linear(x, p))
        diff = (pred[:, 1:]-target_lab[:, 1:])/.012
        # Adjacent cyclic amplitudes: discourage sharp variations between bands.
        return np.r_[(w*robust(diff)).ravel(), .04*(v-start)/.06,
                     .015*(v[1:]-np.roll(v[1:], 1))/.06]

    cs = least_squares(color_errors, start, bounds=([.85]+[-.08]*5,[1.1]+[.08]*5))
    if not cs.success:
        raise RuntimeError(cs.message)
    update(cs.x)
    return p

def synthetic_dng_check():
    """Exercise the installed decoder on an artificial constant-RGB Bayer step wedge."""
    import tempfile
    import tifffile
    black, white = 64, 4095
    # Express a camera neutral under D65 with a diagonal XYZ-to-camera matrix.
    tags = [(50706, "B", 4, (1,4,0,0), False), (50707, "B", 4, (1,1,0,0), False),
            (50708, "s", 0, "PureRAW synthetic test", False),
            (33421, "H", 2, (2,2), False), (33422, "B", 4, (0,1,1,2), False),
            (50714, "H", 1, black, False), (50717, "I", 1, white, False),
            (50721, "2i", 9, (1052,1000,0,1,0,1,0,1,1,1,0,1,0,1,0,1,918,1000), False),
            (50728, "2I", 3, (1,1,1,1,1,1), False), (50778, "H", 1, 21, False)]
    levels = [128, 256, 512, 1024, 2048]
    mosaic = np.tile(np.repeat(np.array(levels, dtype=np.uint16)+black, 40), (80, 1))
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)/"wedge.dng"
        tifffile.imwrite(path, mosaic, photometric=32803, metadata=None, extratags=tags)
        decoded = decode(path)
    medians = np.array([np.median(decoded[20:60, i*40+10:i*40+30] @ REC_XYZ[1])
                        for i in range(len(levels))])
    ratios = medians[1:]/medians[:-1]
    np.testing.assert_allclose(ratios, 2., atol=.015, rtol=0.)
    return ratios.tolist()


def verify():
    from copy import deepcopy
    v = json.loads((HERE/"test_vectors.json").read_text(encoding="utf-8"))
    looks = profiles()
    neutral = looks["PureRAW Neutral"]
    checks = 0

    def check(value, expected):
        nonlocal checks
        np.testing.assert_allclose(value, expected, atol=v["abs_tol"], rtol=0)
        checks += 1

    for row in v["exposure"]:
        check(exposure_scale(row["measured_y"], row["reference_y"], row["ev"]), row["scale"])
    for row in v["signature_encoded"]:
        check(render(row["rec2020"], looks["PureRAW Signature"]), row["expected"])
    row = v["matrix"]
    check(np.asarray(row["rows"]) @ row["input"], row["expected"])
    for row in v["rec_to_srgb"]:
        check(REC_TO_SRGB @ row["input"], row["expected"])
    for row in v["transfer"]:
        check(srgb_encode(row["linear"]), row["code"])
        check(srgb_decode(row["code"]), row["linear"])
    for row in v["tone"]:
        check(tone(row["input"], **looks[row["name"]]["tone"]), row["expected"])
    for row in v["gamut"]:
        check(gamut(row["rgb"], row["y"], row["k"]), row["expected"])
    for row in v["neutral_display"]:
        check(display_linear(row["scene"], neutral), row["expected"])
    check(display_linear(v["mono"]["scene"], looks["PureRAW Monochrome"]), v["mono"]["expected"])
    # Extreme allowed parameter combinations and one-sided slopes at the grey knot.
    from itertools import product
    grid = np.geomspace(1e-9, 2048., 8192)
    for g, s, toe, h in product([.14,.22], [.85,1.45], [1.05,1.9], [.6,2.5]):
        vals = tone(grid, g, s, toe, h)
        assert np.all(np.diff(vals) >= 0)
        eps = 1e-7
        slopes = np.diff(tone(np.array([.18-eps, .18, .18+eps]), g, s, toe, h))/eps
        np.testing.assert_allclose(slopes, g*s/.18, rtol=2e-6)
    rng = np.random.default_rng(1337)
    scene = rng.uniform(-.5, 8, (8192, 3))
    ramp = np.geomspace(1e-9, 2048, 8192)
    for p in looks.values():
        t = tone(ramp, **p["tone"])
        assert np.all(np.diff(t) > 0)
        check(display_linear(np.repeat(ramp[:, None], 3, axis=1), p), np.repeat(t[:, None], 3, axis=1))
        out = display_linear(scene, p)
        assert np.isfinite(out).all() and np.min(out) >= 0 and np.max(out) <= 1
        w = p["mono_weights"] if p["mono"] else Y_WEIGHTS
        check(out @ Y_WEIGHTS, tone(scene @ w, **p["tone"]))
        # Capture quantization and round-trip errors in the portable bounded output.
        assert np.max(abs(srgb_decode(srgb_encode(out))-out)) < 1e-12

    # Synthetic identifiability smoke test. Fades and gamut knee fixed across data and fit.
    truth = deepcopy(neutral)
    truth["tone"].update(grey=.17, slope=1.19, toe=1.38, shoulder=1.42)
    truth.update(sat=.96, lobes=[-.025,.025,-.02,-.035,-.03])
    def tiles(n):
        data = rng.uniform(.1, 1., (n,3))*np.exp2(rng.uniform(-5, 2, (n,1)))
        data[::3] = np.repeat(data[::3, :1], 3, axis=1)
        return data, display_linear(data, truth)
    train, tgt = tiles(768)
    test, ref = tiles(384)
    fit = fit_pairs(train, tgt, np.repeat(np.arange(6), 128), neutral)
    def error(p):
        return float(np.mean(np.linalg.norm(oklab(display_linear(test, p))-oklab(ref), axis=1)))
    before, after = error(neutral), error(fit)
    assert after < before*.20
    return {"array_comparisons": checks, "random_pixels_per_profile": len(scene),
            "monotone_samples_per_profile": len(ramp), "synthetic_DNG_stop_ratios": synthetic_dng_check(),
            "synthetic_fit_train_tiles": len(train), "synthetic_fit_heldout_tiles": len(test),
            "synthetic_mean_Oklab_distance_before": before, "synthetic_mean_Oklab_distance_after": after}


if __name__ == "__main__":
    print(json.dumps(verify(), indent=2))
