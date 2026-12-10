# PureRAW V0.7 Handoff — Imaging Engine 2.0 (`PureRAW-engine-2.0-r1`)

## Current Status
- **Branch:** `milestone/v0.7` (branched from `milestone/v0.6` at `bd93697`; V0.6 tagged `v0.6` at `09d40ed`)
- **Research Provenance:** 7 authoritative research artifacts imported intact into `research/engine-v2/` from `codex/engine-v2-research` @ `fbe64f74f795914d59d9f62b3c7066b7587a6f47` (`C:\Users\Samiul\.codex\worktrees\pureraw-v06-research\PureRAW` preserved untouched).
- **iOS Preservation:** Production iOS app (`App/`, `Core/`, `Tests/`, `project.yml`, `Config/Info.plist`, `.github/workflows/ios.yml`) remains at V0.5 untouched.
- **Stage:** Stages A–F implemented, 25/25 deterministic tests passing (including unmodified oracle + 200k-pixel `[-2, 16]` stress test + Streamlit 7-tab AppTest), live `127.0.0.1:8501` server verified; pushing to `milestone/v0.7` to verify Python CI.

## Stage A — Independent Oracle Verification (`python -B research/engine-v2/reference_engine.py`)
- `array_comparisons`: `42`
- `random_pixels_per_profile`: `8192`
- `monotone_samples_per_profile`: `8192`
- `synthetic_DNG_stop_ratios`: `[2.0005092864202663, 2.0001914445338156, 2.000190404815418, 2.0000478519968907]`
- `synthetic_mean_Oklab_distance_before`: `0.017032651922016796`
- `synthetic_mean_Oklab_distance_after`: `0.00012323561467591232`

## Completed Work (V0.7)
1. **Stage B (`lab/pureraw_lab/decoder_v2.py`):** Versioned Rec.2020/D65 Bayer DNG decoder (`user_flip=0`, `output_bps=16`, `gamma=(1,1)`, `no_auto_bright=True`, `adjust_maximum_thr=0.0`, `highlight_mode=1`, `AHD`, camera WB), strict 2×2 Bayer `BGGR` & WB validation, single `/ 65535` unpack, separated sensor CFA clipping vs decoder RGB rail diagnostics, and content-addressed `BoundedV2DecodeCache`.
2. **Stage C (`lab/pureraw_lab/engine_v2.py`):** Faithful production port of `PureRAW-engine-2.0-r1` (`PureRAW Neutral`, `PureRAW Signature`, `PureRAW Monochrome`), `C¹` global luminance tone curve, Oklab 5-lobe chroma selector, neutral-ray `C¹` gamut compression, 256-row `float32` tiled renderer, optional §5 spatial texture (OFF by default), single EXIF orientation pass, and strict production-boundary input validation + exposure anchor-quality policy (`min_anchor_y=1e-3`, `max_anchor_y=0.95`, `min_snr=10`, `max_clipped_fraction=0.01`, `scale ∈ [1/256, 256]`).
3. **Stages D & E (`lab/app.py`, `lab/pureraw_lab/export.py`, `contracts.py`):** Integrated Engine 2.0 selector alongside selectable Legacy V0.6 across all 7 PureRAW Lab tabs, direct comparison (Legacy V0.6, V2 Neutral/Signature/Monochrome, Camera JPEG Reference, Blind A/B), and full-res tiled sRGB JPEG (q95, 4:4:4, ICC, Orientation=1) & 16-bit TIFF export with complete V2 provenance diagnostics.
4. **Stage F (`lab/pureraw_lab/fitting_v2.py`):** Separate train vs held-out Rec.2020 residual matrix calibration (Huber `δ=0.02` + `0.001·‖D‖²`, identity active until qualification gate passes) and paired-reference `fit_pairs_v2` (tone-only vs tone+colour) with `ReferenceDatasetManifest` scene-split leakage validation and exclusion masks.
5. **Tests & Benchmarks (`lab/tests/test_engine_v2.py`, `test_lab_core.py`):**
   - **25 / 25 tests passed** locally in `8.15s` (16 legacy V0.6 + 9 V2 acceptance/validation/stress tests).
   - **200,000 random RGB `[-2, 16]` stress test:**
     - `PureRAW Neutral`: `f64_luma_err = 2.220e-16`, `f32_max_lin_err = 2.338e-06`, `f32_luma_err = 2.161e-07`
     - `PureRAW Signature`: `f64_luma_err = 2.220e-16`, `f32_max_lin_err = 1.961e-06`, `f32_luma_err = 2.299e-07`
     - `PureRAW Monochrome`: `f64_luma_err = 1.110e-16`, `f32_max_lin_err = 1.676e-07`, `f32_luma_err = 1.676e-07`
   - **12MP (`3024×4032`) tiled (`256` rows) float32 render latency (ThinkPad T15 Gen 1 CPU):** Neutral `8.39s`, Signature `9.04s`, Monochrome `2.06s`.
   - **Live Streamlit server (`127.0.0.1:8501`):** `HTTP health: 200 ok`.
   - **Real DNGs tested:** None present locally; all tests used deterministic synthetic Bayer DNGs and synthetic arrays.

## Build & Test Status
- **Local oracle + 25/25 pytest + live `127.0.0.1:8501` server:** verified (`completed / success`).
- **GitHub Actions Python CI (`milestone/v0.7`, commit `db61d09`):** https://github.com/samiulx19/PureRaw/actions/runs/48630684494 (`completed / success`).
- **iOS CI & app:** Intentionally preserved at V0.5 and untouched.
