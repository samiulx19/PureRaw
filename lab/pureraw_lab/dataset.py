"""Recursive read-only capture discovery, companion matching, and SHA-256 deduplication.

Supports PureRAW's native iOS ``Captures/<UUID>/`` directory layout (with ``.dng``,
``.jpg``, ``.json`` sidecars and ``index.json``) as well as flat or arbitrarily nested
RAW folders without requiring users to rename, move, or reorganize original files.
"""

from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

from .ingestion import compute_sha256

DNG_EXTENSIONS = {".dng"}
COMPANION_IMAGE_EXTENSIONS = (".jpg", ".jpeg", ".heic", ".heif", ".png")
IGNORED_DIR_NAMES = {"__macosx", ".git", ".venv", "__pycache__", ".pytest_cache"}
IGNORED_FILE_NAMES = {".ds_store", "thumbs.db", ".gitkeep", "index.json"}

# In-process stat-keyed SHA-256 cache so repeated UI reruns avoid re-hashing unchanged files.
_SHA256_CACHE: dict[tuple[str, int, int], str] = {}


def _cached_sha256(path: Path) -> str:
    st = path.stat()
    key = (str(path.resolve()), int(st.st_size), int(st.st_mtime_ns))
    digest = _SHA256_CACHE.get(key)
    if digest is None:
        digest = compute_sha256(path)
        _SHA256_CACHE[key] = digest
    return digest


def _is_ignored_path(rel_parts: tuple[str, ...], file_name: str) -> bool:
    if any(part.lower() in IGNORED_DIR_NAMES for part in rel_parts[:-1]):
        return True
    lower = file_name.lower()
    if lower in IGNORED_FILE_NAMES or file_name.startswith("._") or file_name.startswith("."):
        return True
    return False


def _safe_rel_posix(path: Path, root: Path) -> str:
    try:
        return path.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return path.name


def _read_lightweight_sidecar(json_path: Path | None) -> dict[str, Any]:
    if json_path is None or not json_path.is_file():
        return {}
    try:
        data = json.loads(json_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _match_companions_in_folder(
    dng_path: Path,
    folder_files: list[Path],
    dngs_in_folder: list[Path],
) -> tuple[Path | None, Path | None]:
    """Match companion JPEG/HEIC/PNG and JSON sidecar in the same directory without renaming."""
    stem_lower = dng_path.stem.lower()
    jpeg_match: Path | None = None
    json_match: Path | None = None

    # 1. Exact stem match (case-insensitive)
    img_candidates_exact: list[Path] = []
    img_candidates_folder: list[Path] = []
    json_candidates_folder: list[Path] = []

    for f in folder_files:
        if f == dng_path:
            continue
        ext = f.suffix.lower()
        name_lower = f.name.lower()
        if name_lower in IGNORED_FILE_NAMES or f.name.startswith("._") or f.name.startswith("."):
            continue
        if ext in COMPANION_IMAGE_EXTENSIONS:
            if f.stem.lower() == stem_lower:
                img_candidates_exact.append(f)
            else:
                img_candidates_folder.append(f)
        elif ext == ".json":
            if f.stem.lower() == stem_lower:
                json_match = f
            else:
                json_candidates_folder.append(f)

    def _pick_best_image(candidates: list[Path]) -> Path | None:
        if not candidates:
            return None
        priority = {ext: idx for idx, ext in enumerate(COMPANION_IMAGE_EXTENSIONS)}
        return sorted(candidates, key=lambda p: (priority.get(p.suffix.lower(), 99), p.name.lower()))[0]

    jpeg_match = _pick_best_image(img_candidates_exact)

    # 2. Single-capture subfolder fallback (e.g. PureRAW UUID directory with one DNG + one JPEG/JSON)
    if len(dngs_in_folder) == 1:
        if jpeg_match is None and len(img_candidates_folder) == 1:
            jpeg_match = img_candidates_folder[0]
        if json_match is None and len(json_candidates_folder) == 1:
            json_match = json_candidates_folder[0]

    return jpeg_match, json_match


@dataclass
class DiscoveredCapture:
    capture_id: str
    dng_path: Path
    dng_rel_path: str
    sha256: str
    file_size_bytes: int
    jpeg_path: Path | None = None
    jpeg_rel_path: str | None = None
    json_path: Path | None = None
    json_rel_path: str | None = None
    duplicate_rel_paths: list[str] = field(default_factory=list)
    requested_at: str | None = None
    lens_name: str | None = None
    iso: float | None = None
    exposure_seconds: float | None = None
    sidecar_profile: str | None = None
    capture_format: str | None = None

    @property
    def has_jpeg(self) -> bool:
        return self.jpeg_path is not None

    @property
    def has_json(self) -> bool:
        return self.json_path is not None

    @property
    def display_label(self) -> str:
        short_id = self.capture_id[:12] if len(self.capture_id) > 16 else self.capture_id
        parts = [short_id]
        if self.lens_name:
            parts.append(self.lens_name)
        if self.iso is not None:
            parts.append(f"ISO {int(round(self.iso))}")
        if self.exposure_seconds is not None and self.exposure_seconds > 0:
            if self.exposure_seconds < 0.5:
                parts.append(f"1/{int(round(1.0 / self.exposure_seconds))}s")
            else:
                parts.append(f"{self.exposure_seconds:.2f}s")
        badges = ["DNG"]
        if self.has_jpeg:
            badges.append("JPG")
        if self.has_json:
            badges.append("JSON")
        label = " · ".join(parts) + f" [{'+'.join(badges)}]"
        if self.duplicate_rel_paths:
            label += f" ({len(self.duplicate_rel_paths)} dup)"
        return label

    def to_dict(self) -> dict[str, Any]:
        return {
            "capture_id": self.capture_id,
            "dng_rel_path": self.dng_rel_path,
            "sha256": self.sha256,
            "file_size_bytes": self.file_size_bytes,
            "jpeg_rel_path": self.jpeg_rel_path,
            "json_rel_path": self.json_rel_path,
            "duplicate_rel_paths": list(self.duplicate_rel_paths),
            "requested_at": self.requested_at,
            "lens_name": self.lens_name,
            "iso": self.iso,
            "exposure_seconds": self.exposure_seconds,
            "sidecar_profile": self.sidecar_profile,
            "capture_format": self.capture_format,
        }


@dataclass
class DuplicateGroup:
    sha256: str
    canonical_rel_path: str
    duplicate_rel_paths: list[str]

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class DatasetInventory:
    root_dir: str
    total_dng_files_scanned: int
    unique_captures: list[DiscoveredCapture]
    duplicate_groups: list[DuplicateGroup]
    ignored_artifact_count: int
    captures_with_jpeg: int
    captures_with_json: int

    @property
    def duplicate_file_count(self) -> int:
        return sum(len(g.duplicate_rel_paths) for g in self.duplicate_groups)

    def to_dict(self) -> dict[str, Any]:
        return {
            "root_dir": self.root_dir,
            "total_dng_files_scanned": self.total_dng_files_scanned,
            "unique_capture_count": len(self.unique_captures),
            "duplicate_file_count": self.duplicate_file_count,
            "captures_with_jpeg": self.captures_with_jpeg,
            "captures_with_json": self.captures_with_json,
            "ignored_artifact_count": self.ignored_artifact_count,
            "duplicate_groups": [g.to_dict() for g in self.duplicate_groups],
            "unique_captures": [c.to_dict() for c in self.unique_captures],
        }

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, sort_keys=True)


def discover_captures(root_dir: Path) -> DatasetInventory:
    """Recursively discover all DNG captures under ``root_dir``, match companions, and deduplicate via SHA-256.

    Strictly read-only: never modifies, moves, or renames any file or directory.
    """
    root = Path(root_dir)
    if not root.exists():
        return DatasetInventory(
            root_dir=str(root),
            total_dng_files_scanned=0,
            unique_captures=[],
            duplicate_groups=[],
            ignored_artifact_count=0,
            captures_with_jpeg=0,
            captures_with_json=0,
        )

    root_resolved = root.resolve()
    ignored_count = 0
    folder_files_map: dict[Path, list[Path]] = {}
    folder_dngs_map: dict[Path, list[Path]] = {}

    for dirpath, dirnames, filenames in os.walk(root_resolved):
        cur_dir = Path(dirpath)
        # Prune ignored directories in-place so os.walk skips __MACOSX completely
        kept_dirs: list[str] = []
        for d in sorted(dirnames):
            if d.lower() in IGNORED_DIR_NAMES or d.startswith("."):
                ignored_count += 1
            else:
                kept_dirs.append(d)
        dirnames[:] = kept_dirs

        rel_dir_parts = cur_dir.relative_to(root_resolved).parts
        valid_files: list[Path] = []
        valid_dngs: list[Path] = []
        for fname in sorted(filenames):
            rel_parts = rel_dir_parts + (fname,)
            if _is_ignored_path(rel_parts, fname):
                ignored_count += 1
                continue
            fpath = cur_dir / fname
            if not fpath.is_file():
                continue
            valid_files.append(fpath)
            if fpath.suffix.lower() in DNG_EXTENSIONS:
                valid_dngs.append(fpath)

        if valid_dngs:
            folder_files_map[cur_dir] = valid_files
            folder_dngs_map[cur_dir] = valid_dngs

    # Build candidate DiscoveredCapture entries and group by SHA-256
    by_sha: dict[str, list[DiscoveredCapture]] = {}
    total_scanned = 0

    for folder in sorted(folder_dngs_map.keys()):
        folder_files = folder_files_map[folder]
        folder_dngs = folder_dngs_map[folder]
        for dng_path in folder_dngs:
            total_scanned += 1
            sha = _cached_sha256(dng_path)
            jpeg_path, json_path = _match_companions_in_folder(dng_path, folder_files, folder_dngs)
            sidecar = _read_lightweight_sidecar(json_path)

            capture_id = str(sidecar.get("captureID") or dng_path.stem)
            lens_info = sidecar.get("lens") if isinstance(sidecar.get("lens"), dict) else {}
            lens_name = lens_info.get("name") if isinstance(lens_info.get("name"), str) else None

            iso_val: float | None = None
            iso_list = sidecar.get("isoSpeedRatings")
            if isinstance(iso_list, list) and iso_list:
                try:
                    iso_val = float(iso_list[0])
                except Exception:
                    iso_val = None
            elif isinstance(sidecar.get("deviceAtRequest"), dict) and "iso" in sidecar["deviceAtRequest"]:
                try:
                    iso_val = float(sidecar["deviceAtRequest"]["iso"])
                except Exception:
                    iso_val = None

            exp_sec: float | None = None
            if "exposureSeconds" in sidecar:
                try:
                    exp_sec = float(sidecar["exposureSeconds"])
                except Exception:
                    exp_sec = None

            sidecar_profile: str | None = None
            render_diag = sidecar.get("renderDiagnostics")
            if isinstance(render_diag, dict) and isinstance(render_diag.get("recipe"), dict):
                prof = render_diag["recipe"].get("profile")
                if isinstance(prof, str):
                    sidecar_profile = prof

            cap = DiscoveredCapture(
                capture_id=capture_id,
                dng_path=dng_path,
                dng_rel_path=_safe_rel_posix(dng_path, root_resolved),
                sha256=sha,
                file_size_bytes=int(dng_path.stat().st_size),
                jpeg_path=jpeg_path,
                jpeg_rel_path=_safe_rel_posix(jpeg_path, root_resolved) if jpeg_path else None,
                json_path=json_path,
                json_rel_path=_safe_rel_posix(json_path, root_resolved) if json_path else None,
                requested_at=sidecar.get("requestedAt") if isinstance(sidecar.get("requestedAt"), str) else None,
                lens_name=lens_name,
                iso=iso_val,
                exposure_seconds=exp_sec,
                sidecar_profile=sidecar_profile,
                capture_format=sidecar.get("captureFormat") if isinstance(sidecar.get("captureFormat"), str) else None,
            )
            by_sha.setdefault(sha, []).append(cap)

    unique_captures: list[DiscoveredCapture] = []
    duplicate_groups: list[DuplicateGroup] = []

    for sha, candidates in by_sha.items():
        # Prefer the richest matched capture (JPEG + JSON > JPEG or JSON > bare DNG), then deterministic path order
        ranked = sorted(
            candidates,
            key=lambda c: (
                -(int(c.has_jpeg) + int(c.has_json)),
                -int(c.has_json),
                c.dng_rel_path.lower(),
            ),
        )
        canonical = ranked[0]
        if len(ranked) > 1:
            dups = [c.dng_rel_path for c in ranked[1:]]
            canonical.duplicate_rel_paths = dups
            # If a duplicate happened to carry a missing companion (unlikely, defensive), keep canonical clean & report dup
            duplicate_groups.append(
                DuplicateGroup(
                    sha256=sha,
                    canonical_rel_path=canonical.dng_rel_path,
                    duplicate_rel_paths=dups,
                )
            )
        unique_captures.append(canonical)

    # Sort deterministically: timestamped captures first (newest -> oldest), then relative path
    unique_captures.sort(
        key=lambda c: (
            0 if c.requested_at else 1,
            "" if not c.requested_at else c.requested_at,
            c.dng_rel_path.lower(),
        )
    )
    duplicate_groups.sort(key=lambda g: g.canonical_rel_path.lower())

    return DatasetInventory(
        root_dir=str(root_resolved),
        total_dng_files_scanned=total_scanned,
        unique_captures=unique_captures,
        duplicate_groups=duplicate_groups,
        ignored_artifact_count=ignored_count,
        captures_with_jpeg=sum(1 for c in unique_captures if c.has_jpeg),
        captures_with_json=sum(1 for c in unique_captures if c.has_json),
    )
