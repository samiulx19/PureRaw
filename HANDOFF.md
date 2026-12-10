# PureRAW V0.5 Handoff

## Current Status
- **Branch:** `milestone/v0.5` (branched from `milestone/v0.4` at `4c7f9f3`; V0.4 tagged `v0.4` at `8e4de05`)
- **Stage:** Stages A–D implemented (shared `PreviewAnalyzer`, Focus Peaking, Exposure Zebras + Shadow Warning, Luma/RGB Histograms, Core Motion `LevelMonitor`, Composition Guides, Highlight Priority Auto Exposure, vertical EV gesture, Landscape layout + AVFoundation rotation, `AVCaptureEventInteraction` hardware shutter, full hardware shutter range, Intervalometer + Astro guidance, persistent `CaptureIndex` + `GalleryView` + RAW/JPEG toggle `CaptureReviewView`, `QuickToolsSheet`, Performance Diagnostics, and comprehensive deterministic unit tests). Pushing to `milestone/v0.5` for GitHub Actions macOS CI verification.

## Completed Work
1. Tagged V0.4 baseline (`v0.4` → `8e4de05`), branched `milestone/v0.5`, bumped `project.yml` to `0.5.0` (build `5`, unchanged bundle ID `org.pureraw.camera`), enabled Landscape Left/Right in `Config/Info.plist`, and configured `.github/workflows/ios.yml` for `PureRAW-V0.5-unsigned.ipa`.
2. **Stage A (Preview Analysis & Exposure):** Added `Core/ProTools.swift`, `App/Camera/PreviewAnalyzer.swift` (single shared `AVCaptureVideoDataOutput` with reused 160×120 RGBA overlay buffer, thermal throttling, Luma/RGB histograms, peaking, zebras, shadow warning, and Highlight Priority metering), and `App/Camera/LevelMonitor.swift`.
3. **Stage B (Landscape, Hardware Shutter, Intervalometer):** Added `App/Camera/HardwareShutter.swift` (`AVCaptureEventInteraction` iOS 17.2+), adaptive portrait/landscape layout in `CameraView.swift`, `videoRotationAngle` / `videoOrientation` rotation handling, extended `ShutterSpeedScale` stops up to 30s filtered by active hardware limits, vertical fine-adjustment damping on `AdjustmentWheel`, and intervalometer with effective-interval tracking, safety stops, and session JSON export.
4. **Stage C (Persistent Gallery & Capture Index):** Added `Core/CaptureIndex.swift`, atomic `index.json` reconciliation/migration in `Core/CaptureStore.swift`, bounded `GalleryThumbnailCache`, `App/UI/GalleryView.swift` (grid, badges, multi-select export & local delete), and upgraded `App/UI/CaptureReviewView.swift` (RAW/JPEG toggle, embedded RAW preview label, JSON viewer, metadata, export).
5. **Stage D (Quick Tools, Performance Diagnostics, Tests & Docs):** Added `App/UI/QuickToolsSheet` (`QuickToolsPanel.swift`), measured Performance Diagnostics in `SettingsView.swift`, deterministic V0.5 tests in `Tests/CoreTests.swift`, and updated `README.md`.
6. **Imaging Engine Preservation:** `Core/Imaging.swift` and `App/Imaging/RawEngine.swift` remained completely frozen and untouched.

## Remaining Tasks
- Verify `milestone/v0.5` passes `swift test`, iOS `arm64` compilation, and IPA packaging on GitHub Actions.
- Fix any compiler or test errors if encountered.
- Download `build/PureRAW-V0.5-unsigned.ipa` and verify SHA-256.
- Complete physical-device acceptance testing on iPhone 12 Pro (iOS 27.0.1).

## Build Status
- V0.5 pending push and GitHub Actions verification.
