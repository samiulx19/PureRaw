# Signature Generation 4 · Lab prototype 01

This experiment lives entirely in Python. It imports frozen Engine 2.0 and the Lab G3.1 wrapper. No app code, production routing, camera EV, frozen recipe or branch is modified. The optional LUTs, cached scene data, proofs, per-capture measurements and hashes stay under the ignored diagnostics/gen4_preview directory.

## Why the two earlier looks converged

[The Lab wrapper](../../lab/pureraw_lab/signature_g31.py) checks the eight artifact hashes and delegates V2 Neutral to Engine 2.0. It delegates the other three to [signature_g3.py](../signature-gen3/signature_g3.py). Those recipes already have guided contrast, continuous 12-sector Oklab hue, chroma and density fields, optical falloff and gamut compression. Neutral has no creative hue field. Classic retains stronger density and a steeper slope (1.44).

[Documentary and Character](../signature-gen3/signature_g3_1_candidates.json) both put nominal gray at 0.194. Their slopes are 1.30 and 1.22 and toes 1.24 and 1.18. The [refinement notes](../signature-gen3/G3_1_REFINEMENT_NOTES.md) document the reduction of tint, vignette and olive shift to protect neutral walls, portraits and interiors. On a muted scene most pixels receive little sector correction. Character’s softer shoulder and 0.28-stop falloff still differentiate it, especially near the frame edges. [Earlier reserved validation](../signature-gen3/RESERVED_VALIDATION_REPORT.md) measured mean Euclidean Oklab distance 0.00870 between the two. That was a different cohort. It is not a contemporaneous control or a universal threshold.

## Shared input contract

1. Verify the packet hashes and metadata, then decode original Bayer DNGs via v2-r2 in [decoder_v2.py](../../lab/pureraw_lab/decoder_v2.py). Camera WB, WB headroom and BaselineExposure are applied once. LibRaw has no Apple shadowBias stage. This is a Lab zero-added-bias reference, without any empirical inverse of the archived biased grid. It does not verify native CIRAWFilter parity or simulate its lens correction.
2. Use identity residual calibration, 0 EV and the [Engine 2.0 ordinary-shot exposure rule](../engine-v2/ENGINE_SPEC.md). No measured gray patch or per-mode calibration was supplied. Record k=1, unanchored, with scene 0.18 as the common pivot. Scene medians are never forced to gray.
3. Share the same oriented full-resolution scene array and ISO across columns. Three landscapes use sensor orientation 1. The upside-down portrait gets a lossless 180-degree presentation turn after rendering. See sources.json for EXIF, processing orientation and final orientation. These are review choices, not reconstructed gravity readings.
4. Render Character through the verified frozen path. G4 runs the local stage, a shaped 33³ table and a single Engine 2.0 sRGB encode. Save lossless 8-bit PNGs. No edited JPEG is used as input.

## Creative controls

| Candidate | Output gray | Pivot slope | Toe exponent | Green turn ceiling | Shadow fade ceiling |
|---|---:|---:|---:|---:|---:|
| Natural | .212 | 1.36 | 1.08 | 6° | 32% |
| Authentic | .198 | 1.72 | 1.39 | 15° | 54% |
| Cinema | .158 | 1.48 | 1.01 | 9° | 44% |

Natural keeps shadow detail and a comparatively neutral palette. Authentic steepens the transition through gray and adds selective foliage and brick density. Cinema lowers gray, softens the toe and warms bright diffuse surfaces, tapering back toward neutral at the top. The controls are original hypotheses. There is no camera-brand calibration.

- The rational toe and logarithmic shoulder meet with equal first derivative. Positive luminance stays positive. A smooth chroma fade reaches full strength toward black and ends at scene Y=0.10. Periodic Oklab lobes rotate yellow-green toward botanical green and add density and chroma to warm reds. A broad warm low-to-medium-chroma guard reduces skin shifts. It has no semantic knowledge of faces.
- A two-scale self-guided filter acts on log luminance. At 4032 pixels the radii are 2 and 14 pixels. A separate fine residual, shadow and highlight gates, ISO attenuation, a strong-edge gate, ±0.09-stop bound and 3×3 extrema clamp limit ringing. This is a local detail adjustment without global shadow lifting. A perfect step is invariant in testing. Natural textures can still expose artifacts.
- For a GPU port, evaluate detail in a separate pass before lookup. Use reflected edges with a halo of twice the largest radius. LUT axes are R,G,B in Rec.2020, with shaper log1p(64x)/log(257) for x in [0,4]. Texture coordinates are (32u+0.5)/33 for normalized sampling. Reorder memory for the target texture layout. The table stores display-linear sRGB float32 and uses trilinear interpolation. Outside the domain use the analytic transform. The analytic kernel uses Engine 2.0’s neutral-ray soft gamut compression and a 0.992 linear ceiling to reserve an encoded code value. The exported NPZ is a research table, not a platform asset.

## Reproduce from the repository root

Use the existing Lab environment and extracted Phase2A packets. The following commands overwrite derived outputs in the private preview directory. Run the four scripts in order.

```powershell
$python = ".\lab\.venv\Scripts\python.exe"
$env:OPENBLAS_NUM_THREADS = "1"
$env:OMP_NUM_THREADS = "4"
& $python -B -m pytest -q -p no:cacheprovider research/signature-gen4
& $python -B research/signature-gen4/prepare.py
& $python -B research/signature-gen4/render.py
& $python -B research/signature-gen4/proof.py
& $python -B research/signature-gen4/review.py
```

Open index.html for a local split view, overview.jpg for all six scenes, or the individual sheets for full frames and matching 720×284 source crops. The full renders are in renders/. Keep cache/ private. It contains linear scene arrays, not additional source DNGs.

## Measurement definitions

metrics.csv records 24 rows. Use every fifth pixel in both dimensions from offset (2,2) before presentation rotation. Use full images for extrema and rail counts. Summary values are equal-weight scene means except counts, which sum over pixels.

- Midtone contrast is the least-squares slope of log2 display-linear Y against log2 scene Y on the same input mask [0.09, 0.36]. It includes spatial and color effects. The analytic pivot slope is a different measurement.
- Shadow C is mean Oklab chroma for 0 < scene Y < 0.10. Deeper tone alone can reduce this number.
- Hue shift is mean absolute wrapped Oklab hue difference in degrees versus Character where reference C > .025 and candidate C > .015. Compare sample counts before interpreting muted scenes.
- Headroom is 100 × (1 − p99.9 of max display-linear RGB). It describes unused display range, not recoverable sensor stops. White counts any channel at code 255. Black counts pixels with all channels at 0 after rounding. The latter can include real zero input and quantization.
- Pairwise distance is mean Euclidean Oklab difference in unscaled units. LUT error compares trilinear output with the analytic point transform after identical detail enhancement. Neither distance measures aesthetic preference.

The six scenes are mostly architecture with one indoor portrait and one room, ISO 25–125. This sample cannot validate high ISO, varied complexions, saturated foliage, red material reproduction or broad lighting generalization. Keep all three candidates experimental pending visual review.
