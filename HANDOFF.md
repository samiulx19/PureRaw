# PureRAW V0.3 Handoff

## Current Status
- **Branch:** `milestone/v0.3` (not merged to `main`; V0.2 tagged `v0.2` at `7643d27`)
- **Phase A CI Verified Commit:** `878ba39` (GitHub Actions run `48603082986` -> `completed / success`)
- **Stage:** Phases B–E (Capture Formats, PureRAW Imaging Engine 1.0, Colour Profiles & Recipes, DNG Import & Render, Diagnostics & Tests) implemented; pushing to `milestone/v0.3` for full V0.3 GitHub Actions verification.

## Completed Work
1. **Phase A (verified green on CI `48603082986`):**
   - Auto/Manual camera modes, coalesced slider adjustments (`PendingAdjustments`, `ManualTargets`), deferred capture until hardware confirmation, one-tap AF + tap-to-focus in Manual mode without altering exposure, and zero-jump throttled/held sliders.
2. **Phase B (Capture Formats):**
   - Added `CaptureFormat` (`RAW`, `JPEG`, `RAW+JPEG`) in `Core/Imaging.swift`, `CaptureStore`, `CaptureWriter`, `CameraView`, and `CameraDetails`.
   - Always captures genuine Bayer DNG from AVFoundation; never substitutes Apple JPEG/HEIC.
   - Retains original DNG as a recovery file if JPEG rendering fails; supports Files, Photos, Both, and optional JSON diagnostics.
3. **Phase C (PureRAW Imaging Engine 1.0):**
   - Implemented `App/Imaging/RawEngine.swift` using `CIRAWFilter` + reusable `CIContext` (`kCGColorSpaceExtendedLinearSRGB`, `RGBAh`, `cacheIntermediates: false`).
   - Explicit pre-RAW-9 decoder policy (`RawDecoderPolicy.selectPreVersion9`) avoiding iOS 27's CoreML RAW 9 decoder and logging the selected decoder version in `RenderDiagnostics`.
   - Full native resolution, minimized decoder sharpening/local tone mapping/luminance NR/boost, linear exposure/warmth/profile color matrix, perceptual sRGB photographic tone curve with gentle highlight compression, optional controlled sharpening and subtle monochrome grain, and color-managed sRGB JPEG export preserving non-conflicting EXIF/TIFF metadata and orientation.
4. **Phase D (Colour Profiles, Recipes & DNG Import):**
   - Implemented versioned `ProcessingRecipe` (`schemaVersion = 1`) and three experimental, uncalibrated profiles (`Authentic`, `Neutral`, `Monochrome`) with UI tuning sliders and profile reset.
   - Added lightweight **Import DNG & Render JPEG** workflow in `CameraDetails.swift` (`Files → PureRAW → Rendered`).
5. **Phase E (Performance & Tests):**
   - Dedicated serial `processingQueue` bounded to 2 in-flight jobs on A14 Bionic, `autoreleasepool` memory scoping, visible `Developing` indicator while keeping preview live.
   - Added deterministic unit tests for `RawDecoderPolicy`, `ProcessingRecipe`, `ToneCurve` monotonicity/non-clipping, `CaptureFormat` routing, and `CaptureStore` persistence.

## Remaining Tasks
- Push Phases B–E to `milestone/v0.3` and verify green macOS CI build (`swift test` + `xcodebuild` + IPA verification).
- Fix any compilation or test errors if encountered.
- Download `PureRAW-V0.3-unsigned.ipa` locally and verify SHA-256.
- Provide final handoff and physical-device testing checklist.

## Build Status
- Phase A build (`878ba39`): `completed / success` (run `48603082986`).
- Full V0.3 build: pending push.
