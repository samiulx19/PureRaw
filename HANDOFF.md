# PureRAW V0.6 Handoff

## Current Status
- **Branch:** `milestone/v0.6` (branched from `milestone/v0.5` at `31499ce`; V0.5 tagged `v0.5` at `8a451d6`)
- **Stage:** PureRAW Lab V0.6 implemented, locally tested (16 deterministic pytest tests + Streamlit AppTest across all 7 tabs + live `127.0.0.1:8501` HTTP health verification), and pushing to `milestone/v0.6` to verify independent Python CI workflow.
- **iOS Preservation:** The iOS application (`App/`, `Core/`, `Tests/`, `project.yml`, `Config/Info.plist`, `.github/workflows/ios.yml`) and Imaging Engine 1.0 were NOT modified.

## Completed Work
1. **Version management & privacy:** Tagged `v0.5` (`8a451d6`), branched `milestone/v0.6`, updated `.gitignore` to exclude `lab/.venv/`, caches, and all private datasets in `lab/workspace/`.
2. **Python 3.12 reproducible environment:** Installed Python 3.12.10 via Python Install Manager, created `lab/.venv`, installed verified Windows cp312 wheels, and pinned versions in `lab/requirements.txt` (`rawpy==0.28.0`, `numpy==2.5.5`, `scipy==1.18.1`, `colour-science==0.4.7`, `opencv-python-headless==5.1.0.95`, `Pillow==13.0.0`, `tifffile==2026.11.26`, `pillow-heif==1.9.0`, `streamlit==1.68.0`, `matplotlib==3.11.2`, `pytest==9.2.0`).
3. **Modular portable imaging engine (`lab/pureraw_lab/`):**
   - `contracts.py`: Explicit 7-stage processing contracts (colour space, transfer function, numeric range, precision, matrix convention, clipping behavior) ready for future C++ / Metal / Vulkan porting.
   - `ingestion.py`: Read-only DNG/EXIF/TIFF/CFA inspection, SHA-256, container bit-depth vs sensor precision note, untouched Bayer mosaic clipping per channel, companion JSON & optional JPEG/HEIC reference loading.
   - `decoder.py`: Explicit repeatable `rawpy`/LibRaw reference decoder (`AHD`/`DCB`/`DHT`/`PPG`/`VNG`/`LINEAR`, `gamma=(1,1)`, `output_bps=16`, `no_auto_bright=True`, LibRaw NR disabled, decoder clipping measured).
   - `color.py`: Exact IEC 61966-2-1 linear↔sRGB transfer functions, luminance-preserving linear WB shift & RGB gains, row-major 3×3 creative matrix, monochrome panchromatic conversion, saturation, luminance-aware vibrance, and smooth 6-band selective HSL.
   - `tone.py`: Linear EV exposure, `C¹` analytical highlight shoulder, monotonic PCHIP spline tone curve, clipping statistics & clipping overlay visualization.
   - `detail.py`: YCbCr-separated chroma NR, bilateral luminance NR, minimal halo-limited luminance sharpening, and deterministic seeded photographic grain.
   - `pipeline.py`: Bounded LRU decode cache (`max_entries=3`), downsampled interactive previews, full-resolution export path, per-stage millisecond timing diagnostics.
   - `comparison.py`: Aligned MAE/RMSE/max-diff (guarded against mismatched resolutions/exposures), RGB & luma histograms, 100% native crop, pixel sampler, ROI mean/std, randomized blind A/B & preference notes.
   - `calibration.py`: D65 CIE Lab & CIEDE2000 evaluation (`colour-science`), known reference chart JSON import, grid patch sampling, neutral WB evaluation, neutral-preserving least-squares 3×3 CCM fitting, and calibration report export.
   - `recipes.py` & `export.py`: Versioned portable JSON recipe schema (`v1`) with Neutral, Authentic-Inspired, and Monochrome lab starting points, advisory Swift `ProcessingRecipe` correspondence, colour-managed sRGB JPEG / 16-bit TIFF / PNG export (embedded sRGB ICC, `Orientation=1`, read-only DNG guard), and generated `lab/test_vectors/portable_v1_vectors.json`.
4. **Local 7-tab Streamlit UI & Launcher:** `lab/app.py`, `lab/.streamlit/config.toml` (bound to `127.0.0.1:8501`, telemetry disabled), and `Launch-PureRAW-Lab.bat` at repo root.
5. **Tests, CI & Documentation:** `lab/tests/test_lab_core.py` (16 deterministic tests including Streamlit 7-tab smoke test), `.github/workflows/lab-python.yml`, `lab/LAB_GUIDE.md`, `lab/docs/ARCHITECTURE.md`, `lab/docs/PIPELINE.md`, `lab/docs/DATASET_GUIDE.md`, `lab/docs/LICENSES.md`, and updated `README.md`.

## Remaining Tasks
- Verify `.github/workflows/lab-python.yml` passes on GitHub Actions for `milestone/v0.6`.
- Import real iPhone 12 Pro & OPPO Find X8 Pro DNG samples locally into `lab/workspace/originals/` for real-camera evaluation (no real DNG files were present in the repository during V0.6 automated verification).
- Do not merge into `main` or begin V0.7 automatically.

## Build & Test Status
- **Local `pytest -v tests/`:** 16/16 deterministic tests passed (including 7-tab Streamlit `AppTest` smoke test).
- **Local Streamlit server (`127.0.0.1:8501`):** `AppTest OK: tabs= 7 exceptions=0`, `HTTP health: 200 ok`.
- **GitHub Actions Python CI (`milestone/v0.6`, commit `09d40ed`):** https://github.com/samiulx19/PureRaw/actions/runs/48622683897 (`completed / success`).
- **iOS CI:** Intentionally untouched and not re-run (no iOS files modified).
