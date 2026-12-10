# PureRAW V0.2 Handoff

## Current Status
- **Branch:** `milestone/v0.2` (not merged to `main`)
- **Recovery checkpoint commit:** `40a95e3` (`WIP: checkpoint Codex V0.2 changes before audit`)
- **Verified CI build commit:** `7643d27` (`Complete V0.2 audit fixes, Core tests, and CI workflow for milestone/v0.2`)
- **Stage:** V0.2 implementation, macOS unit tests, unsigned iOS Release arm64 build, and IPA download complete. Ready for physical-device acceptance testing on iPhone 12 Pro (iOS 27.0.1).

## Completed Work
1. Configured local Git author identity (`samiulx19 <samiulx19@users.noreply.github.com>`) and preserved Codex's staged V0.2 work in checkpoint commit `40a95e3`.
2. Audited all V0.2 features against requirements:
   - Manual ISO & shutter speed, Auto/Manual exposure, EV bias, manual/auto focus, tap-to-focus, manual/auto white balance, dynamic per-lens capability detection, live luma histogram, rule-of-thirds grid, physical lens switching, PhotoKit original DNG saving, Files/Photos/Both storage options, optional JSON logging, cached last-capture thumbnail, and background capture/disk writes.
3. Applied targeted fixes in `7643d27`:
   - Hardened `Float` ISO and EV bias clamping in `App/Camera/DeviceControls.swift`.
   - Guarded non-finite `exposureDuration.seconds` in `App/Camera/CameraController.swift`.
   - Added tap-to-focus visual reticle animation and grid layout refresh in `App/UI/CameraPreview.swift`.
   - Added explicit `import UIKit` in `App/UI/CameraPreview.swift`, `App/UI/ControlStrip.swift`, and `App/UI/CameraDetails.swift`.
   - Added V0.2 Core unit tests in `Tests/CoreTests.swift` (`AdjustmentRange`, `PreviewLuma`, `StorageDestination`, optional JSON logging, `CaptureStore.export`).
   - Updated `.github/workflows/ios.yml` to build pushes on `milestone/v0.2` and package `PureRAW-V0.2-unsigned.ipa` (`PureRAW-V0.2-unsigned-arm64`).
4. Verified green macOS GitHub Actions build and downloaded unsigned IPA locally.

## Build Status
- **GitHub Actions Run:** https://github.com/samiulx19/PureRaw/actions/runs/48596908120 (`completed / success`)
- **Artifact:** `PureRAW-V0.2-unsigned-arm64` (ID `16429017241`)
- **Local IPA:** `C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW\build\PureRAW-V0.2-unsigned.ipa`
- **IPA Size:** `300,079` bytes
- **IPA SHA-256:** `1D4696DCF35B303535A5B7D176E4353B2ED08BD475DD4CC4F2362271C659F280`

## Remaining Tasks
- Sideload `build/PureRAW-V0.2-unsigned.ipa` onto iPhone 12 Pro (iOS 27.0.1) via Sideloadly.
- Complete physical-device acceptance testing for V0.2 controls, histogram, grid, tap-to-focus, PhotoKit/Files/Both saving, and DNG byte integrity.
- Do not merge to `main` or begin V0.3 until physical-device acceptance is confirmed.
