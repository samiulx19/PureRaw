# Research checkpoint | complete

**Branch:** `codex/engine-v2-research`, based on V0.6 `09d40ed6a3b31ce13f5e4d7fb43a2601fc8ef9f4`. The research files and prior PROJECT_CONTEXT.md belong to the isolated checkout.

| Completed | Artifact |
|---|---|
| Decoder, numerical stage order and calibration correction | ENGINE_SPEC.md §§1–2 |
| Tone curve, creative colour, gamut and texture | ENGINE_SPEC.md §§3–5, reference_engine.py, experimental_profiles.json |
| Data provenance, paired-image fitting and limits | REFERENCE_FITTING.md and fit_pairs in reference_engine.py |
| Oracle, independent expectations, port tasks and physical acceptance | test_vectors.json and ANTIGRAVITY_HANDOFF.md |

**Executed locally:** Windows, existing Lab interpreter, rawpy 0.28.0 / LibRaw 0.22.2, NumPy 2.5.5, SciPy 1.18.1. `python -B reference_engine.py` passed 42 array comparisons (including five end-to-end Signature colours), 16 extreme tone parameter combinations with one-sided grey-slope checks, plus monotonicity, finite/bounded output and transfer invariants on 8,192 ramp samples and 8,192 random signed/high-range pixels per profile. A temporary, artificial RGGB DNG with five known levels passed through actual LibRaw; the measured adjacent 1-stop luminance ratios were 2.000509, 2.000191, 2.000190 and 2.000048.

**Synthetic fitting experiment:** 768 generated training tiles, 384 fresh held-out tiles, deterministic seed 1337. Unweighted mean Euclidean Oklab distance on the held-out tiles was 0.01703265 with the starting profile and 0.00012324 after the ten-parameter fit. Distances are in native Oklab units. Both splits came from the same mathematical renderer with known parameters. This verifies numerical recovery under the assumed model. It supplies no camera or aesthetic validation.

**Open evidence:** Real DNG clipping, native-module availability, WB under difficult spectra, spatial shading, skin and highlight preference, independent chart scores, cross-decoder equivalence, real paired-reference fit and mobile performance. No photographs were incorporated. No production CI/build was necessary for this isolated reference.

**Next action for Antigravity:** Run the oracle, add the versioned Lab input boundary, then acquire the iPhone Wide chart/bracket pilot before turning on any fitted correction. See ANTIGRAVITY_HANDOFF.md for the capture count and decision thresholds.
