# PureRAW V0.3 Handoff

## Current Status
- **Branch:** `milestone/v0.3` (not merged to `main`; V0.2 tagged `v0.2` at `7643d27`)
- **Phase A CI Verified Commit:** `878ba39` (GitHub Actions run `48603082986` -> `completed / success`)
- **Full V0.3 CI Verified Commit:** `2c81030` (GitHub Actions run `48604430990` -> `completed / success`)
- **Stage:** V0.3 implementation, macOS unit tests, unsigned iOS Release `arm64` build, and local IPA download complete. Ready for physical-device acceptance testing on iPhone 12 Pro (iOS 27.0.1).

## Completed Work
1. **Baseline & Branching:** Tagged `v0.2` (`7643d27`), pushed tag, created `milestone/v0.3`, updated `project.yml` to `0.3.0` (build `3`) and `.github/workflows/ios.yml` for `PureRAW-V0.3-unsigned.ipa`.
2. **Phase A — Camera Control Redesign (`878ba39`):**
   - Two primary modes (`Auto` and `Manual`) with automatic seeding from current readings when switching to `Manual`.
   - `Auto` mode manages ISO/shutter/WB/focus with EV compensation (+ `0.0` reset) and tap-to-focus.
   - `Manual` mode exposes ISO, TIME, FOCUS, and WB directly without per-dial Auto/Manual toggles, plus one-tap `AF` and tap-to-focus without altering manual exposure.
   - Coalesced adjustment queue (`PendingAdjustments`, `ManualTargets`), single-transaction `DispatchGroup` hardware acknowledgement, deferred shutter capture until final manual settings confirm, and zero-jump throttled/held sliders.
3. **Phase B — Capture Formats (`2c81030`):**
   - Selectable `RAW`, `JPEG`, and `RAW+JPEG` capture formats.
   - Always captures Bayer RAW DNG from `AVCapturePhotoOutput` (never Apple JPEG/HEIC).
   - Preserves original DNG bytes; retains original DNG as recovery file if JPEG rendering fails. Supports `Files`, `Photos`, `Both`, and optional JSON diagnostics (`schemaVersion = 3`).
4. **Phase C — PureRAW Imaging Engine 1.0 (`App/Imaging/RawEngine.swift`):**
   - Reusable `CIContext` (`kCGColorSpaceExtendedLinearSRGB`, `RGBAh`, `cacheIntermediates: false`).
   - `CIRAWFilter` decoding with explicit pre-RAW-9 decoder policy (`RawDecoderPolicy.selectPreVersion9`) avoiding iOS 27's CoreML RAW 9 decoder and recording the selected decoder in `RenderDiagnostics`.
   - Full native resolution, minimized decoder sharpening/local tone mapping/luminance NR/boost, linear exposure/warmth/color transform, perceptual sRGB photographic tone curve with gentle highlight compression, controlled sharpening & subtle monochrome grain, and color-managed sRGB JPEG export preserving non-conflicting EXIF/TIFF metadata and orientation.
5. **Phase D — Colour Profiles, Recipes & DNG Import:**
   - Versioned `ProcessingRecipe` (`schemaVersion = 1`) and three experimental, uncalibrated profiles (`Authentic`, `Neutral`, `Monochrome`) with tuning sliders and default reset.
   - Lightweight **Import DNG & Render JPEG** workflow in `CameraDetails.swift` (`Files → PureRAW → Rendered`).
6. **Phase E — Performance & Verification:**
   - Bounded async `processingQueue` (max 2 in-flight jobs) with `autoreleasepool` scoping, non-blocking `Developing` UI badge, and deterministic unit tests for `RawDecoderPolicy`, `ProcessingRecipe`, `ToneCurve` monotonicity/non-clipping, `CaptureFormat` routing, `PendingAdjustments`, and `CaptureStore`.

## Build Status
- **GitHub Actions Run (Full V0.3):** https://github.com/samiulx19/PureRaw/actions/runs/48604430990 (`completed / success`)
- **Artifact:** `PureRAW-V0.3-unsigned-arm64` (ID `16432248338`)
- **Local IPA:** `C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW\build\PureRAW-V0.3-unsigned.ipa`
- **IPA Size:** `411,290` bytes
- **IPA SHA-256:** `32397344B5739D394A7B965D2EBC202BBCBE4809EFC5929C8D2A107D43885931`

## Remaining Tasks
- Sideload `build/PureRAW-V0.3-unsigned.ipa` onto iPhone 12 Pro (iOS 27.0.1) via Sideloadly.
- Complete physical-device testing of Auto/Manual controls, sliders, RAW/JPEG/RAW+JPEG captures, pre-RAW-9 decoder diagnostics, profiles, and DNG import.
- Do not merge into `main` until physical-device validation passes.
