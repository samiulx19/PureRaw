# PureRAW V0.5.3 — Exposure Reliability & Preview Consistency Report

**Milestone:** V0.5.3 (Build `8`, Bundle ID `org.pureraw.camera`, Min iOS `16.0`)  
**Branch:** `integration/g3.1-phase1`  
**Target Device:** iPhone 12 Pro (`iPhone13,3`, A14 Bionic, iOS 27.0.1)  
**Scope:** Auto/Manual exposure reliability, ISP preview tone-mapping reduction, GPU Metal exposure-aware live preview prototype, and EDR highlight-headroom preservation prior to native G3.1 Metal integration.

> **Verification Boundary:** All frozen G3.1 research artifacts (8/8 SHA-256 hashes), Desktop Lab tests, Swift core unit tests, and macOS release arm64 compilation are verified by automated execution. Physical-device exposure behavior across real lighting conditions remains **pending on-device testing** using the validation protocol in Section 5.

---

## 1. Root Causes Identified from V0.5.1 / V0.5.2 Physical Hardware Evidence

Analysis of the verified physical iPhone 12 Pro indoor (`5099BADA`, ISO 32, 1/287 s, f/1.6, `EV100 = 11.16`, `BaselineExposure = 0.0`) and outdoor (`D1255894`, ISO 32, 1/868 s, f/1.6, `EV100 = 12.76`, `BaselineExposure = 0.0`) diagnostic pairs established:

1. **Decoder parity is NOT the primary darkness bug:** `CIRAWFilter` Decoder 8 (`boost = 0`, `EDR = 1.0`, `extendedLinearITUR_2020`) matches `LibRaw v2-r2 + DNG FixVignetteRadial` within **−0.0008 EV to −0.0034 EV** (WB difference `< 0.0017 EV`, Oklab ΔE `0.0059–0.0070`).
2. **Stale cross-session Manual exposure persistence:** `CameraController` previously restored persisted `manualISO` and `manualSeconds` across app launches, silently carrying bright daylight settings (e.g. ISO 32, 1/287 s) into indoor scenes.
3. **Apple ISP preview Local Tone Mapping (LTM) & Video HDR:** `AVCaptureVideoPreviewLayer` defaults to `automaticallyAdjustsVideoHDREnabled = true` and `isGlobalToneMappingEnabled = false`, allowing the ISP to lift dark shadows by roughly +1.5 to +2.5 stops in live preview—even while hardware exposure is in `.custom` Manual mode—masking true RAW underexposure.
4. **No Manual exposure meter:** Photographers had no live hardware feedback (`AVCaptureDevice.exposureTargetOffset`) in Manual mode to warn when ISO/shutter diverged by −2 to −4 EV from scene luminance.
5. **Tap-to-focus did not re-meter in Auto mode:** `DeviceControls` set `focusPointOfInterest` without updating `exposurePointOfInterest`, leaving AE biased toward bright windows instead of the tapped subject.
6. **Hard highlight clipping in Engine 1.0:** `CIRAWFilter` defaulted to `extendedDynamicRangeAmount = 0.0`, hard-clipping linear highlights at `1.000` instead of preserving the ~`+0.88 EV` (`1.84` linear) highlight headroom measured on the physical iPhone 12 Pro.

---

## 2. Architecture Changes Implemented in V0.5.3

### 2.1 Auto Exposure Metering (`Core/ProTools.swift`, `App/Camera/DeviceControls.swift`, `App/Camera/CameraController.swift`)

Three selectable Auto-mode metering strategies are provided (Manual mode always ignores Auto metering):

| Strategy | Behavior | Bounds | Purpose |
| --- | --- | --- | --- |
| **Balanced RAW** *(new default)* | Guards midtone visibility (`midtoneFloorP50 = 0.28`) so bright windows do not drag indoor rooms dark; protects large clipped highlight regions (`> 3.5%`) only when midtones are healthy; gently lifts severe backlit underexposure traps (`p50 < 0.16 && bright < 0.08`). | `[−1.0, +0.7] EV` (scene-adaptive, `0.0 EV` on balanced scenes) | Reliable everyday single-frame Bayer RAW exposure without a universal fixed boost. |
| **Highlight Priority** | Protects large bright regions (`> 3.5%`, ignoring `< 1.5%` specular highlights) with a new **midtone floor guard** (`midtoneFloorP50 = 0.22`) so indoor rooms facing windows are not crushed. | `[−1.5, 0.0] EV` | High-contrast daylight / sky protection. |
| **Standard Auto** | Pure Apple AE + exact user EV bias (`autoOffsetEV = 0.0`). | `0.0 EV` | Baseline reference / fallback. |

- **No universal fixed EV boost:** Balanced scenes (`p50 ≈ 0.30–0.50`, `bright < 1.5%`) produce exactly `0.0 EV` offset.
- **Tap-to-meter POI:** In Auto mode (`.continuousAutoExposure`), tapping the viewfinder sets both `focusPointOfInterest` and `exposurePointOfInterest` cleanly, without touching `.custom` Manual exposure.
- **User EV preservation:** Vertical viewfinder drag or the EV dial updates `userBiasEV`, which adds cleanly to any active strategy offset within hardware bounds.

### 2.2 Manual Exposure Reliability (`App/UI/ControlStrip.swift`, `App/Camera/CameraController.swift`)

- **Exact hardware exposure:** User-selected ISO and shutter duration are clamped only to the active lens format's actual hardware limits and never silently compensated.
- **Real-time hardware exposure meter:** Displays `AVCaptureDevice.exposureTargetOffset` on a `−3 .. 0 .. +3 EV` scale (`MM` bar) with clear severity cues (white within `±0.6 EV`, champagne amber `0.6–1.5 EV`, red `≥ 1.5 EV`).
- **Explicit `"0 EV"` Match Meter action:** A single tap adjusts shutter (keeping handholdable `≤ 1/30 s` when lifting) and ISO to zero out `exposureTargetOffset`. This action is **strictly user-initiated** and never runs automatically.
- **No stale cross-session exposure restoration:** Launching the app or activating a lens in Manual mode seeds ISO and shutter fresh from live device metering (preserving only manual white balance Kelvin preference).

### 2.3 Exposure-Aware Live Preview — Technical Feasibility & Prototype (`App/UI/MetalPreviewSurface.swift`, `App/Camera/DeviceControls.swift`, `App/Camera/PreviewAnalyzer.swift`)

#### Technical Feasibility Assessment on iOS / iPhone 12 Pro

| Aspect | Verified iOS Public API Behavior & Constraints |
| --- | --- |
| **Video pixel formats** | `AVCaptureVideoDataOutput` delivers 8-bit bi-planar YCbCr (`420f` full-range preferred, `420v` video-range fallback). True 12-bit Bayer RAW video streaming is not exposed via `AVCaptureVideoDataOutput`. |
| **Color spaces** | `AVCaptureDevice.activeColorSpace` reports `sRGB` or `P3_D65` (recorded into `CaptureMetadata.previewAtRequest`). |
| **ISP tone mapping control** | Setting `automaticallyAdjustsVideoHDREnabled = false`, `isVideoHDREnabled = false` (where supported), and `isGlobalToneMappingEnabled = true` (where supported) disables Apple Video HDR and switches the ISP from aggressive local shadow lifting to a global curve. Enabled by default via **Reduce ISP tone mapping (GTM)** toggle. |
| **Invertibility limitation (explicit)** | **Processed ISP YCbCr video cannot be perfectly inverted into linear Bayer sensor RAW.** The ISP still applies a global tone curve, white balance, demosaicing, and noise reduction before delivering 8-bit `CVPixelBuffer` frames. |
| **GPU Metal prototype** | `MetalCameraPreview` (`MTKView` + `CVMetalTextureCache`) samples Y (`r8Unorm`) and CbCr (`rg8Unorm`) directly on the GPU with zero CPU pixel copies, retaining `CVMetalTexture`/`CVPixelBuffer` until command buffer completion and bounding GPU work with `DispatchSemaphore(value: 1)` so frames drop cleanly rather than queueing latency or spiking memory/thermals. |
| **Exposure-honest tonal toe & profile cue** | Applies a subtle shadow-toe contrast cue (`shadowLinearize = 1.18` fading out smoothly above `0.22` linear luma) to reduce residual ISP shadow lift so underexposed rooms look visibly dark, plus optional lightweight profile cues (`Neutral`, `Authentic` saturation restraint, `Monochrome` luminance). Labelled **`METAL PREVIEW · EST.`** on-screen so users know it is an exposure approximation, not raw sensor output. |
| **Telemetry & histogram accuracy** | `PreviewAnalyzer` records live `meanLuma`, `p10Luma`, `p50Luma`, `p90Luma`, `shadowFraction`, `highlightFraction`, pixel format FourCC, color space, `globalToneMappingEnabled`, `videoHDREnabled`, and `previewMode` into `CaptureMetadata.previewAtRequest` (JSON schema v4) at capture time for direct quantitative comparison against developed DNG/JPEG files. |

### 2.4 Rendering Exposure Consistency (`App/Imaging/RawEngine.swift`)

- **Strict stage separation:** Capture exposure (sensor ISO/shutter), decoder normalization (`CIRAWFilter` pre-RAW-9 Decoder 8 + `BaselineExposure`), and creative rendering (`ProcessingRecipe`) remain explicitly separated.
- **Qualified EDR highlight headroom:** Enabled `rawFilter.extendedDynamicRangeAmount = 1.0` (verified on physical iPhone 12 Pro in V0.5.2 to preserve linear highlight values up to `~1.84` with `0.000%` negative values).
- **Pure highlight-only C¹ shoulder (`LinearHighlightShoulderProcessor`):** A lightweight Metal `CIImageProcessorKernel` compresses only linear values `> 0.85` smoothly into `[0.85, 1.0)` via $y = 0.85 + 0.15 \cdot \frac{u}{1 + u}$ while remaining **100% identity on `[0.0, 0.85]`** (zero shadow lift, zero midtone shift, zero fixed EV boost, zero artificial HDR).
- Both `extendedDynamicRangeAmount` and `baselineExposureEV` are recorded in `RenderDiagnostics`.

---

## 3. Automated Verification Summary

- **Frozen G3.1 Artifacts:** 8/8 SHA-256 hashes verified unchanged (`research/signature-gen3/FROZEN_MANIFEST_G3_1.json`).
- **Swift Core Tests (`Tests/CoreTests.swift`):** Covers `ExposureMeterReading` severity/clamping/NaN safety, `Balanced RAW` midtone-floor guard & highlight protection & backlit-trap lift & zero balanced-scene offset, `Standard Auto` reset, `CaptureMetadata` schema v4 `previewAtRequest` + `exposureTargetOffset` + `GTM`/`HDR` serialization, and `RenderDiagnostics` `EDR`/`BaselineExposure` serialization.
- **Desktop Lab Tests (`lab/tests/`):** 40/40 pytest regression & G3.1 parity tests.
- **iOS Build (`macos-15` GitHub Actions):** Unsigned arm64 Release IPA (`org.pureraw.camera`, v0.5.3 build 8, MinOS 16.0).

---

## 4. Known Limitations

1. **ISP preview vs RAW parity:** Even with `isGlobalToneMappingEnabled = true`, `isVideoHDREnabled = false`, and `Exposure-Aware Metal (Beta)`, Apple's ISP still runs an undisclosed global tone curve on `AVCaptureVideoDataOutput`. Expect remaining `±0.3–0.7 EV` tonal differences in extreme backlit scenes compared to linear Bayer DNG.
2. **Metal preview thermal/battery cost:** Running `AVCaptureVideoDataOutput` + `MTKView` continuously uses slightly more GPU/memory bandwidth than `AVCaptureVideoPreviewLayer` alone; therefore `Standard Apple Preview` (with GTM enabled) remains the default and `Exposure-Aware Metal (Beta)` is opt-in via Pro Tools or Settings.
3. **Engine 1.0 remains frozen for creative profiles:** G3.1 creative profiles (`Documentary`, `Classic`, `Character`) are intentionally not wired into the native iOS renderer yet; that follows physical validation of V0.5.3 exposure reliability.

---

## 5. Physical-Device Validation Protocol (iPhone 12 Pro, iOS 27.0.1)

Install `build/PureRAW-V0.5.3-unsigned.ipa` via Sideloadly. Keep **Log capture JSON diagnostics** ON and format set to **RAW+JPEG** (Authentic or Neutral).

### Part A — Seven Lighting Conditions

Test each condition in **Auto (Balanced RAW)**, then switch to **Manual** (verify ISO/shutter seed from live scene, NOT stale previous session), and compare both **Standard Apple Preview (GTM on)** and **Exposure-Aware Metal (Beta)**:

1. **Bright outdoor daylight** (sky + sunlit street/facade): Verify `Balanced RAW` prevents blown sky clipping without darkening midtones; confirm EDR highlight roll-off has no hard flat-clip band.
2. **Backlit architecture** (dark foreground building against bright sky): Tap foreground building in Auto; verify tap-to-meter lifts foreground cleanly without crushing shadows.
3. **Normally illuminated indoor room**: Confirm walls/furniture are neither severely underexposed nor artificially HDR-lifted; compare preview brightness vs saved JPEG.
4. **Indoor scene facing bright window**: Confirm `Balanced RAW` midtone floor guard refuses to crush room interior; toggle `Standard Auto` vs `Balanced RAW` vs `Highlight Priority` to verify differentiation.
5. **Low-light scene** (dim lamp / evening): Verify preview does not falsely promise bright shadows while Manual meter accurately reports negative EV when shutter is fast.
6. **Auto vs Manual at matched actual exposure**: Note Auto ISO/shutter, switch to Manual (exact same ISO/shutter), capture both; verify identical DNG/JPEG brightness and `exposureTargetOffset ≈ 0.0 EV`.
7. **Exposure sweep (`−2, −1, 0, +1, +2 EV`)**: Perform sweep in Auto (EV dial / vertical drag) and Manual (shutter/ISO using `MM` meter); confirm monotonic brightness progression and zero silent Manual compensation.

### Part B — Quantitative Preview-to-Output Measurement

Each capture's JSON sidecar (`CaptureMetadata` v4) now records:
- `previewAtRequest.p50Luma`, `meanLuma`, `shadowFraction`, `highlightFraction`, `globalToneMappingEnabled`, `videoHDREnabled`, `previewMode`
- `deviceAtRequest.iso`, `seconds`, `bias`, `exposureTargetOffset`
- `renderDiagnostics.extendedDynamicRangeAmount`, `baselineExposureEV`

After capturing test pairs, export the capture folder(s) via Files/Share Sheet to `C:\Users\Samiul\Documents\PureRAW-Device-Tests\` so we can measure aligned preview `p50Luma` vs developed JPEG/DNG `p50` luminance, highlight clipping, and shadow visibility across all 7 lighting conditions before advancing to native G3.1 Metal integration.
