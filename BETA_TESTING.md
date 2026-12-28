# PureRAW Android — Beta Testing & Privacy Guide

Thank you for helping test **PureRAW Android (Experimental Beta)** on real Android hardware. Because Camera2 RAW support varies dramatically across manufacturers and SoCs, structured reports from different phones (Xiaomi, Samsung, Pixel, OnePlus, OPPO, Vivo, Sony, etc.) are especially valuable.

---

## 1. Installing the Experimental Beta APK

1. Download **`PureRAW-0.12.8-arm64-beta.apk`** and **`PureRAW-0.12.8-arm64-beta.apk.sha256`** from the GitHub Pre-Release.
2. *(Recommended)* Verify the SHA-256 checksum before installing:
   - **Windows PowerShell:** `Get-FileHash .\PureRAW-0.12.8-arm64-beta.apk -Algorithm SHA256`
   - **macOS / Linux:** `sha256sum -c PureRAW-0.12.8-arm64-beta.apk.sha256`
3. Transfer the APK to an **ARM64 (`arm64-v8a`) Android 10+ (API 29+)** device.
4. Open the APK file and allow **Install unknown apps** for your browser or file manager if prompted.
   - This is a **non-debuggable experimental beta APK** (`org.pureraw.camera`, signed with APK Signature Schemes v1 + v2 + v3 using the existing development signing key). Android Play Protect may still warn about an unrecognized developer — this is expected for sideloaded betas.
   - Upgrading over an earlier PureRAW Android build (`0.12.7` or earlier) preserves your local PureRAW Library and settings.

---

## 2. What to Test

Please test with **non-sensitive everyday scenes** (e.g., an outdoor street, trees, a neutral gray/white object, a desk mug, or a brightly lit window):

1. **Lens Discovery & Switching:**
   - Note which rear lenses appear on the lens bar (`15mm`, `23mm`, `73mm`, etc.) and whether any switch fails, stalls, or produces a black preview.
   - Check **Settings → Developer Diagnostics → Lens routes** to see which routing strategy (**Direct**, **Logical-Physical**, or **Logical-Zoom**) and RAW stream each lens uses.
   - If any auxiliary rear lens is missing or preview-only, open **Settings → Developer → Export Camera Compatibility Report (JSON)** (works with zero photos taken) and attach the JSON file to your feedback report.
2. **Auto Mode & Computational Capture:**
   - Take captures in **Auto** mode (both **Adaptive** and **Single Frame**) across daylight and indoor lighting.
   - Check viewfinder responsiveness, shutter latency, background queue completion, and saved JPEG quality.
3. **Manual Mode & Manual White Balance (Kelvin):**
   - Switch to **MANUAL** mode and verify ISO, shutter speed, manual focus / tap-to-focus, and the **WB Kelvin slider**.
   - Test **Auto → Manual WB**, **3200 K**, **5500 K**, **8500 K**, **WB presets** (e.g., Daylight / Fluorescent / Incandescent), and returning to **AWB**.
   - Confirm that the live preview and saved JPEG match in white balance direction without extreme green/cyan casts or channel collapse.
4. **RAW / DNG & JPEG Output:**
   - Open captured shots in the built-in **Library / Review** screen.
   - Test **RAW+JPEG** and **Fused DNG+JPEG** formats, **Develop** from Review, and orientation in both portrait and landscape.
5. **Stability & Crashes:**
   - Test rapid successive captures, switching lenses while a previous capture processes, and backgrounding/returning to the app.

---

## 3. How to Report Feedback

When opening a GitHub Issue, please include:

- **Device model & region** (e.g., *Xiaomi 15 Global*, *Samsung Galaxy S24 Ultra*, *OPPO Find X8 Pro*)
- **SoC & Android / OEM OS version** (e.g., *Snapdragon 8 Elite, Android 15 / HyperOS 2*)
- **PureRAW build version** (shown in Settings, e.g., `0.12.8`)
- **Accessible Camera2 lenses** reported by the app (and any lens that failed or showed preview-only)
- **Exact steps to reproduce** any crash, hang, color/WB anomaly, or capture failure, plus whether **Vulkan GPU** or **CPU** backend was used (shown in Settings → Developer diagnostics).

---

## 4. Privacy Warning — Read Before Sharing Any Export

- **All diagnostic sharing is strictly voluntary.** PureRAW has **no `INTERNET` permission** and **never** uploads photos, logs, telemetry, or device data automatically.
- **Diagnostic ZIPs exported from selected captures CAN INCLUDE ORIGINAL FULL-RESOLUTION JPEGS AND RAW DNG SENSOR FILES** (`capture.dng`, `fused.dng`, `PureRAW.jpg`), along with capture timestamps and camera metadata (`capture.json`, `render.json`, `capabilities.json`).
- **To export device camera capabilities WITHOUT any photos:** use **Settings → Developer → Export Camera Compatibility Report** (exports a small standalone JSON with public/logical/physical camera IDs, RAW/ZSL support, discovered/rejected lenses, and session attempts — **zero photos, zero GPS, zero serial numbers**), or **Settings → Developer Diagnostics → Export diagnostic logs & capabilities (ZIP)** for persistent capture logs too.
- **Never attach personal photos, family portraits, faces, private documents, license plates, home interiors, locations, or personal identifiers** to public GitHub Issues. If you choose to share a sample capture ZIP, shoot a **non-sensitive test scene** (such as a plant, teacup, or neutral wall) specifically for testing and inspect the ZIP contents before uploading.
