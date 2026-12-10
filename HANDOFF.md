# PureRAW V0.5 Handoff

## Current Status
- **Branch:** `milestone/v0.5` (not merged to `main`; V0.4 tagged `v0.4` at `8e4de05`)
- **Final V0.5 CI Verified Commit:** `8a451d6` (GitHub Actions run `48616347834` → `completed / success`)
- **Stage:** V0.5 implementation, 23 macOS unit tests, unsigned iOS Release `arm64` build, and local IPA download complete. Ready for physical-device acceptance testing on iPhone 12 Pro (iOS 27.0.1).

## Completed Work
1. **Version management:** Tagged `v0.4` (`8e4de05`), branched `milestone/v0.5`, bumped `project.yml` to `0.5.0` (build `5`, unchanged bundle ID `org.pureraw.camera`), enabled Landscape Left/Right in `Config/Info.plist`, and configured `.github/workflows/ios.yml` for `PureRAW-V0.5-unsigned.ipa`.
2. **Shared Preview Analysis & Pro Viewfinder Overlays:** Replaced `HistogramFeed` with single shared `App/Camera/PreviewAnalyzer.swift` (`160×120` reused RGBA overlay buffer, thermal-adaptive cadence, dropped-frame tracking) driving Focus Peaking (Off/Red/Yellow/White + sensitivity + low-light noise floor), Exposure Zebras (Off/70/90/95/100% + Shadow Warning), Luma & RGB Histograms (full & video range), and Highlight Priority preview metering. Added Core Motion `App/Camera/LevelMonitor.swift` and Composition Guides (`Rule of Thirds`, `Crosshair`, `Golden Ratio`).
3. **Advanced Exposure & Manual Controls:** Added `Standard Auto` and experimental preview-guided `Highlight Priority` (`HighlightPriorityController` with specular rejection, hysteresis, smoothing, and user EV preservation), vertical viewfinder EV pan gesture in Auto mode, extended `ShutterSpeedScale` up to 30s filtered by active hardware bounds, and vertical fine-adjustment damping on `AdjustmentWheel`.
4. **Landscape Operation, Physical Shutter & Intervalometer:** Adaptive portrait/landscape `CameraView` layouts, `videoRotationAngle` (iOS 17+) / `videoOrientation` fallback for preview/photo/analysis connections, public `AVCaptureEventInteraction` (`App/Camera/HardwareShutter.swift`, iOS 17.2+), optional hidden status bar, and non-overlapping Intervalometer with effective-interval tracking, safety stops (thermal critical, `< 200 MB` storage, backgrounding, interruption), session JSON export, and astrophotography guidance.
5. **Persistent Built-In Gallery & Advanced Review:** Versioned `Captures/index.json` (`Core/CaptureIndex.swift` + `Core/CaptureStore.swift`) with legacy folder discovery/migration, `RAW+JPEG` grouping, bounded `GalleryThumbnailCache`, `App/UI/GalleryView.swift` (grid, badges, multi-select export & local delete), and upgraded `App/UI/CaptureReviewView.swift` (RAW/JPEG variant toggle, embedded RAW preview label, JSON viewer, metadata, unmodified export).
6. **Quick Tools, Performance Diagnostics & Tests:** Added `App/UI/QuickToolsPanel.swift`, measured Performance Diagnostics in `SettingsView.swift`, 23 passing deterministic unit tests in `Tests/CoreTests.swift`, and updated `README.md`.
7. **Imaging Engine Preservation:** `Core/Imaging.swift` and `App/Imaging/RawEngine.swift` remained completely frozen and untouched.

## Build Status
- **GitHub Actions Run (Final V0.5):** https://github.com/samiulx19/PureRaw/actions/runs/48616347834 (`completed / success`)
- **Artifact:** `PureRAW-V0.5-unsigned-arm64` (ID `16438897367`)
- **Local IPA:** `C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW\build\PureRAW-V0.5-unsigned.ipa`
- **IPA Size:** `761,482` bytes
- **IPA SHA-256:** `664E16204DD50F90506F448E88E1FF5BDEB709CDA2EC126F5D7D0BA0C601A7ED`

## Remaining Tasks
- Sideload `build/PureRAW-V0.5-unsigned.ipa` onto iPhone 12 Pro (iOS 27.0.1) via Sideloadly.
- Complete physical-device acceptance testing.
- Do not merge into `main` or begin V0.6 until physical-device validation passes.
