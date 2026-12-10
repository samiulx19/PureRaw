# Working on PureRAW

## Milestone and project layout

V0.1 targets portrait, single-shot Bayer DNG capture on physical rear iPhone cameras. The initial acceptance device is an iPhone 12 Pro. The deployment floor is iOS 16.

| Path | Responsibility |
| --- | --- |
| `App/PureRAWApp.swift`, `App/UI/` | SwiftUI lifecycle, preview layer, permission actions, lens selection, diagnostics and system sharing. UI reads snapshots from the controller. |
| `App/Camera/CameraController.swift` | Authorization, discovery, session graph, interruption handling, lens transactions and single-shot orchestration. |
| `App/Camera/CapabilityReader.swift` | Runtime still eligibility and the temporary video-output probe. |
| `App/Camera/RAWPhotoDelegate.swift` | Validate the delivered buffer, obtain AVFoundation’s file bytes, extract documented metadata and wait for terminal capture status. |
| `Core/Reports.swift`, `Core/CaptureStore.swift` | Foundation value types, format-selection policy and local file persistence. Compiled directly into the app and tested as a host Swift package. |
| `Tests/` | Deterministic checks of filtering, numeric format serialization, opaque file bytes, rollback and report coverage. Test fixtures are synthetic. |
| `project.yml`, `Config/Info.plist` | XcodeGen project and iPhone application configuration. |
| `.github/workflows/ios.yml`, `scripts/package-ipa.sh` | macOS tests, unsigned device build, IPA verification and artifact upload. |

## Camera and storage invariants

- Discover rear Ultra Wide, Wide and Telephoto devices through public AVFoundation APIs. Exclude virtual devices. Use the selected physical input at its native zoom.
- Keep graph mutation, start/stop, lens selection and the in-flight delegate on the serial session queue. Pair each `beginConfiguration` with a commit. Restore the preceding input if a lens switch is rejected. Publish value snapshots on the main queue.
- Make a fresh settings object and retain a delegate for each request. Gate overlapping shutters and lens switches. Handle processing and terminal errors independently. Serialize data extraction and persistence on the file queue.
- Require a connected photo output, DNG container compatibility and `isBayerRAWPixelFormat` on the selected format. Recheck support when taking a photo, and check the delivered buffer’s type and request ID. Never compensate for a missing format with a processed image, Apple ProRAW or another lens.
- Save `fileDataRepresentation()` verbatim. Stage the DNG and metadata on the app’s data volume and publish the pair together. Use unique names, preserve originals, and surface failures. Keep the directory layout documented in the README.
- Record pixel codes as unsigned integers. Add a FourCC only when all four bytes are printable. Distinguish visited measurements, empty format lists and unavailable probes. Preserve absence for optional capture metadata.
- A future processing engine can consume the saved DNG URL and sidecar after a successful save. Put any derived files in a separate destination. Keep processing dependencies and pixel transforms out of the acquisition path.

## Coding standards and constraints

Use Swift, SwiftUI, Foundation and public Apple media APIs. Prefer small value types and explicit units in exported fields. Keep permission prompts tied to user actions. Keep the app local with no AI processing, network clients, analytics, paid dependencies, background capture or private APIs. V0.1 does not include manual exposure controls, custom colour rendering or continuous RAW video.

Use `main` as the default branch. Edit the XcodeGen spec and Swift sources. Leave generated Xcode projects, DerivedData, signing material and built IPAs out of Git. Keep all compilation in GitHub Actions on a standard macOS runner. Personal signing happens after artifact download.

## Verification

Use the host package tests to verify behavior that can be asserted without AVFoundation hardware. For build changes, inspect the actual unsigned IPA from the Actions run. Follow the README’s acceptance table for physical behavior. Record device model, OS, commit, lens and exported evidence for each tested configuration. Report source checks, successful compilation and physical observations separately. Never infer continuous RAW video feasibility from advertised video formats.
