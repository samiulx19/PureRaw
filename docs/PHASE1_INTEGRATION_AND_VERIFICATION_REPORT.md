# PureRAW — Production Integration Phase 1 & Native iOS Decoder Qualification Report

**Date:** 2026-12-11 (UTC)  
**Integration Branch:** `integration/g3.1-phase1` (branched from frozen research checkpoint `research/signature-gen3 @ ad68a5cca1cdfbff3de34e2e1ab68d00ffba3866`)  
**Preserved Recoverable Checkpoints:**
- Production V0.7.2 baseline: `milestone/v0.7.2 @ 0c26ab1` (untouched)
- Frozen G3.1 research validation: `research/signature-gen3 @ ad68a5c` (untouched)
- Production iOS V0.5 baseline & Imaging Engine 1.0 (`App/Imaging/RawEngine.swift`): preserved intact (not replaced)

---

## 1. Frozen Artifact Integrity Verification (8 / 8 Intact)

All eight frozen engine, decoder, profile, and verification files listed in `research/signature-gen3/FROZEN_MANIFEST_G3_1.json` remain byte-for-byte identical both locally and on GitHub Actions (`windows-latest`), enforced cross-platform via `.gitattributes` (`text eol=lf` for the 8 frozen files, `binary` for `.bin`/`.f32` fixtures):

| Frozen Artifact | SHA-256 (Verified Identical) |
| :--- | :--- |
| `research/signature-gen3/signature_g3_1_candidates.json` | `6389ae5acce342d427698574fa8d75cee99e1edf79cdbff556f3b9cf30b11ce5` |
| `research/signature-gen3/signature_g3.py` | `06ed02eefe3fdf902076a488bac7c9af79c75d8b2f99903eaa9f831938951d8e` |
| `research/signature-gen3/verify_g3.py` | `4ae74f0aafbf715506b92178abcfabf8d12589970904edef8f6ef29c2434b9c0` |
| `research/signature-gen3/signature_g3_candidates.json` | `8fae1f3feab8ad0984e0813e6342409ec431414602806e928e94948483967c9d` |
| `research/engine-v2/experimental_profiles.json` | `ab7e6010ea3d00db6c47b90bc221c72156a426b97ab60be3dfa07628e017b429` |
| `research/engine-v2/reference_engine.py` | `ed6a7388d89fcd74eb7ab1dce88e19a3322ea57e37d42b3c32bb324bf51ee6bd` |
| `lab/pureraw_lab/decoder_v2.py` | `4d36e909507cad878ac0e9af87712dd622f221e17adb9d79ec3f2807a9fcb278` |
| `lab/pureraw_lab/engine_v2.py` | `664c8472f7404afaf1f2c0be480becad0d90d8d25403860c7f0e644901663365` |

Zero creative profile parameters were modified. Zero reserved captures were accessed.

---

## 2. Phase 1 Deliverables Completed

### 2.1 Production Desktop Lab Integration (`lab/pureraw_lab/signature_g31.py`, `lab/app.py`, `lab/pureraw_lab/export.py`)
- **Authoritative Single Source of Truth:** `signature_g31.py` loads and delegates verbatim to frozen `research/signature-gen3/signature_g3.py` and `lab/pureraw_lab/engine_v2.py` while checking all 8 frozen SHA-256 hashes — zero duplicated or independently drifting math.
- **Selectable Frozen Profile Lineup:**
  - `pureraw.g3_1.documentary` — **G3.1 Documentary (Provisional Default)**
  - `pureraw.g3_1.classic` — **G3.1 Classic**
  - `pureraw.g3_1.character` — **G3.1 Character**
  - `pureraw.v2.neutral` — **V2 Neutral**
  - `pureraw.v2.monochrome` — **V2 Monochrome** (retained black-and-white companion)
- **Preserved Legacy Compatibility:** `Imaging Engine 2.0 (V2 Experimental)` and `Legacy V0.6` modes and recipe JSON schemas remain fully functional and backward-compatible.
- **Reproducible Recipes & Diagnostics:** `FrozenG31Recipe` (`PureRAW-Signature-G3.1-prod-r1`) records `profile_id`, `ev`, `iso`, `decoder_policy_id`, `frozen_manifest_sha256`, and `profile_parameters_sha256` with tamper rejection on import; `export_jpeg` now caches static `srgb_icc_bytes()` for byte-exact repeatability.

### 2.2 Portable Cross-Platform Numerical Parity Fixtures (`fixtures/g3_1_parity/`, `lab/pureraw_lab/fixtures_g31.py`)
- Generated **79** synthetic, non-private, raw little-endian IEEE-754 `float32` `.bin` arrays (`6.26 MB` total) + versioned `fixtures/g3_1_parity/manifest.json` (`PureRAW-G3.1-Parity-Fixtures-v1`) covering:
  1. `random_hdr_8192`: 8,192 high-dynamic-range linear Rec.2020/D65 pixels + intermediate stages (`stage1_y_rec2020`, `stage2_oklab_norm`, `stage3_tone_base`, `stage3b_bspline_deg_chr_den`, `stage4_pre_gamut_linear_srgb`, `stage5_post_gamut_linear_srgb`, `stage6_srgb_encoded`) computed from the float64 oracle (`<= 1e-15` verified against `develop_g3`) across all 4 frozen profiles.
  2. `neutral_axis_ramp`: 512 neutral-axis samples (`0.0`, `1e-6`, `0.18`, `1e-5..16.0`).
  3. `luminance_rays_96`: 96 hue/chroma rays × 64 increasing luminance steps.
  4. `hue_boundary_spline`: 720-sample 0.5° ring crossing `-180°/+180°` and all 12 `30°` B-spline knots.
  5. `extreme_signed_hdr`: 256 extreme signed negatives (`-0.5`), zeros, `1e-12`, pure Rec.2020 primaries, and `+64.0` HDR values (preserving signed values on `V2 Neutral` and documenting the nonnegative clamp at `G3.1`'s input boundary).
  6. `guided_filter_edge_and_noise`: 128×128 step-edge (`0.08 → 0.65`, exact `0.0` overshoot/undershoot) and ISO 50 / ISO 800 flat-noise luminance patches.
  7. `tile_boundary_and_border`: 320×96×3 2D image crossing the 256-row tile boundary (`halo = 45`) and all four image borders (`tile_err == 0.0`).
- Every acceptance tolerance matches the unrelaxed frozen verification contract (`float32_max_linear_abs_err < 3.0e-5`, `max_8bit_srgb_code_err <= 1`, `neutral_max_spread < 3.0e-6` Doc/Cls / `< 0.06` Chr, `tile_err_mc_on < 2.0e-4`).

### 2.3 Phase 2 — Native iOS Diagnostic RAW Decoder Qualification Spike (`Core/DecoderQualification.swift`, `App/Imaging/DecoderQualifier.swift`, `App/UI/DecoderQualificationView.swift`, `App/UI/SettingsView.swift`)
- **Non-Destructive Diagnostic Addition:** Accessible via **Settings → Diagnostics → RAW Decoder Qualification (Spike)**. Does NOT modify `RawEngine.swift`, camera capture, gallery, storage, or original Bayer DNG bytes.
- **Controlled 7-Variant Matrix:** Evaluates pre-RAW-9 decoder policy, `extendedLinearSRGB` vs `extendedLinearITUR_2020`, `RGBAf` (Float32) vs `RGBAh` (Float16), `baselineExposure = 0.0`, `isGamutMappingEnabled = false`, `extendedDynamicRangeAmount = 1.0`, and Apple defaults control — recording runtime `supportedDecoderVersions`, `availableInputKeys`, supported feature flags, exact applied settings, memory telemetry (`os_proc_available_memory()`), decode durations, and full-12MP exact clipping/min/max/mean statistics via bounded 256-row streaming strips.
- **Bounded Lossless Local Export:** Exports top-down row-major little-endian IEEE-754 Float32 linear RGB arrays (`strided_lattice` stride=10 + 3 exact 256×256 tiles: center, brightest highlight region, darkest shadow region) + `qualification_manifest.json` + human-readable `REPORT.md`, archived natively via `NSFileCoordinator(.forUploading)` to a single `.zip` under `Files → PureRAW → Diagnostics → DecoderQualification/` and shareable via native iOS `ShareLink`.

### 2.4 Desktop iOS-vs-LibRaw Decoder Comparison Utility (`lab/pureraw_lab/ios_decoder_compare.py`, `lab/compare_ios_decoder.py`)
- Verifies exact source DNG SHA-256 match, decodes the matching DNG with `PureRAW-decoder-v2-r2`, aligns exact orientation and top-down coordinates in Linear Rec.2020/D65, and decomposes systematic exposure scaling (EV), channel-wise WB drift (`R/G`, `B/G`), neutral chroma preservation, exposure-matched linear MAE/RMSE/Oklab ΔE, highlight headroom & bright-magenta fraction, center-tile spatial Laplacian/Sobel demosaic ratio, Float16 quantization error, direct Rec.2020 vs `extendedLinearSRGB → Rec.2020` consistency, and on-device `BaselineExposure` proof.

---

## 3. Clear Separation of Verified vs Pending Validation

### 3.1 Executed Locally (Windows 11, Python 3.12.10)
- `python -B research/engine-v2/reference_engine.py`: **PASSED** (`42` array comparisons, synthetic DNG stop ratios `[2.00051..2.00005]`, Oklab fit `0.017033 → 0.000123`).
- `python -B research/signature-gen3/verify_g3.py`: **PASSED** (both `G3.0` and `G3.1`, zero relaxed thresholds).
- `pytest -v lab/tests/`: **39 / 39 PASSED** (`test_dataset`, `test_decoder_v2_qualification`, `test_engine_v2`, `test_ios_decoder_compare`, `test_lab_core`, `test_signature_g31` including bit-exact production-vs-reference parity and all 79 `.bin` fixture SHA-256 checks).
- Streamlit `AppTest.from_file('app.py')`: **PASSED** (all 7 tabs load cleanly with zero exceptions).
- Downloaded unsigned IPA inspection (`build/PureRAW-V0.5.1-DecoderQual-unsigned.ipa`): verified `CFBundleIdentifier = org.pureraw.camera`, `CFBundleShortVersionString = 0.5.1`, `CFBundleVersion = 6`, `MinimumOSVersion = 16.0`, 64-bit arm64 Mach-O (`cffaedfe`), zero embedded signature/provisioning.

### 3.2 Executed & Verified on GitHub Actions CI
- **Windows Python CI (`PureRAW Lab Python tests`):** **PASSED** — Run `48754334218` (`4cbb02d`): https://github.com/samiulx19/PureRaw/actions/runs/48754334218 (V2 oracle + frozen G3.1 verification + 39/39 pytest + portable vector check).
- **macOS-15 iOS CI (`PureRAW unsigned iOS build`):** **PASSED** — Run `48754985411` (`49c0593`): https://github.com/samiulx19/PureRaw/actions/runs/48754985411 (`swift test` 26/26 passed including `DecoderQualificationTests` 3/3 + XcodeGen + Release arm64 iOS build + `scripts/package-ipa.sh` verification + artifact `PureRAW-V0.5.1-DecoderQual-unsigned-arm64`).
  - Local IPA: `build/PureRAW-V0.5.1-DecoderQual-unsigned.ipa` (`897,261 bytes`, SHA-256 `1beeb19a46b919f0920ec93bf0274b92b8a3eacd689524838bdfab1c9bd8fddf`).

### 3.3 Physical-Device Verification Still Pending (NOT Yet Claimed)
- Installing `PureRAW-V0.5.1-DecoderQual-unsigned.ipa` via Sideloadly on the physical iPhone 12 Pro (iOS 27.0.1).
- Executing `RAW Decoder Qualification (Spike)` on 3–5 real iPhone 12 Pro Bayer DNGs (Wide, Telephoto, Ultra Wide, daylight + indoor non-zero `BaselineExposure`).
- Measuring actual `CIRAWFilter` decoder versions, `BaselineExposure` scaling, highlight/gamut behavior, Float16 vs Float32 error, and `extendedLinearITUR_2020` parity via `lab/compare_ios_decoder.py`.
- **Full native Swift/Metal G3.1 implementation has NOT started** and awaits physical-device qualification measurements.
