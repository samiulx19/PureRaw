# PureRAW V0.1

PureRAW is a local Bayer RAW still camera for iPhone. The first hardware target is the iPhone 12 Pro running iOS 16 or later. The portrait viewfinder uses a physical rear camera. Each successful shutter request saves AVFoundation’s original DNG bytes and a matching JSON sidecar in Files.

## Verification status at handoff

| Evidence | Status |
| --- | --- |
| Windows source checks | Swift syntax parsed. XcodeGen and workflow YAML, target paths, property list, icon and packaging shell syntax checked. |
| macOS unit tests and iOS compilation | Awaiting the first GitHub Actions run. The source delivery contains no compiled IPA. |
| Physical-device acceptance | Pending. Bayer support, preview, lens switching, file delivery and installation need testing on an actual handset. |

## Build from a Windows workstation

GitHub Actions performs all compilation. The repository root must contain `project.yml` and `.github/workflows/ios.yml` side by side with the `App` and `Core` directories. If using the source ZIP, extract it and open the inner `PureRAW` directory. When importing it into a repository, include the hidden `.github` directory.

1. When ready to publish the source, place these files at the root of your GitHub repository on `main` and enable Actions. The workflow runs on pushes and pull requests targeting `main`. Once it exists on the default branch, you can also select **Actions → PureRAW unsigned iOS build → Run workflow**.
2. Open the workflow run. The standard `macos-15` job prints its Xcode, SDK, Swift and XcodeGen versions, tests the Foundation core with `swift test`, and generates the project with `xcodegen generate --spec project.yml`. The Xcode project is generated afresh for each build. [XcodeGen](https://github.com/yonaskolb/XcodeGen) · [GitHub runner images](https://github.com/actions/runner-images)
3. The job builds the `PureRAW` scheme in Release with `iphoneos`, `generic/platform=iOS`, `ARCHS=arm64` and signing disabled. The packaging script creates `Payload/PureRAW.app`, reopens the IPA, and checks the executable, device platform, architecture, signature and provisioning state.
4. After a successful run, download **PureRAW-V0.1-unsigned-arm64** under **Artifacts**. Extract the outer ZIP to obtain `PureRAW-V0.1-unsigned.ipa`. Compare its SHA-256 to the run summary using PowerShell.

```powershell
Get-FileHash .\PureRAW-V0.1-unsigned.ipa -Algorithm SHA256
```

The job needs repository read access and GitHub’s artifact service. Signing keys, provisioning profiles and Apple accounts belong outside CI. A green run establishes that the core tests passed and that the packaged app compiled for iPhone. Camera acceptance requires the checks below.

## Install the IPA from Windows

An iPhone requires a personally signed and provisioned copy. AltServer for Windows can sign the IPA during installation using a free Apple Account.

1. Set up AltServer on Windows using its prerequisites for Apple device support. Connect the unlocked iPhone over USB and trust the computer. [AltServer Windows setup](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows)
2. With AltServer running, hold **Shift** as you click its notification-area icon. Choose **Sideload .ipa…**, select your iPhone and the extracted `PureRAW-V0.1-unsigned.ipa`, and follow the Apple Account signing prompts. [AltServer direct IPA installation](https://faq.altstore.io/release-notes/altserver)
3. On iOS 16 or later, enable **Settings → Privacy & Security → Developer Mode** and confirm the restart if prompted. If iOS asks for developer trust, open **Settings → General → VPN & Device Management** and trust your own developer profile. Launch PureRAW and tap **Allow Camera**. [Device setup and trust](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows)
4. Development provisioning expires. Free-account installs normally need refreshing after seven days. Keep the same account and app identifier for refreshes, and copy important captures out of Files before deleting the app. [AltStore signing and refresh](https://faq.altstore.io/altstore-classic/your-altstore)

## Use the camera

Select **Ultra Wide**, **Wide** or **Telephoto** from the lenses the device actually exposes. Wide is the initial selection when available. ISO and exposure ranges describe the lens’s active still configuration. Exposure remains automatic. The preview preserves its aspect ratio and can show black margins.

Tap the shutter when it is enabled. The app reads the current photo output’s RAW formats, applies Apple’s Bayer classifier, and intersects the result with the formats supported by the DNG container. It checks again at shutter time. An unsupported lens can still provide a preview and a capability report. Apple ProRAW stays disabled and the capture request has no processed companion. [Apple RAW capture](https://developer.apple.com/documentation/avfoundation/capturing-photos-in-raw-and-apple-proraw-formats)

A delivered photo must match the request ID, report RAW, and carry a Bayer pixel buffer matching the requested format. After the terminal callback succeeds, the app publishes the DNG and sidecar together. A capture or write failure produces an on-screen error.

### Find and export files

In **Files → Browse → On My iPhone → PureRAW**, open the following folders.

```text
Captures/
  <capture UUID>/
    <capture UUID>.dng
    <capture UUID>.json
Reports/
  capabilities-<report UUID>.json
```

**Camera details** has share buttons for the latest capture in the current launch. Earlier captures remain accessible in Files. To export a capability report, visit each lens you want to measure, open **Camera details**, then tap **Save capabilities JSON**. The share button opens the system share sheet when you choose it.

| JSON record | Contents |
| --- | --- |
| Capture sidecar | Schema version, capture UUID, request ID, request time, capture-clock seconds when available, lens, delivered pixel code, RAW dimensions and byte count. ISO ratings, exposure seconds, f-number, focal length and orientation are copied from delivered image metadata when present. |
| Capability report | Schema version, export time, app and OS version, discovered lenses, selected lens and latest measurement per visited lens. Each measurement includes its time, active format, ISO and exposure limits, advertised RAW formats and Bayer/DNG candidates. |
| Video probe within a measurement | Probe configuration dimensions and media subtype, advertised video pixel codes with FourCCs where printable, or a reason the probe was unavailable. |

Wall-clock dates use ISO 8601. Capture-clock seconds use AVFoundation’s timebase. Absent optional EXIF fields mean the camera did not provide a usable value. Lens IDs are local discovery indices within the launch. Match reports and sidecars using lens name and device type across launches.

The video probe briefly attaches an `AVCaptureVideoDataOutput`, inspects its connected configuration and removes it before reading still-photo capabilities. This inventory can inform future experiments. A recording experiment would also need to measure delivered frames, sustained rate, storage throughput and thermal behavior. [Apple video output pixel formats](https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput/availablevideopixelformattypes)

## Privacy and scope

Camera access is the app’s only permission request. Preview, capture and persistence run on device. Capture and report directories are marked for exclusion from device backups. Files and the system share sheet let the owner explicitly move copies. The app has no network client, account, telemetry, location acquisition or third-party runtime dependency. V0.1 covers still acquisition and diagnostics. Custom colour processing and continuous RAW video are deferred.

## Acceptance on an iPhone 12 Pro

Record the commit, Actions run, iOS version, device model and lens for each result. Keep the capability JSON, sidecar and an original test DNG together. The following are expected behaviors to verify.

| Check | Procedure and acceptance criterion |
| --- | --- |
| Permission | On first launch, deny the request. Check the Settings action and disabled shutter. Grant access in Settings and return. A restricted device should explain the restriction. |
| Preview and lenses | Move the camera and switch through each discovered lens. Check live motion, portrait orientation and framing. Cover one physical lens at a time to confirm routing. Read ISO and exposure limits after each switch. |
| Unsupported format | For a lens with an empty Bayer/DNG list, verify that the shutter stays disabled and no file appears. If every tested lens supports Bayer DNG, record this case as untested on hardware. |
| RAW capture | On each eligible lens, take a photo. Confirm one UUID directory with a DNG and matching JSON. Compare file length with `byteCount` and RAW dimensions with the full-size image. Inspect the mosaic tags using the command below. |
| Capture lifecycle | Tap the shutter rapidly, switch lenses, lock/unlock and background/foreground the app. Verify paired files, lens identity and recovery after a camera interruption. A failed write must show an error without publishing a partial pair. |
| Export and persistence | Save capabilities after visiting the lenses. Parse both JSON files, compare each lens’s ranges and pixel codes, share a copy, then relaunch and find the original pair in Files. |

For an independent file check on Windows, run ExifTool against a real capture. Look for a DNG version and the full-size RAW image directory with CFA photometric interpretation and a repeating Bayer pattern. An embedded preview can have its own photometric interpretation. [ExifTool EXIF and DNG tags](https://exiftool.org/TagNames/EXIF.html)

```powershell
exiftool -a -G1 -s -DNGVersion -PhotometricInterpretation -CFARepeatPatternDim -CFAPattern2 -ImageWidth -ImageHeight -ISO -ExposureTime .\capture.dng
Get-Content .\capture.json -Raw | ConvertFrom-Json
```

## Troubleshooting

- **Shutter is disabled.** Check the permission or session message. With a live preview, inspect the selected lens’s Bayer/DNG list under Camera details. Another physical lens can advertise different capabilities.
- **No physical rear camera found.** Use an iPhone for capture acceptance. A simulator cannot establish rear-lens RAW support.
- **Capture or save failed.** Read the displayed system error, check available space, then retry. Previously saved files remain in Files.
- **Missing IPA artifact.** Open the first failing workflow step. Tests, device compilation, packaging and upload must all succeed. Verify that `project.yml` and the workflow are at the repository root and the workflow is enabled.
- **iOS refuses to open the installed app.** Check personal signing, profile trust, Developer Mode and provisioning expiry.

See [AGENTS.md](AGENTS.md) for queue ownership, capture invariants and the future processing boundary.
