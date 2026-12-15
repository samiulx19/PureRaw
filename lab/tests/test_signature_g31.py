"""Regression and production-vs-reference parity tests for Frozen G3.1 integration & portable fixtures."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

import numpy as np
import pytest

from pureraw_lab.engine_v2 import EngineV2Recipe, V2ValidationError, load_v2_experimental_profiles, render_v2_rec2020
from pureraw_lab.export import export_jpeg, export_v2_render_diagnostics
from pureraw_lab.fixtures_g31 import FIXTURE_SCHEMA_VERSION, TARGET_PROFILE_IDS
from pureraw_lab.recipes import LabRecipe, preset_neutral
from pureraw_lab.signature_g31 import (
    DEFAULT_FROZEN_PROFILE_ID,
    FROZEN_PROFILES_BY_ID,
    G31_ENGINE_VERSION,
    G31_PROD_SCHEMA,
    FrozenG31Recipe,
    _load_frozen_g31_raw_candidates,
    _load_frozen_signature_g3_module,
    render_frozen_g31,
    sample_g31_tone_curve,
    verify_frozen_manifest,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = REPO_ROOT / "fixtures" / "g3_1_parity"


def _synthetic_rec2020_tile(h: int = 96, w: int = 128) -> np.ndarray:
    rng = np.random.default_rng(12345)
    y = np.broadcast_to(np.linspace(0.02, 0.85, h, dtype=np.float32)[:, None], (h, w))
    x = np.broadcast_to(np.linspace(0.04, 0.75, w, dtype=np.float32)[None, :], (h, w))
    img = np.stack([y * 0.9 + 0.05, (x + y) * 0.5, x * 0.8 + 0.04], axis=-1)
    img += rng.uniform(0.0, 0.06, size=img.shape).astype(np.float32)
    return img.astype(np.float32)


def test_frozen_manifest_eight_hashes_intact() -> None:
    verified = verify_frozen_manifest()
    assert len(verified) == 8
    assert DEFAULT_FROZEN_PROFILE_ID == "pureraw.g3_1.documentary"
    for pid in (
        "pureraw.v2.neutral",
        "pureraw.g3_1.documentary",
        "pureraw.g3_1.classic",
        "pureraw.g3_1.character",
        "pureraw.v2.monochrome",
    ):
        assert pid in FROZEN_PROFILES_BY_ID


def test_production_vs_frozen_reference_bit_exact_parity() -> None:
    arr = _synthetic_rec2020_tile()
    g3_mod = _load_frozen_signature_g3_module()
    raw_cands = _load_frozen_g31_raw_candidates()
    v2_profs = load_v2_experimental_profiles()

    for pid, cand_key in (
        ("pureraw.g3_1.documentary", "Documentary"),
        ("pureraw.g3_1.classic", "Classic"),
        ("pureraw.g3_1.character", "Character"),
    ):
        rec = FrozenG31Recipe(profile_id=pid, ev=0.25, iso=200.0)
        prod_res = render_frozen_g31(arr, rec, tile_rows=64, orientation=6)
        ref_srgb = g3_mod.render_g3_srgb(
            (arr * np.float32(2.0 ** 0.25)).astype(np.float32),
            raw_cands[cand_key],
            dtype=np.float32,
            tile=64,
            iso=200.0,
            orientation=6,
        )
        assert prod_res.srgb.shape == ref_srgb.shape
        assert float(np.max(np.abs(prod_res.srgb - ref_srgb))) == 0.0
        assert prod_res.engine_version == G31_ENGINE_VERSION
        assert prod_res.profile_id == pid

    # V2 Neutral & V2 Monochrome exact parity
    for pid, v2_key in (
        ("pureraw.v2.neutral", "PureRAW Neutral"),
        ("pureraw.v2.monochrome", "PureRAW Monochrome"),
    ):
        rec = FrozenG31Recipe(profile_id=pid, ev=-0.5, iso=100.0)
        prod_res = render_frozen_g31(arr, rec, tile_rows=64, orientation=1)
        v2_rec = v2_profs[v2_key]
        v2_rec.exposure.ev = -0.5
        ref_res = render_v2_rec2020(arr, v2_rec, tile_rows=64, dtype=np.float32, orientation=1)
        assert float(np.max(np.abs(prod_res.srgb - ref_res.srgb))) == 0.0


def test_frozen_recipe_serialization_tamper_guard_and_backward_compat(tmp_path: Path) -> None:
    rec = FrozenG31Recipe(profile_id="pureraw.g3_1.classic", ev=0.35, iso=160.0)
    saved = rec.save(tmp_path / "classic.g31.json")
    restored = FrozenG31Recipe.from_json(saved.read_text(encoding="utf-8"))
    assert restored.profile_id == "pureraw.g3_1.classic"
    assert restored.ev == pytest.approx(0.35)
    assert restored.schema_version == G31_PROD_SCHEMA

    # Tampered parameter hash must be rejected cleanly
    tampered = json.loads(saved.read_text(encoding="utf-8"))
    tampered["profile_parameters_sha256"] = "0" * 64
    with pytest.raises(V2ValidationError):
        FrozenG31Recipe.from_dict(tampered)

    # Non-finite / out-of-range EV rejected
    with pytest.raises(V2ValidationError):
        FrozenG31Recipe(ev=float("nan")).validate()
    with pytest.raises(V2ValidationError):
        FrozenG31Recipe(ev=9.0).validate()

    # Existing V2 and Legacy V0.6 recipes remain completely backward-compatible
    v2_neutral = load_v2_experimental_profiles()["PureRAW Neutral"]
    assert EngineV2Recipe.from_json(v2_neutral.to_json()).profile_name == "PureRAW Neutral"
    legacy = preset_neutral()
    assert LabRecipe.from_json(legacy.to_json()).profile_name == legacy.profile_name


def test_g31_diagnostics_export_and_tone_curve(tmp_path: Path) -> None:
    arr = _synthetic_rec2020_tile(64, 64)
    rec = FrozenG31Recipe(profile_id="pureraw.g3_1.documentary", ev=0.0, iso=80.0)
    res = render_frozen_g31(arr, rec, tile_rows=64, orientation=1)
    jpg_path = export_jpeg(res.srgb, tmp_path / "doc.jpg", quality=95)
    diag_path = export_v2_render_diagnostics(res, rec, "a" * 64, tmp_path / "doc.diagnostics.json")
    assert jpg_path.exists() and diag_path.exists()
    diag = json.loads(diag_path.read_text(encoding="utf-8"))
    assert diag["profile_id"] == "pureraw.g3_1.documentary"
    assert diag["engine_version"] == G31_ENGINE_VERSION
    assert len(diag["frozen_artifact_sha256"]) == 8

    stops, t_lin, t_srgb = sample_g31_tone_curve("pureraw.g3_1.documentary")
    assert len(stops) == 256
    assert np.all(np.diff(t_lin) >= -1e-12)
    assert np.all(np.diff(t_srgb) >= -1e-12)


def test_portable_cross_platform_fixtures_integrity_and_parity() -> None:
    manifest_path = FIXTURES_DIR / "manifest.json"
    assert manifest_path.exists(), f"Missing fixture manifest at {manifest_path}"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    assert manifest["schema_version"] == FIXTURE_SCHEMA_VERSION
    assert manifest["byte_order"] == "little"
    assert manifest["orientation"] == 1

    # Verify every .bin file referenced in manifest matches its recorded SHA-256 and byte length
    def _check_file_entries(obj: object) -> int:
        checked = 0
        if isinstance(obj, dict):
            if "file" in obj and "sha256" in obj and "byte_length" in obj:
                p = FIXTURES_DIR / obj["file"]
                assert p.exists(), f"Missing fixture binary: {p}"
                raw = p.read_bytes()
                assert len(raw) == obj["byte_length"]
                assert hashlib.sha256(raw).hexdigest() == obj["sha256"]
                checked += 1
            else:
                for val in obj.values():
                    checked += _check_file_entries(val)
        elif isinstance(obj, list):
            for item in obj:
                checked += _check_file_entries(item)
        return checked

    checked_count = _check_file_entries(manifest["suites"])
    assert checked_count >= 75

    # Cross-check Suite 7 (2D tile boundary + border) directly via production render_frozen_g31
    s7 = manifest["suites"]["tile_boundary_and_border"]
    tile_in = np.frombuffer((FIXTURES_DIR / s7["input"]["file"]).read_bytes(), dtype="<f4").reshape(s7["input"]["shape"])
    for pid in TARGET_PROFILE_IDS:
        expected_srgb = np.frombuffer((FIXTURES_DIR / s7["profiles"][pid]["srgb"]["file"]).read_bytes(), dtype="<f4").reshape(
            s7["profiles"][pid]["srgb"]["shape"]
        )
        prod = render_frozen_g31(tile_in, FrozenG31Recipe(profile_id=pid, ev=0.0, iso=100.0), tile_rows=256, orientation=1)
        # Cross-CPU float32 SIMD / FMA rounding (AVX2 vs AVX-512 in cv2.boxFilter) stays well within manifest float32 tolerance (3.0e-5)
        assert float(np.max(np.abs(prod.srgb - expected_srgb))) < manifest["tolerances"]["float32_max_linear_abs_err"]
