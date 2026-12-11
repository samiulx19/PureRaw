# PureRAW V0.5.2 — Physical Device Exposure & Decoder Qualification Investigation

**Date:** 2026-12-11 (UTC)  
**Device:** iPhone 12 Pro (`iPhone13,3`), iOS 27.0.1, Wide 26mm (`f/1.6`)  
**Verified Physical Pairs Analysed Locally (Outside Git):**
- **Indoor:** `5099BADA-BEA9-400A-BE3D-6CB35450DD83.dng` (`SHA-256: babdfe6870376add597865bfe51a26546ab27f417d9fbea1f92789f94d8ca3ab`) + `PureRAW-DecoderQual-babdfe6870-20261211T095948Z.zip` (`ISO 32, 1/287 s, f/1.6, EV100 = 11.16, BE = 0.0, Orient 6`)
- **Outdoor:** `D1255894-D1E0-478B-A363-F5D1A5639827.dng` (`SHA-256: 4a1bcbf8ab94910629e57e6a7440d3a3b8b726c48cd6a5905e4e085f01abbd8f`) + `PureRAW-DecoderQual-4a1bcbf8ab-20261211T095357Z.zip` (`ISO 32, 1/868 s, f/1.6, EV100 = 12.76, BE = 0.0, Orient 6`)

**Invariants Preserved:** All 8 frozen G3.1 artifact SHA-256 hashes, `milestone/v0.7.2` (`0c26ab1`), `research/signature-gen3` (`ad68a5c`), `App/Imaging/RawEngine.swift` (Engine 1.0), and bundle ID `org.pureraw.camera` remain untouched awaiting approval.

---

## 1. Executive Summary of Verified Findings

1. **V0.5.1 Diagnostic Strip Bug — Root Cause Proven & Fixed in V0.5.2:**
   - `CIContext.render(_:toBitmap:rowBytes:bounds:format:colorSpace:)` writes rows **top-to-bottom** (`row 0` = top of `bounds`). V0.5.1 `DecoderQualifier.swift` reversed rows locally inside every 256-row strip (`bmpRow = (hStrip - 1) - localTop`) and inside every 256×256 tile, causing horizontal 256-row bands containing vertically inverted content.
   - Mathematically un-flipping the 256-row strips restored correlation against `LibRaw v2-r2` from `0.656 → 0.994` (indoor lattice), `0.093 → 0.926` (indoor center tile), and `0.217 → 0.9986` (outdoor center tile).
   - Fixed in `Core/DecoderQualification.swift` and `App/Imaging/DecoderQualifier.swift` (`PureRAW-iOS-DecoderQual-v1.1`) with asymmetric multi-strip regression tests in both Swift (`Tests/DecoderQualificationTests.swift`) and Python (`lab/tests/test_ios_decoder_compare.py`).

2. **Breakthrough `CIRAWFilter` vs `LibRaw v2-r2` Physical Parity Result:**
   - On physical iOS 27.0.1, `CIRAWFilter` reports supported decoders `6.dng, 7, 7.dng, 8, 8.dng, 9.dng`; `RawDecoderPolicy.selectPreVersion9` cleanly selected **`8`** (avoiding CoreML RAW `9.dng`).
   - Direct `extendedLinearITUR_2020` agrees with `extendedLinearSRGB → Rec.2020` to **`MAE = 2e-7 – 3e-7`**.
   - Float16 (`RGBAh`) vs Float32 (`RGBAf`) quantization error is `MAE = 6.3e-6 – 2.56e-5`, max `4.5e-4`, deep-shadow (`< 0.01`) median relative error `0.013–0.014%`.
   - **Critical Highlight Finding:** Default `isGamutMappingEnabled = true` + `EDR = 0.0` hard-clips Linear Rec.2020 at `1.000` (`0.000% > 1.0`). Setting **`extendedDynamicRangeAmount = 1.0`** preserves full linear highlight headroom up to **`1.58` (indoor) / `1.84` (outdoor)** with `0.000%` negative channel values!
   - **Critical Lens-Shading (`OpcodeList3`) Proof:** Both iPhone 12 Pro Wide DNGs embed DNG `OpcodeList3` Opcode ID 3 (`FixVignetteRadial`, corner gain up to `2.42×` / `+1.27 EV`). Apple's `CIRAWFilter` applies `FixVignetteRadial` natively while `LibRaw` ignores it. Applying the exact DNG `FixVignetteRadial` polynomial to `LibRaw v2-r2` collapses the entire iOS-vs-LibRaw difference to **near-zero radiometric error**:
     - **Indoor (`pre9_edr_enabled_f32` vs `LibRaw v2-r2 + FixVignetteRadial`):** **`EV = -0.0034`**, `WB = (-0.0004, +0.0007) EV`, `MAE = 0.00154`, **`Oklab ΔE = 0.00703`** (`p95 = 0.0168`).
     - **Outdoor (`pre9_edr_enabled_f32` vs `LibRaw v2-r2 + FixVignetteRadial`):** **`EV = -0.0008`**, `WB = (+0.0017, -0.0011) EV`, `MAE = 0.00645`, **`Oklab ΔE = 0.00589`** (`p95 = 0.0182`).
   - **Implication:** **No arbitrary permanent EV offset is needed between iOS `CIRAWFilter` (Decoder 8, neutral, `EDR=1.0`) and desktop `LibRaw v2-r2`.** Their radiometric exposure scales already match to within `0.003 EV` (`0.2%`)!

3. **Exact Root Cause of Indoor Midtone Darkness:**
   - **Over 95% of the indoor darkness originates from physical sensor exposure (`ISO 32, 1/287 s, f/1.6` → `EV100 = 11.16`, overcast daylight exposure!)** facing a bright sunlit window (`p99 = 0.89 linear`, `0.000%` CFA clipping).
   - At capture, 90% of the indoor room (walls, floor, curtains) sits at **`Y = 0.0084` median (`p50`) / `0.0296` (`p90`)** in `LibRaw v2-r2` and **`0.0140` (`p50`) / `0.0370` (`p90`)** in `CIRAWFilter` neutral — **3.7 to 4.4 stops below 18% middle grey!**
   - **Engine 1.0 Stage-by-Stage Audit (Indoor @ `0.0 EV`):**
     - Stage 1 (`CIRAWFilter` neutral linear sRGB): `p50 = 0.01396`, `p90 = 0.03701`, `p99 = 0.89368`, `mean = 0.04165`.
     - Stage 2 (Linear → sRGB OETF): `p50 = 0.12256` (`31/255`), `p90 = 0.21191` (`54/255`), `mean = 0.15819`.
     - Stage 3 (Engine 1.0 Authentic `CIToneCurve`): `p50 = 0.11356` (`29/255`, only `-2/255` change).
     - Stage 4 (Engine 1.0 Final Authentic sRGB): `p50 = 0.11365` (`29/255`), `mean = 0.14972`.
   - **Conclusion:** Engine 1.0's matrix, `CIToneCurve`, colour-space conversion, and JPEG encoding are **NOT** causing the darkness. The same Engine 1.0 pipeline on the Outdoor capture (`ISO 32, 1/868 s`, `CIRAWFilter p50 = 0.1143`) outputs clean normal brightness (`p50 = 0.3665`, `mean = 0.3924`).

---

## 2. Auto / Manual Capture Audit & Preview-to-Output Discrepancy

### 2.1 Audit of `CameraController.swift` and `DeviceControls.swift`
- **No silent capture-time exposure bug:** `triggerCaptureLocked` properly defers `takePhoto` until `drainAdjustments` receives hardware completion from `setExposureModeCustom(duration:iso:)`.
- **Why UI displayed `ISO 33` while DNG recorded `ISO 32`:** `DeviceControls.read(device)` reads floating-point `Double(device.iso)` (e.g. `32.6` → rounded to `33` in UI), whereas the iPhone 12 Pro sensor / DNG EXIF `ISOSpeedRatings` quantizes to integer `32` (`+0.04 EV`, negligible).
- **Real UX Footgun Identified (`CameraController.swift` lines 447–455):** When relaunching or switching lenses while in **Manual mode**, `activate(_ lens:)` restores `persistedManualISO` / `persistedManualSeconds` from `UserDefaults` (e.g. an earlier bright outdoor setting like `ISO 32, 1/287 s`), even after walking into a dim room! Similarly, toggling Auto → Manual while aiming near a bright sunlit window seeds `manualTargets` directly from the window-metered `ISO 32, 1/287 s`.

### 2.2 Why the Live Preview Looked Brighter Than the Saved Photograph
`AVCaptureVideoPreviewLayer` renders Apple's **processed A14 ISP video stream** (`sessionPreset = .photo`), NOT raw Bayer counts:
1. **Real-Time ISP Local Tone Mapping (LTM) & Shadow Lift:** Even in `.custom` Manual exposure mode (`ISO 32, 1/287 s`), Apple's preview ISP applies dynamic local tone mapping and shadow brightening (~`+1.5 to +2.5 stops` on dark walls next to a bright window) to keep the OLED viewfinder visually readable.
2. **Single-Frame Linear Bayer DNG Has Zero Local Tone Mapping:** Our capture (`AVCapturePhotoSettings(rawPixelFormatType:)`) records untouched 12-bit linear sensor counts. `RawEngine.swift` deliberately sets `boostAmount = 0`, `boostShadowAmount = 0`, and `localToneMapAmount = 0` — revealing the true 4-stop physical underexposure of the walls.
3. **High-Brightness OLED Display Adaptation:** On a bright OLED screen indoors, a lifted ISP preview tricks the photographer into thinking `ISO 32, 1/287 s` is adequately exposed for the room, when physically it is exposed strictly for the outdoor sunlit window.

---

## 3. Controlled Exposure Sweeps (`0` to `+2.0 EV`, Saved Locally Outside Git)

Visual comparison sheets generated at `lab/workspace/outputs/v052-exposure-investigation/exposure_sweep_indoor.jpg` and `exposure_sweep_outdoor.jpg`:

| Scene & Profile | `0.0 EV` (`p50` / `sh%` / `hl%`) | `+0.5 EV` | `+1.0 EV` | `+1.5 EV` | `+2.0 EV` |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Indoor — Engine 1.0 Authentic** | `0.11` / `0.0%` / `0.0%` | `0.14` / `0.0%` / `0.1%` | `0.18` / `0.0%` / `0.6%` | `0.21` / `0.0%` / `1.2%` | `0.26` / `0.0%` / `1.4%` |
| **Indoor — V2 Neutral (Frozen)** | `0.07` / `1.5%` / `0.0%` | `0.09` / `0.3%` / `0.0%` | `0.12` / `0.1%` / `0.0%` | `0.15` / `0.0%` / `0.0%` | `0.18` / `0.0%` / `0.0%` |
| **Indoor — G3.1 Documentary** | `0.05` / `13.4%` / `0.0%` | `0.07` / `4.9%` / `0.0%` | `0.10` / `1.2%` / `0.0%` | `0.13` / `0.2%` / `0.0%` | `0.16` / `0.0%` / `0.0%` |
| **Indoor — G3.1 Classic** | `0.03` / `24.0%` / `0.0%` | `0.05` / `11.1%` / `0.0%` | `0.07` / `3.6%` / `0.0%` | `0.10` / `1.2%` / `0.0%` | `0.14` / `0.3%` / `0.0%` |
| **Outdoor — Engine 1.0 Authentic** | `0.37` / `0.0%` / `0.7%` | `0.45` / `0.0%` / `3.6%` | `0.53` / `0.0%` / `5.0%` | `0.62` / `0.0%` / `5.5%` | `0.71` / `0.0%` / `6.3%` |
| **Outdoor — G3.1 Documentary** | `0.25` / `0.0%` / `0.0%` | `0.31` / `0.0%` / `0.0%` | `0.38` / `0.0%` / `0.0%` | `0.47` / `0.0%` / `0.0%` | `0.57` / `0.0%` / `0.0%` |

*(Key observation: Raising the Outdoor shot by `+1.0` to `+2.0 EV` visibly overexposes the sky and street; raising the Indoor shot by `+1.5` to `+2.0 EV` recovers room legibility only because the physical sensor capture was 4 stops underexposed for the walls — proving an arbitrary permanent EV boost would ruin normal daylight photos!)*

---

## 4. Proposed Physically Justified Exposure & Preview Consistency Strategy (Awaiting Approval)

Do **NOT** apply a permanent global EV boost or retune frozen G3.1 parameters. Instead, upon approval, implement a clean four-part engineering strategy:

1. **Preserve Radiometric `0.0 EV` Reference + Enable `CIRAWFilter` `EDR = 1.0` (Phase 3 Metal G3.1):**
   - Because `CIRAWFilter` (Decoder 8, `boost = 0`, `EDR = 1.0`) matches `LibRaw v2-r2 + FixVignetteRadial` to **`-0.001 to -0.003 EV`**, keep the decoder boundary strictly at `0.0 EV` (respecting DNG `BaselineExposure` natively via `CIRAWFilter` without double-applying it) and unlock `extendedDynamicRangeAmount = 1.0` so `tone_g3` receives full linear highlight headroom (`> 1.0`) instead of hard clipping at `1.0`.
2. **Real-Time Exposure Meter (`exposureTargetOffset`) in Manual Mode UI:**
   - Apple's public `AVCaptureDevice.exposureTargetOffset` property measures the exact difference (in EV stops!) between the current Manual `ISO / shutter` setting and the camera's metered target exposure!
   - Displaying a compact **traditional camera EV meter bar (`-3 .. 0 .. +3 EV`)** in Manual mode immediately warns the photographer when Manual settings are `-3.5 EV` underexposed even if Apple's LTM live preview still looks bright on the OLED!
3. **Disable Stale Cross-Session Manual Exposure Restore (or Add Explicit Lock Badge):**
   - When launching the app in Manual mode, avoid silently reusing an hours-old outdoor `ISO 32, 1/287 s` setting indoors without warning — either re-seed from current AE on fresh cold launch (keeping Manual active only within the session) or display an explicit `MANUAL LOCKED (-3.4 EV)` meter indicator.
4. **Optional Non-Default `BaselineExposure` / Shadow-Protected Preview Warning:**
   - Keep `PreviewAnalyzer`'s live histogram and optional shadow-underexposure warning visible so photographers shooting backlit interiors know when 50%+ of the scene sits in the bottom 10% of sensor dynamic range — letting them intentionally expose for the room (e.g., `ISO 100–200, 1/60 s`) rather than trusting Apple's LTM viewfinder blindly.
   - Note: Still verify one non-zero `BaselineExposure` DNG (e.g. `49AE229D`, `BE ≈ +0.457 EV`) with V0.5.2 once installed to confirm `CIRAWFilter`'s exact on-device `BaselineExposure` scaling before Phase 3 Metal implementation.

---

## 5. V0.5.2 Code Fixes & Diagnostic UX Upgrades Included Now

- **Fixed 256-row strip & tile vertical-inversion bug** in `App/Imaging/DecoderQualifier.swift` + extracted pure testable helpers in `Core/DecoderQualification.swift` (`PureRAW-iOS-DecoderQual-v1.1`).
- **Added asymmetric multi-strip regression tests** in `Tests/DecoderQualificationTests.swift` and `lab/tests/test_ios_decoder_compare.py`.
- **Upgraded desktop comparator** (`lab/pureraw_lab/ios_decoder_compare.py`) with automatic DNG `OpcodeList3` (`FixVignetteRadial`) lens-shading parity analysis and automatic 256-row strip-inversion detection.
- **Upgraded iOS diagnostic UI** (`App/UI/DecoderQualificationView.swift`): selectable picker of all local captured Bayer DNGs + Files import, immediate source card showing rendered **thumbnail, filename, timestamp, exposure metadata, full copyable SHA-256**, and one-tap **Export / Share Original DNG Verbatim** alongside **Share Qualification Bundle (.zip)**.
