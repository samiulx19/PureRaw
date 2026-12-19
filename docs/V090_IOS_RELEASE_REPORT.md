# PureRAW V0.9.0 — Final iOS Release Candidate Report

## 1. Release Overview

PureRAW **V0.9.0 (Build 19)** consolidates the entire iOS camera, raw acquisition, GPU rendering, live Metal preview, noise/texture separation, and offline re-development pipeline onto `main` (tagged `v0.9.0`). It represents the frozen iOS release candidate targeting iPhone 12 Pro (iOS 16.0+ deployment floor, tested on iOS 27.0.1) and establishes a clean, self-contained specification baseline for a future Android Camera2 + GPU port once target Android hardware is available.

| Property | Value |
| --- | --- |
| Release Version | `0.9.0` (Build `19`) |
| Bundle Identifier | `org.pureraw.camera` (preserved unchanged for Sideloadly & container continuity) |
| Minimum Deployment Target | `iOS 16.0` |
| Distribution Artifact | `build/PureRAW-V0.9.0-unsigned.ipa` (`PureRAW-V0.9.0-unsigned-arm64`) |
| Default Branch | `main` (clean merge from `milestone/v0.8.5-leica-texture`) |
| Release Tag | `v0.9.0` |
| Default Photographic Profile | Fresh install restores `G3.1 Documentary` (`Core/RenderSelection.swift`); switching to G4 selects `G4 Authentic` (`pureraw.g4.authentic`) |
| Default Texture & Noise Mode | `Leica Organic` |

---

## 2. Frozen iOS V0.9.0 Architecture

### 2.1 Genuine Bayer RAW Acquisition & `FlatRAW` (`App/Camera/`, `Core/FlatRAW.swift`, `Core/CaptureStore.swift`)
- Captures single-shot physical rear Bayer DNG files (`isBayerRAWPixelFormat`, 13mm Ultra Wide, 26mm Wide, 52mm Telephoto; virtual devices excluded) and saves `fileDataRepresentation()` bytes verbatim.
- Never substitutes Apple ProRAW, processed JPEG, or HEIC for Bayer RAW.
- **`FlatRAW`** (`Core/FlatRAW.swift`) generates an optional non-destructive flat companion export (`Flat/<stem>-flat.dng`) for classic single-IFD Bayer DNGs by redirecting TIFF tag `50730` (`BaselineExposure`) to a newly appended `0/1` `SRATIONAL` without modifying the original Bayer strip/tile bytes or the saved original `.dng`.
- Supports `Files`, `Photos`, and `Both` storage destinations with optional JSON diagnostic sidecars.

### 2.2 Frozen Signature Generation 4 (`Core/G4Metal.swift`, `Core/G4Assets/*.g4lut`, `research/signature-gen4/frozen.json`)
- **Profiles:** `G4 Authentic` (`pureraw.g4.authentic`), `G4 Natural` (`pureraw.g4.natural`), and `G4 Cinema` (`pureraw.g4.cinema`).
- **Decoder Boundary:** Pre-RAW-9 `CIRAWFilter` decoding into extended linear Rec.2020/D65 (`RGBAf`), `boostAmount = 0`, `boostShadowAmount = 0`, `shadowBias = 0.0`, `isGamutMappingEnabled = false`, `isLensCorrectionEnabled = false` (G4 legacy reference in `Core/NativeLinearPipeline.swift:63`; G3.1 sets `true`), `sharpnessAmount = 0`, `detailAmount = 0`, `extendedDynamicRangeAmount = 1.0`, `exposure = 0`.
- **GPU Pipeline (`G4Metal.swift`):**
  1. Tile-striped linear Rec.2020/D65 ingestion using shared `G31MetalTilePool` (~90.8 MiB peak GPU memory on 12MP input).
  2. Dual-scale separable `BORDER_REFLECT_101` guided filter microcontrast (`near` radius 2, `eps = 0.045²`; `wide` scale-normalized radius `round(14 * longEdge / 4032)`, `eps = 0.22²`) with ISO-aware noise gating (`min(1, sqrt(160 / max(1, iso)))`).
  3. 33³ tetrahedral 3D LUT interpolation in log-encoded Rec.2020 space (`*.g4lut`, `33 × 33 × 33 × 12 = 431,244` bytes per table, runtime SHA-256 verified before GPU buffer upload).
  4. Single IEC 61966-2-1 sRGB output encode with highlight/shadow clipping counters.

### 2.3 1080p Metal Live Preview (`Core/PreviewMetal.swift`, `App/UI/MetalPreviewSurface.swift`)
- Serial one-frame-at-a-time GPU preview pipeline running up to 1080p (`PreviewSize.fit`, preserving sensor aspect ratio without upscaling).
- Reads `CVPixelBuffer` color attachments through `CoreImage` into linear Rec.2020 and runs the active `G4Metal` or `G31MetalRenderer` shader live on `CAMetalLayer` (sRGB tagged), eliminating the Apple ISP preview-to-output brightness discrepancy.
- Automatically switches to a flat neutral RAW monitor (`MonitorMode.flat`) when `RAW`-only capture mode is selected.
- **Physical Device Verification (V0.8.0 on iPhone 12 Pro):** Verified 1:1 preview-to-saved-JPEG brightness parity across indoor Wide (26mm) and Telephoto (52mm) captures.

### 2.4 V0.8.5 Leica Organic Noise & Texture Separation (`Core/LeicaTextureMetal.swift`)
- Independent, modular pre-look texture stage executed on linear Rec.2020/D65 `Float32` tiles **before** frozen `G4Metal` / `G31MetalRenderer`, leaving all frozen G4 LUTs, matrices, and tone curves completely untouched.
- **Three Selectable Modes (`TextureNoiseMode`):**
  - **`Leica Organic` (Default):** ISO-adaptive `CIRAWFilter.colorNoiseReductionAmount` (`0.35` at ISO ≤ 64 → `0.85` at ISO ≥ 800), restrained `luminanceNoiseReductionAmount` (`0.0` at ISO ≤ 160 → `0.28` at ISO ≥ 800, `sharpnessAmount = 0`, `detailAmount = 0`), plus a `7×7` (radius 3) edge-aware shadow-adaptive Oklab `(a, b)` chroma-plane bilateral Metal kernel with exact linear luminance restoration (`Y_out = Y_in`), deterministic coordinate-seeded fine monochrome micro-grain (`0.007` tapering down at high ISO on creative profiles), and ultra-subtle `0.06 EV` corner falloff on `G4 Authentic` / `G4 Cinema` only.
  - **`Pure Unfiltered`:** `0.0` decoder NR, no Metal texture pass — exact V0.8.0 unfiltered sensor baseline.
  - **`Low-Light Clean`:** Stronger chroma (`0.45 → 0.90`) and mid-high ISO (`≥ 500`) luminance cleanup (`0.0 → 0.40`) without artificial sharpening.
- **Verified Metal GPU Metrics (`LeicaTextureTests`):**
  - Shadow chroma blotch SD ratio: `R-G = 0.143` (85.7% reduction), `G-B = 0.154` (84.6% reduction).
  - Neutral exposure shift: `meanY_delta = 0.00194 EV` (strictly `< 0.01 EV`).
  - Edge acutance preservation: `1.0029` (no plastic smoothing or haloing).

### 2.5 Multi-Lens `13mm` / `26mm` / `52mm` Qualification (`Core/G31Engine.swift`, `App/Imaging/RawEngine.swift`)
- Native `G4 Metal` qualifies automatically across rear Ultra Wide (`13mm`), Wide (`26mm`), and Telephoto (`52mm`) physical lenses when `ISO ≤ 800` (with a Settings toggle `Restrict G4 to Wide (26mm) only` and `Allow native GPU above ISO 800`).
- Every capture JSON sidecar records `lensDeviceType`, `effectiveISO`, `textureNoiseMode`, `decoderColorNR`, `decoderLumaNR`, `chromaBilateralStrength`, `microGrainAmount`, `opticalFalloffStops`, decode/GPU/encode timings, memory footprint, and thermal state.

### 2.6 V0.9.0 Offline Gallery `G4 Lab` Re-Rendering (`App/UI/CaptureReviewView.swift`, `App/Camera/CameraController.swift`, `App/Imaging/RawEngine.swift`, `Core/CaptureStore.swift`)
- Any captured DNG in the Gallery can be re-rendered non-destructively via the **`G4 Lab`** sheet in `CaptureReviewView`.
- Supports all **3 G4 profiles** (`G4 Authentic`, `G4 Natural`, `G4 Cinema`, or batch `All 3 G4 Profiles`) × all **3 Texture & Noise modes** (`Leica Organic`, `Pure Unfiltered`, `Low-Light Clean`) × `−2.0 .. +2.0 EV` trim.
- Routes directly through `RawEngine.render(dngData:recipe:context:)` using the capture's original lens ID and ISO so offline `G4 Lab` renders achieve **exact parameter parity** with live capture.
- Exports rendered JPEGs and a full `diagnostics.json` report into `Documents/Exports/<stem>-G4-<mode>-<id>/` without modifying the original Bayer DNG or Gallery record.
- `CaptureReviewView` `ENGINE` metadata badge accurately labels native G4 captures as `G4 Metal`.

### 2.7 Preserved Engines & Backward Compatibility
- Frozen **G3.1 Native Metal** (`V2 Neutral`, `G3.1 Documentary`, `G3.1 Classic`, `G3.1 Character`) and **Legacy Engine 1.0** (`Authentic`, `Neutral`, `Monochrome`) remain intact and selectable.
- Existing Gallery records, captures, and Desktop Lab recipes remain fully backward-compatible.

---

## 3. Frozen Artifact Integrity Verification

No frozen G4 LUTs, frozen G3.1 research artifacts, or frozen Metal core files (`Core/G4Metal.swift`, `Core/PreviewMetal.swift`, `Core/FlatRAW.swift`, `Core/LeicaTextureMetal.swift`) were modified in V0.9.0.

### Frozen G4 LUTs (`research/signature-gen4/frozen.json`)
| Asset | Size (bytes) | Verified SHA-256 |
| --- | --- | --- |
| `Core/G4Assets/Natural.g4lut` | `431,244` | `c4c3ecd3cc58686232a49d0219e55dcd692e2a9d5be649bac28c192f3bbe66fa` |
| `Core/G4Assets/Authentic.g4lut` | `431,244` | `7b5a2f4e9f071f4c9f7b4e0e39e5ca2dcd50881c6fc7c28f13f734f3eb05a659` |
| `Core/G4Assets/Cinema.g4lut` | `431,244` | `40fd8651167384d625695e4b5670856d24e6948149a18fd12545ed0328c47502` |

### Frozen G3.1 Artifacts (`research/signature-gen3/FROZEN_MANIFEST_G3_1.json`)
| Artifact | Verified SHA-256 |
| --- | --- |
| `research/signature-gen3/signature_g3_1_candidates.json` | `6389ae5acce342d427698574fa8d75cee99e1edf79cdbff556f3b9cf30b11ce5` |
| `research/signature-gen3/signature_g3.py` | `06ed02eefe3fdf902076a488bac7c9af79c75d8b2f99903eaa9f831938951d8e` |
| `research/signature-gen3/verify_g3.py` | `4ae74f0aafbf715506b92178abcfabf8d12589970904edef8f6ef29c2434b9c0` |
| `research/signature-gen3/signature_g3_candidates.json` | `8fae1f3feab8ad0984e0813e6342409ec431414602806e928e94948483967c9d` |
| `research/engine-v2/experimental_profiles.json` | `ab7e6010ea3d00db6c47b90bc221c72156a426b97ab60be3dfa07628e017b429` |
| `research/engine-v2/reference_engine.py` | `ed6a7388d89fcd74eb7ab1dce88e19a3322ea57e37d42b3c32bb324bf51ee6bd` |
| `lab/pureraw_lab/decoder_v2.py` | `4d36e909507cad878ac0e9af87712dd622f221e17adb9d79ec3f2807a9fcb278` |
| `lab/pureraw_lab/engine_v2.py` | `664c8472f7404afaf1f2c0be480becad0d90d8d25403860c7f0e644901663365` |

---

## 4. Verification Status

Verification distinguishes deterministic automated tests, CI device compilation, prior physical-device verification, and pending physical-device checks:

| Layer | Status | Scope & Notes |
| --- | --- | --- |
| **Swift & Metal Host/GPU Tests (`swift test` on macOS-15 CI)** | Verified on `main` CI run | 67 tests covering `CoreTests` (26), `G31ParityTests` (10 across 79 portable fixture arrays), `ObservationTests` (10 + Phase 2A U8 parity), `ProfileRoutingTests` (5), `LeicaTextureTests` (5 including 9-combination offline G4 matrix & live Metal GPU shadow chroma test), `DecoderQualificationTests` (4), `GravityRotationTests` (3), `G4Tests` (2), `PreviewMetalTests` (2). |
| **Python Desktop Lab Tests (`pytest -q lab/tests/`)** | Verified locally & CI | Full Desktop Lab, decoder v2-r2, engine v2, and frozen G3.1 parity suite passes. |
| **Release `arm64` IPA Build & Inspection** | Verified on `main` CI run | Unsigned `PureRAW-V0.9.0-unsigned.ipa` verified for `org.pureraw.camera`, Version `0.9.0`, Build `19`, `MinimumOSVersion 16.0`, no `_CodeSignature`. |
| **Physical Hardware (iPhone 12 Pro, iOS 27.0.1)** | V0.8.0 verified; V0.8.5/V0.9.0 ready for sideload | V0.8.0 live 1080p Metal preview, FlatRAW, and G4 capture verified on device. V0.9.0 `Leica Organic` indoor ISO 400–800 shadow cleanup, multi-lens `13mm`/`52mm` G4 captures, and offline `G4 Lab` UI await final sideload confirmation. |

---

## 5. Android Port Readiness Blueprint

The repository is structured so a future Android port (e.g., OPPO Find X8 Pro via Android Camera2 `RAW_SENSOR` + Vulkan/OpenGL ES compute) can achieve strict mathematical parity with iOS V0.9.0 without re-doing colour science:

1. **Camera2 Bayer Acquisition & DNG:** Capture `ImageFormat.RAW_SENSOR` with `DngCreator` (saving untouched Bayer bytes verbatim; no vendor multi-frame HDR or processed JPEG substitution). Expose physical logical/sub-camera IDs (`LENS_FACING_BACK`) matching focal lengths (`13mm`/`26mm`/`52mm` equivalents).
2. **Decoder Input Contract:** Decode Bayer DNG via LibRaw/C++ (qualified `PureRAW-decoder-v2-r2` policy in `lab/pureraw_lab/decoder_v2.py`) or equivalent linear pipeline into extended linear **Rec.2020/D65 Float32** with camera WB applied once, auto-brightening disabled, and `BaselineExposure` handled once.
3. **Noise & Texture Stage (`Core/LeicaTextureMetal.swift`):** Port `TextureNoisePlan.resolve(mode:iso:profile:)` and the `7×7` Oklab `(a, b)` chroma-plane bilateral + luminance-restoration + deterministic hash grain + corner falloff compute shader verbatim to GLSL/Vulkan compute.
4. **Frozen G4 Renderer (`Core/G4Metal.swift` + `Core/G4Assets/*.g4lut`):** Load the exact binary `33 × 33 × 33 × float3` `.g4lut` files directly into Android assets, verify the 3 SHA-256 hashes at runtime, and port the 6-stage `G4Metal` compute graph (`g4_extract`, separable `BORDER_REFLECT_101` guided filter at `r=2` and `r=round(14*longEdge/4032)`, `g4_finish` tetrahedral LUT + single sRGB encode).
5. **Cross-Platform Numerical Verification:** Validate the Android GPU/CPU renderer against the 79 portable binary test vectors in `research/signature-gen3/fixtures/` and the frozen G4 LUT hashes before visual field testing.
