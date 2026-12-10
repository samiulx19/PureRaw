# PureRAW V0.4

PureRAW is a local Bayer RAW still camera and custom RAW-to-JPEG imaging instrument for iPhone. The initial acceptance device is an iPhone 12 Pro running iOS 16 or later (tested on iOS 27.0.1). Every exposure captures genuine Bayer RAW DNG from the selected physical rear camera—never Apple ProRAW, Apple JPEG, or HEIC.

## Features (V0.4)

- **Minimalist camera interface:** Maximized 4:3 viewfinder, circular physical focal-length lens selectors (`13mm`, `26mm`, `52mm`), compact top toolbar (format, self-timer, grid, histogram, settings, non-blocking `Developing` indicator), and one-handed bottom capture deck.
- **AUTO & MANUAL modes:** Instant mode switching with automatic seeding from live exposure telemetry. Manual mode exposes tactile horizontal adjustment dials for **ISO**, **TIME** (with photographic shutter stops), **FOCUS** (plus one-tap **AF** and tap-to-focus without changing manual exposure), and **WB**.
- **Everyday usability:** Persistent settings across launches (clamped to active lens limits), self-timer (`Off`, `3s`, `5s`, `10s`) with countdown & cancellation, long-press **AE/AF lock**, subtle capture feedback & optional haptics, quick colour profile menu, and full-screen **last-capture review** with pinch-to-zoom, panning, metadata, and original-byte export.
- **Capture formats:** `RAW` (original Bayer DNG), `JPEG` (developed from Bayer DNG via PureRAW Imaging Engine 1.0), and `RAW+JPEG` from the same exposure. Original DNGs are retained as recovery files if JPEG rendering fails.
- **PureRAW Imaging Engine 1.0 (frozen in V0.4):** Uses `CIRAWFilter` with an explicit pre-RAW-9 decoder policy (avoiding iOS 27's CoreML RAW 9 decoder), `kCGColorSpaceExtendedLinearSRGB` (`RGBAh`) working space, custom photographic tone curve, experimental uncalibrated profiles (`Authentic`, `Neutral`, `Monochrome`), tunable versioned recipes, and lightweight **Import DNG & Render JPEG** testing.
- **Organized 5-section Settings:** Capture, Display, Processing, Diagnostics, and About.

## Build from a Windows workstation

GitHub Actions performs all Swift tests and iOS `arm64` compilation on `macos-15`.

1. Push changes to `milestone/v0.4` (or `main`), or run **Actions → PureRAW unsigned iOS build → Run workflow**.
2. The workflow runs `swift test`, validates `Config/Info.plist`, generates `PureRAW.xcodeproj` via XcodeGen, compiles `PureRAW` in Release (`iphoneos`, `arm64`, unsigned), and verifies the packaged IPA via `scripts/package-ipa.sh`.
3. Download **PureRAW-V0.4-unsigned-arm64** under **Artifacts**, extract `PureRAW-V0.4-unsigned.ipa`, and verify its SHA-256:

```powershell
Get-FileHash .\PureRAW-V0.4-unsigned.ipa -Algorithm SHA256
```

## Install on iPhone using Sideloadly for Windows

1. Connect your unlocked iPhone over USB and drag `PureRAW-V0.4-unsigned.ipa` into [Sideloadly](https://sideloadly.io/).
2. Keep the bundle identifier unchanged (`org.pureraw.camera`) to preserve Sideloadly signing and on-device captures.
3. Enable **Developer Mode** and trust your developer profile in iOS Settings if prompted.

## File layout

In **Files → Browse → On My iPhone → PureRAW**:

```text
Captures/
  <capture UUID>/
    <capture UUID>.dng   (RAW / RAW+JPEG / recovery)
    <capture UUID>.jpg   (JPEG / RAW+JPEG)
    <capture UUID>.json  (optional diagnostics sidecar, schemaVersion 3)
Rendered/
  <stem>-<id>/
    <stem>-<id>.jpg      (imported DNG render)
    <stem>-<id>.json     (optional render diagnostics)
Reports/
  capabilities-<report UUID>.json
```

## Physical-device verification

Record device model, OS version, commit SHA, Actions run, and tested lenses. Verify:
- **Responsiveness & controls:** Smooth tactile horizontal dials (ISO, shutter, focus, WB, EV) with no snap-back, clean Auto/Manual switching, one-tap AF in Manual, and long-press AE/AF lock.
- **Capture & formats:** Genuine Bayer DNG (`exiftool` CFA tags), custom JPEG rendering (`decoderVersion < 9`), RAW+JPEG paired output, Files/Photos/Both destinations, and self-timer countdown/cancellation.
- **Review & persistence:** Full-screen last-capture zoom/pan/export, embedded RAW preview labeling, and settings persistence across relaunch.

See [AGENTS.md](AGENTS.md) for queue ownership and capture invariants, and [HANDOFF.md](HANDOFF.md) for current milestone status.
