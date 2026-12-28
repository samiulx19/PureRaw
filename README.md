# PureRAW

PureRAW is an experimental, open-source computational photography camera application focused on natural photographic rendering, genuine Bayer RAW capture, manual camera controls, and 100% on-device processing.

All image capture, fusion, color processing, and storage happen locally on the device. PureRAW includes **no cloud uploads, no analytics, no automatic telemetry, no location/GPS tagging, and no generative AI upscaling or skin/texture synthesis**.

- **Android (Active Beta — V0.12.8):** Independent Camera2 + Kotlin/Compose + C++/Vulkan computational RAW camera inside [`Android/`](Android/). See [`BETA_TESTING.md`](BETA_TESTING.md) to test on Android devices.
- **iOS (Frozen Reference — V0.9.0):** Native Swift/AVFoundation/Metal Bayer DNG camera (`App/`, `Core/`, `Tests/`), preserved untouched.

---

## PureRAW Android (V0.12.8 — Experimental Beta)

### Implemented Features

- **Universal Android Camera2 Multi-Camera Discovery & 3-Tier Routing:** Public `cameraIdList` and logical `physicalCameraIds` enumeration (no hardcoded camera IDs, no privileged vendor APIs), 3-tier routing (**Direct Physical**, **Logical-Physical** with hybrid/compact fallbacks, and runtime-verified **Logical-Zoom**), per-sensor calibration isolation (`SensorCalibrationResolver`), and real-time OpenGL ES 3.0 viewfinder with focus peaking, highlight zebras, shadow warning, live Luma/RGB histograms, composition guides, and electronic level.
- **Manual Controls & Sensor-Calibrated White Balance:**
  - Independent **Manual ISO, shutter speed, manual focus / tap-to-focus / AE-AF lock**, and **EV compensation** (including Auto ISO ceiling and minimum shutter constraints).
  - **Sensor-calibrated Manual Kelvin white balance** (`2000 K–10000 K`) derived directly from each physical sensor's Camera2 calibration matrices (`ColorTransform1/2`, `CalibrationTransform1/2`, `ReferenceIlluminant1/2`) with compatible `COLOR_CORRECTION_GAINS`, `COLOR_CORRECTION_TRANSFORM`, explicit DNG `AsShotNeutral` serialization, and native Camera2 AWB scene presets.
- **RAW Capture & Multi-Frame Computational Fusion:**
  - Single-frame Bayer **RAW/DNG** capture via `DngCreator` and multi-frame **RAW burst fusion** (coarse-to-fine alignment, local motion rejection, 16×16 FFT Wiener merge) with **adaptive capture planning** (Auto Adaptive burst, Forced HDR, Single Frame, and optional manual burst frame count).
  - **Mixed-exposure HDR** capture with `-2 EV` short highlight-rescue brackets and scene-linear **16-bit Computational Linear DNG (`fused.dng`)** export alongside original sensor DNG and JPEG.
  - **Zero Shutter Lag (ZSL)** bounded pre-shutter RAW ring buffering where supported by the device's Camera2 HAL, with automatic fallback to fast post-shutter bursts.
- **Photographic Rendering (`G7 Natural` & `G6`):**
  - Experimental **G7 Natural** scene-adaptive photographic pipeline (per-sensor DNG calibration self-consistency audit, noise-aware scene/subject exposure placement, grounded black-floor local tone mapping, dual-estimator illuminant adaptation bypassed during manual WB, OpenDRT-inspired display transform) plus preserved **G6 Natural/Classic** and legacy 33³ tetrahedral LUT profiles.
  - **Native C++17 & Vulkan Compute Engine:** Hardware-accelerated Vulkan compute backend for burst alignment, FFT fusion, chroma denoising, and G7/G6 rendering with automatic CPU fallback and verified CPU/Vulkan numerical parity.
- **Built-In Library & Voluntary Export:**
  - Asynchronous, crash-recoverable processing queue with provisional thumbnails, full-screen review, offline re-development from fused or single-frame DNGs, privacy-verified JPEG/DNG/Flat-DNG export, and strictly **voluntary** standalone Camera Compatibility Report JSON (works with zero photos) and diagnostic ZIP exports (no automatic uploads).

### Known Limitations & Device Compatibility

- **Experimental Android Beta:** PureRAW Android is an early, debug-signed beta intended for technical evaluation, not a finished consumer replacement or universal camera.
- **Primary Qualification Device:** Active development and hardware testing have focused primarily on the **OPPO Find X8 Pro Global** (MediaTek Dimensity 9400 / Immortalis-G925, public `15 mm`, `23 mm`, and `73 mm` Camera2 routes).
- **Other OEMs Unverified:** **Xiaomi, Samsung, Google Pixel, OnePlus, Sony, and other Android devices are currently unverified.** Behavior depends heavily on each OEM's public Camera2 `RAW_SENSOR`, `MANUAL_SENSOR`, `SYNC_MAX_LATENCY`, lens shading map, and `TRANSFORM_MATRIX` implementation.
- **Restricted Physical Lenses:** Some smartphones restrict auxiliary telephoto or ultrawide cameras from third-party Camera2 applications; PureRAW only accesses publicly advertised Camera2 camera IDs.
- **Active Development Areas:** High-ISO noise/detail balance, indoor Auto-WB under mixed non-Planckian LED/fluorescent lighting, adaptive HDR triggering across diverse lighting conditions, and cross-OEM Camera2 compatibility remain under active development. Do not expect universal Android compatibility or parity with dedicated cameras across all scenes.

---

## Building PureRAW Android

### Requirements

- **JDK 21 / 25** (e.g., Android Studio JBR)
- **Android SDK 36**, **Build-Tools 36.0.0**, **NDK 28.2.13676358**, **CMake 3.22.1** (with Ninja)
- **Gradle 9.3.1** (via included `./gradlew` / `gradlew.bat` wrapper; AGP 9.1.1)
- Target ABI: `arm64-v8a` (`minSdk 29`, `targetSdk 36`, 16 KiB native ELF/APK page alignment)

### Build & Test Commands

```bash
cd Android
# Linux / macOS
./gradlew assembleBeta assembleDebug testDebugUnitTest

# Windows PowerShell
.\gradlew.bat assembleBeta assembleDebug testDebugUnitTest
```

The standalone ARM64 APKs (signed with v1 + v2 + v3 schemes) are written to:
- Non-debuggable beta APK: `Android/app/build/outputs/apk/beta/app-beta.apk`
- Debug APK: `Android/app/build/outputs/apk/debug/app-debug.apk`

For optional host C++ native checks (using LLVM-MinGW `clang++` and Python 3.12 with `Android/requirements.txt`), see [`Android/README.md`](Android/README.md).

---

## Beta Testing

See **[`BETA_TESTING.md`](BETA_TESTING.md)** for debug APK installation steps, suggested test cases, and mandatory privacy guidance before sharing any voluntary diagnostic reports on GitHub.

---

## PureRAW iOS (Frozen V0.9.0 Reference)

The top-level `App/`, `Core/`, `Tests/`, `Config/`, `project.yml`, and `.github/workflows/ios.yml` directories contain the frozen PureRAW iOS V0.9.0 Swift/AVFoundation/Metal Bayer RAW camera (`org.pureraw.camera`, iOS 16+, GitHub Actions macOS build). Historical iOS release tags (`v0.1` through `v0.9.0`) remain untouched.

---

## License & Third-Party Attributions

PureRAW is licensed under the **Apache License 2.0** — see [`LICENSE`](LICENSE).

Key dependencies and vendored components in `Android/`:

- **AndroidX / Jetpack Compose / Material 3 / ExifInterface** — Apache License 2.0
- **Khronos Vulkan Headers (`Android/native/vendor/vulkan/`, `vk_video/`)** — Apache License 2.0 / MIT
- **`stb_image_write.h` (`Android/native/vendor/stb_image_write.h`)** — Public Domain / MIT (Sean Barrett)
- **Algorithmic References:** Public computational photography literature including HDR+ burst alignment/merging, Handheld Multi-Frame Super-Resolution, Kang et al. (2002) Planckian locus approximation, Bradford chromatic adaptation, Oklab perceptual color space (Björn Ottosson), and OpenDRT-inspired display rendering principles. All implementations inside `Android/native/` and `Android/app/` are original clean-room code.
