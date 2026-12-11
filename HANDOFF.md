# PureRAW — Engineering Handoff

## Current Status
- **Active Branch:** `integration/g3.1-phase1`
- **Active Milestone:** **PureRAW V0.5.3 — Exposure Reliability & Preview Consistency** (v0.5.3, Build `8`, Bundle ID `org.pureraw.camera`, Min iOS `16.0`).
- **Completed Implementation:**
  - **Auto Exposure (`Balanced RAW` default, midtone-guarded `Highlight Priority`, `Standard Auto`):** Added midtone floor guard preventing backlit windows from crushing indoor rooms, bounded `[−1.0, +0.7] EV` scene-adaptive assist with `0.0 EV` on balanced scenes (zero universal fixed boost), preserved user EV bias, and fixed Auto tap-to-focus to also re-meter `exposurePointOfInterest`.
  - **Manual Exposure Reliability:** Added real-time `AVCaptureDevice.exposureTargetOffset` meter bar (`−3..0..+3 EV`) in `ControlStrip.swift`, explicit user-triggered `"0 EV"` Match Meter action (never automatic), stopped silently restoring stale cross-session `manualISO`/`manualSeconds` across launches, and preserved exact user-selected exposure without silent compensation.
  - **Exposure-Aware Live Preview Prototype:** Enabled ISP local-tone-mapping reduction (`isGlobalToneMappingEnabled = true`, `isVideoHDREnabled = false`, toggleable in Pro Tools & Settings), built zero-copy GPU Metal live preview (`App/UI/MetalPreviewSurface.swift` using `MTKView` + `CVMetalTextureCache` + 1-frame semaphore + retained texture handles), and wired live preview telemetry (`p10/p50/p90/mean`, shadow/highlight fractions, GTM/HDR state, preview mode) into `CaptureMetadata.previewAtRequest` (JSON schema v4).
  - **Rendering Headroom Consistency:** Enabled qualified `CIRAWFilter` `extendedDynamicRangeAmount = 1.0` + pure highlight-only C¹ Metal shoulder (`LinearHighlightShoulderProcessor`, 100% identity on `[0.0, 0.85]`, smooth compression above `0.85`) without shifting shadows or midtones; recorded `extendedDynamicRangeAmount` and `baselineExposureEV` in `RenderDiagnostics`.
  - **Documentation & Tests:** Wrote `docs/V053_EXPOSURE_RELIABILITY_AND_PREVIEW_REPORT.md` (including 7-condition physical-device validation protocol) and added V0.5.3 Swift core regression tests in `Tests/CoreTests.swift`.
- **Preserved Checkpoints & Constraints:**
  - Production V0.7.2 baseline: `milestone/v0.7.2 @ 0c26ab1` (untouched).
  - Frozen G3.1 validation baseline: `research/signature-gen3 @ ad68a5c` (untouched).
  - All 8 frozen G3.1 artifact SHA-256 hashes in `research/signature-gen3/FROZEN_MANIFEST_G3_1.json` verified intact (40/40 pytest passed).
  - G3.1 creative parameters untouched; full native G3.1 Metal renderer intentionally deferred pending physical V0.5.3 exposure validation.

## Verification Status
- **Local Desktop Lab (`pytest -v lab/tests/`):** 40/40 PASSED (including 8/8 frozen G3.1 hashes & parity).
- **CI Workflows & Unsigned V0.5.3 IPA:** Triggered on push to `integration/g3.1-phase1` (details updated below once CI finishes).
- **Physical-Device Validation:** Pending on-device execution on iPhone 12 Pro (iOS 27.0.1) using `docs/V053_EXPOSURE_RELIABILITY_AND_PREVIEW_REPORT.md` Section 5.
