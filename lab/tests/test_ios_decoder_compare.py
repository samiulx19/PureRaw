"""Deterministic tests for the desktop iOS CIRAWFilter vs LibRaw v2-r2 comparison utility."""

from __future__ import annotations

import hashlib
import json
import zipfile
from pathlib import Path

import numpy as np
import pytest

from pureraw_lab.engine_v2 import REC_TO_SRGB_64
from pureraw_lab.ios_decoder_compare import compare_ios_bundle_against_libraw, render_comparison_markdown


def _write_f32(path: Path, arr: np.ndarray) -> tuple[int, str]:
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = np.ascontiguousarray(arr, dtype="<f4").tobytes(order="C")
    path.write_bytes(raw)
    return len(raw), hashlib.sha256(raw).hexdigest()


def _build_mock_ios_bundle(tmp_path: Path, ref_rec2020: np.ndarray, fake_dng_path: Path) -> Path:
    h, w, _ = ref_rec2020.shape
    stride = 4
    tile_sz = 32
    dng_bytes = fake_dng_path.read_bytes()
    dng_sha = hashlib.sha256(dng_bytes).hexdigest()

    bundle_dir = tmp_path / "PureRAW-DecoderQual-mock"
    bundle_dir.mkdir(parents=True, exist_ok=True)

    # Inject known systematic +0.50 EV exposure scale + known WB drift (R*1.05, B*0.96)
    ev_scale = 2.0 ** 0.50
    wb_drift = np.array([1.05, 1.00, 0.96], dtype=np.float64)
    ios_rec2020_base = ref_rec2020.astype(np.float64) * ev_scale * wb_drift[None, None, :]
    ios_srgb_f32 = (ios_rec2020_base @ REC_TO_SRGB_64.T).astype(np.float32)
    ios_srgb_f16 = ios_srgb_f32.astype(np.float16).astype(np.float32)
    ios_rec2020_f32 = ios_rec2020_base.astype(np.float32)
    ios_be0_rec2020 = (ios_rec2020_base / (2.0 ** 0.457)).astype(np.float32)

    variants_data = [
        ("pre9_neutral_linear_srgb_f32", "kCGColorSpaceExtendedLinearSRGB", "RGBAf_float32", ios_srgb_f32),
        ("pre9_neutral_linear_rec2020_f32", "kCGColorSpaceExtendedLinearITUR_2020", "RGBAf_float32", ios_rec2020_f32),
        ("pre9_neutral_linear_srgb_f16", "kCGColorSpaceExtendedLinearSRGB", "RGBAh_float16_decoded_to_float32", ios_srgb_f16),
        ("pre9_baseline_exp_zero_f32", "kCGColorSpaceExtendedLinearITUR_2020", "RGBAf_float32", ios_be0_rec2020),
    ]

    variants_json = []
    for vid, space, prec, arr in variants_data:
        samples = []
        lat = arr[0::stride, 0::stride, :]
        lat_rel = f"{vid}/strided_lattice.f32"
        nbytes, sha = _write_f32(bundle_dir / lat_rel, lat)
        samples.append({
            "name": "strided_lattice",
            "relativePath": lat_rel,
            "kind": "strided_lattice",
            "originX": 0,
            "originY": 0,
            "width": lat.shape[1],
            "height": lat.shape[0],
            "strideX": stride,
            "strideY": stride,
            "channels": 3,
            "dtype": "ieee754_float32",
            "byteOrder": "little",
            "layout": "row_major_C_top_down_RGB",
            "byteLength": nbytes,
            "sha256": sha,
        })
        cx, cy = (w - tile_sz) // 2, (h - tile_sz) // 2
        tile = arr[cy : cy + tile_sz, cx : cx + tile_sz, :]
        t_rel = f"{vid}/tile_0_center.f32"
        tb, tsha = _write_f32(bundle_dir / t_rel, tile)
        samples.append({
            "name": "tile_0_center",
            "relativePath": t_rel,
            "kind": "crop_tile",
            "originX": cx,
            "originY": cy,
            "width": tile_sz,
            "height": tile_sz,
            "strideX": 1,
            "strideY": 1,
            "channels": 3,
            "dtype": "ieee754_float32",
            "byteOrder": "little",
            "layout": "row_major_C_top_down_RGB",
            "byteLength": tb,
            "sha256": tsha,
        })
        variants_json.append({
            "spec": {"id": vid, "title": vid, "colorSpace": space, "precision": prec},
            "appliedSettings": {"decoderVersion": "8"},
            "outputWidth": w,
            "outputHeight": h,
            "orientationApplied": 1,
            "decodeDurationMs": 210.5,
            "samples": samples,
            "error": None,
        })

    manifest = {
        "schemaVersion": "PureRAW-iOS-DecoderQual-v1",
        "generatedAtUTC": "2026-12-11T09:00:00Z",
        "source": {"fileName": fake_dng_path.name, "byteCount": len(dng_bytes), "sha256": dng_sha, "dngBaselineExposure": 0.457},
        "device": {"machineIdentifier": "iPhone13,3", "marketingModel": "iPhone", "systemName": "iOS", "systemVersion": "27.0.1"},
        "runtimeCapabilities": {"activeDecoderVersion": "8", "defaultDecoderVersion": "9"},
        "variants": variants_json,
        "totalDurationMs": 842.0,
    }
    (bundle_dir / "qualification_manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    zip_path = tmp_path / "PureRAW-DecoderQual-mock.zip"
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for p in sorted(bundle_dir.rglob("*")):
            if p.is_file():
                zf.write(p, f"{bundle_dir.name}/{p.relative_to(bundle_dir).as_posix()}")
    return zip_path


def test_ios_decoder_comparator_recovers_exposure_wb_f16_and_be(tmp_path: Path) -> None:
    rng = np.random.default_rng(777)
    yy, xx = np.mgrid[0:128, 0:160].astype(np.float32)
    ref = np.stack([
        0.04 + 0.50 * (yy / 127.0) + 0.08 * np.sin(xx * 0.2),
        0.05 + 0.45 * (xx / 159.0) + 0.06 * np.cos(yy * 0.2),
        0.03 + 0.40 * ((127.0 - yy) / 127.0),
    ], axis=-1).astype(np.float32)
    ref = np.clip(ref + rng.uniform(0.0, 0.03, size=ref.shape).astype(np.float32), 0.005, 1.4)

    fake_dng = tmp_path / "synthetic_match.dng"
    fake_dng.write_bytes(b"SYNTHETIC-BAYER-DNG-PAYLOAD-FOR-SHA-CHECK")

    zip_path = _build_mock_ios_bundle(tmp_path, ref, fake_dng)
    report = compare_ios_bundle_against_libraw(zip_path, fake_dng, predecoded_ref_rec2020=ref)

    assert report["sha256_verified_match"] is True
    v_2020 = report["variants"]["pre9_neutral_linear_rec2020_f32"]
    lat = v_2020["samples"]["strided_lattice"]
    assert lat["orientation_sanity"]["alignment_ok"] is True
    # Should recover ~+0.50 EV (plus tiny R/G/B weighted Y offset from 1.05/1.00/0.96 WB)
    assert abs(lat["exposure_scaling"]["exposure_delta_ev"] - 0.515) < 0.025
    assert abs(lat["white_balance_drift"]["rg_ratio_ios_over_libraw"] - 1.05) < 0.002
    assert abs(lat["white_balance_drift"]["bg_ratio_ios_over_libraw"] - 0.96) < 0.002
    assert v_2020["samples"]["tile_0_center"]["spatial_demosaic"]["high_freq_laplacian_corr"] > 0.999

    # Direct Rec.2020 vs extendedLinearSRGB->Rec.2020 must agree to float32 precision
    sc = report["rec2020_direct_vs_srgb_matrix_consistency"]
    assert sc is not None and sc["max_abs"] < 1e-5

    # Float16 quantization error should be small but strictly > 0
    q16 = report["float16_quantization_vs_float32"]
    assert q16 is not None and 0.0 < q16["max_abs_linear_rec2020"] < 2e-3

    # BaselineExposure=0 delta should recover +0.457 EV
    be = report["baseline_exposure_probe"]
    assert be is not None and abs(be["measured_default_over_be0_ev"] - 0.457) < 0.005

    md = render_comparison_markdown(report)
    assert "PureRAW iOS CIRAWFilter vs LibRaw v2-r2" in md
    assert "pre9_neutral_linear_rec2020_f32" in md

    # Wrong DNG SHA-256 must fail cleanly when strict_sha_match=True
    wrong_dng = tmp_path / "wrong.dng"
    wrong_dng.write_bytes(b"DIFFERENT-DNG")
    with pytest.raises(ValueError, match="SHA-256 mismatch"):
        compare_ios_bundle_against_libraw(zip_path, wrong_dng, predecoded_ref_rec2020=ref)


def test_strip_inversion_detector_distinguishes_clean_v052_from_buggy_v051() -> None:
    from pureraw_lab.ios_decoder_compare import _detect_strip_band_inversion

    # Asymmetric 600x80 image spanning 3 strips of 256 rows: [0..255], [256..511], [512..599]
    h, w = 600, 80
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float64)
    ref = np.stack([
        0.05 + 0.8 * (yy / (h - 1)) + 0.1 * np.sin(yy * 0.09) * np.cos(xx * 0.15),
        0.10 + 0.5 * (xx / (w - 1)) + 0.2 * (yy / (h - 1)),
        0.08 + 0.4 * np.cos(yy * 0.05) ** 2,
    ], axis=-1).astype(np.float32)

    stride = 10
    clean_lat = ref[0::stride, 0::stride, :].astype(np.float64)
    clean_chk = _detect_strip_band_inversion(clean_lat, ref, h, stride, strip_rows=256)
    assert clean_chk["strip_band_inversion_detected"] is False
    assert clean_chk["direct_corr"] > 0.9999

    # Simulate V0.5.1 local 256-row strip flip bug
    bug_ys = [(r * stride // 256) * 256 + min(256, h - (r * stride // 256) * 256) - 1 - (r * stride % 256) for r in range(clean_lat.shape[0])]
    buggy_lat = ref[np.array(bug_ys, dtype=int), 0::stride, :].astype(np.float64)
    bug_chk = _detect_strip_band_inversion(buggy_lat, ref, h, stride, strip_rows=256)
    assert bug_chk["strip_band_inversion_detected"] is True
    assert bug_chk["strip_unflipped_corr"] > 0.9999

