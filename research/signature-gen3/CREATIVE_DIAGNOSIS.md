# PureRAW Signature Generation 3 — Creative Diagnosis (`CREATIVE_DIAGNOSIS.md`)

**Date:** 2026-12-11  
**Baseline Audited:** Astra `PureRAW-Signature-G2.1` (`codex/signature-gen2` @ `bb3acf5`) on `PureRAW-decoder-v2-r2`

---

## 1. Root-Cause Diagnosis: Why Gen 2.1 Candidates Appeared Nearly Identical

Human review of the Gen 2.1 anonymous sheets found all three candidates (`Authentic`, `Classic`, `Atmospheric`) nearly indistinguishable at ordinary viewing size (`mean Oklab ΔE vs Neutral`: Authentic `0.00495`, Classic `0.01790`, Atmospheric `0.00679` — all more conservative than old V2 Signature `0.02277`).

Code inspection of `research/signature-gen2/signature_reference.py` and `signature_candidates.json` plus isolated component ablations (`02_component_ablation_A_to_E_overview.jpg`) identified **five compounding mechanisms** that suppressed creative identity:

1. **Clustered, Near-Neutral Tone Curves:**
   - All three Gen 2.1 candidates raised `grey` *above* Neutral (`0.184–0.190` vs `0.180`) while keeping `toe` very shallow (`1.10–1.235` vs Neutral `1.15`) and `slope` mild (`1.035–1.285`).
   - Result: Shadow weight remained milky/lifted (`blocked shadow 0.04%–0.13%`), removing the grounded dark anchor and midtone separation observable in Xiaomi Leica Authentic and traditional digital camera JPEGs (`PHOTOGRAPHIC_REFERENCE_STUDY.md`).
2. **Triple Multiplicative Attenuation on Hue, Chroma & Density:**
   - Every spline output `(angle, chroma, density)` was simultaneously attenuated by:
     - Uniform cubic B-spline averaging `(1, 4, 1)/6`,
     - Early upper-luminance roll-off (`1 - ramp(base, 0.47, 0.87)` — tapering colour character starting at sRGB `0.72`!),
     - Narrow neutral/muted-chroma ramp (`ramp(c, 0.008, 0.043)`), AND
     - Aggressive high-chroma suppression (`Q = 1 - ramp(c, 0.10, 0.22)` choking gain down to `0` on rich produce/foliage).
   - Combined with conservative bounds (`|D| <= 10°`, `|U| <= 0.30`, `|J| <= 0.25 stops`), real pixels often received only `1–3°` hue shift, `+3%–8%` chroma, and `0.04–0.10` stops of density — below ordinary viewing-size discrimination.
3. **Microcontrast Disabled & Over-Clamped:**
   - Gen 2.1 disabled `micro_y` (`amount = 0`) for primary comparisons.
   - Even when enabled up to `0.30` in our Stage 1 ablation (`microcontrast_100pct/`), `micro_y`'s tight `5×5` (`radius=2px`) morphological clamp against a `σ = 2.5 → 11 px` Difference-of-Gaussians band suppressed ~90% of genuine medium-scale relief (`mean ΔE <= 0.001`), rendering it virtually invisible at 100%.
4. **Absence of Optical & Tonal-Atmosphere Dimensions:**
   - Keeping strict zero radial falloff and strict zero shadow/highlight tonal balance on *every* candidate prevented the third expressive direction (`Atmospheric` / `Character`) from separating visually from neutral documentary renderings.

---

## 2. Targeted Mathematical Extensions (`research/signature-gen3/signature_g3.py`)

Rather than rewriting the core imaging engine, `PureRAW-Signature-G3.0` preserves Astra's exact `PureRAW-decoder-v2-r2` contract, homogeneity-normalized Oklab selector, `C²` 12-sector periodic cubic B-spline, odds-based density, and exact-luminance neutral-ray `gamut_v2`, while introducing five targeted, numerically bounded extensions:

1. **Un-Choked Chroma & Luminance Gating:**
   - `c_gate = ramp(c, 0.006, 0.028)` protects pure neutrals (`C < 0.006`) while letting muted warm/green materials respond.
   - `lit = ramp(base, 0.003, 0.045) * (1 - ramp(base, 0.62, 0.94))` preserves colour substance into lit midtones while protecting clipped whites.
   - `protect = 1 - 0.65 * ramp(c, 0.14, 0.28)` tapers vivid colours smoothly to a `0.35` floor instead of choking to `0`, letting `gamut_v2` handle gamut boundaries continuously.
2. **Expanded Validated Parameter Bounds & Smooth Black Anchor:**
   - `|D| <= 20°` with cyclic step `<= 20°` (strictly non-folding: guaranteed `dH'/dH >= 0.333`), `|U| <= 0.60`, `|J| <= 0.70 stops`, `slope ∈ [0.85, 1.85]`, `toe ∈ [1.00, 2.15]`, plus optional smooth `C¹` black anchor `y_eff = y^2 / (y + ba)` (`ba ∈ [0, 0.008]`) that grounds lifted shadow floors without crushing real black detail (`0 → 0`).
3. **Edge-Preserving Guided-Filter Natural Microcontrast (`micro_luminance`):**
   - Replaces unguided DoG + `5×5` clamp with a resolution-scaled Guided Filter band (`r_lo = 2px`, `r_hi = 18px` @ 4032px, `eps = 0.012 / 0.18`), ISO noise attenuation, and broad-window (`r_hi`) range clamping.
   - Verified numerically: **exact `0.0` overshoot/undershoot on 3-stop hard step edges**, `1.00005` flat-noise SD ratio at ISO 50 (`1.00002` at ISO 800), and **`0.0` tile seam error**.
4. **Optional Natural Wide-Radius Optical Falloff (`vignette_stops ∈ [0, 0.75]`):**
   - Smooth scene-linear radial roll-off (`2^(-v * r^2.7)`), OFF (`0.0`) for Documentary, subtle (`0.22`) for Classic, expressive (`0.42`) for Character.
5. **Optional Bounded Shadow/Highlight Tonal Balance (`split_tone`):**
   - Strictly `0.0` on Documentary & Classic (exact neutral spread `1.19e-7`); restrained cool-shadow / warm-highlight balance on Character, anchored cleanly to `0` at pure black and specular white.
