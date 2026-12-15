# PureRAW V0.5

PureRAW is a local Bayer RAW still camera, professional viewfinder instrument, built-in capture library, and custom RAW-to-JPEG imaging engine for iPhone. The initial acceptance device is an iPhone 12 Pro running iOS 16 or later (tested on iOS 27.0.1). Every exposure captures genuine Bayer RAW DNG from the selected physical rear camera—never Apple ProRAW, Apple JPEG, or HEIC.

## Features (V0.5)

- **Professional Viewfinder Tools (shared preview-analysis pipeline):**
  - **Focus Peaking** (Off / Red / Yellow / White, adjustable sensitivity, low-light noise floor; estimated from preview luminance edges, never baked into saved photos).
  - **Exposure Zebras** (Off / 70% / 90% / 95% / 100%) + optional **Shadow Warning** (preview-based warnings, distinct from exact Bayer RAW sensor headroom).
  - **Histograms:** Live **Luminance** and **RGB** histograms handling both full-range and video-range YCbCr buffers.
  - **Electronic Level:** Core Motion gravity-based horizon indicator (portrait & landscape) with optional level haptic.
  - **Composition Guides:** Rule of Thirds, Centre Crosshair, and Golden Ratio (`0.382 / 0.618`), independent of the electronic level.
- **Advanced Exposure & Manual Controls:**
  - **Standard Auto** and experimental preview-guided **Highlight Priority** auto exposure (specular rejection, hysteresis, bounded EV, preserves user EV).
  - Vertical viewfinder pan gesture for EV adjustment in Auto mode (disabled in Manual mode).
  - Tactile horizontal adjustment dials (`AdjustmentWheel`) with vertical fine-adjustment damping, full actual hardware shutter-duration range (no arbitrary 1s cap), one-tap **AF** in Manual mode, long-press **AE/AF lock**, and persistent settings.
- **Portrait & Landscape Operation + Physical Shutter:**
  - Adaptive portrait and landscape camera layouts using current AVFoundation rotation APIs (`videoRotationAngle` on iOS 17+ / `videoOrientation` fallback) so DNG and JPEG orientations are accurate without double-rotation.
  - Public **Volume / Hardware Shutter** support via `AVCaptureEventInteraction` (iOS 17.2+), with enable/disable toggle and optional hidden status bar.
- **Intervalometer & Astrophotography:**
  - Configurable interval, frame count (or continuous), initial delay, format (`RAW`/`JPEG`/`RAW+JPEG`), optional AE/AF lock, effective interval display, safe cancellation (thermal critical, low storage `< 200 MB`, backgrounding, interruption), session JSON report export, and discreet astrophotography guidance.
- **Persistent Built-In Gallery & Advanced Capture Review:**
  - Versioned `Captures/index.json` grouping `RAW+JPEG` pairs into single logical captures, automatic discovery/migration of existing V0.1–V0.4 folders, bounded lazy thumbnail cache, multi-select batch export & local deletion with confirmation.
  - Full-screen review with **RAW / JPEG** variant toggle, clearly labeled `"RAW Preview (Embedded)"`, pinch-to-zoom, pan, full metadata, JSON diagnostics viewer, and unmodified DNG/JPEG export.
- **PureRAW Imaging Engine 1.0 (frozen in V0.5):**
  - `CIRAWFilter` with explicit pre-RAW-9 decoder policy, `kCGColorSpaceExtendedLinearSRGB` (`RGBAh`), experimental uncalibrated profiles (`Authentic`, `Neutral`, `Monochrome`), tunable versioned recipes, DNG import & render, and recovery DNG preservation on render failure.
- **Performance Diagnostics:** Measured preview FPS, overlay analysis time, capture latency, last JPEG render time, queue depth, dropped analysis frames, thermal state, available storage, and failure count under **Settings → Diagnostics**.

## Desktop Imaging Laboratory (PureRAW Lab V0.7.1)

The `lab/` directory contains a local, offline Python 3.12 desktop RAW research laboratory and portable imaging architecture for inspecting Bayer DNGs from PureRAW iOS and Android Open Camera, comparing **Imaging Engine 2.0 (`PureRAW-engine-2.0-r1`)** against **Legacy V0.6**, running exposure brackets and synchronized 100% crops, exporting labelled comparison contact sheets, running randomized blind A/B evaluations, and preparing Rec.2020 residual calibration & paired reference fitting.

- **One-click Windows launcher:** Double-click `Launch-PureRAW-Lab.bat` in the repository root (binds to `127.0.0.1:8501` only, UTF-8 console, telemetry disabled).
- **Beginner guide:** [lab/LAB_GUIDE.md](lab/LAB_GUIDE.md)
- **Architecture & contracts:** [lab/docs/ARCHITECTURE.md](lab/docs/ARCHITECTURE.md) · [lab/docs/PIPELINE.md](lab/docs/PIPELINE.md) · [lab/docs/DATASET_GUIDE.md](lab/docs/DATASET_GUIDE.md)
- **Engine 2.0 research & reference sources:** [research/engine-v2/ENGINE_SPEC.md](research/engine-v2/ENGINE_SPEC.md) · [research/engine-v2/REFERENCE_SOURCES.md](research/engine-v2/REFERENCE_SOURCES.md)
- **Privacy:** Private RAW photographs, reference JPEGs, experimental outputs, calibration files, and `.venv` are excluded from Git via `.gitignore`.

## Roadmap

- **V0.1 – V0.2:** Genuine physical-lens Bayer DNG capture, capability reporting, PhotoKit integration, manual exposure/focus/WB, basic histogram & grid. *(Completed)*
- **V0.3:** Auto/Manual camera modes, RAW / JPEG / RAW+JPEG formats, PureRAW Imaging Engine 1.0 (pre-RAW-9 decoder policy), experimental Authentic / Neutral / Monochrome profiles, DNG import & render. *(Completed)*
- **V0.4:** Minimalist camera UX, tactile horizontal adjustment wheels, self-timer, AE/AF lock, persistent settings, last-capture review, 5-section Settings. *(Completed)*
- **V0.5:** Shared preview-analysis engine (focus peaking, zebras, Luma/RGB histograms), electronic level, composition guides, Highlight Priority auto exposure, landscape layout, public hardware shutter, intervalometer, persistent gallery & capture index, performance diagnostics. *(Completed)*
- **V0.6:** Desktop Imaging Laboratory (`lab/`) with rawpy/LibRaw reference pipeline, modular portable stage contracts, interactive Colour/Tone/Texture/Comparison/Calibration/Export workspace, versioned JSON recipes & portable test vectors, one-click Windows launcher, and independent Python CI. *(Completed)*
- **V0.7:** Imaging Engine 2.0 (`PureRAW-engine-2.0-r1`) implemented inside PureRAW Lab alongside selectable Legacy V0.6: Rec.2020/D65 reference decoder, `C¹` global luminance tone curve, Oklab 5-lobe chroma selection + neutral-ray gamut compression, 256-row float32 tiled rendering, strict production-boundary validation & anchor-quality policy, separated train/held-out Rec.2020 residual calibration & `fit_pairs` infrastructure, and 200k-pixel stress verification. *(Completed)*
- **V0.7.1:** Real-RAW qualification & photographic research preparation: EXIF orientation root-cause investigation & non-destructive manual rotation override, LibRaw `BaselineExposure` & exposure-headroom forensic analysis, opt-in bounded experimental global EV recommendation, exposure-bracket & profile contact-sheet export, synchronized 100% crop comparison, UTF-8 launcher fix, and `REFERENCE_SOURCES.md` research manifest. *(Current milestone)*
- **Future milestones:** Daylight matched RAW+JPEG sample collection, real-camera calibration cohort acquisition (iPhone 12 Pro & OPPO Find X8 Pro), portable C++ / Metal / Vulkan mobile engine port, RAW video research.

## Build & Sideload from Windows

GitHub Actions compiles all Swift tests and unsigned `arm64` IPAs on `macos-15`.

1. Download **PureRAW-V0.5-unsigned-arm64** from the successful Actions run and extract `PureRAW-V0.5-unsigned.ipa`.
2. Verify SHA-256: `Get-FileHash .\PureRAW-V0.5-unsigned.ipa -Algorithm SHA256`
3. Sideload onto your iPhone using [Sideloadly](https://sideloadly.io/) keeping bundle ID `org.pureraw.camera` unchanged.

See [AGENTS.md](AGENTS.md) and [HANDOFF.md](HANDOFF.md) for architecture invariants and current build status.
