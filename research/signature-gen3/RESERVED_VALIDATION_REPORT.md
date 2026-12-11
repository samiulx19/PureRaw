# PureRAW Signature G3.1 — Frozen Reserved-Cohort Validation Report

**Date:** 2026-12-11 (UTC)  
**Research Branch:** `research/signature-gen3` (continuing from approved G3.1 development checkpoint `63aab7cf43712b78e9054b2070a1171af66ed0cd`)  
**Frozen Profiles Evaluated:** `V2 Neutral`, `G3.1 Documentary` (provisional default), `G3.1 Classic`, `G3.1 Character`  
**Decoder Policy:** `PureRAW-decoder-v2-r2` (`highlight_mode=2` Blend, single camera WB, single WB-headroom + `BaselineExposure` linear Rec.2020/D65 float32 normalization)  
**Primary Controlled Condition:** `0.00 EV`, zero parameter modifications before, during, or after reserved-cohort access.  
**Production Baseline Status:** Production `milestone/v0.7.2` (`0c26ab1`), Astra `codex/signature-gen2` (`bb3acf5`), and iOS V0.5 (`org.pureraw.camera`) remain completely untouched.

---

## 1. Frozen Artifact SHA-256 Lock Verification

Pre-validation and post-validation SHA-256 hashes were computed over all 8 frozen engine, decoder, profile, and verification files recorded in `FROZEN_MANIFEST_G3_1.json`. **All 8/8 hashes matched byte-for-byte (`pre_post_hashes_match = true`).**

| Artifact | Pre & Post SHA-256 (Verified Identical) |
| :--- | :--- |
| `research/signature-gen3/signature_g3_1_candidates.json` | `6389ae5acce342d427698574fa8d75cee99e1edf79cdbff556f3b9cf30b11ce5` |
| `research/signature-gen3/signature_g3.py` | `06ed02eefe3fdf902076a488bac7c9af79c75d8b2f99903eaa9f831938951d8e` |
| `research/signature-gen3/verify_g3.py` | `4ae74f0aafbf715506b92178abcfabf8d12589970904edef8f6ef29c2434b9c0` |
| `research/signature-gen3/signature_g3_candidates.json` | `8fae1f3feab8ad0984e0813e6342409ec431414602806e928e94948483967c9d` |
| `research/engine-v2/experimental_profiles.json` | `ab7e6010ea3d00db6c47b90bc221c72156a426b97ab60be3dfa07628e017b429` |
| `research/engine-v2/reference_engine.py` | `ed6a7388d89fcd74eb7ab1dce88e19a3322ea57e37d42b3c32bb324bf51ee6bd` |
| `lab/pureraw_lab/decoder_v2.py` | `4d36e909507cad878ac0e9af87712dd622f221e17adb9d79ec3f2807a9fcb278` |
| `lab/pureraw_lab/engine_v2.py` | `664c8472f7404afaf1f2c0be480becad0d90d8d25403860c7f0e644901663365` |

---

## 2. Pre-Validation Numerical Verification (All Passed — Zero Thresholds Relaxed)

### 2.1 Unmodified V2 Reference Oracle (`research/engine-v2/reference_engine.py`)
- **42** numerical array comparisons passed (`8,192` random signed/high-range pixels + `8,192` monotonic ramp samples per profile).
- Synthetic Bayer DNG stop ratios: `[2.00051, 2.00019, 2.00019, 2.00005]`.
- Synthetic held-out Oklab calibration distance: `0.01703265 → 0.00012324` (`768` train / `384` held-out tiles).

### 2.2 Frozen G3.1 Numerical Acceptance Table (`research/signature-gen3/verify_g3.py`)

Both preserved baseline `G3.0` and frozen `G3.1` passed all checks without relaxing any acceptance threshold:

| Check | Acceptance Threshold | G3.1 Documentary | G3.1 Classic | G3.1 Character | Status |
| :--- | :--- | :---: | :---: | :---: | :---: |
| Float32 vs Float64 max linear err | `< 3.0e-5` | `7.81e-6` | `4.40e-6` | `6.68e-6` | PASS |
| Max 8-bit sRGB code err | `<= 1` | `1` | `1` | `1` | PASS |
| Min luminance ray `dY` (96 rays) | `>= -1.0e-12` | `+1.96e-7` | `+3.89e-8` | `+4.00e-7` | PASS |
| Neutral axis max spread | `< 3.0e-6` (Doc/Cls), `< 0.06` (Chr split-tone) | `1.19e-7` | `1.19e-7` | `0.0263` | PASS |
| Hue monotonicity slope range | `> 0.30` (non-folding) | `[0.933, 1.104]` | `[0.898, 1.153]` | `[0.792, 1.186]` | PASS |
| Tile vs full-frame error (MC OFF) | `== 0.0` | `0.0` | `0.0` | `0.0` | PASS |
| Tile vs full-frame error (MC ON, halo) | `< 2.0e-4` | `0.0` | `0.0` | `0.0` | PASS |
| Guided-Filter step overshoot / undershoot | `< 0.01` | `0.0 / 0.0` | `0.0 / 0.0` | `0.0 / 0.0` | PASS |
| Flat noise SD ratio (ISO 50 / ISO 800) | `< 1.03` / `< 1.02` | `1.00005 / 1.00002` | `1.00005 / 1.00002` | `1.00005 / 1.00002` | PASS |
| Full-12MP repeat determinism (`sRGB` float32) | `max_diff == 0.0` | `0.0` (exact) | `0.0` (exact) | — | PASS |

---

## 3. Reserved-Cohort Evaluation (6 Captures at `0.00 EV`, Single Frozen Pass)

> **Evaluation Discipline Disclosure:** The six reserved captures (`#05, #10, #12, #13, #14, #18`) were strictly excluded from all G3.0 and G3.1 parameter refinement. However, because they were previously inspected during Round 1 / Round 2 decoder reviews, they constitute an **unoptimized reserved generalization cohort**, not a completely unseen blind hardware dataset. Any subsequent creative tuning requires a brand-new development and validation dataset.

### 3.1 Four-Stage Clipping & Luminance Telemetry

| Scene | Lens / ISO / Shutter | Stage 1 Sensor CFA Clip (max ch) | Stage 2 Decoder uint16 Max Rail | Stage 3 Linear `Y > 1.0` | Mean Luma (`V1 / N / Doc / Cls / Chr`) | Deep Shadow `<= 4/255` (`V1 / N / Doc / Cls / Chr`) | Output All-Ch Highlight `>= 0.99` (`Doc / Cls / Chr`) | Oklab ΔE vs Neutral (`Doc / Cls / Chr`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **#05** Sun disc & backlit roofline | Wide, ISO 40, `1/13333 s` | `0.046%` (R) | `0.000%` | `0.154%` | `0.303 / 0.273 / 0.270 / 0.255 / 0.268` | `6.68% / 0.09% / 0.99% / 5.04% / 0.64%` | `0.00% / 0.00% / 0.00%` | `0.020 / 0.036 / 0.014` |
| **#10** Indoor meal plate | Wide, ISO 80, `1/100 s` | `0.003%` (G) | `0.000%` | `0.007%` | `0.382 / 0.325 / 0.318 / 0.298 / 0.316` | `0.02% / 0.00% / 0.00% / 0.03% / 0.00%` | `0.00% / 0.00% / 0.00%` | `0.021 / 0.039 / 0.018` |
| **#12** Urban rickshaw street | Wide, ISO 32, `1/774 s` | `0.026%` (G) | `0.000%` | `1.078%` | `0.362 / 0.305 / 0.295 / 0.273 / 0.294` | `0.13% / 0.00% / 0.00% / 0.01% / 0.00%` | `0.00% / 0.00% / 0.00%` | `0.019 / 0.039 / 0.016` |
| **#13** Telephoto tree canopy | Tele, ISO 25, `1/695 s` | `0.000%` | `0.000%` | `0.000%` | `0.305 / 0.307 / 0.299 / 0.277 / 0.296` | `1.16% / 0.00% / 0.00% / 0.01% / 0.00%` | `0.00% / 0.00% / 0.00%` | `0.021 / 0.040 / 0.016` |
| **#14** Fish market display | Wide, ISO 32, `1/707 s` | `0.002%` (G) | `0.000%` | `0.002%` | `0.344 / 0.293 / 0.284 / 0.264 / 0.285` | `0.26% / 0.00% / 0.03% / 0.18% / 0.01%` | `0.00% / 0.00% / 0.00%` | `0.018 / 0.038 / 0.014` |
| **#18** Telephoto street stall | Tele, ISO 25, `1/296 s` | `0.022%` (G) | `0.000%` | `0.102%` | `0.384 / 0.372 / 0.374 / 0.357 / 0.368` | `0.01% / 0.00% / 0.00% / 0.00% / 0.00%` | `0.00% / 0.00% / 0.00%` | `0.023 / 0.037 / 0.015` |

**Mean Pairwise Oklab Separation Across the 6 Reserved Scenes:**
- `V2 Neutral vs G3.1 Documentary`: **`0.02033`**
- `V2 Neutral vs G3.1 Classic`: **`0.03816`**
- `V2 Neutral vs G3.1 Character`: **`0.01549`**
- `G3.1 Documentary vs G3.1 Classic`: **`0.02038`**
- `G3.1 Documentary vs G3.1 Character`: **`0.00870`**
- `G3.1 Classic vs G3.1 Character`: **`0.02410`**

### 3.2 Per-Scene Visual Audit & Honest Documented Weaknesses

All 6 technical 6-way sheets (`technical_6/`) and 6 native 100% 12MP texture crops (`crops_100pct/`) were visually inspected without altering any profile:

1. **`#05` (Direct morning sun & backlit building roofline, Wide ISO 40):**
   - **Strengths:** Smooth, artifact-free hazy sun-disc roll-off (`0.000%` magenta highlights, `0.000%` all-channel highlight clip) despite `0.046%` red-channel physical sensor saturation inside the solar core. `Documentary` (`0.99%` shadows) and `Character` (`0.64%`) preserve building facade masonry and window frames much better than `Engine 1.0` (`6.68%` shadows).
   - **Documented Weakness:** Under extreme `1/13333 s` direct-sun silhouettes, `G3.1 Classic`'s deeper toe (`1.35`) + optical vignette (`0.16 EV`) pushes `5.04%` of the heavily underexposed building base to `<= 4/255` (still lower than `Engine 1.0`'s `6.68%`, but noticeably darker in the lower-corner architecture than `V2 Neutral` or `Documentary`).
2. **`#10` (Indoor meal plate & golden dal on dark marble, Wide ISO 80):**
   - **Strengths:** Completely eliminates the tiny bright-magenta rim fringe present in `Engine 1.0` (`0.073% → 0.000%` across all four frozen profiles). Clean white porcelain rim transition, appetizing warm yellow-ochre separation on the dal, crisp 100% micro-texture.
   - **Documented Weakness:** At `0.00 EV`, all four V2/G3.1 profiles are noticeably darker (`mean_luma 0.298–0.325`) than `Engine 1.0` (`0.382`) because `v2-r2` preserves fixed camera-metered exposure (`BE = 0.0`) without `CIRAWFilter`'s implicit midtone lift. Also, `Character`'s subtle warm-highlight split-tone adds a faint cream warmth to the white ceramic plate compared to strictly neutral `V2 Neutral` / `Documentary`.
3. **`#12` (Urban rickshaw street, crimson banner, asphalt & sky, Wide ISO 32):**
   - **Strengths:** Rich, non-neon crimson banner and storefront reds; crisp brick, lettering, and bicycle-spoke texture at 100% with zero Guided-Filter halos; neutral grey asphalt stays neutral on `Documentary` and `Classic`; `1.078%` linear `Y > 1.0` sky/bright-sign headroom compresses cleanly to `0.000%` all-channel clipping.
   - **Documented Weakness:** As in `#10`, `0.00 EV` mean brightness (`0.273–0.305`) sits below `Engine 1.0` (`0.362`); `Classic` darkens shaded shop interiors noticeably (`p05 = 0.073`), though without numerical black crushing (`0.005% <= 4/255`).
4. **`#13` (Telephoto backlit tree canopy & fine branches, Telephoto ISO 25):**
   - **Strengths:** Strong generalization on the Telephoto sensor (`0.000%` sensor clip, `0.000%` output highlight clip). Fine backlit twigs against hazy sky show zero haloing, zero chromatic fringing, and natural botanical leaf separation (`Documentary` cleanest realistic green, `Classic` deeper bark/leaf contrast, `Character` warmer atmospheric olive). Outperforms `Engine 1.0` on shadow legibility (`0.00–0.01%` vs `1.16%` shadows).
   - **Documented Weakness:** Subtle overall brightness remains slightly restrained in the lower tree trunk (`Classic p05 = 0.055`).
5. **`#14` (Fish market display, metallic scales & wet ground, Wide ISO 32):**
   - **Strengths:** Exceptional tactile rendering of iridescent metallic carp scales and small silver fish at 100% native resolution without `Engine 1.0`'s harsher specular highlight flattening (`mean_luma 0.344` vs `0.264–0.293`). Zero highlight clipping (`0.000%`) and clean silver-neutral plastic tub tones.
   - **Documented Weakness:** `Classic`'s vignette + contrast slightly darkens the dark wet market corners (`0.182% <= 4/255`).
6. **`#18` (Telephoto candid street stall & shaded skin tones, Telephoto ISO 25):**
   - **Strengths:** Clean telephoto midtone exposure (`mean_luma 0.357–0.374`, closely matching `Engine 1.0`'s `0.384`), natural dark-skin tones under deep awning shade (`Documentary` and `Character` keep faces legible with zero black crush, `0.000%`), crisp Bengali signage text at 100%, zero haloing around high-contrast power wires.
   - **Telemetry Note (`bright_magenta_pct`):** `Documentary` (`0.056%`) and `Classic` (`0.029%`) triggered the automated bright-magenta detector on `#18`. Visual inspection of `tech_18_399D71AD.jpg` confirms these pixels correspond to **real bright red-pink/magenta clothing & striped canopy fabric** (foreground child's bright pink/red trousers and sunlit patterned awning) rather than clipped-sky highlight artifacts (`0.000%` all-channel highlight clip).
   - **Documented Weakness:** In the deeply shaded stall interior (`crop_reserved_18`), `G3.1 Classic` pulls shaded human faces noticeably darker (`p05 = 0.106` vs `0.128` Documentary / `0.135` Character / `0.150` Neutral). Also, `G3.1 Documentary` vs `G3.1 Character` mean Oklab separation (`0.0087`) is modest on low-chroma neutral scenes (`#05`, `#14`), becoming most visible on foliage/skin/atmospheric highlights.
7. **Cohort Coverage Limitation (Important):**
   - All 6 reserved captures are low-ISO (`ISO 25–80`) scenes from Wide (`4`) and Telephoto (`2`). **Zero Ultra Wide captures and zero high-ISO (`ISO 400–1600+`) indoor/night scenes** exist in this reserved cohort. Future hardware validation before final iOS V2 release must explicitly test high-ISO noise behavior and Ultra Wide optical/CFA characteristics on a fresh cohort.

---

## 4. Desktop Reference Performance Characterization (Native 12MP, 4032×3024)

> **Scope Warning:** All measurements below characterize the **unoptimized desktop Python/NumPy/OpenCV CPU reference implementation** on Windows. They must **NOT** be extrapolated to iPhone 12 Pro (A14 Bionic) Metal GPU latency or iOS Jetsam memory.

### 4.1 Hardware & Software Execution Environment
- **OS / Platform:** Windows 11 (`Windows-11-10.0.26300-SP0`)
- **CPU:** Intel x64 (`Intel64 Family 6 Model 142 Stepping 12`, 8 logical CPUs)
- **Runtime:** Python `3.12.10`, NumPy `2.5.5`, OpenCV `5.1.0`, rawpy `0.28.0`, `LibRaw 0.22.2`
- **Tiling:** 256-row strips with `halo = 45 px` for Guided-Filter microcontrast (`r_lo = 2`, `r_hi = 18`)

### 4.2 Stage-by-Stage 12MP Latency, Repeat Consistency & Peak Memory (3 Repeats Each)

| Pipeline Stage | Wide #12 — G3.1 Documentary (Mean ± SD / [Min–Max]) | Telephoto #13 — G3.1 Classic (Mean ± SD / [Min–Max]) | Share of E2E |
| :--- | :---: | :---: | :---: |
| **1. Decode (`PureRAW-decoder-v2-r2`)** | `1,663.5 ± 72.9 ms` (`[1,600.8 – 1,765.7]`) | `2,049.0 ± 168.8 ms` (`[1,822.3 – 2,227.4]`) | `10.2% – 11.5%` |
| **2. Guided-Filter Microcontrast** | `2,331.7 ± 74.8 ms` (`[2,242.9 – 2,426.0]`) | `2,499.1 ± 67.0 ms` (`[2,415.0 – 2,578.8]`) | `14.0% – 14.3%` |
| **3. Oklab `Y=0.18` Prepare** | `1,605.0 ± 85.7 ms` (`[1,492.3 – 1,700.1]`) | `1,722.6 ± 54.4 ms` (`[1,652.8 – 1,785.5]`) | `9.6% – 9.9%` |
| **4. Creative Tone + B-Spline + Inverse Oklab** | `6,417.6 ± 141.8 ms` (`[6,263.8 – 6,606.0]`) | `7,168.8 ± 99.7 ms` (`[7,031.1 – 7,264.1]`) | `39.4% – 40.1%` |
| **5. Exact-Luminance `gamut_v2`** | `2,959.1 ± 91.0 ms` (`[2,849.1 – 3,071.9]`) | `3,108.4 ± 40.6 ms` (`[3,054.5 – 3,152.6]`) | `17.4% – 18.2%` |
| **6. sRGB OETF + Orientation + JPEG q95 Export** | `1,300.9 ± 53.8 ms` (`[1,228.6 – 1,357.7]`) | `1,302.0 ± 11.5 ms` (`[1,285.8 – 1,310.1]`) | `7.3% – 8.0%` |
| **End-to-End Total** | **`16,283.5 ± 496.4 ms`** (`[15.68 – 16.89 s]`) | **`17,856.7 ± 423.4 ms`** (`[17.26 – 18.22 s]`) | **100%** |
| **Peak Traced Python Heap (`tracemalloc`)** | `1,020.15 MB` | `1,023.91 MB` | — |
| **Process Peak OS Working Set (RSS)** | **`1,113.70 MB`** (steady post-GC `657.7 MB`) | **`1,117.56 MB`** (steady post-GC `661.6 MB`) | — |
| **Repeat-Run Bit-Exact Float32 sRGB** | **`True`** (`max_diff = 0.0`, SHA-256 `a7ef2227...`) | **`True`** (`max_diff = 0.0`, SHA-256 `38669e60...`) | — |

*(Determinism note: Encoded float32 sRGB pixel arrays are **100% bit-exact** across all 3 repeats (`max_diff = 0.0`). Note that `Pillow`/`ImageCms.createProfile("sRGB")` embeds a wall-clock ICC creation timestamp header, so raw JPEG container bytes may differ by ICC header bytes when exports cross a 1-second boundary unless a cached static sRGB ICC byte blob is reused.)*

### 4.3 Identified Optimization Opportunities (Documented Only — Frozen Code Untouched)
1. **Per-Pixel Kernel Fusion (Stages 3 + 4 + 5 + sRGB OETF = ~75% of desktop runtime):** In Python/NumPy, these stages allocate dozens of intermediate tile arrays across separate memory-bandwidth-bound ufunc calls (`~11.0–12.0 s`). In a compiled C++/SIMD or native Metal compute shader, all per-pixel math fuses into **one single register-resident pass** with zero intermediate DRAM traffic.
2. **Pre-Allocate/Reuse Tile Scratch Buffers & Stream Output Tiles:** Python's `1,020 MB` peak heap stems from holding full-frame decoded Rec.2020 (`146 MB`), full-frame output linear (`146 MB`), full-frame float32 sRGB (`146 MB`), plus temporary NumPy arrays. Writing `uint8` directly per tile cuts full-frame output buffer memory by `4×` (`146 MB → 36.6 MB`).
3. **Cache Static sRGB ICC Profile Bytes:** Caching `srgb_icc_bytes()` once at module load eliminates wall-clock ICC header drift and makes repeated JPEG exports byte-for-byte identical too.
4. **Guided-Filter Separable Box + Min/Max:** Using separable 1D horizontal/vertical passes in Metal (`r32Float` single-channel textures) keeps Guided Filter well bounded in both ALU and memory footprint.

---

## 5. Acceptance Summary & Next-Step Gate

- [x] Pre-validation and post-validation SHA-256 hashes match byte-for-byte (8/8 frozen artifacts).
- [x] Unmodified V2 reference oracle and full G3.1 numerical suite passed with zero relaxed thresholds.
- [x] All 6 reserved captures (`#05, #10, #12, #13, #14, #18`) evaluated in a single frozen pass at `0.00 EV`.
- [x] Zero frozen parameters modified; zero unsupported claims of photographic superiority.
- [x] Honest visual weaknesses and cohort coverage gaps (Ultra Wide / high-ISO) explicitly documented.
- [x] Native 12MP desktop reference performance characterized separately from mobile projections.
- [x] Production branches (`milestone/v0.7.2`, `main`) and iOS V0.5 remain completely untouched.

**Status:** **STOPPED — Awaiting explicit human review of `PureRAW-Signature-Gen3.1-Frozen-Validation.zip` and approval before any production Desktop Lab or native iOS Swift/Metal integration.**
