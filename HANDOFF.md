# PureRAW — Engineering Handoff

## Current Status
- **Active Branch:** `integration/g3.1-phase1`
- **Completed Stage:** Production Integration Phase 1 + Phase 2 + **V0.5.2 Physical-Device Exposure & Decoder Qualification Investigation** (`docs/V052_EXPOSURE_AND_DECODER_INVESTIGATION_REPORT.md`).
  - Proven & fixed V0.5.1 256-row strip vertical-inversion bug (`Core/DecoderQualification.swift`, `App/Imaging/DecoderQualifier.swift`, asymmetric multi-strip Swift & Python regression tests).
  - Proven physical iPhone 12 Pro (iOS 27.0.1) `CIRAWFilter` Decoder 8 (`EDR = 1.0`, neutral) matches `LibRaw v2-r2 + DNG FixVignetteRadial` to **`-0.0008 EV` to `-0.0034 EV`**, `WB < 0.0017 EV`, `Oklab ΔE = 0.0059–0.0070`.
  - Proven indoor midtone darkness was >95% physical sensor underexposure (`ISO 32, 1/287 s, EV100 = 11.16` facing sunlit window) masked by Apple `AVCaptureVideoPreviewLayer` ISP Local Tone Mapping, NOT Engine 1.0 tone/matrix/encoding.
  - Upgraded `DecoderQualificationView.swift` with multi-capture DNG library picker, source thumbnail/filename/timestamp/SHA-256 verification card, and verbatim original DNG export.
- **Preserved Checkpoints:**
  - Production V0.7.2 baseline: `milestone/v0.7.2 @ 0c26ab1` (untouched)
  - Frozen G3.1 validation baseline: `research/signature-gen3 @ ad68a5c` (untouched)
  - All 8 frozen artifact SHA-256 hashes in `research/signature-gen3/FROZEN_MANIFEST_G3_1.json` verified intact.
  - Existing iOS V0.5 production renderer (`App/Imaging/RawEngine.swift`), bundle ID (`org.pureraw.camera`), and iOS 16.0 floor preserved untouched.

## Verified Builds & Artifacts
- **Windows Python CI (`PureRAW Lab Python tests`):** PASSED — https://github.com/samiulx19/PureRaw/actions/runs/48754334218 (V2 oracle + frozen G3.1 verification + 39/39 pytest).
- **macOS-15 iOS CI (`PureRAW unsigned iOS build`):** PASSED — https://github.com/samiulx19/PureRaw/actions/runs/48754985411 (26/26 `swift test` + Release arm64 compile + IPA verification).
- **Diagnostic Unsigned IPA:** `build/PureRAW-V0.5.1-DecoderQual-unsigned.ipa` (`897,261 bytes`, SHA-256 `1beeb19a46b919f0920ec93bf0274b92b8a3eacd689524838bdfab1c9bd8fddf`).
- **Phase 1 Review Package:** `build/PureRAW-Production-Integration-Phase1.zip` (non-private artifacts only; excluded from Git).

## Pending Next Gate (Awaiting Physical iPhone 12 Pro Results)
1. Owner installs `build/PureRAW-V0.5.1-DecoderQual-unsigned.ipa` via Sideloadly (`org.pureraw.camera`).
2. Owner runs **Settings → Diagnostics → RAW Decoder Qualification (Spike)** on 3–5 real iPhone 12 Pro DNGs (following `docs/PHYSICAL_DEVICE_DECODER_QUALIFICATION_GUIDE.md`) and exports the `.zip` qualification bundles locally.
3. Run `lab/compare_ios_decoder.py` against the matching original DNGs to quantify exact `CIRAWFilter` vs `LibRaw v2-r2` exposure, WB, highlight, colour-space, and Float16 deltas.
4. Only after physical-device decoder qualification measurements are reviewed, begin full native Swift/Metal G3.1 implementation.
