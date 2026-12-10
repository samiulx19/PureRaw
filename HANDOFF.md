# PureRAW V0.4 Handoff

## Current Status
- **Branch:** `milestone/v0.4` (not merged to `main`; V0.3 tagged `v0.3` at `2c81030`)
- **Stage A+B CI Verified Commit:** `b0d09b8` (GitHub Actions run `48611243013` → `completed / success`)
- **Final V0.4 CI Verified Commit:** `8e4de05` (GitHub Actions run `48612116077` → `completed / success`)
- **Stage:** V0.4 implementation, macOS unit tests, unsigned iOS Release `arm64` build, and local IPA download complete. Ready for physical-device acceptance testing on iPhone 12 Pro (iOS 27.0.1).

## Completed Work
1. **Version management:** Tagged `v0.3` (`2c81030`), branched `milestone/v0.4`, bumped `project.yml` to `0.4.0` (build `4`, unchanged bundle ID `org.pureraw.camera`), configured `.github/workflows/ios.yml` for `PureRAW-V0.4-unsigned.ipa`.
2. **Stage A — Main UI & Tactile Dials (`b0d09b8`):** Minimalist black/charcoal instrument interface with restrained warm champagne-amber accent, accurate 4:3 viewfinder framing, circular focal-length lens selectors (`13mm`, `26mm`, `52mm`), and horizontal tactile `AdjustmentWheel` ruler dials with logarithmic ISO/shutter scaling, photographic shutter-speed snapping, and haptic detents.
3. **Stage B — Everyday Usability (`b0d09b8`):** Persistent settings restoration with hardware clamping, self-timer (`Off`, `3s`, `5s`, `10s`) with countdown & cancellation, shutter blink & optional haptics, long-press AE/AF lock with unlock pill, thermal-aware `CaptureQueueGate`, one-shot `RAWPhotoDelegate` guard, and quick colour profile menu.
4. **Stage C — Capture Review & Settings Redesign (`8e4de05`):** Full-screen `CaptureReviewView` (pinch-to-zoom, pan, double-tap zoom, embedded RAW preview labeling, metadata strip, original DNG/JPEG/JSON export) and 5-section `SettingsView` (Capture, Display, Processing, Diagnostics, About), replacing `CameraDetails.swift`.
5. **Stage D — Tests & Documentation (`8e4de05`):** Deterministic tests for `CameraPreferences`, `SelfTimerOption`/`TimerState`, `ShutterSpeedScale`, AE/AF lock coalescing, `CaptureQueueGate`, and frozen V0.3 recipe defaults in `Tests/CoreTests.swift`. Updated `README.md`.
6. **Imaging Engine Preservation:** `Core/Imaging.swift` and `App/Imaging/RawEngine.swift` remained completely frozen and untouched.

## Build Status
- **GitHub Actions Run (Final V0.4):** https://github.com/samiulx19/PureRaw/actions/runs/48612116077 (`completed / success`)
- **Artifact:** `PureRAW-V0.4-unsigned-arm64` (ID `16436662234`)
- **Local IPA:** `C:\Users\Samiul\Documents\Codex\2026-12-10\act-as-a-senior-ios-camera-2\outputs\PureRAW\build\PureRAW-V0.4-unsigned.ipa`
- **IPA Size:** `517,890` bytes
- **IPA SHA-256:** `CB12996EA8B56E66652A1FF487BE8A409B18B5FB364C410055B235D1B5722998`

## Remaining Tasks
- Sideload `build/PureRAW-V0.4-unsigned.ipa` onto iPhone 12 Pro (iOS 27.0.1) via Sideloadly.
- Complete physical-device acceptance testing for V0.4 controls, dials, AE/AF lock, self-timer, capture review, 5-section Settings, persistence, and repeated captures.
- Do not merge into `main` or begin V0.5 until physical-device validation passes.
