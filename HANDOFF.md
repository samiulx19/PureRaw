# PureRAW V0.4 Handoff

## Current Status
- **Branch:** `milestone/v0.4` (branched from `milestone/v0.3` at `bc88d6b`; V0.3 tagged `v0.3` at `2c81030`)
- **Stage:** Stage A & Stage B implemented (version metadata, redesigned minimalist camera UI, tactile horizontal adjustment wheel dials, circular focal-length lens selectors, persistent settings, self-timer, capture feedback, AE/AF lock, thermal-aware queue gating, quick colour profile menu). Pushing Stage A+B checkpoint to `milestone/v0.4` for GitHub Actions verification.

## Completed Work
1. Tagged V0.3 baseline (`v0.3` → `2c81030`) and branched `milestone/v0.4`.
2. Updated `project.yml` (`0.4.0`, build `4`, unchanged bundle ID `org.pureraw.camera`) and `.github/workflows/ios.yml` (`PureRAW-V0.4-unsigned.ipa`).
3. Preserved `Core/Imaging.swift` and `App/Imaging/RawEngine.swift` completely unchanged.
4. Added `Core/CameraPreferences.swift` (`SelfTimerOption`, `TimerState`, `ShutterSpeedScale`, `CaptureQueueGate`, `CameraPreferences`, `Lens.focalLengthLabel`) and AE/AF lock commands in `Core/CameraControls.swift`.
5. Updated `App/Camera/DeviceControls.swift`, `App/Camera/RAWPhotoDelegate.swift` (one-shot callback guard), and `App/Camera/CameraController.swift` (persistent settings restoration & clamping, self-timer with safe cancellation, AE/AF lock, thermal-aware queue limit, shutter flash ID).
6. Redesigned `App/UI/CameraPreview.swift` (4:3 boundary frame, tap-to-focus + long-press AE/AF lock reticles), `App/UI/ControlStrip.swift` (`AdjustmentWheel` tactile ruler dial with photographic shutter snapping & haptic detents), and `App/UI/CameraView.swift` (minimalist instrument layout, top toolbar, circular focal-length lens selectors, quick colour profile selector).

## Remaining Tasks
- Verify Stage A+B compiles and passes `swift test` on GitHub Actions.
- Implement Stage C: Full-screen `CaptureReviewView` (pinch-to-zoom, pan, metadata, share/export) and redesigned 5-section `SettingsView` (Capture, Display, Processing, Diagnostics, About).
- Implement Stage D: Comprehensive deterministic unit tests, README & HANDOFF updates, final CI build, and local download of `build/PureRAW-V0.4-unsigned.ipa`.

## Build Status
- Stage A+B checkpoint pending push and GitHub Actions verification.
