"""Compile PureRAW Vulkan compute GLSL shaders to embedded SPIR-V C++ header."""
from pathlib import Path
import struct, subprocess, sys

root = Path(__file__).resolve().parent
ndk_root = root.parents[1] / ".tools" / "sdk" / "ndk"
glslc_candidates = list(ndk_root.rglob("glslc.exe"))
if not glslc_candidates:
    sys.exit("glslc.exe not found under Android/.tools/sdk/ndk")
glslc = sorted(glslc_candidates)[-1]

shaders = [
    ("kSpv_norm_alt", "norm_alt.comp"),
    ("kSpv_pyr_l0", "pyr_l0.comp"),
    ("kSpv_pyr_down", "pyr_down.comp"),
    ("kSpv_ref_init", "ref_init.comp"),
    ("kSpv_align_level", "align_level.comp"),
    ("kSpv_align_median", "align_median.comp"),
    ("kSpv_fft_wiener_merge", "fft_wiener_merge.comp"),
    ("kSpv_finalize_burst", "finalize_burst.comp"),
    ("kSpv_sr_lk_refine", "sr_lk_refine.comp"),
    ("kSpv_sr_robustness", "sr_robustness.comp"),
    ("kSpv_sr_gather", "sr_gather.comp"),
    ("kSpv_sr_resolve", "sr_resolve.comp"),
    ("kSpv_chroma_denoise", "chroma_denoise.comp"),
    ("kSpv_chroma_denoise_planar", "chroma_denoise_planar.comp"),
    ("kSpv_g6_stats", "g6_stats.comp"),
    ("kSpv_g6_render", "g6_render.comp"),
    ("kSpv_g7_stats", "g7_stats.comp"),
    ("kSpv_g7_render", "g7_render.comp"),
]

out_header = root.parent / "vulkan_shaders_spv.h"
lines = [
    "#pragma once",
    "// Auto-generated from Android/native/shaders/*.comp via glslc -O --target-env=vulkan1.1.",
    "#include <cstdint>",
    "#include <cstddef>",
    "",
    "namespace pure::vk_spv {",
    "",
]

for sym, fname in shaders:
    src = root / fname
    spv = root / (fname + ".spv")
    cmd = [str(glslc), "-O", "--target-env=vulkan1.1", str(src), "-o", str(spv)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        sys.stderr.write(f"FAILED {fname}:\n{res.stdout}\n{res.stderr}\n")
        sys.exit(res.returncode)
    data = spv.read_bytes()
    assert len(data) % 4 == 0, f"Unaligned SPIR-V {fname}"
    words = struct.unpack(f"<{len(data)//4}I", data)
    spv.unlink()
    lines.append(f"static constexpr uint32_t {sym}[{len(words)}] = {{")
    for i in range(0, len(words), 8):
        chunk = ", ".join(f"0x{w:08x}u" for w in words[i:i+8])
        lines.append(f"    {chunk},")
    lines.append("};")
    lines.append("")
    print(f"OK {fname:24s} -> {len(data):5d} bytes ({len(words)} SPIR-V words)")

lines.append("} // namespace pure::vk_spv")
lines.append("")
out_header.write_text("\n".join(lines), encoding="utf-8")
print(f"Wrote {out_header} ({out_header.stat().st_size} bytes)")
