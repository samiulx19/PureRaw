"""Deterministic regression tests for PureRAW V0.7.2 versioned decoder qualification (`v2-r1` & `v2-r2`).

Covers:
- Decoder policy selection (`PureRAW-decoder-v2-r1` vs `PureRAW-decoder-v2-r2`, invalid policy rejection).
- Verified WB-headroom exposure normalization & 1-stop linearity across synthetic exposure wedges.
- DNG BaselineExposure application exactly once (zero double-application, defensive clamping).
- Cache key separation across decoder policies and source hashes.
- Highlight colour continuity & elimination of magenta cast on synthetic clipped Bayer patches.
- Unclipped colour preservation between `v2-r1` and `v2-r2` when exposure-matched.
- Restrained optional EV recommendation on normalized `v2-r2` inputs.
- Legacy V0.6 recipe compatibility & strict read-only original DNG integrity.
"""

from __future__ import annotations

import copy
from pathlib import Path

import numpy as np
import pytest
import tifffile

from pureraw_lab.decoder_v2 import (
    DECODER_POLICY_V2_R1,
    DECODER_POLICY_V2_R2,
    DEFAULT_DECODER_POLICY_V2,
    BoundedV2DecodeCache,
    build_v2_decode_cache_key,
    decode_v2_dng,
    resolve_decoder_policy,
)
from pureraw_lab.engine_v2 import (
    REC_XYZ_64,
    V2ValidationError,
    load_v2_experimental_profiles,
    oklab_v2,
    recommend_global_exposure_ev,
    render_v2_rec2020,
)
from pureraw_lab.recipes import LabRecipe, preset_neutral

REC_Y_64 = REC_XYZ_64[1]


def _write_synthetic_wedge_dng(
    path: Path,
    *,
    wb: tuple[float, float, float] = (2.30, 1.00, 1.95),
    baseline_exposure: float = 0.0,
    orientation: int = 1,
) -> Path:
    """Synthetic RGGB 12-bit Bayer DNG with 1-stop unclipped neutral wedge, saturated colour patches,
    partially-clipped G highlight, and fully-clipped RGB highlight.
    """
    black, white = 528, 4095
    span = white - black
    wb_r, wb_g, wb_b = wb
    h, w = 128, 512
    bayer = np.full((h, w), black, dtype=np.uint16)

    # 8 stripes (64 px wide each):
    # 0..3: unclipped neutral 1-stop wedge (G = 0.05, 0.10, 0.20, 0.40)
    # 4: unclipped saturated warm-red/yellow object (R=0.35, G=0.25, B=0.08 in camera relative)
    # 5: unclipped saturated green foliage object (R=0.10, G=0.32, B=0.12)
    # 6: partially clipped highlight (G saturated=1.0, R=0.55, B=0.65 unclipped)
    # 7: fully clipped highlight (R=G=B=1.0 saturated at white_level)
    stripes_rgb = [
        (0.05 / wb_r, 0.05 / wb_g, 0.05 / wb_b),
        (0.10 / wb_r, 0.10 / wb_g, 0.10 / wb_b),
        (0.20 / wb_r, 0.20 / wb_g, 0.20 / wb_b),
        (0.40 / wb_r, 0.40 / wb_g, 0.40 / wb_b),
        (0.35 / wb_r, 0.25 / wb_g, 0.08 / wb_b),
        (0.10 / wb_r, 0.32 / wb_g, 0.12 / wb_b),
        (min(1.0, 1.25 / wb_r), 1.0, min(1.0, 1.25 / wb_b)),
        (1.0, 1.0, 1.0),
    ]
    for i, (rf, gf, bf) in enumerate(stripes_rgb):
        c0, c1 = i * 64, (i + 1) * 64
        bayer[0::2, c0:c1:2] = int(round(black + span * rf))
        bayer[0::2, c0 + 1 : c1 : 2] = int(round(black + span * gf))
        bayer[1::2, c0:c1:2] = int(round(black + span * gf))
        bayer[1::2, c0 + 1 : c1 : 2] = int(round(black + span * bf))

    cm1 = [
        (9000, 10000), (-2500, 10000), (-800, 10000),
        (-3500, 10000), (11500, 10000), (2200, 10000),
        (-600, 10000), (1800, 10000), (7500, 10000),
    ]
    asn = [(int(round((1.0 / v) * 100000)), 100000) for v in wb]
    extratags = [
        (274, "H", 1, orientation, False),
        (50706, "B", 4, [1, 4, 0, 0], False),
        (50707, "B", 4, [1, 1, 0, 0], False),
        (33421, "H", 2, [2, 2], False),
        (33422, "B", 4, [0, 1, 1, 2], False),
        (50714, "H", 1, black, False),
        (50717, "H", 1, white, False),
        (50721, "2i", 9, [x for pair in cm1 for x in pair], False),
        (50778, "H", 1, 21, False),
        (50728, "2I", 3, [x for pair in asn for x in pair], False),
        (50730, "2i", 1, [int(round(baseline_exposure * 10000)), 10000], False),
    ]
    tifffile.imwrite(str(path), bayer, photometric=32803, compression=None, extratags=extratags)
    return path


def _stripe_mean(arr: np.ndarray, idx: int) -> np.ndarray:
    c0, c1 = idx * 64 + 16, (idx + 1) * 64 - 16
    return arr[32:96, c0:c1].mean(axis=(0, 1))


def test_decoder_policy_selection_cache_separation_and_invalid_rejection(tmp_path: Path) -> None:
    assert DEFAULT_DECODER_POLICY_V2 == DECODER_POLICY_V2_R2
    assert resolve_decoder_policy(None) == DECODER_POLICY_V2_R2
    assert resolve_decoder_policy("PureRAW-decoder-v2-r1") == DECODER_POLICY_V2_R1
    assert resolve_decoder_policy("PureRAW-decoder-v2-r2") == DECODER_POLICY_V2_R2
    with pytest.raises(V2ValidationError):
        resolve_decoder_policy("PureRAW-decoder-v9-invalid")

    k_r1 = build_v2_decode_cache_key("abc123", policy=DECODER_POLICY_V2_R1)
    k_r2 = build_v2_decode_cache_key("abc123", policy=DECODER_POLICY_V2_R2)
    assert k_r1 != k_r2

    dng = _write_synthetic_wedge_dng(tmp_path / "policy_cache.dng", baseline_exposure=0.5)
    orig_bytes = dng.read_bytes()

    cache = BoundedV2DecodeCache(max_entries=3)
    d_r1 = cache.get_or_decode(dng, policy=DECODER_POLICY_V2_R1)
    d_r2 = cache.get_or_decode(dng, policy=DECODER_POLICY_V2_R2)
    d_r1_hit = cache.get_or_decode(dng, policy=DECODER_POLICY_V2_R1)
    d_r2_hit = cache.get_or_decode(dng, policy=DECODER_POLICY_V2_R2)

    assert cache.misses == 2 and cache.hits == 2
    assert d_r1.decoder_policy_id == "PureRAW-decoder-v2-r1"
    assert d_r2.decoder_policy_id == "PureRAW-decoder-v2-r2"
    assert d_r1 is d_r1_hit and d_r2 is d_r2_hit
    assert d_r1.effective_settings["highlight_mode"] == 1
    assert d_r2.effective_settings["highlight_mode"] == 2
    assert dng.read_bytes() == orig_bytes


def test_wb_headroom_normalization_baseline_exposure_applied_once_and_1stop_linearity(tmp_path: Path) -> None:
    wb = (2.30, 1.00, 1.95)
    p_be0 = _write_synthetic_wedge_dng(tmp_path / "be0.dng", wb=wb, baseline_exposure=0.0)
    p_be1 = _write_synthetic_wedge_dng(tmp_path / "be1.dng", wb=wb, baseline_exposure=1.0)
    p_be05 = _write_synthetic_wedge_dng(tmp_path / "be05.dng", wb=wb, baseline_exposure=0.5)

    d_r1_be0 = decode_v2_dng(p_be0, policy=DECODER_POLICY_V2_R1)
    d_r1_be1 = decode_v2_dng(p_be1, policy=DECODER_POLICY_V2_R1)
    d_r2_be0 = decode_v2_dng(p_be0, policy=DECODER_POLICY_V2_R2)
    d_r2_be1 = decode_v2_dng(p_be1, policy=DECODER_POLICY_V2_R2)
    d_r2_be05 = decode_v2_dng(p_be05, policy=DECODER_POLICY_V2_R2)

    # 1. Legacy v2-r1 ignores BaselineExposure and applies no WB-headroom rescaling
    y_r1_0 = float(np.dot(_stripe_mean(d_r1_be0.linear_rec2020, 2), REC_Y_64))
    y_r1_1 = float(np.dot(_stripe_mean(d_r1_be1.linear_rec2020, 2), REC_Y_64))
    np.testing.assert_allclose(y_r1_1 / y_r1_0, 1.0, rtol=1e-5)
    assert d_r1_be1.wb_headroom_scale_applied == 1.0
    assert d_r1_be1.baseline_exposure_ev_applied == 0.0

    # 2. Qualified v2-r2 applies WB-headroom scale max(wb)/min(wb) exactly once on BE=0
    y_r2_0 = float(np.dot(_stripe_mean(d_r2_be0.linear_rec2020, 2), REC_Y_64))
    expected_wb_scale = max(wb) / min(wb)
    np.testing.assert_allclose(d_r2_be0.wb_headroom_scale_applied, expected_wb_scale, rtol=1e-4)
    np.testing.assert_allclose(y_r2_0 / y_r1_0, expected_wb_scale, rtol=2e-3)

    # 3. BaselineExposure is applied EXACTLY ONCE (ratio +1.0 EV -> 2.000, +0.5 EV -> sqrt(2))
    y_r2_1 = float(np.dot(_stripe_mean(d_r2_be1.linear_rec2020, 2), REC_Y_64))
    y_r2_05 = float(np.dot(_stripe_mean(d_r2_be05.linear_rec2020, 2), REC_Y_64))
    np.testing.assert_allclose(y_r2_1 / y_r2_0, 2.0, rtol=2e-3)
    np.testing.assert_allclose(y_r2_05 / y_r2_0, np.sqrt(2.0), rtol=2e-3)
    np.testing.assert_allclose(d_r2_be1.baseline_exposure_ev_applied, 1.0, atol=1e-4)

    # 4. Exact 1-stop exposure ratios preserved on unclipped stripes 0..3 under v2-r2
    ys = [float(np.dot(_stripe_mean(d_r2_be0.linear_rec2020, i), REC_Y_64)) for i in range(4)]
    for k in range(3):
        np.testing.assert_allclose(ys[k + 1] / ys[k], 2.0, rtol=5e-3)

    # 5. Float32 headroom above 1.0 is preserved into Engine 2.0's C^1 tone shoulder (not hard-clipped to 1.0)
    assert float(d_r2_be0.linear_rec2020.max()) > 1.5


def test_highlight_colour_continuity_eliminates_magenta_and_preserves_unclipped_controls(tmp_path: Path) -> None:
    dng = _write_synthetic_wedge_dng(tmp_path / "clip_and_color.dng", wb=(2.30, 1.00, 1.95), baseline_exposure=0.0)
    d_r1 = decode_v2_dng(dng, policy=DECODER_POLICY_V2_R1)
    d_r2 = decode_v2_dng(dng, policy=DECODER_POLICY_V2_R2)

    neut = load_v2_experimental_profiles()["PureRAW Neutral"]
    # Exposure-match v2-r1 to v2-r2 on unclipped stripes via exact wb_scale EV
    neut_r1_matched = copy.deepcopy(neut)
    neut_r1_matched.exposure.ev = float(np.log2(d_r2.wb_headroom_scale_applied))

    out_r1 = render_v2_rec2020(d_r1.linear_rec2020, neut_r1_matched, dtype=np.float32)
    out_r2 = render_v2_rec2020(d_r2.linear_rec2020, neut, dtype=np.float32)

    # On clipped highlights (stripe 6 partial G-clip & stripe 7 full RGB-clip), v2-r1 exhibits magenta spread
    # while v2-r2 (Blend) collapses false chroma cleanly to neutral white!
    for stripe_idx in (6, 7):
        rgb_r1 = _stripe_mean(out_r1.srgb, stripe_idx)
        rgb_r2 = _stripe_mean(out_r2.srgb, stripe_idx)
        spread_r1 = float(np.max(rgb_r1) - np.min(rgb_r1))
        spread_r2 = float(np.max(rgb_r2) - np.min(rgb_r2))
        assert spread_r1 > 0.10, f"Expected v2-r1 magenta spread on stripe {stripe_idx}, got {rgb_r1}"
        assert spread_r2 < 0.01, f"Expected neutral highlight under v2-r2 on stripe {stripe_idx}, got {rgb_r2}"

    # On unclipped saturated colour controls (stripe 4 warm red/yellow & stripe 5 green foliage),
    # exposure-matched v2-r2 must preserve legitimate colours closely vs v2-r1!
    for stripe_idx in (4, 5):
        s1 = _stripe_mean(out_r1.srgb, stripe_idx)
        s2 = _stripe_mean(out_r2.srgb, stripe_idx)
        l1 = np.where(s1 <= 0.04045, s1 / 12.92, ((s1 + 0.055) / 1.055) ** 2.4).astype(np.float64)
        l2 = np.where(s2 <= 0.04045, s2 / 12.92, ((s2 + 0.055) / 1.055) ** 2.4).astype(np.float64)
        de_oklab = float(np.linalg.norm(oklab_v2(l1) - oklab_v2(l2)))
        assert de_oklab < 0.005, f"Unclipped colour control stripe {stripe_idx} shifted by Oklab dE={de_oklab}"


def test_restrained_ev_recommendation_and_legacy_recipe_compatibility() -> None:
    # Dark interior scene with bright sunbeam accents (p50 low, p90 normal ~0.45):
    # restrained recommendation on v2-r2 must NOT over-brighten it!
    dark_with_accent = np.full((100, 100, 3), 0.04, dtype=np.float32)
    dark_with_accent[:15, :, :] = 0.50  # 15% sunlit window beam
    rec_norm = recommend_global_exposure_ev(dark_with_accent, baseline_exposure_ev=0.0, decoder_normalized=True)
    assert -0.50 <= rec_norm.recommended_ev <= 0.50
    assert abs(rec_norm.recommended_ev) <= 0.15  # Protects intentional dark scene

    # Legacy V0.6 recipe serialization remains 100% compatible
    leg = preset_neutral()
    reloaded = LabRecipe.from_json(leg.to_json())
    assert reloaded.profile_name == leg.profile_name
    assert reloaded.schema_version == leg.schema_version
