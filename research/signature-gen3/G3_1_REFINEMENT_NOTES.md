# PureRAW Signature G3.1 — Parameter Refinement Notes & Exposure Robustness (`G3_1_REFINEMENT_NOTES.md`)

**Date:** 2026-12-11  
**Baseline Preserved:** `PureRAW-Signature-G3.0` (`research/signature-gen3/signature_g3_candidates.json`)  
**Refined Recipes:** `PureRAW-Signature-G3.1` (`research/signature-gen3/signature_g3_1_candidates.json`)  
**Cohort Scope:** All 15 development captures (`#01–#04, #06–#09, #11, #15–#17, #19–#21`). **Zero reserved captures accessed (`0 / 6`).**

---

## 1. Visual Audit of G3.0 Across All 15 Development Captures & Portrait Study

Before editing any parameter, we rendered all 15 development captures with G3.0 (`g30_baseline_15/`) and ran an isolated 4-factor portrait decomposition study on `#08` (soft-light portrait) and `#09` (ISO 500 mirror portrait) separating Hue, Chroma, Skin Density, and Tonal Contrast (`portrait_study/`):

1. **Source Clipping Confirmation on `#07` (Direct-Sun Portrait Stress Test):**
   - Verified directly at sensor CFA level: **`2.15%`** of raw Bayer pixels saturate at `white_level = 4095`. Confirmed consistent with owner manual RAW editing — `#07` is retained strictly as a highlight-transition stress test, not an engine defect.
2. **Portrait Factor Study (`#08`, `#09`):**
   - **Tonal contrast & midtone placement (`grey` + `slope` + `toe`)** was the dominant lever lifting `#08` from "acceptable/flat" into crisp, natural 3D presence: raising `grey` toward `0.191–0.194` with controlled `slope (1.30–1.44)` and moderated `toe (1.24–1.35)` lifted facial dimensionality without washing out dark fabrics.
   - **Skin hue & density:** Negative red-sector hue (`-4.5°` in G3.0 Classic) bled slightly ruddy/pink into sector 2 (`60°` skin); keeping sector 2 hue gently positive (`+0.5°` to `+2.0°`) and skin density slightly negative (`-0.02` to `-0.09`) preserved luminous, natural skin tones.
3. **Cross-Scene Weaknesses Identified on G3.0 (All 15 Development Scenes):**
   - **`G3.0 Classic`:** Excessive shadow blocking on `#04` (`11.92% <= 4/255`), `#15` (`2.91%`), and `#11` (`1.00%`); overall luminance `0.027–0.059` darker than Neutral; ruddy red bleed on `#08` skin; overly cool/dark greens (`+9°`, `density +0.50`) compared to owner-preferred Documentary greens.
   - **`G3.0 Documentary`:** Preferred greens and natural skin tones, but `#04` showed `5.00%` shadow blocking and `#08` portrait midtones sat slightly flat (`grey=0.186`).
   - **`G3.0 Character`:** Preferred luminous skin, but `vignette = 0.42` + `split_tone` (`neutral_max_spread = 0.051`) tinted neutral bright walls/concrete (`#01, #06, #08, #19, #20, #21`) slightly warm with visible corner darkening.

---

## 2. Exact Parameter Changes (G3.0 → G3.1) & Visual Justification

### A. `PureRAW Documentary` (G3.0 → G3.1)
| Parameter | G3.0 | G3.1 | Justification |
| --- | --: | --: | --- |
| `tone.grey / slope / toe / shoulder / black_anchor` | `0.186 / 1.24 / 1.32 / 1.65 / 0.0012` | `0.194 / 1.30 / 1.24 / 1.62 / 0.0005` | Improves `#08` portrait presence & cuts `#04` blocked shadows from `5.00% → 2.27%` (`#15: 0.52% → 0.04%`). |
| `density_stops[2]` (60° skin) | `+0.03` | `-0.02` | Subtle skin luminosity lift while keeping 100% of G3.0's preferred green spline & skin hue/chroma verbatim. |
| `microcontrast.amount` | `0.12` | `0.14` | Mild organic texture clarity (Guided Filter, zero overshoot, zero ISO 500 noise boost). |
| **Preserved Unchanged** | All 12 `hue_degrees`, all 12 `chroma_delta`, green `density_stops[4..6]`, `vignette=0.0`, `split_tone=OFF` | Identical | Preserves owner-preferred green and neutral skin rendering. |

### B. `PureRAW Classic` (G3.0 → G3.1)
| Parameter | G3.0 | G3.1 | Justification |
| --- | --: | --: | --- |
| `tone.grey / slope / toe / shoulder / black_anchor` | `0.181 / 1.42 / 1.46 / 1.58 / 0.0020` | `0.191 / 1.44 / 1.35 / 1.54 / 0.0009` | Eliminates underexposed appearance across all 15 scenes; cuts blocked shadows (`#04: 11.92% → 6.69%`, `#11: 1.00% → 0.13%`, `#15: 2.91% → 0.95%`). |
| `hue_degrees[0..2]` (red → skin) | `-3.0, -4.5, +0.5°` | `-2.0, -2.0, +1.0°` | Removes ruddy red-sector B-spline bleed into human skin while retaining rich crimson reds. |
| `chroma_delta[0..2]` & `density_stops[2]` | `+0.28/+0.30/+0.12`, `+0.05` | `+0.24/+0.24/+0.10`, `-0.04` | Natural luminous skin tones against dense shadows and deep colours. |
| `hue_degrees[4..6]` & `density_stops[4..6]` (greens) | `+6.5/+9.0/+4.0°`, `+0.38/+0.50/+0.42` | `+3.5/+5.5/+2.5°`, `+0.28/+0.38/+0.32` | Keeps richer botanical density than Documentary without turning greens artificially cool/dark blue-emerald. |
| `vignette_stops` / `microcontrast` | `0.22` / `0.24` | `0.16` / `0.22` | Cleaner indoor corners while retaining sculptural optical presence. |

### C. `PureRAW Character` (G3.0 → G3.1)
| Parameter | G3.0 | G3.1 | Justification |
| --- | --: | --: | --- |
| `tone.grey / slope / toe / shoulder / black_anchor` | `0.188 / 1.18 / 1.22 / 0.92 / 0.0008` | `0.194 / 1.22 / 1.18 / 0.96 / 0.0004` | Cleaner midtone life on `#08`, open creamy shadows (`#04: 2.88% → 1.59%`), smooth highlight roll-off. |
| `split_tone` (`sh_a/sh_b/hi_a/hi_b`) | `-0.0012/-0.0045/+0.0010/+0.0035` | `-0.0007/-0.0024/+0.0005/+0.0018` | Cuts neutral-wall tint in half (`neutral_max_spread: 0.051 → 0.026`) so concrete/plaster stays authentic rather than filter-tinted. |
| `vignette_stops` | `0.42` | `0.28` | Keeps recognizable optical framing without dark wall-corner artifacts on `#06, #08, #21`. |
| `hue_degrees[4..6]` & `chroma_delta[4..6]` (greens) | `-13.5/-14.5/-8.5°`, `-0.16/-0.24/-0.22` | `-9.5/-10.5/-6.0°`, `-0.10/-0.15/-0.14` | Preserves warm editorial olive-moss identity while avoiding overly dry/desaturated vegetation. |

---

## 3. Exposure Robustness (`-1.0` to `+1.0 EV`) & Four-Stage Clipping Distinction

Evaluated on `#07` (direct-sun stress test), `#08` (soft portrait), `#11` (backlit street), and `#15` (vegetable market) in `exposure_robustness/exposure_robustness_metrics.json`:

1. **Stage 1 — Sensor RAW CFA Clipping (Physical, Unrecoverable):** Fixed at capture (`#07: 2.15%`, `#11: 7.41%`, `#15: 0.04%`, `#08: 0.00%`). Post-capture `-1.0 EV` lowers output brightness smoothly but **cannot recover** detail already saturated at sensor `white_level = 4095` (as visibly confirmed on `#07`'s sunlit forehead core at `-1.0 EV`).
2. **Stage 2 — Decoder `uint16` Rails (`PureRAW-decoder-v2-r2`):** LibRaw `Blend` keeps blended highlight ratios neutral across all four scenes prior to `float32` WB+BE normalization (`exact_max` near `0%` on `#08, #15`, clean neutral white on `#07, #11`).
3. **Stage 3 — Creative Pre-Gamut Linear Demand (`Y > 1.0`):** Increases smoothly with `+0.5/+1.0 EV` and flows directly into Engine 2.0's `C¹` highlight shoulder without abrupt clipping or hue folding.
4. **Stage 4 — Final sRGB Output Clipping (`all channels >= 0.99`):** Remains smoothly bounded across `-1.0` to `+1.0 EV` with zero false magenta/cyan boundary bands on all three G3.1 profiles.

---

## 4. Numerical Regression Verification (G3.0 + G3.1 + Unmodified V2 Oracle)

- **Unmodified V2 Oracle (`research/engine-v2/reference_engine.py`):** **PASSED** (`42` array comparisons, `8,192` samples/profile, stop ratios `~2.000`).
- **`verify_g3.py` (Both G3.0 and G3.1 verified):** **PASSED**
  - G3.1 `Documentary`: `float_max_err = 7.81e-6`, `neutral_max_spread = 1.19e-7`, `hue_slope = [0.933, 1.104]`, `tile_err = 0.0 / 0.0`.
  - G3.1 `Classic`: `float_max_err = 4.40e-6`, `neutral_max_spread = 1.19e-7`, `hue_slope = [0.898, 1.153]`, `tile_err = 0.0 / 0.0`.
  - G3.1 `Character`: `float_max_err = 6.68e-6`, `neutral_max_spread = 0.0263`, `hue_slope = [0.792, 1.186]`, `tile_err = 0.0 / 0.0`.
  - Guided-Filter Microcontrast: `step_overshoot_hi = 0.0`, `step_undershoot_lo = 0.0`, `flat_noise_sd_ratio_iso50 = 1.000052`, `iso800 = 1.000023`.
