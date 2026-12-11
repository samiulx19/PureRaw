# PureRAW V0.7.1 Handoff — Real-RAW Qualification & Photographic Research Preparation

## Current Status
- **Branch:** `milestone/v0.7.1` (branched from `milestone/v0.7` @ `0ac6abd`; verified V0.7 baseline tagged `v0.7` @ `db61d09` and pushed to `origin`)
- **Astra Reference Integrity:** All 7 original artifacts in `research/engine-v2/` (`ENGINE_SPEC.md`, `reference_engine.py`, `experimental_profiles.json`, `test_vectors.json`, `REFERENCE_FITTING.md`, `ANTIGRAVITY_HANDOFF.md`, `STATUS.md`) remain unmodified; `python -B research/engine-v2/reference_engine.py` passes identically.
- **iOS Preservation:** Production iOS app (`V0.5`) remains untouched (`org.pureraw.camera`).
- **Private Data Exclusion:** `lab/workspace/originals/49AE229D-71A9-4EF6-AFF0-D8DA16D8756D.DNG` and exported contact sheets under `lab/workspace/outputs/` remain excluded from Git via `.gitignore`.

## Verified Findings (Real iPhone 12 Pro Bayer DNG: `49AE229D-71A9-4EF6-AFF0-D8DA16D8756D.DNG`)

### 1. Orientation Root Cause (Verified)
- **Finding:** PureRAW Lab's `apply_exif_orientation` and LibRaw `flip=6` are both **mathematically exact** (`np.rot90(d_flip0, 3)` matches LibRaw auto-flip with `max_diff = 0`, and all 8 EXIF orientations `1..8` match `PIL.ImageOps.exif_transpose` on an asymmetric test pattern).
- **Root Cause:** Visual inspection of sensor-native `user_flip=0` (`Orient 1`) showed the desk/ThinkPad upside down (`180°`). The iPhone was physically held in **Landscape Left** (which requires EXIF `Orientation = 3`), **but** the DNG carries embedded `EXIF Orientation = 6` (`90° CW`, portrait) — originating at iOS capture (V0.1–V0.4 hardcoded portrait orientation or iOS Rotation Lock). Applying `Orientation = 6` to an upside-down landscape frame produced the sideways image.
- **Resolution:** Added a non-destructive **Orientation override** selector (`Auto (EXIF)`, `0° (Orient 1)`, `90° CW (Orient 6)`, `180° (Orient 3)`, `90° CCW (Orient 8)`) in the Lab sidebar (`resolve_effective_orientation` in `lab/pureraw_lab/engine_v2.py`), applied consistently across RAW Inspector, Colour/Tone/Texture Labs, Comparison Workspace, Contact Sheets, Legacy V0.6, and Full-Resolution Export without modifying the original DNG.

### 2. Exposure Normalization & LibRaw `BaselineExposure` (Verified)
- **LibRaw Behavior (Proven):** Synthetic Bayer DNG test (`DNG BaselineExposure tag 50730 = 0.0 EV` vs `+1.0 EV`) produced identical linear Rec.2020 `median Y = 0.126996` (`ratio = 1.000000`). Under our pinned decoder contract (`no_auto_bright=True, adjust_maximum_thr=0.0, bright=1.0, exp_shift=None`), **LibRaw does NOT apply DNG `BaselineExposure`**.
- **Measured Real-DNG Statistics (`49AE229D`, iPhone 12 Pro Wide, `4032×3024`, ISO 400, 1/40 s, f/1.6):**
  - DNG `BaselineExposure`: `16288/35609 = +0.4574 EV`; Black level `528`; White level `4095`; `camera_wb = [2.3218, 1.0000, 2.0029, 0.0]`.
  - Sensor CFA clipping (`>= white_level`): `R = 1.3918%`, `G = 1.6327%`, `B = 0.8301%`, `G2 = 1.6150%`.
  - Decoder Rec.2020 rails: `exact_zero = {R: 0.0323%, G: 0.1150%, B: 0.4844%}`, `exact_max = {R: 0.0%, G: 0.0%, B: 1.8889%}`, `near_rail (>=0.995) = {R: 0.0%, G: 0.0%, B: 1.8913%}` (LibRaw `scale_colors` scales down by `1 / max(cam_mul) ≈ -1.215 EV` with `highlight_mode=1`, producing the expected magenta highlight cast on the clipped laptop screen documented in `ENGINE_SPEC.md §5`).
  - Linear Rec.2020 Y percentiles: `p1=0.001524`, `p5=0.003636`, `p10=0.006197`, `p25=0.014073`, **`p50=0.042442`**, `p75=0.067486`, `p90=0.082003`, `p95=0.110873`, **`p99=0.500215`**, `p99.9=0.527478`, `p100=0.531908` (`mean Y = 0.055623`).
  - Shadow distribution: `<= 0.01: 18.512%`, `<= 0.02: 32.282%`, `<= 0.05: 56.111%`.
  - Unused linear highlight headroom: `log2(1/p99) = +0.999 EV`, `log2(1/p99.9) = +0.923 EV`.
- **Experimental Opt-In Proposal (NOT auto-applied):** Implemented `analyze_linear_rec2020_exposure` and `recommend_global_exposure_ev` (bounded `[-1.5, +2.0 EV]`, `target_median_y = 0.11`, highlight ceiling `log2(0.95 / p99) + 0.50`). On `49AE229D`, it suggests **`+1.35 EV`** with full diagnostic rationale. Default `0.0 EV` fixed reference path and manual EV slider remain unchanged.

### 3. Reference Photographic Research (`research/engine-v2/REFERENCE_SOURCES.md`)
- Documented publicly accessible sources (DPReview Leica M11/Q3, Xiaomi 14/15 Ultra, RAW.PIXLS.US CC0, Samsung S7-ISP, MIT-Adobe FiveK, ZRR, RAISE) and separated visual-inspiration galleries from legally cleared quantitative fitting cohorts.
- **Fitting Blocker (Honest Status):** No legally cleared, matched RAW + Xiaomi Leica Authentic / Leica M11 / Q3 JPEG dataset is publicly licensed for numerical optimization; therefore `fit_pairs_v2` was NOT run on proprietary third-party photos and zero coefficients were fabricated.

### 4. Evaluation Workflow, Recursive Captures Discovery & Launcher Polish
- Implemented `lab/pureraw_lab/dataset.py` (`discover_captures`) for recursive read-only discovery of PureRAW `Captures/<UUID>/` subfolders and standalone DNGs, automatic companion `.jpg`/`.jpeg`/`.heic`/`.png` and `.json` matching, SHA-256 duplicate detection (preferring richer bundles while preserving original files untouched), and safe ignoring of `__MACOSX` / AppleDouble `._*` artifacts.
- Integrated recursive capture discovery, matched sidecar inspection, Dataset Inventory & SHA-256 Duplicate Report, and automatic matched-JPEG comparison into `lab/app.py`.
- Verified against the local private dataset in `lab/workspace/originals/` (excluded from Git): **21 unique DNGs scanned** (**20 matched `RAW+JPEG+JSON` daylight bundles** inside `Captures/<UUID>/` — 16 Wide, 4 Telephoto — plus **1 standalone DNG**, **0 SHA-256 duplicates**, `__MACOSX` & `index.json` ignored cleanly).
- Added `baseline_exposure_ev` parsing (`ingestion.py`), `build_labelled_contact_sheet` (`export.py`), synchronized 100% crop comparison and one-click exposure bracket (`0, +0.457, +0.5, +1.0, +1.5, +2.0 EV`) + Matched JPEG / Neutral / Signature / Monochrome contact-sheet export in `lab/app.py`.
- Updated `Launch-PureRAW-Lab.bat` to V0.7.1 with `chcp 65001 >nul`, `PYTHONUTF8=1`, and clean ASCII box banner.
- Exported local verification contact sheets (gitignored):
  - `lab/workspace/outputs/49AE229D-exposure-bracket-contact-sheet.jpg`
  - `lab/workspace/outputs/49AE229D-v2-profiles-contact-sheet.jpg`

## Verification & CI Status
- **Automated Tests (`pytest -v tests/`):** **29 / 29 passed** in `9.45s` (16 V0.6 + 9 V0.7 + 2 V0.7.1 orientation/exposure + 2 recursive Captures discovery/SHA-256 dedup tests, plus unmodified Engine 2.0 oracle).
- **Live Local Server:** Verified `127.0.0.1` Streamlit `/_stcore/health` -> `200 ok`.
- **GitHub Actions Python CI (`.github/workflows/lab-python.yml`):** Pushing recursive Captures discovery update to `milestone/v0.7.1` to confirm green CI.

## Next Step (After V0.7.1)
- Capture a balanced daylight/mixed-lighting iPhone 12 Pro Bayer DNG cohort (with ColorChecker / neutral grey target and optional matched reference JPEGs) before running quantitative calibration or refining `PureRAW Signature`.
