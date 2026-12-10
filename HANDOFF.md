# PureRAW V0.4 Handoff

## Current Status
- **Branch:** `milestone/v0.4` (not merged to `main`; V0.3 tagged `v0.3` at `2c81030`)
- **Stage A+B CI Verified Commit:** `b0d09b8` (GitHub Actions run `48611243013` → `completed / success`)
- **Stage:** Stages C & D implemented (full-screen `CaptureReviewView`, 5-section `SettingsView`, removal of obsolete `CameraDetails.swift`, deterministic V0.4 regression test suite, updated `README.md`). Pushing final V0.4 commit for macOS CI build and IPA download.

## Completed Work
1. **Version management:** Tagged `v0.3` (`2c81030`), branched `milestone/v0.4`, bumped `project.yml` to `0.4.0` (build `4`, unchanged bundle ID `org.pureraw.camera`), configured `.github/workflows/ios.yml` for `PureRAW-V0.4-unsigned.ipa`.
2. **Stage A — Main UI & Tactile Dials (`b0d09b8`):** Minimalist black/charcoal instrument interface with warm champagne-amber accent, 4:3 preview framing, circular physical focal-length lens selectors (`13mm`, `26mm`, `52mm`), and horizontal tactile `AdjustmentWheel` dials with logarithmic ISO/shutter scaling, photographic shutter stops, and haptic detents.
3. **Stage B — Everyday Usability (`b0d09b8`):** Persistent settings restoration with hardware clamping, self-timer (`Off`, `3s`, `5s`, `10s`) with countdown & cancellation, shutter blink & optional haptic feedback, long-press AE/AF lock with unlock pill, thermal-aware `CaptureQueueGate`, one-shot `RAWPhotoDelegate` guard, and quick colour profile selector.
4. **Stage C — Capture Review & Settings Redesign:** Added full-screen `CaptureReviewView` (pinch-to-zoom, pan, double-tap zoom, embedded RAW preview labeling, metadata strip, original DNG/JPEG/JSON export) and 5-section `SettingsView` (Capture, Display, Processing, Diagnostics, About), superseding `CameraDetails.swift`.
5. **Stage D — Tests & Documentation:** Added deterministic unit tests for `CameraPreferences`, `SelfTimerOption`/`TimerState`, `ShutterSpeedScale`, AE/AF lock coalescing, `CaptureQueueGate`, and frozen V0.3 recipe defaults in `Tests/CoreTests.swift`. Updated `README.md`.
6. **Imaging Engine Preservation:** `Core/Imaging.swift` and `App/Imaging/RawEngine.swift` remained completely frozen and untouched.

## Remaining Tasks
- Verify final V0.4 GitHub Actions macOS build (`swift test` + `xcodebuild` + IPA verification).
- Download `build/PureRAW-V0.4-unsigned.ipa` and verify SHA-256.
- Sideload and complete physical-device acceptance testing on iPhone 12 Pro (iOS 27.0.1).

## Build Status
- Stage A+B build (`b0d09b8`): `completed / success` (run `48611243013`).
- Final V0.4 build: pending push.
