# PureRAW V0.5.1 (Decoder Qualification Spike) — Physical iPhone Testing Guide

> **Purpose:** Measure actual `CIRAWFilter` behavior on the physical **iPhone 12 Pro (iOS 27.0.1)** and compare lossless linear Float32 outputs directly against desktop **`PureRAW-decoder-v2-r2`** (`LibRaw 0.22.2`) from the exact same Bayer DNGs.
>
> **Safety:** Production Imaging Engine 1.0 (`RawEngine.swift`), bundle identifier `org.pureraw.camera`, original Bayer DNG bytes, existing gallery records, and Sideloadly signing compatibility are all preserved untouched.

---

## 1. Install the Diagnostic IPA via Sideloadly (Windows)

1. Locate the compiled unsigned arm64 IPA in `build/`:
   - `build/PureRAW-V0.5.1-DecoderQual-unsigned.ipa`
2. Connect the iPhone 12 Pro via USB and open **Sideloadly**.
3. Drag `PureRAW-V0.5.1-DecoderQual-unsigned.ipa` into Sideloadly.
4. Keep the bundle identifier unchanged (`org.pureraw.camera`) so existing PureRAW V0.5 settings and local captures stay intact.
5. Sign and install with your Apple ID.
6. Launch PureRAW and open **Settings → About** to confirm `PureRAW v0.5.1 (6)` is running.

---

## 2. Select Representative Bayer DNG Captures to Qualify

To establish a reliable cross-lens decoder parity baseline (without guessing or extrapolating from a single scene), run the qualification procedure on **3–5 real iPhone 12 Pro Bayer DNGs** covering:

1. **Wide camera — daylight / mixed highlights** (e.g., `#12` urban street or `#11` clipped sky).
2. **Wide camera — soft/indoor low-light with non-zero `BaselineExposure`** (e.g., `49AE229D` indoor shot with `BaselineExposure ≈ +0.457 EV` or `#10` meal plate).
3. **Telephoto camera** (e.g., `#13` backlit canopy or `#18` street stall).
4. **Ultra Wide camera** (one freshly captured Bayer DNG if available, to characterize all 3 rear lenses).
5. **High-ISO indoor/night shot (`ISO 400–800+`)** (if available, to evaluate noise/Float16 shadow behavior).

Transfer existing DNGs into the iPhone's **Files** app (e.g. `On My iPhone → PureRAW` or `Downloads`), or capture new Bayer DNGs directly in PureRAW (`RAW` or `RAW+JPEG`).

---

## 3. Run the On-Device Qualification Procedure (No Mac / Xcode Required)

1. Open **PureRAW** on the iPhone 12 Pro.
2. Tap **Settings** (gear icon) → scroll to **Diagnostics** → tap **RAW Decoder Qualification (Spike)**.
3. Tap either:
   - **Import Bayer DNG & Run Qualification** (select a `.dng` from Files), OR
   - **Qualify Latest Captured DNG** (runs directly on your most recent local PureRAW capture).
4. Wait while all **7 controlled `CIRAWFilter` variants** execute sequentially (~5–20 seconds per DNG):
   - `pre9_neutral_linear_srgb_f32` — Pre-RAW-9 neutral controls, Extended Linear sRGB, Float32 (`RGBAf`)
   - `pre9_neutral_linear_rec2020_f32` — Pre-RAW-9 neutral controls, Extended Linear Rec.2020, Float32 (`RGBAf`)
   - `pre9_neutral_linear_srgb_f16` — Pre-RAW-9 neutral controls, Extended Linear sRGB, Float16 (`RGBAh`)
   - `pre9_baseline_exp_zero_f32` — Pre-RAW-9 neutral controls with `baselineExposure = 0.0`
   - `pre9_gamut_map_off_f32` — Pre-RAW-9 neutral controls with `isGamutMappingEnabled = false`
   - `pre9_edr_enabled_f32` — Pre-RAW-9 neutral controls with `extendedDynamicRangeAmount = 1.0`
   - `pre9_apple_defaults_f32` — Pre-RAW-9 with Apple's default boost/local-tone-map/NR enabled (diagnostic control)
5. Review the on-screen summary:
   - Verify **Active Decoder** vs **Default Decoder** (confirming pre-RAW-9 selection worked on iOS 27.0.1).
   - Verify zero variant errors.

---

## 4. Export the Qualification Bundle Locally

1. Tap **Share Qualification Bundle (.zip)** to send `PureRAW-DecoderQual-<sha10>-<timestamp>.zip` (~12–20 MB per DNG) to Windows via Files, iCloud Drive, local SMB share, or USB transfer.
2. Every bundle is also persisted locally on-device under:
   - `Files → On My iPhone → PureRAW → Diagnostics → DecoderQualification/`
3. Keep all diagnostic bundles local — **never commit private DNGs or exported bundles to Git**.

---

## 5. Run the Desktop iOS-vs-LibRaw Comparison Utility (Windows)

Once the exported `.zip` bundle is on your Windows machine alongside the **exact same original `.dng`**:

```powershell
lab\.venv\Scripts\python.exe lab\compare_ios_decoder.py `
  --bundle "path\to\PureRAW-DecoderQual-XXXXXXXXXX-YYYYMMDDTHHMMSSZ.zip" `
  --dng "path\to\matching-original.dng" `
  --out-dir "lab\workspace\outputs\ios-decoder-compare"
```

The utility verifies the exact SHA-256 match between the iOS export and desktop DNG, aligns top-down coordinates in Linear Rec.2020/D65, and writes:
- `<bundle>-comparison.json` (full numerical telemetry: exposure EV delta, R/G & B/G WB drift, neutral chroma drift, exposure-matched MAE/Oklab ΔE, highlight headroom, spatial Laplacian ratio, Float16 quantization error, direct Rec.2020 vs matrix consistency, and `BaselineExposure` proof).
- `<bundle>-comparison.md` (human-readable report).

Send the resulting desktop comparison reports (or `.zip` bundles) back before beginning the full native Swift/Metal G3.1 implementation.
