# PureRAW V0.6.0 — Native G3.1 Swift/Metal Rendering Engine Report

**Milestone:** V0.6.0-G3.1-Beta (Build `9`, Bundle ID `org.pureraw.camera`, Min iOS `16.0`)  
**Branch:** `milestone/v0.6.0-native-g3.1` (branched from tagged V0.5.3 baseline `v0.5.3 @ ac43b7d`)  
**Verified Build Commit:** `a5b02f4`  
**Target Hardware:** iPhone 12 Pro (`iPhone13,3`, A14 Bionic, iOS 27.0.1)

> **Verification Boundary:** All 8/8 frozen G3.1 artifact SHA-256 hashes, 40/40 Windows Python Lab tests, 40/40 macOS Swift CPU & live Metal GPU (`Apple Paravirtual device`) 79-fixture parity tests, and Xcode 16.4 / iOS 18.5 SDK Release `arm64` compilation are verified by automated execution. **Physical iPhone 12 Pro GPU latency, peak Jetsam memory, thermal behavior, and real-world photographic appearance remain pending on-device testing** using Section 6 below.

---

## 1. Architecture Summary

### 1.1 Native Swift & Metal Engine (`Core/G31Engine.swift`, `Core/G31MetalRenderer.swift`)

Faithfully translates the authoritative frozen desktop reference (`research/signature-gen3/signature_g3.py`, `signature_g3_1_candidates.json`, `research/engine-v2/reference_engine.py`, `lab/pureraw_lab/engine_v2.py`) into native Swift + Metal Shading Language (MSL) executing strictly in **32-bit IEEE-754 `float`** (zero Float16 shortcuts, zero Core Image LUT/filter approximations):

- **Four Frozen Profiles:**
  - `V2 Neutral` (`pureraw.v2.neutral`, SHA-256 `765dd15c...`) — preserves signed linear Rec.2020 directly.
  - `G3.1 Documentary` (`pureraw.g3_1.documentary`, SHA-256 `813027ca...`) — **provisional default**.
  - `G3.1 Classic` (`pureraw.g3_1.classic`, SHA-256 `0e5303e7...`).
  - `G3.1 Character` (`pureraw.g3_1.character`, SHA-256 `c5600cdc...`).
- **Exact Stage Ordering:**
  1. Single exposure scale (`2^ev`) on linear Rec.2020/D65 input (`extendedLinearITUR_2020`).
  2. Separable 2D Guided-Filter log2-luminance microcontrast (`micro_luminance`: dual-channel `rg32Float` H+V box filter with exact `BORDER_REFLECT_101`, `r_lo = round(2 * size/4032)`, `r_hi = round(18 * size/4032)`, `eps_lo = 0.012`, `eps_hi = 0.18`, ISO attenuation `min(1, sqrt(160/iso))`, separable broad `r_hi` erode/dilate anti-overshoot range clamp).
  3. **Single Fused 32-bit Float Metal Compute Kernel (`g31_develop_fused_u8` / `_f32`):**
     - Wide-radius scene-linear optical falloff (`apply_optical_falloff`).
     - `Y = 0.18` homogeneity-normalized Oklab (`REC_LMS` → signed `cbrt` → `LAB`).
     - C¹ photographic tone curve with smooth `black_anchor` sink (`tone_g3`, numerically guarded `expm1_safe`/`log1p_safe`).
     - Precomputed 12-sector C² periodic cubic B-spline (`bspline_field`, exact Euclidean modulo `[0, 12)`).
     - G3 un-choked luminance/chroma gates, high-chroma taper, shadow/highlight fades, highlight weak-tint suppression, odds-based density, bounded split-tone.
     - Inverse Oklab → exact-luminance ray scaling → neutral-ray C¹ `gamut_v2` → IEC 61966-2-1 `srgb_encode_v2` + atomic highlight/shadow clipping counters.

### 1.2 Decoder Integration & Explicit Qualification Policy (`App/Imaging/RawEngine.swift`)

- **Qualified `CIRAWFilter` Configuration (Zero Double-Processing):**
  - Pre-RAW-9 decoder policy (`RawDecoderPolicy.selectPreVersion9`, e.g., Decoder `8` on iOS 27.0.1).
  - `boostAmount = 0`, `boostShadowAmount = 0`, `localToneMapAmount = 0`, `sharpnessAmount = 0`, `moireReductionAmount = 0`, `luminanceNoiseReductionAmount = 0`, `colorNoiseReductionAmount = 0`.
  - `extendedDynamicRangeAmount = 1.0`, `isGamutMappingEnabled = false`, `isLensCorrectionEnabled = true` (explicitly reconciles Apple lens shading with desktop `LibRaw v2-r2 + DNG OpcodeList3 FixVignetteRadial`, previously measured within `−0.0008 .. −0.0034 EV` on iPhone 12 Pro Wide).
  - Streams 256-row tiles (`halo = 45 px` at 12MP) directly from `CIContext(mtlDevice:workingFormat:.RGBAf)` via `CIRenderDestination(mtlTexture:, isFlipped: true)` into pooled `rgba32Float` Rec.2020 GPU textures with **zero CPU/GPU transfer** and **zero legacy tone/highlight/colour stacking**.
- **Explicit Lens & ISO Qualification Policy (`G31QualificationPolicy`):**
  - **Provisionally qualified:** Wide (26mm) at `ISO ≤ 800`.
  - **Unqualified (explicit fallback to Engine 1.0 unless user enables experimental opt-in in Settings):** Ultra Wide (13mm), Telephoto (52mm), and `ISO > 800`.
  - Every capture records `renderingEngine`, `profileID`, `profileParametersSHA256`, `lensQualificationStatus`, `fallbackReason`, `lensShadingReconciliation`, `decodeDurationSeconds`, `gpuRenderDurationSeconds`, `encodeDurationSeconds`, `memoryFootprintMB`, `thermalStateAtRender`, `highlightClippedPercent`, and `shadowClippedPercent` in JSON diagnostics.

### 1.3 Memory & Performance Architecture (Target: A14 Bionic)

- Reusable `G31MetalTilePool` allocates `(width, stripH)` GPU textures once and reuses them across tiles and across all 4 profiles during batch export, purging on backgrounding or serious/critical thermal state.
- Estimated 12MP (`4032 × 3024`, `tileRows = 256`, `halo = 45`, `stripH = 346`) working set:
  - GPU tile pool: **~82.2 MB** (`inRec2020` 22.3 MB + Guided-Filter `r32Float`/`rg32Float` scratch 55.8 MB + `outU8` 4.1 MB).
  - Output `RGBA8` JPEG staging buffer: **~48.8 MB**.
  - Total incremental renderer footprint: **~131 MB** (within the ~150 MB provisional target; actual Jetsam `phys_footprint` and 12MP timing must be measured on physical iPhone 12 Pro).

---

## 2. Numerical Parity Verification (79 Portable Fixtures — Zero Relaxed Thresholds)

All measurements recorded from GitHub Actions macOS-15 run [`48780557617`](https://github.com/samiulx19/PureRaw/actions/runs/48780557617) (`swift test`: **40/40 passed**, 0 failures, 21.5 s):

### 2.1 Live Metal GPU Parity (`Apple Paravirtual device` on macOS-15)

| Frozen Profile | Suite 1 (8,192 HDR) sRGB Max Err | Suite 5 (Signed/HDR) sRGB Max Err | Suite 7 (320×96 2D Tiled + GF + Vignette) sRGB Max Err | Max 8-Bit sRGB Code Err | Contract Threshold |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **V2 Neutral** | `9.24e-7` | `4.17e-7` | `1.10e-6` | `1` | `< 3.0e-5`, `≤ 1` |
| **G3.1 Documentary** | `2.88e-5` | `1.10e-6` | `3.26e-6` | `1` | `< 3.0e-5`, `≤ 1` |
| **G3.1 Classic** | `7.09e-6` | `2.98e-7` | `3.78e-6` | `1` | `< 3.0e-5`, `≤ 1` |
| **G3.1 Character** | `1.79e-5` | `1.31e-6` | `3.77e-6` | `1` | `< 3.0e-5`, `≤ 1` |

### 2.2 Native Swift Float32 CPU Reference Parity (All 7 Suites, 79/79 Binaries)

- **Suite 0 (Manifest & Integrity):** 79/79 fixture `.bin` files verified exact byte lengths.
- **Suite 1 (8,192 HDR + All Intermediate Stages):**
  - `Documentary`: `linear_max_err = 1.35e-5`, `srgb_max_err = 7.93e-6` (`< 3.0e-5`)
  - `Classic`: `linear_max_err = 1.03e-5`, `srgb_max_err = 1.11e-5` (`< 3.0e-5`)
  - `Character`: `linear_max_err = 1.19e-5`, `srgb_max_err = 1.59e-5` (`< 3.0e-5`)
  - `V2 Neutral`: passed `< 3.0e-5` across `stage1`, `stage5`, `stage6`.
- **Suite 2 (512 Neutral Axis Ramp):** Neutral spread `< 3.0e-6` (`Neutral`, `Documentary`, `Classic`) and `< 0.06` (`Character`); parity `< 3.0e-5`.
- **Suite 3 (96×64 Luminance Rays):** Monotonic across all 96 rays × 4 profiles; parity `< 3.0e-5`.
- **Suite 4 (720 Hue Ring + 12 B-Spline Knots):** Min hue slope `≥ 0.30` (non-folding); parity `< 3.0e-5` across all 4 profiles.
- **Suite 5 (256 Extreme Signed `−0.5` & `+64.0` HDR):** Zero NaN/Inf, `[0, 1]` bounds, V2 Neutral signed preservation, G3.1 nonnegative clamp; parity `< 3.0e-5`.
- **Suite 6 (128×128 Guided Filter Edge & ISO 50/800 Noise):** Step overshoot `≤ 0.01`, undershoot `≤ 0.01`, noise SD ratios within `1.03` / `1.02`; parity `< 3.0e-5`.
- **Suite 7 (320×96 2D Tile Boundary, Border & Determinism):** Repeat runs bit-identical (`0.0`); tile-vs-full-frame exact `0.0` (Neutral) and `< 2.0e-4` (G3.1 with halo); parity `< 3.0e-5`.
- **`CIRenderDestination(isFlipped: true)` Tiled Top-Down Orientation Test:** Verified zero vertical flip and zero seam discontinuity across full (`128`-row) and short final (`44`-row) Metal tiles using asymmetric `CGImage` fixtures.

---

## 3. Automated CI & Integrity Summary

| Check | Status | Reference |
| :--- | :---: | :--- |
| **Frozen G3.1 Artifact Hashes (Pre & Post)** | **8/8 INTACT** | `research/signature-gen3/FROZEN_MANIFEST_G3_1.json` |
| **Windows Python CI (`PureRAW Lab Python tests`)** | **40/40 PASSED** | [Run 48778335987](https://github.com/samiulx19/PureRaw/actions/runs/48778335987) |
| **macOS-15 iOS CI (`PureRAW unsigned iOS build`)** | **40/40 Swift+Metal PASSED + IPA Built** | [Run 48780557617](https://github.com/samiulx19/PureRaw/actions/runs/48780557617) |
| **Unsigned IPA Verification** | **PASSED** (`org.pureraw.camera`, v0.6.0 build 9, MinOS 16.0, unsigned) | `build/PureRAW-V0.6.0-G3.1-Beta-unsigned.ipa` (`1,097,166 bytes`, SHA-256 `e5882b5854e71b02a24a94461a83a30b6cec7e3447faed212d6d9736e82de730`) |
| **Physical iPhone 12 Pro Validation** | **PENDING** | See Section 6 below |

---

## 4. Camera App Integration & 4-Profile Single-DNG Export

- **Profile Selector (`CameraView.swift`):** Exposes `Documentary` (provisional default), `Classic`, `Character`, and `Neutral` under `PureRAW G3.1 (Native Metal)`, alongside preserved Legacy `Authentic` and `Monochrome` (and full `Engine 1.0 (Legacy)` toggle in Settings).
- **Lightweight Profile Preview Cues (`MetalPreviewSurface.swift`):** When **Exposure-Aware Metal (Beta)** preview is active, provides lightweight approximate cues for each profile clearly badged **`METAL PREVIEW · EST.`** (distinct from full-resolution G3.1 rendering).
- **Single-DNG 4-Profile Batch Export (`CaptureReviewView.swift` & `SettingsView.swift`):**
  - Tap **`4×G3.1`** on any capture with a local DNG in the Gallery review view, or **Settings → Processing → Import DNG & Render All 4 G3.1 Profiles**, to render all four frozen profiles (`V2 Neutral`, `G3.1 Documentary`, `G3.1 Classic`, `G3.1 Character`) from the exact same original DNG without modifying the original capture, saving 4 labelled JPEGs + combined diagnostics JSON to `Files → PureRAW → Exports/` with one-tap multi-file Share Sheet export.

---

## 5. Known Limitations

1. **Lens & High-ISO Qualification:** Only Wide (26mm, ISO ≤ 800) has provisional two-capture hardware qualification. Ultra Wide (13mm), Telephoto (52mm), and ISO > 800 default to explicit Engine 1.0 fallback unless enabled via Settings for experimental testing.
2. **Physical A14 Latency & Memory Unmeasured:** macOS paravirtual Metal tests confirm mathematical correctness, not real A14 Bionic render duration, peak Jetsam footprint, or sustained thermal throttling under rapid bursts.
3. **Preview vs Final Engine:** Live `Exposure-Aware Metal (Beta)` preview operates on 8-bit ISP YCbCr frames with lightweight cues and cannot replicate full 12MP Guided-Filter microcontrast or exact Oklab spline rendering.

---

## 6. Physical-Device Testing Instructions (iPhone 12 Pro, iOS 27.0.1)

1. Sideload `build/PureRAW-V0.6.0-G3.1-Beta-unsigned.ipa` via Sideloadly (`org.pureraw.camera`; preserves existing captures and V0.5.3 settings).
2. Confirm **Settings → Processing → Rendering engine** is set to **G3.1 Native Metal (Beta)** and **Capture format** is **RAW+JPEG** with **Log capture JSON diagnostics** ON.
3. Capture 4–6 scenes on **Wide (26mm)** across daylight, portrait/skin tones, foliage, backlit sky, and indoor room using **Documentary** (default). Confirm original DNGs remain untouched and UI stays responsive during background rendering.
4. Open one capture in the **Gallery**, inspect the **JSON** sidecar for `decodeDurationSeconds`, `gpuRenderDurationSeconds`, `encodeDurationSeconds`, `renderDurationSeconds`, `memoryFootprintMB`, `thermalStateAtRender`, `highlightClippedPercent`, and `shadowClippedPercent`.
5. Tap **`4×G3.1`** in the capture review bar (or import an existing verified DNG in **Settings → Import DNG & Render All 4 G3.1 Profiles**) to generate all 4 frozen profiles (`V2 Neutral`, `Documentary`, `Classic`, `Character`) from the exact same DNG, share/export the bundle, and visually compare against Desktop Lab renderings.
6. Verify **Ultra Wide (13mm)** or **Telephoto (52mm)** cleanly falls back to Engine 1.0 with an explicit `fallbackReason` in JSON when experimental unqualified-lens override is OFF, and optionally test switching back to **Engine 1.0 (Legacy)** (`Authentic` / `Monochrome`).
