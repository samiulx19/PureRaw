# PureRAW Signature G3.1 — Production Integration Readiness (Desktop Lab & Native iOS Swift/Metal)

> **Status:** Readiness blueprint ONLY. **No production Lab or iOS V0.5 code has been modified.** Production `milestone/v0.7.2` (`0c26ab1`), iOS V0.5 (`org.pureraw.camera`), and PureRAW Imaging Engine 1.0 (`App/Imaging/RawEngine.swift`) remain completely untouched pending explicit human approval after reviewing `PureRAW-Signature-Gen3.1-Frozen-Validation.zip`.

---

## 1. Frozen Target Profile Roster

If human review approves the frozen G3.1 reserved-cohort package, PureRAW's production photographic rendering lineup consists of four frozen, selectable profiles (plus existing `V2 Monochrome` as an optional black-and-white companion):

| Profile | Role | Source Definition | Key Visual Character |
| :--- | :--- | :--- | :--- |
| **V2 Neutral** | Scientific / editing reference | `research/engine-v2/experimental_profiles.json` | Zero hue shift, zero colour density bias, zero microcontrast, clean C¹ roll-off. |
| **G3.1 Documentary** | **Provisional default** | `research/signature-gen3/signature_g3_1_candidates.json` | Natural skin tones, faithful botanical greens, crisp Guided-Filter relief (`0.14`), zero vignette, zero neutral tint (`spread = 1.19e-7`). |
| **G3.1 Classic** | Expressive density & contrast | `research/signature-gen3/signature_g3_1_candidates.json` | Deeper tonal anchor, richest colour density, subtle optical falloff (`0.16 EV`), microcontrast (`0.22`), zero neutral tint (`spread = 1.19e-7`). |
| **G3.1 Character** | Warm atmospheric rendering | `research/signature-gen3/signature_g3_1_candidates.json` | Open highlight shoulder (`0.96`), warm luminous skin, restrained olive foliage shift, optical falloff (`0.28 EV`), bounded subtle split-tone (`spread = 0.0263`). |

---

## 2. Critical Cross-Platform Requirement: RAW Decoder Boundary Parity (`LibRaw v2-r2` vs `CIRAWFilter`)

This is the **single highest technical risk** for native iOS integration and must be solved before porting creative math:

1. **Current iOS V0.5 Engine 1.0 (`App/Imaging/RawEngine.swift`)** decodes Bayer DNG via `CIRAWFilter`:
   - Explicitly selects the highest supported pre-RAW-9 decoder (`RawDecoderPolicy.selectPreVersion9`) on iOS 27 to avoid Apple's CoreML RAW 9 demosaic/denoise.
   - Disables `boostAmount = 0`, `boostShadowAmount = 0`, `localToneMapAmount = 0`, `sharpnessAmount = 0`, `moireReductionAmount = 0`.
   - Outputs into `CIContext` working space `kCGColorSpaceExtendedLinearSRGB` (`CIFormat.RGBAh`, 16-bit half-float).
2. **Frozen G3.1 Desktop Reference (`PureRAW-decoder-v2-r2` + `signature_g3.py`)** expects:
   - **Linear Rec.2020 / D65** floating-point input (`float32`), camera white balance applied **once**, single `BaselineExposure` + white-balance headroom normalization, `highlight_mode=2` (Blend), and **zero** automatic brightening or tone curve.
3. **Required Pre-Port Qualification Experiment (iOS Device):**
   - Measure `CIRAWFilter` output on actual iPhone 12 Pro DNGs (e.g., `#05`, `#10`, `#12`, `#13`, `#18`) with `boostAmount=0`, `localToneMapAmount=0`, `gamutMappingEnabled` / `extendedDynamicRangeAmount` explicitly tested, outputting `kCGColorSpaceExtendedLinearITUR_2020` (if supported by `CIRAWFilter` / `CIContext`) or converting `extendedLinearSRGB → linearRec2020` via exact D65 3×3 matrix.
   - **Verify three things on physical hardware before claiming parity:**
     1. Does `CIRAWFilter` already apply DNG `BaselineExposure` and exposure scaling matching `v2-r2`'s `2^(BE + WB_headroom)` scale? (Avoid double-scaling!)
     2. How does `CIRAWFilter` handle partially clipped CFA highlights vs LibRaw `highlight_mode=2` (Blend)? Confirm zero magenta highlight regression on clipped skies/sunlit skin.
     3. Measure residual Oklab ΔE between `CIRAWFilter` neutral linear output and `LibRaw v2-r2` linear output on the same 6–10 iPhone 12 Pro DNGs. Document any decoder-induced baseline delta honestly rather than silently retuning G3.1 parameters on iOS.

---

## 3. Native Swift / Metal Pipeline Architecture (Target: iPhone 12 Pro, A14 Bionic)

Do **not** implement G3.1 using stacked `CIFilter` approximations (`CIToneCurve`, `CIColorMatrix`, `CIColorControls`), because G3.1 relies on exact mathematical equations (homogeneity-normalized Oklab at `Y=0.18`, 12-sector periodic cubic B-spline, edge-preserving Guided Filter with anti-overshoot clamp, exact-luminance `gamut_v2`).

Instead, implement a dedicated **Metal compute pipeline** (either invoked via `MTLComputeCommandEncoder` directly or wrapped cleanly inside a tiled `CIImageProcessorKernel` / standalone `MetalRawRenderer`):

### 3.1 Stage Decomposition & Precision Requirements

| Stage | Operation | Precision Requirement | Notes for Metal (MSL) |
| :--- | :--- | :--- | :--- |
| **1. Input Linearize** | `CIRAWFilter` → Linear Rec.2020/D65 + single exposure gain | **`float32` (`rgba32Float`)** or verified **`rgba16Float`** input with **internal `float32` ALU** | Half-float (`rgba16Float`) has ~`1e-3` relative error; **all intermediate math (Oklab `cbrt`, B-spline, tone curve, `gamut_v2` root) MUST execute in `float` (32-bit)** inside the kernel! |
| **2. Guided-Filter Microcontrast** (`micro_luminance`) | Separable box filters (`r_lo = round(2 * size/4032)`, `r_hi = round(18 * size/4032)`) on `Y_2020` + local variance `a = cov/(var+eps)` + broad `r_hi` min/max range clamp | **`float32` (`r32Float`)** single-channel textures | **CRITICAL:** `var = E[I²] - E[I]²` suffers catastrophic cancellation in `float16`! Use `r32Float` for `Y`, `Y²`, `mean_I`, `mean_II`, `a`, `b`, and separable H+V sliding-window or MPS `MPSImageBox` + custom range-clamp pass. Notice `micro_luminance` is a single-channel luminance stage (`48 MB` full-frame in `r32Float`, or `~5 MB` per 256-row tile with `halo=45`). |
| **3. Fused Creative Kernel** | `apply_optical_falloff` → `tone_g3` → Oklab (`Y=0.18` normalized) → `bspline_field` (12-sector C² table in constant buffer) → hue/chroma/density/fade/split-tone → inverse Oklab → `gamut_v2` → `srgb_encode_v2` | **Single fused MSL compute kernel** operating in 32-bit `float` | **Major optimization vs desktop Python:** Desktop Python allocates >15 full-tile temporary arrays across separate NumPy ufuncs (~11.7 s of the ~17.5 s desktop runtime). In Metal, Stages 3 + 4 (Oklab, B-spline, tone, inverse Oklab, `gamut_v2`, sRGB OETF) are **100% per-pixel** and fuse into **one single compute pass** with zero intermediate global-memory writes! |
| **4. Orientation & Export** | Apply EXIF orientation once → 8-bit `RGBA8` / `BGRA8` sRGB → `CGImageDestination` JPEG q95 (`kCGImagePropertyOrientation = 1`, embedded sRGB ICC profile, preserve EXIF/TIFF metadata) | `rgba8Unorm` output | Reuse existing `RawEngine.buildExportMetadata` & `encodeJPEG` pattern (updating `kCGImagePropertyTIFFSoftware` and quality to `0.95` with 4:4:4 chroma subsampling if supported by ImageIO, or documenting ImageIO's subsampling behavior). |

### 3.2 Memory Management & A14 Bionic Constraints

The iPhone 12 Pro (A14 Bionic, 6 GB unified RAM) shares memory between the live `AVCaptureSession`, SwiftUI UI, gallery thumbnails, and background RAW rendering under strict iOS Jetsam limits:

- **Never allocate full-frame multi-copy float32 arrays simultaneously** (the unoptimized desktop Python reference reaches ~1.0 GB traced Python allocations across whole-frame buffers + NumPy temporaries).
- **Tile-based Metal dispatch (256-row or 512-row strips with `halo = ceil(max(6, 2.5 * 18 * size/4032)) = 45 px`):**
  - Input tile `(256 + 90) × 4032 × 16 bytes (rgba32Float)` ≈ **22.3 MB**.
  - Guided-Filter scratch single-channel `r32Float` tiles (5 buffers) ≈ **28 MB**.
  - Output sRGB tile `256 × 4032 × 4 bytes (rgba8Unorm)` ≈ **4.1 MB**.
  - Total GPU working set per tile stays well under **~60–80 MB**, leaving generous headroom alongside `AVCaptureSession` and avoiding Jetsam termination even during intervalometer bursts.
- **Strictly serialized background render queue:** Maintain a dedicated serial QoS-utility/user-initiated render queue (`maxConcurrentOperationCount = 1`) with `autoreleasepool` per capture, bounded pending-job queue, and graceful thermal-state throttling (`ProcessInfo.processInfo.thermalState`), matching existing PureRAW V0.5 storage/gallery guarantees.
- **Do NOT extrapolate desktop timings to A14 latency:** Desktop Python CPU timings (~17.5–18.1 s/12MP) reflect single-threaded/unfused NumPy loops on an Intel laptop CPU. Actual A14 Metal render duration, thermal behavior, and peak Jetsam memory MUST be measured directly on the physical iPhone 12 Pro after implementation.

---

## 4. Reference Parity & Automated Verification Contract

Before any G3.1 Metal or Swift implementation is accepted into the iOS app or production Lab:

1. **Frozen Numerical Test Vectors (Cross-Platform Parity Suite):**
   - Generate deterministic binary/JSON test vectors from the frozen Python `signature_g3.py` oracle covering:
     - 8,192 random signed/high-dynamic-range Rec.2020 pixels per profile (`Documentary`, `Classic`, `Character`, `Neutral`).
     - 96 monotonic luminance rays + neutral axis ramp (`R=G=B`).
     - Synthetic 2D edge-step & flat-noise patch (`128 × 128`) for Guided-Filter `micro_luminance` (`step_overshoot == 0.0`, noise SD ratio within spec) and tile-boundary exactness (`halo = 45 px`).
     - One downsampled real Rec.2020 linear tile (synthetic or non-private chart fixture in Git; full 12MP private captures locally).
   - **Parity Acceptance Thresholds (Metal `float32` vs Python `float64` oracle):**
     - Pointwise creative + gamut linear max abs error: `< 5.0e-5` (`<= 1` 8-bit sRGB code level).
     - Guided-Filter tile vs full-frame error: `< 2.0e-4` (exact `0.0` with `halo >= 45`).
     - Neutral axis spread: `< 3.0e-6` (`Documentary`, `Classic`, `Neutral`), `< 0.06` (`Character` bounded split-tone, reference `0.0263`).
     - Zero NaN/Inf on extreme signed Rec.2020 inputs (`[-0.5, +16.0]`).

---

## 5. Safe Integration Plan with Existing iOS V0.5 (`org.pureraw.camera`)

To preserve 100% backwards compatibility with existing V0.5 users, Sideloadly signing, and original Bayer DNG integrity:

1. **Preserve Invariants (Non-Negotiable):**
   - Bundle identifier `org.pureraw.camera` unchanged.
   - Original `AVCapturePhoto.fileDataRepresentation()` Bayer DNG bytes saved verbatim before any rendering.
   - Existing `RawEngine` (Imaging Engine 1.0) retained as a selectable legacy engine option (`Engine 1.0` vs `Engine 2.0 / G3.1`) until physical-device iOS qualification completes.
   - If Metal rendering fails or is interrupted, preserve the original DNG and surface a clear non-blocking error.
2. **Schema & UI Evolution (`Core/Imaging.swift`, `Core/CameraPreferences.swift`, `Core/CaptureIndex.swift`):**
   - Bump `ProcessingRecipe.schemaVersion` (v1 → v2) with clean backward-compatible Codable decoding of existing v1 gallery index records and saved user preferences.
   - Add `RenderingEngineVersion` enum (`v1Legacy`, `v2G31Frozen`) and expand `ColorProfile` cleanly (`neutral`, `documentary`, `classic`, `character`, `monochrome`, preserving legacy `authentic` mapping for v1 records).
   - Record exact engine version (`PureRAW-Signature-G3.1`), decoder version (`CIRAWFilter` version), profile hash/ID, and render duration inside `RenderDiagnostics` and optional JSON sidecars.
3. **Phased Rollout Order (Only After Human Approval):**
   - **Phase 1 (Desktop Production Lab):** Promote frozen `G3.1` profiles and `signature_g3.py` renderer into `lab/pureraw_lab/` alongside `V2 Neutral` / `Legacy V0.6` with full pytest coverage and CI verification.
   - **Phase 2 (iOS Decoder Parity Spike):** Measure `CIRAWFilter` vs `LibRaw v2-r2` linear Rec.2020 agreement on physical iPhone 12 Pro captures.
   - **Phase 3 (Native Swift/Metal G3.1 Implementation):** Implement tiled Metal compute pipeline, pass cross-platform parity vectors in GitHub Actions macOS CI, and validate visually + thermally on physical iPhone 12 Pro.
   - **Phase 4 (Fresh Unseen Hardware Validation Cohort):** Capture a brand-new unseen multi-scene iPhone 12 Pro dataset (including human portraits, interiors, night/high-ISO, bright sun/sky, Wide + Ultra Wide + Telephoto) for final photographic sign-off.
