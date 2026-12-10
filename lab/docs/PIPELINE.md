# PureRAW Lab — Reference RAW Pipeline & Decoder Comparison

## Reference Decoding Parameters (`rawpy` / LibRaw)

PureRAW Lab explicitly specifies every LibRaw parameter in `pureraw_lab/decoder.py`:

- `demosaic_algorithm`: Explicit user selection (`AHD` default; `DCB`, `DHT`, `PPG`, `VNG`, `LINEAR` selectable in Texture Lab).
- `output_color = ColorSpace.sRGB` with `gamma = (1.0, 1.0)` and `output_bps = 16` → normalized to `float32` linear sRGB.
- `no_auto_bright = True`: Disables LibRaw's histogram auto-stretching so exposure behaves repeatably.
- `fbdd_noise_reduction = Off`: Disables implicit LibRaw noise reduction.
- `use_camera_wb = True` (default) or explicit `auto` / `daylight` / `custom` multipliers.
- `highlight_mode = 0` (clip, configurable in recipe).

**Important disclosure:** `rawpy` output is **developed linear RGB**, NOT untouched Bayer sensor data. Untouched Bayer mosaic counts (`raw.raw_image_visible`), black/white levels, and per-channel sensor clipping are inspected separately in Stage 1 (`ingestion.py`).

## LibRaw vs Apple `CIRAWFilter` (iOS Imaging Engine 1.0)

| Aspect | PureRAW Lab (`rawpy` / LibRaw) | PureRAW iOS (`CIRAWFilter` pre-RAW-9) |
| --- | --- | --- |
| Demosaicing | Explicit LibRaw algorithms (`AHD`, `DCB`, `DHT`, `PPG`, `VNG`, `LINEAR`) | Apple internal proprietary demosaicing (pre-RAW-9 decoder policy) |
| Colour Matrix / DNG Calibration | LibRaw uses DNG `ColorMatrix1/2`, `ForwardMatrix`, `AsShotNeutral` directly | Apple applies proprietary camera-specific colour tables & DNG tags |
| Working Space | `linear_srgb_float32` (CPU NumPy) | `kCGColorSpaceExtendedLinearSRGB` (`RGBAh`, GPU Core Image) |
| Highlight Headroom | LibRaw `highlight_mode=0` clips at `1.0` unless unclip/blend selected; measured per decode | `CIRAWFilter` in extended linear preserves >1.0 headroom natively |
| Tone Curve | Analytical `C¹` linear shoulder + IEC sRGB OETF + monotonic PCHIP spline | `CILinearToSRGBToneCurve` → 5-point `CIToneCurve` → `CISRGBToneCurveToLinear` |
| Exact Parity Claim | **Not claimed** — differences between LibRaw and Apple `CIRAWFilter` require matched intermediate captures to quantify | Frozen V0.3 baseline until calibrated V0.7+ engine |

## Known Limitations

- Real iPhone 12 Pro and OPPO Find X8 Pro DNG datasets are not included in Git; all CI tests validate synthetic deterministic fixtures.
- Full dual-illuminant (D65 + Illuminant A) camera calibration profiles belong to V0.7.
- High-resolution (48–50 MP) DNG decoding on CPU takes several seconds on initial load; interactive edits reuse the bounded LRU decoded linear cache and downsampled preview.
