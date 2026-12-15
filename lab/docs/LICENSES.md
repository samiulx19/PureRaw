# PureRAW Lab — Dependency Licensing Notes

All packages are open-source and installed into the project-local `lab/.venv` virtual environment:

| Package | License | Role |
| --- | --- | --- |
| `rawpy` | MIT (bundles LibRaw: LGPL-2.1 / CDDL-1.0) | Reference Bayer DNG/RAW decoding & metadata inspection |
| `numpy` | BSD-3-Clause | Vectorized float32 image mathematics |
| `scipy` | BSD-3-Clause | PCHIP monotonic tone splines & least-squares CCM fitting |
| `colour-science` | BSD-3-Clause | CIE Lab conversions & CIEDE2000 colour difference metrics |
| `opencv-python-headless` | Apache-2.0 | Area downsampling, bilateral NR, luminance Gaussian blur |
| `Pillow` | MIT-CMU | Colour-managed sRGB JPEG/PNG encoding & ICC profiles |
| `tifffile` | BSD-3-Clause | Direct TIFF/DNG tag reading & 16-bit ICC-tagged TIFF export |
| `pillow-heif` | BSD-3-Clause (bundles libheif: LGPL-3.0) | Optional HEIC reference image decoding |
| `streamlit` | Apache-2.0 | Localhost-only interactive laboratory UI (telemetry disabled) |
| `matplotlib` | PSF-based | Tone curve and RGB/luminance histogram plotting |
| `pytest` | MIT | Deterministic automated testing |

**LGPL Note:** `rawpy` bundles LibRaw (LGPL-2.1/CDDL) and `pillow-heif` bundles libheif (LGPL-3.0) as dynamically/separately installed Python packages in the local research tool (`lab/`), completely separate from the PureRAW iOS app.
