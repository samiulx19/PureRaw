# PureRAW Signature G3.1 — Frozen Reserved-Cohort Validation Review Guide

This review package contains the **single, strictly frozen** reserved-cohort validation of the four approved PureRAW rendering profiles on the six reserved iPhone 12 Pro captures (`#05, #10, #12, #13, #14, #18`) at **0.00 EV** using the qualified **`PureRAW-decoder-v2-r2`** decoder.

**Zero creative parameters were modified** before, during, or after this evaluation. All eight frozen artifacts matched byte-for-byte in pre-validation and post-validation SHA-256 checks (`FROZEN_MANIFEST_G3_1.json`).

---

## Recommended 5-Minute Review Order

1. **Optional Blind Check First (`blind_four_profile/`):**
   - Open `blind_four_profile/blind_05.jpg` through `blind_18.jpg` at fixed display brightness.
   - Each sheet shows the four frozen profiles (**V2 Neutral**, **G3.1 Documentary**, **G3.1 Classic**, **G3.1 Character**) in randomized A/B/C/D positions.
   - Record quick notes in `blind_four_profile/BLIND_SCORECARD.txt` before opening `blind_key_open_last/99_Reserved_Blind_Reveal_Key.txt`.
2. **Six-Scene Overview (`01_reserved6_overview.jpg`):**
   - Inspect cross-scene consistency across all six reserved captures (`Engine 1.0 | V2 Neutral | Old V2 Sig | G3.1 Doc | G3.1 Cls | G3.1 Chr`).
3. **Full Six-Way Technical Comparisons (`technical_6/`):**
   - `tech_05_0D5DD3EA.jpg` — Direct morning sun disc & backlit apartment silhouette (Wide, ISO 40).
   - `tech_10_A0388947.jpg` — White porcelain plate highlights & golden dal on dark marble (Wide, ISO 80).
   - `tech_12_5A2E4504.jpg` — Urban rickshaw street, crimson banner, concrete & sky (Wide, ISO 32).
   - `tech_13_743BAAD9.jpg` — Telephoto backlit fine tree canopy & branches (Telephoto, ISO 25).
   - `tech_14_46C56364.jpg` — Metallic fish scales, wet concrete & market shadows (Wide, ISO 32).
   - `tech_18_399D71AD.jpg` — Telephoto candid street stall, shaded dark skin tones & mixed fabrics (Telephoto, ISO 25).
4. **Native-Resolution 100% Texture Crops (`crops_100pct/`):**
   - Inspect fine edges, specular highlights, foliage twigs, metallic scales, and shaded skin texture at 1:1 native 12MP pixels (zero Guided-Filter halos or sharpening artifacts).
5. **Individual Full-Resolution 12MP JPEGs (`full_res_jpegs/`):**
   - All 24 full-resolution 4032×3024 JPEGs (6 scenes × 4 frozen profiles: `Neutral`, `Documentary`, `Classic`, `Character`) with embedded sRGB ICC profiles and `Orientation=1`.
6. **Engineering & Readiness Reports:**
   - `RESERVED_VALIDATION_REPORT.md` — Hash lock verification, numerical acceptance table, 4-stage clipping & honest weakness audit, and desktop 12MP stage-by-stage performance benchmark.
   - `PRODUCTION_INTEGRATION_READINESS.md` — Concrete roadmap for Desktop Lab integration and native iOS Swift/Metal (`CIRAWFilter` parity, float32 ALU/Guided-Filter precision, tiled A14 memory budget, cross-platform test vectors).
   - Machine-readable JSON telemetry: `FROZEN_MANIFEST_G3_1.json`, `numerical_verification_results.json`, `reserved_clipping_and_telemetry.json`, `performance_benchmark.json`.

---

## Important Methodological Disclosures

- **Provisional Default, Not Exclusive Winner:** PureRAW offers all four selectable profiles (`V2 Neutral`, `G3.1 Documentary` [provisional default], `G3.1 Classic`, `G3.1 Character`).
- **Reserved-Cohort Provenance:** These six captures were excluded from all G3.0 and G3.1 parameter tuning, but they appeared visually during earlier Round 1/Round 2 reviews. They validate generalization against unseen tuning scenes, **not** a completely unseen blind hardware cohort. Any future creative refinement must use a freshly captured dataset and new independent validation cohort.
- **Desktop Reference Timings Only:** `performance_benchmark.json` measures desktop Python/NumPy CPU execution and must **not** be extrapolated to iPhone 12 Pro / A14 Metal latency or memory.
- **Production Untouched:** `milestone/v0.7.2` (`0c26ab1`), iOS V0.5 (`org.pureraw.camera`), and Imaging Engine 1.0 remain untouched awaiting your explicit approval to proceed.
