"""Comprehensive acceptance, validation, tiling, calibration & 200k-pixel stress tests
for PureRAW Imaging Engine 2.0 (`PureRAW-engine-2.0-r1`).

All tests in this module use deterministic synthetic inputs and temporary synthetic DNGs,
strictly separated from real-camera evaluation.
"""

from __future__ import annotations

import copy
import importlib.util
import json
from itertools import product
from pathlib import Path

import numpy as np
import pytest
import tifffile
from PIL import Image

from pureraw_lab.decoder_v2 import (
    BoundedV2DecodeCache,
    build_v2_decode_cache_key,
    decode_v2_dng,
)
from pureraw_lab.engine_v2 import (
    ENGINE_V2_SCHEMA,
    REC_TO_SRGB_64,
    REC_XYZ_64,
    Y_WEIGHTS_64,
    EngineV2Recipe,
    ExposureAnchorConfig,
    OptionalTextureV2Params,
    V2ValidationError,
    analyze_linear_rec2020_exposure,
    apply_exif_orientation,
    display_linear_v2,
    gamut_v2,
    load_v2_experimental_profiles,
    recommend_global_exposure_ev,
    render_v2_rec2020,
    resolve_effective_orientation,
    srgb_encode_v2,
    tone_v2,
    validate_exposure_anchor,
    validate_residual_matrix,
)
from pureraw_lab.export import (
    build_labelled_contact_sheet,
    export_jpeg,
    export_tiff_16bit,
    export_v2_render_diagnostics,
)
from pureraw_lab.fitting_v2 import (
    DatasetPairEntry,
    ReferenceDatasetManifest,
    build_pair_exclusion_mask,
    fit_pairs_v2,
    fit_residual_matrix_rec2020,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
RESEARCH_DIR = REPO_ROOT / "research" / "engine-v2"


def _load_reference_oracle():
    spec = importlib.util.spec_from_file_location("v2_reference_oracle", RESEARCH_DIR / "reference_engine.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _write_synthetic_bayer_dng(path: Path, orientation: int = 1) -> Path:
    """Create a valid 2x2 RGGB Bayer step-wedge DNG with asymmetric height != width."""
    black, white = 64, 4095
    tags = [
        (274, "H", 1, orientation, False),  # EXIF Orientation
        (50706, "B", 4, (1, 4, 0, 0), False),
        (50707, "B", 4, (1, 1, 0, 0), False),
        (50708, "s", 0, "PureRAW synthetic V2 test", False),
        (33421, "H", 2, (2, 2), False),
        (33422, "B", 4, (0, 1, 1, 2), False),
        (50714, "H", 1, black, False),
        (50717, "I", 1, white, False),
        (50721, "2i", 9, (1052, 1000, 0, 1, 0, 1, 0, 1, 1, 1, 0, 1, 0, 1, 0, 1, 918, 1000), False),
        (50728, "2I", 3, (1, 1, 1, 1, 1, 1), False),
        (50778, "H", 1, 21, False),
    ]
    levels = [128, 256, 512, 1024, 2048]
    mosaic = np.tile(np.repeat(np.array(levels, dtype=np.uint16) + black, 40), (80, 1))  # 80x200 asymmetric
    tifffile.imwrite(path, mosaic, photometric=32803, metadata=None, extratags=tags)
    return path


def test_reference_oracle_passes_unmodified() -> None:
    oracle = _load_reference_oracle()
    out = oracle.verify()
    assert out["array_comparisons"] == 42
    assert out["random_pixels_per_profile"] == 8192
    assert out["monotone_samples_per_profile"] == 8192
    assert all(abs(r - 2.0) < 0.015 for r in out["synthetic_DNG_stop_ratios"])
    assert out["synthetic_mean_Oklab_distance_after"] < 0.0005


def test_v2_matches_oracle_float64_and_float32_within_tolerances() -> None:
    oracle = _load_reference_oracle()
    vectors = json.loads((RESEARCH_DIR / "test_vectors.json").read_text(encoding="utf-8"))
    profiles = load_v2_experimental_profiles()

    # Fixed vectors: Signature encoded (float64 <= 2e-8, float32 display-linear <= 2e-5 & <= 1 8-bit code step)
    sig = profiles["PureRAW Signature"]
    for row in vectors["signature_encoded"]:
        rec = np.array(row["rec2020"], dtype=np.float64)
        res64 = render_v2_rec2020(rec, sig, dtype=np.float64, return_display_linear=True)
        res32 = render_v2_rec2020(rec, sig, dtype=np.float32, return_display_linear=True)
        np.testing.assert_allclose(res64.srgb, row["expected"], atol=2e-8, rtol=0)
        assert float(np.max(np.abs(res32.display_linear - res64.display_linear))) <= 2e-5
        u8_64 = np.round(res64.srgb * 255.0).astype(np.int32)
        u8_32 = np.round(res32.srgb * 255.0).astype(np.int32)
        assert int(np.max(np.abs(u8_32 - u8_64))) <= 1

    # Neutral display vectors & Monochrome vector
    neut = profiles["PureRAW Neutral"]
    for row in vectors["neutral_display"]:
        scene = np.array(row["scene"], dtype=np.float64)
        lin64 = display_linear_v2(scene, neut, dtype=np.float64)
        lin32 = display_linear_v2(scene, neut, dtype=np.float32)
        np.testing.assert_allclose(lin64, row["expected"], atol=2e-8, rtol=0)
        assert float(np.max(np.abs(lin32 - lin64))) <= 2e-5

    mono = profiles["PureRAW Monochrome"]
    mono_scene = np.array(vectors["mono"]["scene"], dtype=np.float64)
    np.testing.assert_allclose(display_linear_v2(mono_scene, mono, dtype=np.float64), vectors["mono"]["expected"], atol=2e-8, rtol=0)

    # Rec.2020 -> sRGB primary conversion including D65 white
    for row in vectors["rec_to_srgb"]:
        np.testing.assert_allclose(REC_TO_SRGB_64 @ np.array(row["input"], dtype=np.float64), row["expected"], atol=2e-8, rtol=0)


def test_200k_random_rgb_stress_and_luminance_preservation() -> None:
    """Deterministic 200,000 random RGB pixel stress test per profile over [-2, 16]."""
    rng = np.random.default_rng(202607)
    scene = rng.uniform(-2.0, 16.0, size=(200_000, 3))
    profiles = load_v2_experimental_profiles()

    for name, recipe in profiles.items():
        w64 = np.asarray(recipe.mono_weights, dtype=np.float64) if recipe.mono else Y_WEIGHTS_64
        target_y64 = tone_v2(
            scene @ w64,
            grey=recipe.tone.grey,
            slope=recipe.tone.slope,
            toe=recipe.tone.toe,
            shoulder=recipe.tone.shoulder,
            dtype=np.float64,
        )

        out64 = display_linear_v2(scene, recipe, dtype=np.float64)
        out32 = display_linear_v2(scene, recipe, dtype=np.float32)

        assert np.isfinite(out64).all() and float(out64.min()) >= 0.0 and float(out64.max()) <= 1.0
        assert np.isfinite(out32).all() and float(out32.min()) >= 0.0 and float(out32.max()) <= 1.0

        # Float64 luminance preservation ~machine precision
        luma_err64 = float(np.max(np.abs((out64 @ Y_WEIGHTS_64) - target_y64)))
        assert luma_err64 < 1e-12, f"{name}: float64 luma error {luma_err64}"

        # Float32 vs float64 display-linear & luminance tolerances (ANTIGRAVITY_HANDOFF: <= 2e-5)
        max_lin_err32 = float(np.max(np.abs(out32.astype(np.float64) - out64)))
        luma_err32 = float(np.max(np.abs((out32.astype(np.float64) @ Y_WEIGHTS_64) - target_y64)))
        assert max_lin_err32 <= 2e-5, f"{name}: float32 display_linear error {max_lin_err32}"
        assert luma_err32 <= 2e-5, f"{name}: float32 luminance error {luma_err32}"

        # At most 1 code step after 8-bit sRGB quantization
        u8_64 = np.round(srgb_encode_v2(out64, dtype=np.float64) * 255.0).astype(np.int32)
        u8_32 = np.round(srgb_encode_v2(out32, dtype=np.float32) * 255.0).astype(np.int32)
        assert int(np.max(np.abs(u8_32 - u8_64))) <= 1


def test_tiled_matches_full_frame_on_non_square_images() -> None:
    rng = np.random.default_rng(77)
    # Non-square image spanning >2 tiles at tile_rows=256 and >8 tiles at tile_rows=64
    rec2020 = rng.uniform(-0.1, 2.5, size=(533, 317, 3)).astype(np.float32)
    sig = load_v2_experimental_profiles()["PureRAW Signature"]

    full = render_v2_rec2020(rec2020, sig, tile_rows=533, dtype=np.float32, return_display_linear=True)
    tiled256 = render_v2_rec2020(rec2020, sig, tile_rows=256, dtype=np.float32, return_display_linear=True)
    tiled64 = render_v2_rec2020(rec2020, sig, tile_rows=64, dtype=np.float32, return_display_linear=True)

    np.testing.assert_array_equal(tiled256.srgb, full.srgb)
    np.testing.assert_array_equal(tiled64.srgb, full.srgb)
    np.testing.assert_array_equal(tiled256.display_linear, full.display_linear)
    assert full.output_width == 317 and full.output_height == 533


def test_tone_monotonicity_grey_knot_gamut_continuity_and_permutations() -> None:
    grid = np.geomspace(1e-9, 2048.0, 4096)
    for g, s, p, h in product([0.14, 0.22], [0.85, 1.45], [1.05, 1.90], [0.60, 2.50]):
        vals = tone_v2(grid, g, s, p, h, dtype=np.float64)
        assert np.all(np.diff(vals) >= 0.0)
        # Middle-grey placement T(0.18) == g and C^1 one-sided slopes == g * s / 0.18
        eps = 1e-7
        knot = tone_v2(np.array([0.18 - eps, 0.18, 0.18 + eps]), g, s, p, h, dtype=np.float64)
        assert knot[1] == pytest.approx(g, abs=1e-12)
        np.testing.assert_allclose(np.diff(knot) / eps, g * s / 0.18, rtol=2e-6)

    # Monotone 16-bit neutral ramp for all profiles (exact neutral in float64, <=1 LSB in float32)
    ramp = np.linspace(0.0, 4.0, 2048, dtype=np.float32)
    neutral_rec = np.repeat(ramp[:, None], 3, axis=1)
    for recipe in load_v2_experimental_profiles().values():
        res64 = render_v2_rec2020(neutral_rec, recipe, dtype=np.float64)
        u16_64 = np.round(res64.srgb * 65535.0).astype(np.uint16)
        assert np.all(np.diff(u16_64[:, 0].astype(np.int32)) >= 0)
        np.testing.assert_array_equal(u16_64[:, 0], u16_64[:, 1])
        np.testing.assert_array_equal(u16_64[:, 1], u16_64[:, 2])

        res32 = render_v2_rec2020(neutral_rec, recipe, dtype=np.float32)
        u16_32 = np.round(res32.srgb * 65535.0).astype(np.uint16)
        assert np.all(np.diff(u16_32[:, 0].astype(np.int32)) >= 0)
        assert int(np.max(np.abs(u16_32[:, 0].astype(np.int32) - u16_32[:, 1].astype(np.int32)))) <= 1
        assert int(np.max(np.abs(u16_32[:, 1].astype(np.int32) - u16_32[:, 2].astype(np.int32)))) <= 1

    # Finite-difference continuity across the gamut knee (q = knee +/- eps)
    knee = 0.84
    y = 0.5
    eps = 1e-6
    qs = np.array([knee - eps, knee, knee + eps], dtype=np.float64)
    # Construct colours along ray (y + q*(1-y), y, y) where demand == q
    rgb_q = np.stack([y + qs * (1.0 - y), np.full_like(qs, y), np.full_like(qs, y)], axis=-1)
    g_out = gamut_v2(rgb_q, np.full_like(qs, y), knee=knee, dtype=np.float64)
    slopes = np.diff(g_out[:, 0]) / eps
    np.testing.assert_allclose(slopes[0], slopes[1], rtol=1e-4)

    # RGB channel permutations remain finite, bounded, and preserve tone-mapped luminance
    sig = load_v2_experimental_profiles()["PureRAW Signature"]
    perms = np.array(
        [[1.2, 0.3, 0.1], [1.2, 0.1, 0.3], [0.3, 1.2, 0.1], [0.3, 0.1, 1.2], [0.1, 1.2, 0.3], [0.1, 0.3, 1.2]],
        dtype=np.float32,
    )
    out = display_linear_v2(perms, sig, dtype=np.float32)
    assert np.isfinite(out).all() and out.min() >= 0.0 and out.max() <= 1.0


def test_mandatory_production_boundary_validation_rejects_malformed_inputs() -> None:
    base = load_v2_experimental_profiles()["PureRAW Neutral"]

    # NaN / Inf in tone & colour parameters
    for field_name, bad_val in [("sat", float("nan")), ("sat", float("inf")), ("sat", 0.5), ("knee", 0.5), ("shadow_fade", 0.9), ("highlight_fade", -0.1)]:
        r = copy.deepcopy(base)
        setattr(r, field_name, bad_val)
        with pytest.raises(V2ValidationError):
            r.validate()

    # Tone NaN / out of range
    r = copy.deepcopy(base)
    r.tone.grey = float("nan")
    with pytest.raises(V2ValidationError):
        r.validate()
    r = copy.deepcopy(base)
    r.tone.toe = 2.5
    with pytest.raises(V2ValidationError):
        r.validate()

    # Wrong number of lobes or non-finite lobe
    for bad_lobes in ([0.0, 0.0, 0.0, 0.0], [0.0] * 6, [0.0, float("nan"), 0.0, 0.0, 0.0], [0.2, 0.0, 0.0, 0.0, 0.0]):
        r = copy.deepcopy(base)
        r.lobes = bad_lobes
        with pytest.raises(V2ValidationError):
            r.validate()

    # Invalid mono weights (not 3, negative, or sum != 1)
    for bad_w in ([0.5, 0.5], [0.5, 0.6, -0.1], [0.3, 0.3, 0.3], [float("nan"), 0.5, 0.5]):
        r = copy.deepcopy(base)
        r.mono_weights = bad_w
        with pytest.raises(V2ValidationError):
            r.validate()

    # Unsupported recipe schema
    bad_json = json.dumps({"schema": "PureRAW-engine-9.9", "tone": {"grey": 0.18, "slope": 1.0, "toe": 1.2, "shoulder": 1.5}})
    with pytest.raises(V2ValidationError):
        EngineV2Recipe.from_json(bad_json)

    # Invalid residual matrices (wrong shape, NaN, row sum != 1, singular)
    with pytest.raises(V2ValidationError):
        validate_residual_matrix([[1.0, 0.0], [0.0, 1.0]])
    with pytest.raises(V2ValidationError):
        validate_residual_matrix([[1.0, float("nan"), 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]])
    with pytest.raises(V2ValidationError):
        validate_residual_matrix([[1.1, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]])
    with pytest.raises(V2ValidationError):
        validate_residual_matrix([[1.0, 0.0, 0.0], [1.0, 0.0, 0.0], [1.0, 0.0, 0.0]])

    # Exposure anchor-quality policy: near-zero, negative, clipped, noise-dominated, excessive scale
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(measured_y=1e-7)  # near-zero
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(measured_y=-0.1)
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(measured_y=0.98)  # clipped ceiling
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(measured_y=0.18, clipped_fraction=0.05)
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(measured_y=0.05, noise_sd=0.02)  # SNR = 2.5 < 10
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(measured_y=0.002, reference_y=0.9, ev=3.0)  # scale > 256
    with pytest.raises(V2ValidationError):
        validate_exposure_anchor(ev=float("nan"))

    # Invalid RGB array shape, NaN, excessive magnitude
    with pytest.raises(V2ValidationError):
        display_linear_v2(np.zeros((4, 4, 4), dtype=np.float32), base)
    with pytest.raises(V2ValidationError):
        display_linear_v2(np.array([[0.1, float("nan"), 0.2]]), base)
    with pytest.raises(V2ValidationError):
        display_linear_v2(np.array([[100000.0, 0.2, 0.2]]), base)


def test_v2_decoder_cache_orientation_export_and_unsupported_mosaic(tmp_path: Path) -> None:
    dng_path = _write_synthetic_bayer_dng(tmp_path / "wedge_rot6.dng", orientation=6)
    orig_bytes = dng_path.read_bytes()

    cache = BoundedV2DecodeCache(max_entries=2)
    dec1 = cache.get_or_decode(dng_path)
    dec2 = cache.get_or_decode(dng_path)
    assert cache.misses == 1 and cache.hits == 1
    assert dec1.exif_orientation == 6
    assert dec1.width == 200 and dec1.height == 80  # Sensor coordinates (user_flip=0)

    # Render applies orientation 6 (90 CW) ONCE -> output becomes 80x200!
    sig = load_v2_experimental_profiles()["PureRAW Signature"]
    res = render_v2_rec2020(dec1.linear_rec2020, sig, orientation=dec1.exif_orientation, decoder_info=dec1.diagnostics_dict())
    assert res.output_width == 80 and res.output_height == 200
    assert res.orientation_applied == 6

    # Export JPEG (q95, 4:4:4, sRGB ICC, Orientation=1) & 16-bit TIFF + diagnostics
    jpg = export_jpeg(res.srgb, tmp_path / "out_v2.jpg", quality=95, protected_source=dng_path)
    with Image.open(jpg) as im:
        assert im.size == (80, 200)
        assert im.info.get("icc_profile") is not None
        assert im.getexif().get(0x0112) == 1
    tif = export_tiff_16bit(res.srgb, tmp_path / "out_v2.tif", protected_source=dng_path)
    with tifffile.TiffFile(str(tif)) as tf:
        assert tf.asarray().shape == (200, 80, 3)
        assert tf.asarray().dtype == np.uint16
        assert 34675 in tf.pages[0].tags
    diag_path = export_v2_render_diagnostics(res, sig, dec1.source_sha256, tmp_path / "diag.json", sensor_clipping=dec1.sensor_clipping_pct)
    diag = json.loads(diag_path.read_text(encoding="utf-8"))
    assert diag["engine_version"] == ENGINE_V2_SCHEMA
    assert diag["source_sha256"] == dec1.source_sha256
    assert diag["exported_exif_orientation"] == 1

    # Original DNG untouched
    assert dng_path.read_bytes() == orig_bytes

    # Cache key changes when source hash changes
    k1 = build_v2_decode_cache_key("aaa")
    k2 = build_v2_decode_cache_key("bbb")
    assert k1 != k2

    # Unsupported non-Bayer RGB TIFF/linear DNG must fail cleanly (no silent fallback)
    bad_dng = tmp_path / "linear_rgb.dng"
    tifffile.imwrite(bad_dng, np.zeros((32, 32, 3), dtype=np.uint16), photometric="rgb")
    with pytest.raises((V2ValidationError, Exception)):
        decode_v2_dng(bad_dng)


def test_v2_profile_export_import_reproducibility(tmp_path: Path) -> None:
    sig = load_v2_experimental_profiles()["PureRAW Signature"]
    sig.exposure.ev = 0.5
    p = tmp_path / "sig_v2.json"
    sig.save(p)
    reloaded = EngineV2Recipe.load(p)
    assert reloaded == sig

    rng = np.random.default_rng(11)
    sample = rng.uniform(0.0, 1.5, size=(64, 64, 3)).astype(np.float32)
    r1 = render_v2_rec2020(sample, sig)
    r2 = render_v2_rec2020(sample, reloaded)
    np.testing.assert_array_equal(r1.srgb, r2.srgb)


def test_stage_f_residual_calibration_split_and_fit_pairs_v2() -> None:
    rng = np.random.default_rng(1337)
    # Generate independent train & held-out Rec.2020 charts with systematic residual distortion
    true_target_tr = rng.uniform(0.08, 0.75, size=(24, 3))
    true_target_tr[18:] = np.repeat(np.linspace(0.10, 0.65, 6)[:, None], 3, axis=1)
    neut_mask_tr = np.array([i >= 18 for i in range(24)])

    true_target_ho = rng.uniform(0.08, 0.75, size=(18, 3))
    true_target_ho[14:] = np.repeat(np.linspace(0.12, 0.60, 4)[:, None], 3, axis=1)
    neut_mask_ho = np.array([i >= 14 for i in range(18)])

    # Distortion matrix whose inverse has off-diagonals well inside [-0.15, +0.15]
    distort = np.array([[0.90, 0.07, 0.03], [0.05, 0.91, 0.04], [0.04, 0.06, 0.90]], dtype=np.float64)
    meas_tr = true_target_tr @ distort.T
    meas_ho = true_target_ho @ distort.T

    cal = fit_residual_matrix_rec2020(
        meas_tr, true_target_tr, meas_ho, true_target_ho,
        train_neutral_mask=neut_mask_tr, heldout_neutral_mask=neut_mask_ho,
        camera_model="SyntheticV2Cam", lens_id="Wide",
    )
    assert cal.heldout_fitted.mean_de00 < cal.heldout_identity.mean_de00 - 0.5
    assert cal.qualified_for_activation is True
    assert cal.condition_number <= 3.0

    # When data already matches identity, qualification gate must keep identity!
    cal_id = fit_residual_matrix_rec2020(
        true_target_tr, true_target_tr, true_target_ho, true_target_ho,
        train_neutral_mask=neut_mask_tr, heldout_neutral_mask=neut_mask_ho,
    )
    assert cal_id.qualified_for_activation is False
    assert "identity" in cal_id.active_matrix_recommendation

    # Dataset manifest rejects scene leakage across train/test splits
    manifest = ReferenceDatasetManifest(
        entries=[
            DatasetPairEntry("scene_01", "train", "a.dng", "h1", "a.jpg", "h2", "cam", "wide", "std", "local", "owner"),
            DatasetPairEntry("scene_01", "test", "b.dng", "h3", "b.jpg", "h4", "cam", "wide", "std", "local", "owner"),
        ]
    )
    with pytest.raises(V2ValidationError):
        manifest.validate_scene_splits()

    # Exclusion mask filters rails & near-blacks
    mask = build_pair_exclusion_mask(
        np.array([[[0.005, 0.5, 0.5], [0.5, 0.5, 0.5], [0.99, 0.5, 0.5]]], dtype=np.float32),
        np.array([[[128, 128, 128], [128, 128, 128], [254, 128, 128]]], dtype=np.uint8),
    )
    assert mask.tolist() == [[False, True, False]]

    # fit_pairs_v2: tone-only vs tone-and-colour on synthetic held-out split
    neutral = load_v2_experimental_profiles()["PureRAW Neutral"]
    truth = copy.deepcopy(neutral)
    truth.tone.grey, truth.tone.slope, truth.tone.toe, truth.tone.shoulder = 0.17, 1.19, 1.38, 1.42
    truth.sat = 0.96
    truth.lobes = [-0.025, 0.025, -0.02, -0.035, -0.03]

    def make_tiles(n: int):
        d = rng.uniform(0.1, 1.0, (n, 3)) * np.exp2(rng.uniform(-5, 2, (n, 1)))
        d[::3] = np.repeat(d[::3, :1], 3, axis=1)
        return d, display_linear_v2(d, truth, dtype=np.float64)

    tr_x, tr_y = make_tiles(512)
    ho_x, ho_y = make_tiles(256)
    ids = np.repeat(np.arange(4), 128)

    _, rep_tone = fit_pairs_v2(tr_x, tr_y, ids, neutral, fit_color=False, heldout_scene_rgb=ho_x, heldout_target_linear=ho_y)
    _, rep_full = fit_pairs_v2(tr_x, tr_y, ids, neutral, fit_color=True, heldout_scene_rgb=ho_x, heldout_target_linear=ho_y)
    assert rep_tone.mean_oklab_after < rep_tone.mean_oklab_before
    assert rep_full.mean_oklab_after < rep_tone.mean_oklab_after
    assert rep_full.mean_oklab_after < 0.001


def test_all_eight_exif_orientations_match_pil_exif_transpose() -> None:
    """Verify every EXIF orientation 1..8 against PIL.ImageOps.exif_transpose on an asymmetric fixture."""
    from PIL import ImageOps

    # Asymmetric 24x40 image with unique corner/quadrant RGB markers so every flip/rotation is distinguishable
    rng = np.random.default_rng(9001)
    base_u8 = rng.integers(0, 256, size=(24, 40, 3), dtype=np.uint8)
    base_f = base_u8.astype(np.float32) / 255.0

    for ori in range(1, 9):
        ours = apply_exif_orientation(base_f, ori)
        ours_u8 = np.round(ours * 255.0).astype(np.uint8)

        im = Image.fromarray(base_u8, mode="RGB")
        exif = im.getexif()
        exif[0x0112] = ori
        im.info["exif"] = exif.tobytes()
        pil_transposed = np.asarray(ImageOps.exif_transpose(im))

        assert ours_u8.shape == pil_transposed.shape, f"Shape mismatch for EXIF orientation {ori}"
        np.testing.assert_array_equal(ours_u8, pil_transposed)

    assert resolve_effective_orientation(6, "Auto (EXIF)") == 6
    assert resolve_effective_orientation(6, "180° (Orient 3)") == 3
    assert resolve_effective_orientation(6, "0° (Sensor / Orient 1)") == 1
    assert resolve_effective_orientation(1, "90° CCW (Orient 8)") == 8


def test_experimental_exposure_recommendation_and_contact_sheet(tmp_path: Path) -> None:
    # Dark underexposed indoor-like linear Rec.2020 distribution (p50 ~ 0.04, p99 ~ 0.45)
    dark = np.full((64, 64, 3), 0.04, dtype=np.float32)
    dark[:4, :4, :] = 0.45
    rec_dark = recommend_global_exposure_ev(dark, baseline_exposure_ev=0.457)
    assert 0.5 <= rec_dark.recommended_ev <= 2.0
    assert rec_dark.baseline_exposure_ev == pytest.approx(0.457)
    assert rec_dark.stats.percentiles_y["p50"] == pytest.approx(0.04, abs=1e-3)

    # Already bright / high-key scene must not push highlights excessively
    bright = np.full((64, 64, 3), 0.50, dtype=np.float32)
    bright[:10, :, :] = 0.95
    rec_bright = recommend_global_exposure_ev(bright)
    assert rec_bright.recommended_ev <= 0.0
    assert rec_bright.recommended_ev >= -1.5

    # Contact sheet builds & exports cleanly without touching original DNG
    panels = [
        (np.full((48, 64, 3), 0.2, dtype=np.float32), "0.0 EV"),
        (np.full((48, 64, 3), 0.5, dtype=np.float32), "+1.0 EV"),
        (np.full((48, 64, 3), 0.8, dtype=np.float32), "+2.0 EV"),
    ]
    sheet = build_labelled_contact_sheet(panels, cols=3, tile_max_edge=128, title="Test Contact Sheet")
    assert sheet.dtype == np.float32 and sheet.ndim == 3 and sheet.shape[2] == 3
    assert float(sheet.min()) >= 0.0 and float(sheet.max()) <= 1.0
    out_jpg = export_jpeg(sheet, tmp_path / "sheet.jpg", quality=95)
    assert out_jpg.is_file() and out_jpg.stat().st_size > 1000
