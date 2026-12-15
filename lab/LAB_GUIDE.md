# PureRAW Lab — Beginner's Guide

PureRAW Lab is a local, offline desktop RAW research laboratory for inspecting Bayer DNG photographs, designing photographic tone curves and colour recipes, comparing demosaicing/texture, and preparing scientific camera calibration.

## 1. Launch PureRAW Lab

Double-click **`Launch-PureRAW-Lab.bat`** in the PureRAW repository root.

- Runs strictly on **`http://127.0.0.1:8501`** (localhost only).
- Works completely offline after initial dependency installation.
- Telemetry is disabled.

## 2. Import Your First Bayer DNG

1. Copy a `.dng` file (and optional companion `.json` sidecar) from your iPhone (**Files → On My iPhone → PureRAW → Captures**) or Android Open Camera onto your Windows PC.
2. In the left sidebar under **1. RAW Source**, click **Browse files** and select your `.dng`.
   - PureRAW Lab copies it read-only into `lab/workspace/originals/` (excluded from Git automatically).
   - **Your original DNG is never modified or overwritten.**
3. Open **Tab 1 — RAW Inspector** to inspect:
   - Camera make/model, lens model, RAW mosaic dimensions, and Bayer CFA pattern (e.g. `RGGB`).
   - Black levels, white levels, container bit depth (distinct from optical sensor precision), and per-channel sensor clipping.
   - Camera WB multipliers, `ColorMatrix1/2`, `AsShotNeutral`, and SHA-256 checksum.

## 3. Adjust a Photographic Tone Curve

1. Open **Tab 3 — Tone Lab**.
2. Adjust **Black point**, **Shadows**, **Midtone contrast**, **Highlight compression**, **Highlight shoulder knee**, and **Photographic S-curve**.
3. Watch the live **Tone Curve** plot on the left: PureRAW Lab uses a mathematically monotonic PCHIP spline + analytical `C¹` highlight shoulder, preventing tonal inversion and harsh highlight clipping.
4. Enable **Overlay highlight (red) & shadow (blue) clipping** to verify where clipping occurs.

## 4. Explore Colour & Compare Texture at 100%

- **Tab 2 — Colour Lab:** Experiment with linear EV exposure, relative temperature/tint shift, RGB gains, an editable 3×3 creative colour matrix, vibrance, saturation, and 6-band selective HSL.
- **Tab 4 — Texture Lab:** Switch between LibRaw demosaicing algorithms (`AHD`, `DCB`, `DHT`, `PPG`, `VNG`, `LINEAR`), adjust minimal luminance sharpening, bilateral luminance NR, chroma-only NR, or deterministic seeded grain, and inspect the synchronized **100% native pixel crop** side by side.
- **Tab 5 — Comparison:** Compare Reference vs Experimental, load an iPhone/PureRAW JPEG reference, or run a **Blind Randomized A/B** evaluation and save your human preference notes to `lab/workspace/notes/`.

## 5. Export a Recipe & Full-Resolution Image

1. Open **Tab 7 — Recipes & Export**.
2. Give your recipe a clear name and description, then click **Save Recipe JSON to workspace/recipes/**.
3. Choose **sRGB JPEG (quality 95)**, **16-bit sRGB TIFF**, or **sRGB PNG** and click **Render & Export Full Resolution**.
4. Both the colour-managed image (with embedded sRGB ICC profile and `Orientation=1`) and a matching `.diagnostics.json` report (recording source SHA-256, decoder version, timings, and full recipe) are written to `lab/workspace/outputs/`.
