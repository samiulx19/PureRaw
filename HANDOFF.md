# PureRAW — Engineering Handoff

## Phase 2A · 0.6.1 (10) diagnostic branch

The observation build at `549ac62` passed the [unsigned macOS build](https://github.com/samiulx19/PureRaw/actions/runs/49106187049). The earlier 0.6.0 milestone remains the control. See the [phone checklist](docs/V061_FIELD_CHECK.md) and [packet schema, build checks and open questions](docs/V061_PHASE2A.md). Pause for device evidence before changing exposure or routing.

## Preserved V0.6.0 status
- **Active Branch:** `milestone/v0.6.0-native-g3.1`
- **Active Milestone:** **PureRAW V0.6.0 — Native G3.1 Swift/Metal Rendering Engine** (v0.6.0, Build `9`, Bundle ID `org.pureraw.camera`, Min iOS `16.0`).
- **Completed Implementation:**
  - **Native Swift Float32 Reference (`Core/G31Engine.swift`) & Metal GPU Compute Pipeline (`Core/G31MetalRenderer.swift`):** Complete authoritative port of frozen `V2 Neutral`, `G3.1 Documentary` (provisional default), `G3.1 Classic`, and `G3.1 Character` strictly in 32-bit float (separable `BORDER_REFLECT_101` Guided Filter + range clamp + fused Oklab/B-spline/tone/gamut/sRGB kernel + reusable `G31MetalTilePool` ~82 MB at 12MP).
  - **Qualified Decoder & Fallback Routing (`App/Imaging/RawEngine.swift`):** Pre-RAW-9 `CIRAWFilter` (`boost=0`, `EDR=1.0`, `isGamutMappingEnabled=false`, `isLensCorrectionEnabled=true`, `RGBAf` linear Rec.2020/D65 tiled direct to GPU with zero double-processing); explicit `G31QualificationPolicy` fallback to Legacy Engine 1.0 for unqualified Ultra Wide / Telephoto / ISO > 800 unless opted in.
  - **Per-Capture Diagnostics & 4-Profile Single-DNG Export (`Core/Imaging.swift`, `Core/CaptureStore.swift`, `App/UI/CaptureReviewView.swift`, `App/UI/SettingsView.swift`, `App/UI/CameraView.swift`, `App/UI/MetalPreviewSurface.swift`):** Records decode/GPU/encode/total latency, `phys_footprint` memory MB, thermal state, clipping %, qualification/fallback provenance; adds **`4×G3.1`** single-DNG batch export in Gallery review and Settings DNG importer.
  - **Report:** `docs/V060_NATIVE_G31_ENGINE_REPORT.md`.
- **Preserved Checkpoints & Constraints:**
  - Tagged V0.5.3 baseline: `v0.5.3 @ ac43b7d` (`integration/g3.1-phase1` preserved untouched).
  - Production V0.7.2 baseline: `milestone/v0.7.2 @ 0c26ab1` (untouched).
  - Frozen G3.1 research baseline: `research/signature-gen3 @ ad68a5c` (untouched).
  - All **8/8 frozen G3.1 artifact SHA-256 hashes** verified intact before and after implementation.

## Verified Builds & Parity Results
- **Verified V0.6.0 Build Commit:** `a5b02f4` on `milestone/v0.6.0-native-g3.1`.
- **Windows Python CI (`PureRAW Lab Python tests`):** **40/40 PASSED** — https://github.com/samiulx19/PureRaw/actions/runs/48778335987
- **macOS-15 iOS CI (`PureRAW unsigned iOS build`):** **PASSED** — https://github.com/samiulx19/PureRaw/actions/runs/48780557617
  - `swift test`: **40/40 PASSED** (`CoreTests` 26/26, `DecoderQualificationTests` 4/4, `G31ParityTests` 10/10 across all 79 portable fixture binaries).
  - Live Metal GPU (`Apple Paravirtual device`) 2D tiled Suite 7 sRGB max errors: Neutral `1.10e-6`, Documentary `3.26e-6`, Classic `3.78e-6`, Character `3.77e-6` (`max_8bit_code_err = 1`, contract `< 3.0e-5`).
  - Xcode 16.4 / iOS 18.5 SDK Release `arm64` compilation & IPA verification: **PASSED**.
- **Installable Unsigned IPA (local, gitignored):**
  - Path: `build/PureRAW-V0.6.0-G3.1-Beta-unsigned.ipa` (`1,097,166 bytes`)
  - SHA-256: `e5882b5854e71b02a24a94461a83a30b6cec7e3447faed212d6d9736e82de730`
  - Verified `Info.plist`: `org.pureraw.camera`, Version `0.6.0` (Build `9`), `MinimumOSVersion 16.0`, unsigned (`_CodeSignature` absent).

## Pending Next Gate (Awaiting Physical iPhone 12 Pro Evidence)
- Install `build/PureRAW-V0.6.0-G3.1-Beta-unsigned.ipa` via Sideloadly and execute `docs/V060_NATIVE_G31_ENGINE_REPORT.md` Section 6 to measure real A14 Bionic latency/memory/thermals and review 4-profile photographic output before any creative refinement or release.
