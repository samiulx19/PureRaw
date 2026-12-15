# PureRAW Signature Generation 3 — Pilot Experiment Results (`EXPERIMENT_RESULTS.md`)

**Date:** 2026-12-11  
**Branch:** `research/signature-gen3` (isolated from `milestone/v0.7.2` @ `0c26ab1` and `codex/signature-gen2` @ `bb3acf5`)  
**Engine / Decoder:** `PureRAW-Signature-G3.0` on qualified `PureRAW-decoder-v2-r2` (`0.00` user EV)  
**Pilot Cohort:** 5 representative development captures ONLY (`#07` direct-sun portrait, `#08` soft-light portrait, `#11` backlit street/shop, `#15` vegetable market, `#16` leafy vegetation). **Zero reserved evaluation captures accessed (`0 / 6`).**  
**Decision Status:** Pending human blind review. **No winning candidate is declared.**

---

## 1. Stage 1 — Controlled Strength Sweep (`0×`–`4×`) & Isolated Component Ablations (`A`–`E`)

Using Astra's Gen 2.1 `Classic` as `1×` and applying bounded interpolation relative to `Neutral (0×)` (`01_strength_sweep_0x_to_4x_overview.jpg`, `02_component_ablation_A_to_E_overview.jpg`):

| Pilot Scene | `1× G2.1` ΔE vs N | `1× G3` ΔE vs N | `2× G3` ΔE vs N | `3× G3` ΔE vs N | `4× G3` ΔE vs N | Ablation Dominant Drivers (2.5×) |
| --- | --: | --: | --: | --: | --: | --- |
| `#07` Direct-sun portrait | `0.0237` | `0.0248` | `0.0414` | `0.0527` | `0.0590` | Tone (`0.050`) + Chroma/Density (`0.008`) |
| `#08` Soft-light portrait | `0.0199` | `0.0203` | `0.0352` | `0.0460` | `0.0524` | Tone (`0.039`) + Chroma/Density (`0.014`) |
| `#11` Backlit street/shop | `0.0224` | `0.0230` | `0.0386` | `0.0492` | `0.0552` | Tone (`0.047`) + Chroma/Density (`0.006`) |
| `#15` Vegetable market | `0.0235` | `0.0239` | `0.0408` | `0.0522` | `0.0589` | Tone (`0.046`) + Chroma/Density (`0.017`) |
| `#16` Leafy vegetation | `0.0240` | `0.0242` | `0.0422` | `0.0542` | `0.0610` | Tone (`0.038`) + Chroma/Density (`0.031`) + Hue (`0.007`) |

- **Visual sweet spot:** `2×` to `2.5×` produces immediate camera-like dimensionality (grounded shadows, lush greens/reds, solid black fabrics) while `4×` over-darkens backlit shadows (`#11`) and pushes portrait skin contrast too hard (`#07`, `#08`).

---

## 2. Stage 2 — Three Differentiated Gen 3 Candidates

Complete recipes in `research/signature-gen3/signature_g3_candidates.json`:

| Candidate | Core Visual Identity | Tone (`grey / slope / toe / sh / ba`) | Vignette | Guided MC | Split-Tone |
| --- | --- | --- | --: | --: | --- |
| **PureRAW Documentary** | Faithful, grounded documentary look; strict neutral greys, natural skin & honest greens. | `0.186 / 1.24 / 1.32 / 1.65 / 0.0012` | `0.00` | `0.12` | OFF |
| **PureRAW Classic** | Xiaomi Leica Authentic-inspired weight: sculptural shadows, deep emerald greens, crimson reds, luminous skin, tactile 3D relief. | `0.181 / 1.42 / 1.46 / 1.58 / 0.0020` | `0.22` | `0.24` | OFF |
| **PureRAW Character** | Atmospheric editorial look: open creamy shadows, long highlight roll-off, olive-moss greens, terracotta warmth, subtle cool/warm split & optical framing. | `0.188 / 1.18 / 1.22 / 0.92 / 0.0008` | `0.42` | `0.18` | Subtle (`±0.0045`) |

### Pairwise Oklab Differentiation Matrix (Mean Across 5 Pilot Scenes)

| Pair | Mean Oklab ΔE | Interpretation |
| --- | --: | --- |
| `Neutral` vs `Old V2 Signature` | `0.02449` | Existing baseline reference |
| `Neutral` vs **`Gen3 Documentary`** | `0.02484` | Restrained, grounded documentary step |
| `Neutral` vs **`Gen3 Classic`** | **`0.05427`** | **> 2.2× stronger separation than Old Signature, > 3× stronger than Gen 2.1 Classic** |
| `Neutral` vs **`Gen3 Character`** | `0.02332` | Distinct hue/atmosphere & optical character (olive greens + warm highlights + vignette) |
| **`Documentary` vs `Classic`** | **`0.03078`** | Clearly visible contrast & density separation at normal viewing size |
| **`Classic` vs `Character`** | **`0.03555`** | Strongest editorial divergence (deep emerald/sculpted vs olive/airy/warm) |
| **`Documentary` vs `Character`** | `0.01234` | Distinct hue/green/vignette character despite similar midtone brightness (`0.0176` on foliage `#16`) |

---

## 3. Numerical Regression Verification (`verify_g3.py` & Unmodified V2 Oracle)

- **Unmodified `research/engine-v2/reference_engine.py`:** **PASSED** (`42` array comparisons, `8,192` samples/profile, stop ratios `~2.000`).
- **`research/signature-gen3/verify_g3.py`:** **PASSED**

| Candidate | Float32 Max Err | Max 8-bit Code Err | Min Ray `dY` (96 rays) | Neutral Max Spread | Hue Slope `[min, max]` | Tile Err (MC OFF / ON) |
| --- | --: | --: | --: | --: | --- | --: |
| **Documentary** | `9.62e-06` | `1.0` | `+4.04e-08` | `1.19e-07` | `[0.933, 1.104]` | `0.0 / 0.0` |
| **Classic** | `6.41e-06` | `1.0` | `+5.21e-09` | `1.19e-07` | `[0.860, 1.252]` | `0.0 / 0.0` |
| **Character** | `3.84e-06` | `0.0` | `+1.53e-07` | `0.0513` *(bounded split)* | `[0.735, 1.238]` | `0.0 / 0.0` |

- **Guided-Filter Microcontrast:** `step_overshoot_hi = 0.0`, `step_undershoot_lo = 0.0`, `flat_noise_sd_ratio_iso50 = 1.000052`, `flat_noise_sd_ratio_iso800 = 1.000023`.

---

## 4. Review Instructions & Generalization Risks

1. Review `blind_review/blind_07.jpg .. blind_16.jpg` first using `blind_review/00_Scorecard.txt` before opening `blind_key_open_last/99_Reveal_Key.txt`.
2. Inspect `candidates_technical/`, `crops_100pct/` (including `Classic MC OFF` vs `MC ON`), and `microcontrast_guided_100pct/` (`0.00` to `0.36`).
3. **Generalization Watch-List (Not Yet Tested on All 21 Captures or Fresh Daylight/Night Sets):**
   - `Classic` deep shadows (`toe=1.46`, `black_anchor=0.0020`) must be verified on low-light ISO 500+ interiors (`#09`, `#21`) and night street scenes before any full-cohort freeze.
   - `Character` warm highlight split-tone and olive green shift must be checked on fluorescent interiors and neutral concrete/plaster architecture.
   - Full 21-scene rendering and reserved-cohort validation will only proceed after human review approves a promising direction.
