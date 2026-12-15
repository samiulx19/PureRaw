# PureRAW — Engineering Handoff

## Current Release: PureRAW V0.9.0 (Final iOS Release Candidate)

- **Default Branch:** `main` (cleanly merged from `milestone/v0.8.5-leica-texture`)
- **Release Tag:** `v0.9.0`
- **App Metadata:** Version `0.9.0`, Build `19`, Bundle ID `org.pureraw.camera`, Minimum iOS `16.0`
- **Release Report & Android Port Blueprint:** [`docs/V090_IOS_RELEASE_REPORT.md`](docs/V090_IOS_RELEASE_REPORT.md)

### Frozen V0.9.0 iOS Architecture Summary
1. **Signature Generation 4 (`Core/G4Metal.swift`, `Core/G4Assets/*.g4lut`, `research/signature-gen4/frozen.json`):**
   - Frozen `G4 Authentic` (default), `G4 Natural`, and `G4 Cinema` profiles.
   - Pre-RAW-9 `CIRAWFilter` decode into extended linear Rec.2020/D65 (`shadowBias = 0.0`), dual-scale `BORDER_REFLECT_101` guided microcontrast, 33³ tetrahedral 3D LUT interpolation (runtime SHA-256 verified), and single IEC sRGB encode (~90.8 MiB peak GPU memory at 12MP).
2. **1080p Metal Live Preview (`Core/PreviewMetal.swift`, `App/UI/MetalPreviewSurface.swift`):**
   - Serial 1080p GPU preview sharing `G4Metal` / `G31MetalRenderer` shaders with flat neutral RAW monitor mode in `RAW`-only capture. Verified 1:1 brightness parity against saved JPEGs on iPhone 12 Pro (V0.8.0).
3. **FlatRAW Companion Export (`Core/FlatRAW.swift`):**
   - Preserves original Bayer DNG bytes verbatim while exporting non-destructive neutral flat `.dng` copies with `BaselineExposure` redirected to `0/1`.
4. **Leica Organic Noise & Texture Separation (`Core/LeicaTextureMetal.swift`):**
   - Modular pre-look Rec.2020 `Float32` stage (`Leica Organic` default, `Pure Unfiltered`, `Low-Light Clean`): ISO-adaptive `CIRAWFilter` chroma/luma NR + `7×7` shadow-adaptive Oklab `(a, b)` chroma-plane bilateral filter with exact luminance restoration (`meanY_delta = 0.00194 EV`, `R-G` shadow chroma SD reduced 85.7%, `G-B` reduced 84.6%, edge acutance `1.0029`) + deterministic monochrome micro-grain and subtle `0.06 EV` corner falloff on G4 Authentic/Cinema.
5. **Multi-Lens `13mm` / `26mm` / `52mm` Qualification (`Core/G31Engine.swift`, `App/Imaging/RawEngine.swift`):**
   - Ultra Wide (`13mm`), Wide (`26mm`), and Telephoto (`52mm`) qualify natively for `G4 Metal` at `ISO ≤ 800`, with an optional Wide-only restriction toggle in Settings and complete lens + texture telemetry in JSON sidecars.
6. **Offline Gallery `G4 Lab` Re-Rendering (`App/UI/CaptureReviewView.swift`, `App/Camera/CameraController.swift`, `App/Imaging/RawEngine.swift`, `Core/CaptureStore.swift`):**
   - Re-renders any captured DNG through `G4 Authentic`, `G4 Natural`, `G4 Cinema`, or all 3 profiles × all 3 `Texture & Noise` modes × `−2.0..+2.0 EV` trim via `RawEngine.render` with exact live-capture parameter parity, exporting JPEGs + `diagnostics.json` without modifying the original DNG.

### Preserved Checkpoints & Frozen Artifacts
- **Frozen G4 LUTs (`research/signature-gen4/frozen.json`):** All 3 `.g4lut` SHA-256 hashes verified intact; `Core/G4Metal.swift`, `Core/PreviewMetal.swift`, `Core/FlatRAW.swift`, `Core/LeicaTextureMetal.swift` untouched in V0.9.0.
- **Frozen G3.1 Artifacts (`research/signature-gen3/FROZEN_MANIFEST_G3_1.json`):** All 8/8 artifact SHA-256 hashes verified intact.
- **Historical Milestones Preserved:** `v0.1` (`a7955e6`), `v0.5.3` (`ac43b7d`), `milestone/v0.6.0-native-g3.1` (`a5b02f4`), `milestone/v0.7.2` (`0c26ab1`), `codex/v0.8.0-metal-preview` (`0f67408`), `milestone/v0.8.5-leica-texture` (`8676683` → V0.9.0).

### Pending Physical-Device & Next-Platform Gates
- **iOS V0.9.0 Sideload Check (iPhone 12 Pro, iOS 27.0.1):** Sideload `build/PureRAW-V0.9.0-unsigned.ipa`, confirm `Leica Organic` indoor/telephoto (`ISO 400–800`) shadow chroma cleanup vs `Pure Unfiltered`, verify `13mm`/`52mm` G4 Metal capture telemetry, and test offline Gallery **`G4 Lab`** re-rendering across all 3 G4 profiles × 3 Texture & Noise modes.
- **Future Android Port:** Follow Section 5 of [`docs/V090_IOS_RELEASE_REPORT.md`](docs/V090_IOS_RELEASE_REPORT.md) once target Android Camera2 hardware is available.
