"""Deterministic synthetic test suite for PureRAW Lab V0.6.

Note: These tests exercise mathematical correctness, contracts, calibration recovery,
metadata error handling, and colour-managed export using deterministic synthetic arrays
and temporary files. Camera-specific real-DNG validation is tracked separately.
"""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
import tifffile
from PIL import Image

from pureraw_lab.calibration import (
    ChartPatchSpec,
    compute_ciede2000,
    run_calibration_evaluation,
)
from pureraw_lab.color import (
    LUMA_WEIGHTS,
    apply_creative_color_linear,
    apply_matrix_3x3,
    compute_wb_shift_gains,
    linear_to_srgb,
    srgb_to_linear,
)
from pureraw_lab.comparison import (
    compare_aligned_images,
    compute_histograms,
    compute_roi_stats,
    create_blind_ab_assignment,
    extract_100_percent_crop,
)
from pureraw_lab.decoder import DecodedReference, normalize_raw_bayer_counts
from pureraw_lab.detail import apply_detail_stage, generate_deterministic_grain
from pureraw_lab.export import (
    export_jpeg,
    export_png,
    export_tiff_16bit,
    generate_portable_test_vectors,
)
from pureraw_lab.ingestion import estimate_raw_mosaic_clipping, inspect_raw_file
from pureraw_lab.pipeline import BoundedDecodeCache, LabPipeline
from pureraw_lab.recipes import (
    DetailParams,
    LabRecipe,
    ToneParams,
    preset_authentic_inspired,
    preset_monochrome,
    preset_neutral,
)
from pureraw_lab.tone import (
    apply_exposure_linear,
    apply_highlight_shoulder_linear,
    apply_tone_stage,
    compute_clipping_stats,
    sample_curve_for_plot,
)


def test_black_and_white_level_normalization() -> None:
    counts = np.array([[512, 2304, 4095, 0, 5000]], dtype=np.uint16)
    norm = normalize_raw_bayer_counts(counts, black_level=512.0, white_level=4095.0)
    assert norm[0, 0] == pytest.approx(0.0, abs=1e-6)
    assert norm[0, 1] == pytest.approx((2304 - 512) / (4095 - 512), abs=1e-5)
    assert norm[0, 2] == pytest.approx(1.0, abs=1e-6)
    assert norm[0, 3] == 0.0
    assert norm[0, 4] == 1.0
    with pytest.raises(ValueError):
        normalize_raw_bayer_counts(counts, black_level=4095.0, white_level=512.0)


def test_matrix_convention_row_major_right_multiply_transpose() -> None:
    # Matrix that swaps R -> G, G -> B, B -> R: c_out = M @ c_in
    m = np.array([[0.0, 0.0, 1.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], dtype=np.float32)
    rgb = np.array([[[0.2, 0.5, 0.8]]], dtype=np.float32)
    out = apply_matrix_3x3(rgb, m)
    np.testing.assert_allclose(out[0, 0], [0.8, 0.2, 0.5], atol=1e-6)


def test_white_balance_shift_preserves_neutral_luminance() -> None:
    for temp in (-0.8, 0.0, 0.8):
        for tint in (-0.6, 0.0, 0.6):
            gains = compute_wb_shift_gains(temp, tint, [1.0, 1.0, 1.0])
            neutral_luma = float(np.dot(gains, LUMA_WEIGHTS))
            assert neutral_luma == pytest.approx(1.0, abs=1e-5)


def test_linear_srgb_transfer_roundtrip_precision() -> None:
    ramp = np.linspace(0.0, 1.0, 1024, dtype=np.float32)
    encoded = linear_to_srgb(ramp)
    decoded = srgb_to_linear(encoded)
    assert encoded[0] == 0.0
    assert encoded[-1] == pytest.approx(1.0, abs=1e-6)
    assert float(np.max(np.abs(decoded - ramp))) < 1e-5


def test_exposure_ev_scaling_preserves_headroom() -> None:
    lin = np.array([[[0.5, 0.25, 0.8]]], dtype=np.float32)
    plus1 = apply_exposure_linear(lin, +1.0)
    minus1 = apply_exposure_linear(lin, -1.0)
    np.testing.assert_allclose(plus1[0, 0], [1.0, 0.5, 1.6], atol=1e-6)
    np.testing.assert_allclose(minus1[0, 0], [0.25, 0.125, 0.4], atol=1e-6)


def test_tone_curve_monotonicity_across_grayscale_ramps_and_extremes() -> None:
    for bp in (0.0, 0.08, 0.15):
        for wp in (0.85, 1.0):
            for shadows in (-0.5, 0.0, 0.5):
                for contrast in (-0.5, 0.0, 0.5):
                    for comp in (0.0, 0.5, 1.0):
                        for scurve in (0.0, 0.25, 0.5):
                            params = ToneParams(
                                black_point=bp,
                                white_point=wp,
                                shadows=shadows,
                                midtone_contrast=contrast,
                                highlight_compression=comp,
                                highlight_shoulder=0.75,
                                s_curve_strength=scurve,
                            )
                            _, y = sample_curve_for_plot(params, num_points=512)
                            diffs = np.diff(y)
                            assert np.all(diffs >= -1e-6), f"Non-monotonic curve for {params}"
                            assert float(y.min()) >= 0.0
                            assert float(y.max()) <= 1.0


def test_highlight_shoulder_compresses_unbounded_linear_smoothly() -> None:
    x = np.linspace(0.0, 8.0, 500, dtype=np.float32)[:, None, None]
    rgb = np.repeat(x, 3, axis=2)
    out = apply_highlight_shoulder_linear(rgb, compression=0.7, shoulder_srgb=0.78)[:, 0, 0]
    assert np.all(np.diff(out) >= -1e-6)
    assert float(out[0]) == 0.0
    assert float(out[-1]) < 1.0
    assert float(out[-1]) > 0.85


def test_gamut_clipping_and_mosaic_clipping_estimates() -> None:
    img = np.zeros((10, 10, 3), dtype=np.float32)
    img[0, :, :] = 1.0  # 10% highlight clipped
    img[1:3, :, :] = 0.0  # 20% + rest 70% = 90% shadow clipped
    img[3:, :, :] = 0.5
    stats = compute_clipping_stats(img)
    assert stats.highlight_clipped_pct == pytest.approx(10.0, abs=1e-3)
    assert stats.shadow_clipped_pct == pytest.approx(20.0, abs=1e-3)

    # Synthetic 4x4 RGGB Bayer mosaic where all R pixels hit white_level=4095
    mosaic = np.full((4, 4), 1000, dtype=np.uint16)
    colors = np.array([[0, 1, 0, 1], [3, 2, 3, 2], [0, 1, 0, 1], [3, 2, 3, 2]], dtype=np.uint8)
    mosaic[colors == 0] = 4095
    clipped = estimate_raw_mosaic_clipping(mosaic, colors, b"RGBG", white_level=4095)
    assert clipped["R"] == 100.0
    assert clipped["G"] == 0.0
    assert clipped["B"] == 0.0


def test_recipe_serialization_clamping_and_presets() -> None:
    for preset_fn in (preset_neutral, preset_authentic_inspired, preset_monochrome):
        r = preset_fn()
        roundtrip = LabRecipe.from_json(r.to_json())
        assert roundtrip == r.clamped()
        swift_summary = r.to_swift_compatible_summary()
        assert swift_summary["swiftSchemaVersion"] == 1

    # Clamping handles NaN and out-of-range inputs cleanly
    bad = preset_monochrome()
    bad.exposure.exposure_ev = float("nan")
    bad.color.saturation = 0.8  # Monochrome must force -1.0
    bad.tone.black_point = 0.9
    clamped = bad.clamped()
    assert clamped.exposure.exposure_ev == 0.0
    assert clamped.color.saturation == -1.0
    assert clamped.tone.black_point == pytest.approx(0.15)


def test_deterministic_grain_reproducibility() -> None:
    g1 = generate_deterministic_grain(64, 64, amount=0.3, seed=2026)
    g2 = generate_deterministic_grain(64, 64, amount=0.3, seed=2026)
    g3 = generate_deterministic_grain(64, 64, amount=0.3, seed=9999)
    np.testing.assert_array_equal(g1, g2)
    assert not np.allclose(g1, g3)

    base = np.full((32, 32, 3), 0.5, dtype=np.float32)
    out1 = apply_detail_stage(base, DetailParams(grain_amount=0.25, grain_seed=42))
    out2 = apply_detail_stage(base, DetailParams(grain_amount=0.25, grain_seed=42))
    np.testing.assert_array_equal(out1, out2)


def test_metadata_error_handling_and_original_file_protection(tmp_path: Path) -> None:
    with pytest.raises(FileNotFoundError):
        inspect_raw_file(tmp_path / "does_not_exist.dng")

    fake_dng = tmp_path / "original.dng"
    fake_dng.write_bytes(b"ORIGINAL_DNG_BYTES")
    img = np.full((16, 16, 3), 0.5, dtype=np.float32)

    # Must refuse writing .dng or overwriting original
    with pytest.raises(ValueError):
        export_jpeg(img, fake_dng, protected_source=fake_dng)
    with pytest.raises(ValueError):
        export_tiff_16bit(img, fake_dng, protected_source=fake_dng)
    assert fake_dng.read_bytes() == b"ORIGINAL_DNG_BYTES"


def test_export_orientation_icc_and_16bit_tiff(tmp_path: Path) -> None:
    img = np.linspace(0.0, 1.0, 32 * 24 * 3, dtype=np.float32).reshape((24, 32, 3))

    jpg = export_jpeg(img, tmp_path / "out.jpg", quality=95)
    with Image.open(jpg) as im:
        assert im.size == (32, 24)
        assert im.info.get("icc_profile") is not None
        exif = im.getexif()
        assert exif.get(0x0112) == 1  # Orientation = Normal

    png = export_png(img, tmp_path / "out.png")
    with Image.open(png) as im:
        assert im.size == (32, 24)
        assert im.info.get("icc_profile") is not None

    tif = export_tiff_16bit(img, tmp_path / "out.tif")
    with tifffile.TiffFile(str(tif)) as tf:
        arr = tf.asarray()
        assert arr.dtype == np.uint16
        assert arr.shape == (24, 32, 3)
        assert 34675 in tf.pages[0].tags  # ICCProfile embedded


def test_comparison_alignment_and_blind_ab() -> None:
    a = np.full((32, 32, 3), 0.4, dtype=np.float32)
    b = np.full((32, 32, 3), 0.5, dtype=np.float32)
    c = np.full((16, 16, 3), 0.5, dtype=np.float32)

    ok = compare_aligned_images(a, b)
    assert ok.comparable is True
    assert ok.mae == pytest.approx(0.1, abs=1e-5)

    mismatch = compare_aligned_images(a, c)
    assert mismatch.comparable is False
    assert len(mismatch.warnings) >= 1

    exp_mismatch = compare_aligned_images(a, b, same_exposure=False)
    assert exp_mismatch.comparable is False

    hists = compute_histograms(a, bins=32)
    assert int(np.sum(hists["luma"])) == 32 * 32

    crop, box = extract_100_percent_crop(a, 0.5, 0.5, crop_size=16)
    assert crop.shape == (16, 16, 3)
    assert box == (8, 8, 24, 24)

    roi = compute_roi_stats(a, 0, 0, 10, 10)
    assert roi.mean_luma == pytest.approx(0.4, abs=1e-4)

    ab1 = create_blind_ab_assignment(123)
    ab2 = create_blind_ab_assignment(123)
    assert ab1 == ab2
    assert set(ab1.values()) == {"reference", "experimental"}


def test_scientific_calibration_ciede2000_and_matrix_recovery() -> None:
    # Known synthetic D65 patches in linear sRGB
    ref_linear = np.array(
        [
            [0.40, 0.15, 0.10],
            [0.12, 0.42, 0.14],
            [0.10, 0.18, 0.50],
            [0.55, 0.48, 0.12],
            [0.35, 0.16, 0.42],
            [0.18, 0.18, 0.18],  # Neutral
            [0.50, 0.50, 0.50],  # Neutral
        ],
        dtype=np.float64,
    )
    # Identical patches have ~0 CIEDE2000
    zero_de = compute_ciede2000(ref_linear, ref_linear)
    assert float(np.max(zero_de)) < 1e-4

    # Simulate an uncalibrated camera matrix distortion + slight WB tint
    distortion = np.array(
        [
            [0.88, 0.08, 0.04],
            [0.05, 0.90, 0.05],
            [0.03, 0.09, 0.88],
        ],
        dtype=np.float64,
    )
    measured = np.clip(ref_linear @ distortion.T, 0.0, 1.0)
    specs = [
        ChartPatchSpec(name=f"P{i}", reference_linear_srgb=ref_linear[i].tolist(), is_neutral=(i >= 5))
        for i in range(len(ref_linear))
    ]
    report = run_calibration_evaluation(measured, specs, camera_model="SyntheticTestCam")
    assert report.mean_delta_e2000_before > 1.0
    assert report.mean_delta_e2000_after < 0.05


def test_bounded_decode_cache_and_portable_test_vectors() -> None:
    cache = BoundedDecodeCache(max_entries=2)
    dummy = DecodedReference(
        linear_rgb=np.zeros((4, 4, 3), dtype=np.float32),
        width=4, height=4, decoder_version="test", demosaic_algorithm="AHD",
        white_balance_mode="camera", working_color_space="linear_srgb_float32",
        decode_duration_ms=1.0, clipped_pixels_pct=0.0, zero_pixels_pct=100.0, half_size=False,
    )
    cache.put(("a",), dummy)
    cache.put(("b",), dummy)
    cache.put(("c",), dummy)
    assert len(cache) == 2
    assert cache.get(("a",)) is None
    assert cache.get(("c",)) is not None

    vectors = generate_portable_test_vectors()
    assert vectors["schema_version"] == 1
    assert set(vectors["preset_outputs_before_detail"].keys()) == {"neutral", "authentic_inspired", "monochrome"}
    assert vectors["srgb_roundtrip_error_max"] < 1e-5

    pipe = LabPipeline()
    res = pipe.process_linear_array(np.full((32, 32, 3), 0.18, dtype=np.float32), preset_authentic_inspired())
    assert res.output_width == 32 and res.output_height == 32
    assert res.total_duration_ms >= 0.0


def test_streamlit_app_smoke_all_seven_tabs() -> None:
    from streamlit.testing.v1 import AppTest

    app_path = Path(__file__).resolve().parent.parent / "app.py"
    at = AppTest.from_file(str(app_path))
    at.run(timeout=30)
    assert not at.exception
    labels = [t.label for t in at.tabs]
    for expected in ("1. RAW Inspector", "2. Colour Lab", "3. Tone Lab", "4. Texture Lab", "5. Comparison", "6. Calibration & Fitting", "7. Recipes & Export"):
        assert expected in labels

