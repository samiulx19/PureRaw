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
