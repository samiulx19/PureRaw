# DNG Dataset Collection Guide (iPhone 12 Pro & OPPO Find X8 Pro)

Keep all personal photographs strictly inside `lab/workspace/` (excluded from Git via `.gitignore`). Never commit personal DNGs or rendered images.

## Recommended Capture Set

### 1. iPhone 12 Pro (PureRAW iOS)
Capture pairs in **RAW+JPEG** mode (using `Neutral` or `Authentic`) with JSON diagnostics enabled across all 3 physical rear lenses (`13mm`, `26mm`, `52mm`):
- **Daylight outdoor scene** (foliage, blue sky, bright clouds, neutral concrete/asphalt).
- **Human skin tones** (window light and shade) — essential for evaluating restrained saturation & warmth.
- **High-contrast highlights** (sunlit white surfaces, specular reflections) — tests highlight shoulder roll-off.
- **Fine texture & low light** (brick/fabric/hair at ISO 50–1600) — tests demosaic algorithms and NR/grain balance.

### 2. OPPO Find X8 Pro (Android Open Camera / Camera2 API)
- Enable Camera2 API and **RAW (DNG)** capture in Open Camera; disable digital zoom and HDR.
- Capture matched scenes across available physical rear cameras alongside optional reference JPEGs.

### 3. Scientific Colour Chart Captures (Preparation for V0.7 Calibration)
- Photograph a physical 24-patch colour checker (e.g. Calibrite/X-Rite ColorChecker Classic) evenly lit at 45° with zero glare under:
  1. Shade / overcast daylight (~5500–6500K, near D65).
  2. Tungsten / warm indoor light (~2800–3200K, near Illuminant A).
- Expose cleanly so the white patch reaches ~70–85% of sensor white level with **0.0% raw clipping** in **Tab 1 — RAW Inspector**.
- Import your measured reference patch JSON in **Tab 6 — Calibration** to inspect neutral WB gains and CIEDE2000 errors.
