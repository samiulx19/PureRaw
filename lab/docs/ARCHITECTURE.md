# PureRAW Lab — Modular Portable Imaging Architecture

## Design Goals

PureRAW Lab separates **sensor-specific calibration** from **shared creative photographic rendering** so that every mathematical stage is auditable in Python/NumPy (`float32`), verified with portable numeric test vectors, and ready for future C++ / Metal / Vulkan implementation.

## Stage Processing Contracts

| Stage | Module | Input Space | Output Space | Transfer Function | Numeric Range | Precision |
| --- | --- | --- | --- | --- | --- | --- |
| 1. RAW Ingestion | `ingestion.py` | Sensor Native CFA Mosaic | Read-only CFA Mosaic | Linear sensor counts | `[0, 2^bits - 1]` | `uint16` |
| 2. Reference Decode | `decoder.py` | Sensor Native CFA Mosaic | Linear sRGB (D65) | Linear (`gamma=1.0`, `no_auto_bright=True`) | `[0.0, 1.0]` | `uint16 → float32` |
| 3. Exposure | `tone.py` | Linear sRGB | Linear sRGB | Linear (`× 2^EV`) | `[0.0, +∞)` | `float32` |
| 4a. Linear Colour | `color.py` | Linear sRGB | Linear sRGB | Linear (WB shift, gains, 3×3 matrix, sat/vib) | `[0.0, +∞)` | `float32` |
| 5. Tone Mapping | `tone.py` | Linear sRGB | Display sRGB | `C¹` shoulder → IEC sRGB OETF → PCHIP curve | `[0.0, 1.0]` | `float32` |
| 4b. Selective HSL | `color.py` | Display sRGB | Display sRGB | sRGB OETF (6-band smooth cosine HSL) | `[0.0, 1.0]` | `float32` |
| 6. Detail Processing | `detail.py` | Display sRGB | Display sRGB | Rec.709 YCbCr (chroma NR, luma NR, sharpen, grain) | `[0.0, 1.0]` | `float32` |
| 7. Output Encoding | `export.py` | Display sRGB | sRGB IEC61966-2.1 | sRGB OETF (already applied once; NO double gamma) | `uint8` / `uint16` | `uint8` / `uint16` |

## Matrix & Portability Conventions

- **3×3 Matrices:** Row-major `M` where column RGB vector `c_out = M @ c_in`. For `(H, W, 3)` buffers, `rgb_out = rgb_in @ M.T`.
- **Single Transfer Function:** Linear-to-sRGB OETF (`linear_to_srgb`) is applied **once** inside Stage 5. Output encoders never apply a second gamma curve.
- **No Double Calibration:** LibRaw applies sensor-to-linear-sRGB conversion once in Stage 2; Stage 4 applies only user-controlled relative creative transforms.
- **Future C++ / Metal / Vulkan Path:** Each stage operates purely on contiguous `float32` pixel arrays and versioned JSON parameters (`LabRecipe` schema v1), validated against `lab/test_vectors/portable_v1_vectors.json`.

## Compatibility with Swift `Core/Imaging.swift` (`ProcessingRecipe`)

- Swift V0.3/V0.5 `ProcessingRecipe` is a flat 10-field struct designed for Apple Core Image (`CIRAWFilter` + `CIToneCurve`).
- `LabRecipe` (`schema_version = 1`, `engine_version = "lab-1.0"`) structures parameters into `decoder`, `exposure`, `color`, `tone`, `detail`, and `calibration_ref` blocks, supporting editable 3×3 matrices, 6-band selective HSL, analytical highlight shoulders, and explicit decoder assumptions.
- `LabRecipe.to_swift_compatible_summary()` provides an advisory read-only projection without mutating the frozen iOS Imaging Engine 1.0 profiles.

## Imaging Engine 2.0 (`PureRAW-engine-2.0-r1`, V0.7)

Implemented in `lab/pureraw_lab/engine_v2.py`, `decoder_v2.py`, and `fitting_v2.py` based on the approved scientific specification in `research/engine-v2/ENGINE_SPEC.md` (provenance: `codex/engine-v2-research` @ `fbe64f74f795914d59d9f62b3c7066b7587a6f47`):

- **Coexistence with Legacy V0.6:** Both `Imaging Engine 2.0` (`PureRAW-engine-2.0-r1`) and `Legacy V0.6` (`lab-1.0`) are selectable side-by-side inside PureRAW Lab without stacking V0.6 PCHIP curves onto V2.
- **Decoder-Relative Rec.2020 Input Contract (`decoder_v2.py`):** Strict 2×2 Bayer (`BGGR`: 1B, 2G, 1R) & camera WB validation (no silent fallback on ProRAW/linear DNG), `rawpy`/LibRaw AHD decode into linear Rec.2020/D65 (`output_bps=16`, `gamma=(1,1)`, `no_auto_bright=True`, `adjust_maximum_thr=0.0`, `highlight_mode=1`, `user_flip=0`), single `/ 65535` unpack to `float32`, separated sensor CFA clipping vs decoder RGB rail diagnostics, and content-addressed cache key (`source_sha256`, decoder build, full effective settings, orientation policy).
- **Approved Photographic Renderer (`engine_v2.py`):** Optional neutral-preserving residual matrix (default identity), Rec.2020 → extended linear sRGB, single exposure scale with EV, `C¹` global luminance tone curve `T(Y)` (middle-grey knot `g`, midtone slope `s`, shadow toe `p`, highlight shoulder `h`), Oklab 5-lobe chroma selector (`30°, 60°, 110°, 145°, 255°`), shadow/highlight chroma fades, neutral-ray `C¹` gamut compression `G(t, F·d)`, single final IEC sRGB OETF, and single EXIF pixel orientation before exporting `Orientation=1`.
- **Tiled Float32 Execution:** Processes `256` image rows per tile in `float32` (bit-identical to full-frame, zero full-resolution `float64` allocations in production rendering).
- **Production-Boundary Validation & Anchor-Quality Policy:** Rejects NaN/Inf, out-of-range parameters, non-5-element lobes, non-unit-sum/non-positive mono weights, ill-conditioned (`cond > 3`) or non-neutral residual matrices, unsupported recipe schemas, and near-zero (`< 1e-3`), clipped (`>= 0.95` or `clipped_fraction > 1%`), or noise-dominated (`SNR < 10`) exposure anchors (documented as engineering guardrails, not universal calibrated sensor thresholds).
- **Calibration & Reference Fitting (`fitting_v2.py`):** Separate train vs held-out Rec.2020 residual matrix solver (Huber `δ=0.02` + `0.001·‖D‖²`, off-diagonals `±0.15`, identity retained until qualification gate passes) and `fit_pairs_v2` (tone-only vs tone+colour) with scene-split leakage validation and exclusion masks.

