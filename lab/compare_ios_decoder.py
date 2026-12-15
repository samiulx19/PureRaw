"""CLI entrypoint for comparing an exported iOS CIRAWFilter qualification bundle against LibRaw v2-r2.

Usage:
    python lab/compare_ios_decoder.py --bundle path/to/PureRAW-DecoderQual-*.zip --dng path/to/original.dng --out-dir lab/workspace/outputs/ios-decoder-compare
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

LAB_DIR = Path(__file__).resolve().parent
if str(LAB_DIR) not in sys.path:
    sys.path.insert(0, str(LAB_DIR))

from pureraw_lab.ios_decoder_compare import compare_ios_bundle_against_libraw, render_comparison_markdown


def main() -> None:
    parser = argparse.ArgumentParser(description="Compare exported iOS CIRAWFilter linear bundle against LibRaw v2-r2.")
    parser.add_argument("--bundle", required=True, type=Path, help="Path to exported iOS qualification .zip or directory.")
    parser.add_argument("--dng", required=True, type=Path, help="Path to the exact matching original Bayer DNG.")
    parser.add_argument("--out-dir", type=Path, default=LAB_DIR / "workspace" / "outputs" / "ios-decoder-compare", help="Output directory for JSON and Markdown reports.")
    parser.add_argument("--allow-sha-mismatch", action="store_true", help="Do not abort on SHA-256 mismatch (debugging only).")
    args = parser.parse_args()

    report = compare_ios_bundle_against_libraw(
        args.bundle,
        args.dng,
        strict_sha_match=not args.allow_sha_mismatch,
    )
    args.out_dir.mkdir(parents=True, exist_ok=True)
    stem = args.bundle.stem
    json_path = args.out_dir / f"{stem}-comparison.json"
    md_path = args.out_dir / f"{stem}-comparison.md"
    json_path.write_text(json.dumps(report, indent=2, sort_keys=True), encoding="utf-8")
    md_path.write_text(render_comparison_markdown(report), encoding="utf-8")
    print(f"Wrote comparison reports:\n  JSON: {json_path}\n  MD:   {md_path}")


if __name__ == "__main__":
    main()
