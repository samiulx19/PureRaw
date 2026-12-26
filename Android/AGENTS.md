# PureRAW Android

This directory is the entire Android project. Run project commands here and keep Android changes, scripts, assets, fixtures, documentation, build products and local tooling inside it.

## Frozen iOS project

Never modify the iOS project during Android development. Treat everything outside this directory in the repository as read-only, including the root project files, source, assets, dependencies, documentation, workflows, research, lab, test archives and builds. Only explicit authorization for iOS development permits changes there. Do not run generators, cleaners, formatters or builds against the parent project.

Copy any necessary reference material into this directory as independent files. Never use links, imports, build inputs, test paths or fallback searches that reach into the parent project. Android must still build and test when copied by itself.

## Verification

Follow README.md from this directory. Use the Gradle wrapper and Android's own Python environment. Keep signing material, private samples, tool installations, caches and generated outputs out of Git. Default tests must work without private images. Keep synthetic test resources out of the APK.

Preserve capture originals and the local-only camera workflow. Keep profile input checksums and packaged assets consistent. Report compilation, host tests and physical-device results separately.
