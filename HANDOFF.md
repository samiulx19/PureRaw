# PureRAW V0.3 Handoff

## Current Status
- **Branch:** `milestone/v0.3` (branched from `milestone/v0.2` at `73d9211`; V0.2 tagged as `v0.2` at `7643d27`)
- **Stage:** Phase A (Camera Control Redesign) implemented; pushing to `milestone/v0.3` for GitHub Actions verification before starting Phases B–E (Capture Formats + PureRAW Imaging Engine 1.0).

## Completed Work
1. Tagged V0.2 baseline (`v0.2` -> `7643d27`), committed final V0.2 handoff (`73d9211`), and created `milestone/v0.3`.
2. Updated `project.yml` to `0.3.0` (build `3`) and `.github/workflows/ios.yml` to build `milestone/v0.3` and produce `PureRAW-V0.3-unsigned.ipa`.
3. Implemented Phase A (Camera Control Redesign):
   - Added `CameraMode` (`auto`, `manual`), `ManualTargets`, `ControlCommand`, and `PendingAdjustments` coalescer in `Core/CameraControls.swift`.
   - Updated `App/Camera/DeviceControls.swift` to apply coalesced `PendingAdjustments` batches in one `lockForConfiguration()` transaction with `DispatchGroup` hardware acknowledgement.
   - Updated `App/Camera/CameraController.swift` with Auto/Manual mode switching (seeding manual targets from current Auto readings), coalesced adjustment draining, deferred capture until final manual settings confirm, and per-lens mode re-initialization on lens switch.
   - Redesigned `App/UI/ControlStrip.swift` and `App/UI/CameraView.swift`: clean Auto/Manual toggle, EV + live telemetry in Auto, direct ISO/TIME/FOCUS/WB sliders in Manual (with one-tap AF + tap-to-focus without altering manual exposure), and zero-jump throttled/held slider bindings.
   - Added deterministic unit tests for `ManualTargets` and `PendingAdjustments` in `Tests/CoreTests.swift`.

## Remaining Tasks
- Verify Phase A compiles and passes `swift test` on GitHub Actions.
- Implement Phase B: Capture formats (`RAW`, `JPEG`, `RAW+JPEG`) with Bayer RAW capture and DNG recovery on render failure.
- Implement Phase C: PureRAW Imaging Engine 1.0 (`CIRAWFilter` with explicit pre-RAW-9 decoder selection, linear working space, custom tone curve, color transform, sharpening/grain, sRGB JPEG export).
- Implement Phase D: Colour profiles (`Authentic`, `Neutral`, `Monochrome`), versioned `ProcessingRecipe`, and lightweight DNG import & render tool.
- Implement Phase E: Performance/memory bounds, diagnostics, deterministic tests, final CI build, and local V0.3 IPA download.

## Build Status
- Phase A pending push and GitHub Actions verification.
