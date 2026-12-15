"""Deterministic tests for recursive PureRAW Captures discovery, companion matching, and SHA-256 deduplication."""

from __future__ import annotations

import json
from pathlib import Path

from pureraw_lab.dataset import discover_captures
from pureraw_lab.ingestion import compute_sha256


def _write_fake_capture(
    folder: Path,
    stem: str,
    dng_bytes: bytes,
    *,
    with_jpeg: bool = True,
    with_json: bool = True,
    dng_ext: str = ".dng",
    jpg_ext: str = ".jpg",
    capture_id: str | None = None,
    requested_at: str | None = None,
    lens_name: str = "Wide",
    iso: int = 100,
) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    dng = folder / f"{stem}{dng_ext}"
    dng.write_bytes(dng_bytes)
    if with_jpeg:
        (folder / f"{stem}{jpg_ext}").write_bytes(b"\xff\xd8\xff\xe0FAKEJPEG" + dng_bytes[:8])
    if with_json:
        meta = {
            "captureID": capture_id or stem,
            "captureFormat": "RAW+JPEG" if with_jpeg else "RAW",
            "lens": {"name": lens_name},
            "isoSpeedRatings": [iso],
            "exposureSeconds": 0.01,
            "requestedAt": requested_at or "2026-12-11T04:00:00Z",
            "renderDiagnostics": {"recipe": {"profile": "Authentic"}},
        }
        (folder / f"{stem}.json").write_text(json.dumps(meta), encoding="utf-8")
    return dng


def test_recursive_captures_discovery_matches_companions_and_ignores_macosx(tmp_path: Path) -> None:
    root = tmp_path / "originals"
    captures = root / "Captures"
    captures.mkdir(parents=True)
    (captures / "index.json").write_text('{"schemaVersion": 1, "entries": []}', encoding="utf-8")

    # Two nested PureRAW UUID folders
    u1 = "0D5DD3EA-ABB8-4AD3-A841-8528E82AAC38"
    u2 = "13EEC31C-45FE-4A95-B584-CBA1ACE2A83A"
    d1 = _write_fake_capture(captures / u1, u1, b"RAW_FRAME_ONE_BYTES_0001", requested_at="2026-12-11T03:58:31Z", lens_name="Wide", iso=40)
    d2 = _write_fake_capture(captures / u2, u2, b"RAW_FRAME_TWO_BYTES_0002", dng_ext=".DNG", jpg_ext=".JPEG", requested_at="2026-12-11T03:59:10Z", lens_name="Telephoto", iso=80)

    # Standalone bare DNG at root (unique content)
    standalone = _write_fake_capture(root, "49AE229D-STANDALONE", b"RAW_STANDALONE_BYTES_0003", with_jpeg=False, with_json=False, dng_ext=".DNG")

    # macOS zip junk & AppleDouble files that must be safely ignored
    macosx = root / "__MACOSX" / "Captures" / u1
    macosx.mkdir(parents=True)
    (macosx / f"._{u1}.dng").write_bytes(b"APPLEDOUBLE_JUNK")
    (captures / u1 / f"._{u1}.dng").write_bytes(b"APPLEDOUBLE_INLINE_JUNK")
    (root / ".DS_Store").write_bytes(b"DSSTORE")

    inv = discover_captures(root)
    assert inv.total_dng_files_scanned == 3
    assert len(inv.unique_captures) == 3
    assert inv.duplicate_file_count == 0
    assert inv.captures_with_jpeg == 2
    assert inv.captures_with_json == 2
    assert inv.ignored_artifact_count >= 4

    by_id = {c.capture_id: c for c in inv.unique_captures}
    assert by_id[u1].dng_rel_path == f"Captures/{u1}/{u1}.dng"
    assert by_id[u1].jpeg_rel_path == f"Captures/{u1}/{u1}.jpg"
    assert by_id[u1].json_rel_path == f"Captures/{u1}/{u1}.json"
    assert by_id[u1].lens_name == "Wide"
    assert by_id[u1].sidecar_profile == "Authentic"

    assert by_id[u2].dng_rel_path == f"Captures/{u2}/{u2}.DNG"
    assert by_id[u2].jpeg_rel_path == f"Captures/{u2}/{u2}.JPEG"
    assert by_id[u2].json_rel_path == f"Captures/{u2}/{u2}.json"
    assert by_id[u2].lens_name == "Telephoto"

    assert by_id["49AE229D-STANDALONE"].has_jpeg is False
    assert by_id["49AE229D-STANDALONE"].has_json is False

    # Original directory structure & bytes completely preserved
    assert d1.is_file() and d2.is_file() and standalone.is_file()
    assert compute_sha256(d1) == by_id[u1].sha256


def test_sha256_duplicate_detection_prefers_richer_bundle_and_preserves_files(tmp_path: Path) -> None:
    root = tmp_path / "originals"
    payload = b"IDENTICAL_BAYER_RAW_PAYLOAD_XYZ_999999"

    # Bare duplicate sitting at root with a different filename
    bare_dup = _write_fake_capture(root, "COPY_AT_ROOT", payload, with_jpeg=False, with_json=False, dng_ext=".DNG")

    # Full PureRAW UUID bundle inside Captures/ with JPEG + JSON
    uuid = "743BAAD9-7102-4A33-9B40-D4F92F3D60AC"
    bundle_dng = _write_fake_capture(root / "Captures" / uuid, uuid, payload, with_jpeg=True, with_json=True)

    # Second duplicate inside another subfolder with JPEG only
    sub_dup = _write_fake_capture(root / "backup_copy", "OTHER_NAME", payload, with_jpeg=True, with_json=False)

    inv = discover_captures(root)
    assert inv.total_dng_files_scanned == 3
    assert len(inv.unique_captures) == 1
    assert inv.duplicate_file_count == 2
    assert len(inv.duplicate_groups) == 1

    canonical = inv.unique_captures[0]
    assert canonical.dng_path.resolve() == bundle_dng.resolve()
    assert canonical.has_jpeg is True
    assert canonical.has_json is True
    assert sorted(canonical.duplicate_rel_paths) == sorted(["COPY_AT_ROOT.DNG", "backup_copy/OTHER_NAME.dng"])

    # Read-only guarantee: none of the duplicates were deleted, moved, or renamed
    assert bare_dup.is_file() and bundle_dng.is_file() and sub_dup.is_file()
    assert compute_sha256(bare_dup) == compute_sha256(bundle_dng) == compute_sha256(sub_dup)
