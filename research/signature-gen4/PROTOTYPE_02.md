# Signature Generation 4 · Authentic v2

Lab only. Prototype 01 remains the control. All files from this experiment are local to diagnostics/gen4_preview_v2 except the Python sources and these notes. No Swift, Metal, Lab decoder, user exposure or frozen render parameters change.

## Interpretation of the references

The four JPEGs supply display-referred examples, without paired scene-linear exposures. They cannot identify a camera response curve, prove skin accuracy or define a single global gain. Sample normalized rectangles on upright images as shown in anchor_regions.jpg. Two files have no ICC profile and are treated as sRGB. The pub is tagged sRGB. The car uses the sRGB transfer function with P3 primaries. Convert its linear P3 RGB via D65 XYZ to extended linear sRGB without clipping before measuring Y or Oklab.

For each image and region, anchors.csv reports the luminance distribution, the p10 to median distance in stops, and occupancy and median Y within display-linear 0.18–0.50. Bright color density is the 90th percentile Oklab chroma among pixels with Y ≥ 0.50. Warmth is assessed using median chroma, median chroma relative to lightness, and angle of the mean Oklab a,b vector. Hue is unreliable near gray. These are appearance descriptors sensitive to lighting, composition, patch selection, encoding and sensor exposure. Bright-color percentiles measure the rendered colors that remain. They cannot recover lost sensor detail or a physical shoulder slope.

## Changes to the transform

Use the same v2-r2 as-shot white balance and WB headroom normalization, single DNG BaselineExposure, k=1 unanchored and zero additional EV. LibRaw has no Apple shadowBias step. This experiment cannot verify CIRAWFilter output. Each freshly decoded array must equal the corresponding Prototype 01 cache. Keep the archived controls byte-identical except for one frame where the previous half turn placed the roof at the bottom. Its upright copies are compared pixel for pixel after rotation. All columns share the same geometry.

- Gray placement changes from 0.198 to 0.245. Toe exponent moves from 1.39 to 1.20. Pivot log slope changes from 1.72 to 1.59 and shoulder exponent from 1.80 to 1.70. The 5% neutral maps to 4.20%, 18% to 24.5%, and 50% to 63.56%. True black stays at zero. No histogram normalization or local shadow lift is used.
- Medium-frequency contrast uses up to 1.55 times the v1 amount from scene Y 0.18 to 0.50, with smooth transitions outside. Fine sharpening, log residual bound, edge veto, local extrema clamp and ISO gate remain fixed. A lower global slope can coexist with stronger medium-scale texture.
- Shadow chroma attenuation falls to zero by Y=0.06 with a maximum of 32%. The warm hue weight reduces that maximum to 4.8% at full protection. A separate moderate-chroma guard adds up to 14.5% chroma through the warm midtones. Near-neutral pixels have no hue-dependent split tint.
- Smooth Oklab hue pulls toward 37°, 137° and 251° favor terracotta, green and blue respectively. A warm low-chroma guard separates skin from saturated reds. Selective density keeps color depth, while the global saturation parameter drops from 1.17 to 1.08. These controls do not recognize objects.
- Bake the analytical point transform into a 33³ RGB float32 table. Use the v1 log shaper and the same [0,4] domain. In v2, interpolate tetrahedrally by sorting each cell's fractional components descending and visiting the four vertices along that path. This keeps neutrals on the cube diagonal. Use the exact v2 lookup for future parity tests, since ordinary trilinear sampling differs. The exported table excludes the spatial detail pass.

## Reproduction

Use the original ignored Phase2A packets, four original reference JPEGs and the complete Prototype 01 cache, renders and sources.json. Run the first prototype's documented steps only if that baseline is missing. Run the following from the repository root using the Lab environment.

```powershell
$python = ".\lab\.venv\Scripts\python.exe"
$env:OPENBLAS_NUM_THREADS = "1"
$env:OMP_NUM_THREADS = "4"
& $python -B research/signature-gen4/anchors_v2.py
& $python -B research/signature-gen4/render_v2.py
& $python -B research/signature-gen4/proof_v2.py
Push-Location lab
.\.venv\Scripts\python.exe -B -m pytest -q -p no:cacheprovider tests ../research/signature-gen4
Pop-Location
```

## Reading the outputs

Open index.html for the wipe, overview.jpg for six frames and each capture PNG for 1:1 detail. The viewer opens with Authentic v1 at left and v2 at right. The PNG files in renders/ are the full resolution results.

- metrics.csv contains one row per scene and look. summary.csv weights each scene equally. All frames have the same pixel count. Black means all three 8-bit channels rounded to 0, white means any channel rounded to 255. Compute these counts at native resolution. The v2 run rejects any scene at or above 0.15% black or with any white pixels. This metric cannot detect every loss of near-black texture.
- Sample all other statistics every fifth pixel along both axes starting at (2,2). Verify sampled RGB against each PNG after quantization. Mid Y is mean display-linear Y on a fixed scene-linear mask of 0.18–0.50. Deep Y is median output Y where 0 < scene Y < 0.05. The reference JPEG midtone statistics use a display mask and are not numerically interchangeable with these paired RAW measurements.
- Keep the [v1 definitions](README.md) for midtone slope, shadow C, hue versus Character, display headroom, Oklab distance and analytical LUT error. regions.csv reports matched local patches. pairwise.csv reports Oklab differences. sources.json records input hashes and presentation. Keep output data private.
- The six RAWs do not supply matched saturated foliage, blue sky, mixed pub lamps or a car interior. Synthetic hue tests check direction and range only. Judge material fidelity on additional comparable RAWs before considering a production profile.
