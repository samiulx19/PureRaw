# PureRAW — Engineering Handoff

## Current Status
- **Active Branch:** `integration/g3.1-phase1`
- **Completed Stage:** Production Integration Phase 1 (Desktop Lab frozen G3.1 + 79 portable cross-platform parity fixtures) & Phase 2 (Native iOS `CIRAWFilter` decoder qualification spike + desktop iOS-vs-LibRaw comparator).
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
