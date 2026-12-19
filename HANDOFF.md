# PureRAW — Engineering Handoff

## Active Branch: PureRAW V0.9.1 — Physical-Device Validation Build

- **Validation Branch:** `milestone/v0.9.1-validation` (branched from `main @ 1063fbe` / `v0.9.0`; **NOT merged to `main`**)
- **App Metadata:** Version `0.9.1`, Build `20`, Bundle ID `org.pureraw.camera`, Minimum iOS `16.0`
- **Field Validation Guide:** [`docs/V091_VALIDATION_GUIDE.md`](docs/V091_VALIDATION_GUIDE.md)

### V0.9.1 Validation Build Summary
1. **Diagnostic & Documentation Corrections:**
   - Separated true signed pre-texture **`S1`** tap from post-texture **`S2`** tap in `App/Imaging/RawEngine.swift` and `App/Imaging/RenderObservation.swift` (`decodedPreTextureMeanLinearY`, `postTextureMeanLinearY`).
   - Updated composed tile halo to `baseHalo + (texturePlan.needsMetalPass ? 3 : 0)` (`31` rows at 4032px).
   - Froze `textureNoiseMode`, `decodingPolicy`, `restrictG4ToWideOnly`, and `allowUnqualifiedG31` atomically at shutter press in `App/Camera/CameraController.swift`.
   - Added `Core/ValidationDiagnostics.swift` recording radial exposure (`center`/`mid`/`corner` linear Y, `cornerMinusCenterEV`), outer-corner noise (`cornerLumaNoiseSD`, `cornerChromaNoiseSD`), true per-channel highlight clipping (`any/R/G/B >= 0.99`), `244` plateau %, and `DecoderGeometryTelemetry` (native sensor size, decoded extent origin/size, aspect delta, `lensShadingApplicationCount`).
   - Reconciled `docs/V090_IOS_RELEASE_REPORT.md` inaccuracies (`isLensCorrectionEnabled = false` for G4 legacy, `Low-Light Clean` `0.45–0.90` / `0.0–0.40`, clean-install `G3.1 Documentary` fallback).
2. **Experimental Corrected Decoding Path (`RawDecodingPolicy`):**
   - Preserves `g4Legacy` (`CIRAWFilter.isLensCorrectionEnabled = false`) as default reproducible G4 reference.
   - Adds opt-in `correctedLensShading` (`CIRAWFilter.isLensCorrectionEnabled = true` applied **exactly once**, including Ultra Wide `WarpRectilinear2` + `FixVignetteRadial`, zero ISO-dependent exposure boost).
3. **Experimental G5A Candidate A Route (`Core/G5Metal.swift`, `Core/G5Assets/*.g5lut`):**
   - Exposes `G5A Authentic` (`A5_Authentic_G5A`), `G5A Natural` (`N7_Natural_G5A`), and `G5A Cinema` (`C2_Cinema_G5A`) via `G5A Experimental (Metal)` and live 1080p Metal preview without replacing frozen G4.
4. **Same-DNG 3-Way Validation (`Gallery → G4 Lab`):**
   - 1-tap **`3-Way Compare: G4 Legacy · G4 Corrected · G5A Corrected`** exports all 3 JPEGs + combined diagnostics JSON from identical DNG bytes under identical texture mode and EV.

### Preserved Stable Production Baseline (`main @ 1063fbe`, tag `v0.9.0`)
- All **3/3 frozen G4 `.g4lut` binaries**, `Core/G4Metal.swift`, `Core/FlatRAW.swift`, `Core/LeicaTextureMetal.swift`, and all **8/8 frozen G3.1 artifacts** remain byte-identical.
- `main` (`v0.9.0`, Build `19`, verified 67/67 Swift/Metal + 43/43 Python CI) remains untouched until V0.9.1 physical-device results on iPhone 12 Pro (`13mm`/`26mm`/`52mm`) are reviewed.
