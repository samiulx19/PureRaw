# PureRAW V0.9.1 — Physical-Device Validation Build Guide

**Branch:** `milestone/v0.9.1-validation` (not merged to `main`)  
**Version:** `0.9.1` (Build `20`) · Bundle ID `org.pureraw.camera` · Min iOS `16.0`  
**Target Device:** iPhone 12 Pro (`13mm` Ultra Wide, `26mm` Wide, `52mm` Telephoto)

---

## 1. What V0.9.1 Changes (and What Remains Frozen)

### Preserved Unchanged (Reproducible Reference)
- **Frozen G4 Assets & Engine:** `Core/G4Assets/*.g4lut`, `Core/G4Assets/*.g4ref`, `Core/G4Metal.swift`, `Core/FlatRAW.swift`, `Core/LeicaTextureMetal.swift`, `research/signature-gen4/frozen.json`, and all 8 frozen G3.1 artifacts remain byte-identical.
- **Default Decoding Behaviour:** `RawDecodingPolicy.g4Legacy` (`CIRAWFilter.isLensCorrectionEnabled = false`, `exposure = 0`, `shadowBias = 0`) remains the default for G4 so V0.9.0 captures remain 100% reproducible.
- **No ISO Exposure Boost:** Zero ISO-dependent exposure compensation is applied anywhere in the pipeline.
- **Existing Camera UI & Workflow:** Unchanged; all experimental V0.9.1 controls live cleanly in Settings and Gallery **`G4 Lab`**.

### New in V0.9.1
1. **Experimental Corrected Decoding Path (`RawDecodingPolicy.correctedLensShading`):**
   - Enables `CIRAWFilter.isLensCorrectionEnabled = true` **exactly once** (applying Apple DNG `OpcodeList3` `FixVignetteRadial` + Ultra Wide `WarpRectilinear2` with zero second shading/warp pass in Metal).
   - Logs full `decoderGeometry` telemetry (`nativeSensorWidth/Height`, `decodedExtentOriginX/Y`, `decodedWidth/Height`, `aspectRatioDelta`, `lensShadingApplicationCount = 1`) to verify Ultra Wide geometric correction and crop alignment directly on device.
2. **Experimental G5A Candidate A Route (`G5A Experimental (Metal)`):**
   - Exposes `G5A Authentic`, `G5A Natural`, and `G5A Cinema` (33³ Candidate A LUTs in `Core/G5Assets/`, runtime SHA-256 verified) via `Core/G5Metal.swift` and live 1080p Metal preview without replacing G4.
   - Prefers Candidate A (`A5_Authentic_G5A`) over Candidate B due to lower 33³ LUT approximation error and absent visual preference.
3. **Diagnostic & Documentation Corrections:**
   - **Separated `S1` (pre-texture) vs `S2` (post-texture):** Samples signed linear Rec.2020 `inTex` *before* `LeicaTextureMetal` runs in-place (`decodedPreTextureMeanLinearY` / `decodedSampleMeanLinearY` = true `S1`), and samples `postTextureMeanLinearY` (`S2`) separately.
   - **Exact Composed Tile Halo:** `baseHalo + (texturePlan.needsMetalPass ? 3 : 0)` (`31` rows at 4032px).
   - **Atomic Shutter Option Freezing:** Freezes `textureNoiseMode`, `decodingPolicy`, `restrictG4ToWideOnly`, and `allowUnqualifiedG31` at shutter press instead of delivery.
   - **Rich Validation Telemetry (`RenderDiagnostics`):** True `anyChannelClippedPercent`, per-channel `red/green/blueClippedPercent`, `highlightPlateau244Percent`, radial `center/mid/corner` linear Y + `cornerMinusCenterEV`, and outer-corner `cornerLumaNoiseSD` / `cornerChromaNoiseSD`.
   - **Reconciled `docs/V090_IOS_RELEASE_REPORT.md`:** Corrected G4 legacy `isLensCorrectionEnabled = false`, `Low-Light Clean` NR ranges (`0.45–0.90` / `0.0–0.40`), and clean-install fallback (`G3.1 Documentary`).
4. **1-Tap 3-Way Same-DNG Comparison (`Gallery → G4 Lab`):**
   - Renders `1_G4_Legacy`, `2_G4_Corrected`, and `3_G5A_Corrected` from the **exact same Bayer DNG** under identical `Texture & Noise` mode and EV, saving all 3 JPEGs + combined diagnostics JSON for immediate side-by-side review.

---

## 2. Physical-Device Field Validation Checklist (iPhone 12 Pro)

Capture **RAW+JPEG** (`Standard Auto`, `0.00 EV`, `Metal` preview, `Leica Organic` default; repeat key shots with `Pure Unfiltered`) across **all three physical rear lenses (`13mm`, `26mm`, `52mm`)**:

### A. Same-DNG 3-Way Isolation Test (`13mm`, `26mm`, `52mm`)
1. Capture one **daylight outdoor scene** (bright sky + shaded foliage/buildings) and one **indoor ISO 400–800 scene** (portraits/dark furniture/warm walls) on each of `13mm`, `26mm`, and `52mm`.
2. Open each capture in **Gallery → `G4 Lab`** and tap **`3-Way Compare: G4 Legacy · G4 Corrected · G5A Corrected`** (for `Authentic`, and repeat on 2–3 scenes for `Natural` and `Cinema`).
3. Inspect the 3 exported JPEGs and `diagnostics.json`:
   - **Decoding isolation (`1_G4_Legacy` vs `2_G4_Corrected`):**
     - Check `radialExposure.cornerMinusCenterEV` (should tighten noticeably on `13mm` and `26mm` when corrected).
     - Check `outputTelemetry.cornerLumaNoiseSD` & `cornerChromaNoiseSD` at ISO 400–800 (confirm whether corner noise remains acceptable with `Leica Organic` vs `Pure Unfiltered`).
     - Check `outputTelemetry.anyChannelClippedPercent` and `red/green/blueClippedPercent` (confirm no unacceptable sky/highlight blowouts when lens shading is enabled).
     - Check `decoderGeometry`: verify `lensShadingApplicationCount == 1`, `decodedWidth × decodedHeight`, and `aspectRatioDelta` on **Ultra Wide `13mm`** (confirm geometric correction & crop alignment match the live viewfinder framing cleanly without unexpected cropping or distortion).
   - **Colour-science isolation (`2_G4_Corrected` vs `3_G5A_Corrected`):**
     - Evaluate whether G5A improves shadow colour separation, bright sunlit material colours, and highlight graduation (`highlightPlateau244Percent`) once lens shading is corrected.

### B. Live Preview Alignment & Exposure Consistency
1. In **Settings → Processing**, switch **`G4 / G5A decoding path`** to **`Corrected (Lens Corr. On)`** and shoot paired outdoor/indoor frames on `13mm`, `26mm`, and `52mm` with `Collect Phase 2A evidence` enabled.
2. Compare `jpegMinusPreviewEV` and `decodedMinusVideoSampleEV` in the capture JSON sidecar against `G4 Legacy (Lens Corr. Off)` shots of the same framing.
3. Verify on `13mm` Ultra Wide that framing edges match between the live Metal preview and saved corrected JPEG (confirming `WarpRectilinear2` alignment).
4. Run **Check deterministic replay (4 renders)** on one corrected capture to confirm 4/4 identical JPEG SHA-256 hashes and zero tap perturbation.
