# PureRAW Android (`org.pureraw.camera`)

Standalone Android Studio / Gradle project for **PureRAW Android (V0.12.6 — Experimental Beta)**.

For project overview, feature list, known limitations, and license/attributions, see the root [`README.md`](../README.md). For device installation and beta feedback instructions, see [`BETA_TESTING.md`](../BETA_TESTING.md).

## Project Layout

| Path | Responsibility |
| --- | --- |
| `app/src/main/java/org/pureraw/camera/` | Camera2 session/capture lifecycle (`Camera.kt`), discovery (`Survey.kt`), sensor-calibrated manual WB (`ManualWhiteBalance.kt`), ZSL ring buffer & watchdog (`ZslRingBuffer.kt`), asynchronous job queue (`ProcessingQueue.kt`), storage/export (`Storage.kt`, `FlatDng.kt`, `Jpeg.kt`), OpenGL ES 3.0 viewfinder (`GpuViewfinder.kt`), diagnostics (`CaptureDiagnostics.kt`). |
| `app/src/main/java/org/pureraw/camera/ui/` | Jetpack Compose Material 3 camera, gallery, review, quick tools, and settings screens. |
| `native/` | C++17 & Vulkan compute imaging engine (`engine.cpp`, `dng.h`, `color.h`, `burst.h`, `vulkan_burst.h`, `g7_render.h`, `photo_render.h`, `look.h`, `tone.h`, `dng_writer.h`, `fast_jpeg.h`, `super_res.h`, `checks.cpp`) and GLSL compute shaders (`native/shaders/`). |
| `app/src/main/assets/looks/` | Pre-built 33³ tetrahedral LUT tables (`*.g4lut`, `*.g5lut`, `*.g31`) regenerated deterministically from `profile_source/`. |
| `app/src/test/` | JVM & Robolectric unit tests with 100% synthetic fixtures (`bayer.bin`, `synthetic.jpg`, `fast_jpeg_dri.jpg`). |

## Build & Test

Configure `JAVA_HOME` (JDK 21/25) and `ANDROID_HOME` (SDK 36, Build-Tools 36.0.0, NDK 28.2.13676358, CMake 3.22.1). On Windows, `env.ps1` auto-detects Android Studio's JBR and an optional local `.tools/sdk` directory.

```powershell
# Build arm64-v8a debug APK (16 KiB aligned) and run unit tests
.\gradlew.bat assembleDebug testDebugUnitTest
```

Output APK: `app/build/outputs/apk/debug/app-debug.apk`.

### Optional Host C++ Native Suite (Windows)

With LLVM-MinGW `clang++` and a Python 3.12 virtual environment (`pip install -r requirements.txt`):

```powershell
clang++ -std=c++17 -O3 -static -Inative/vendor native/engine.cpp -o out/neutral.exe -lpsapi
clang++ -std=c++17 -O3 -static -Inative/vendor native/checks.cpp -o out/checks.exe
.\out\checks.exe (Get-ChildItem app/src/main/assets/looks -File | ForEach-Object FullName)
.\.venv\Scripts\python.exe -E -s validate.py 0
```

Running `validate.py 0` exercises all 24 synthetic Bayer/exposure/CFA/privacy/truncation checks without requiring any external DNG files.

## Privacy & Local Storage

- All captures remain strictly in app-private storage (`files/captures/`) unless you explicitly enable saving copies to `Pictures/PureRAW` or initiate a manual share/export.
- PureRAW requests **no network permission (`INTERNET` is absent)** and **no location permission**; GPS EXIF tags are never written.
- Private DNGs, JPEGs, diagnostic ZIPs, keystores, and `local.properties` are excluded via `.gitignore`.
