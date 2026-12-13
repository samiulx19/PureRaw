# PureRAW 0.6.1 · iPhone 12 Pro field check

## Before installing

1. Recover any remaining six original examples and finish T01–T07 on 0.6.0 (9) if possible. Copy the original capture folders to the PC first. Keep missing shots marked missing. Do not remove the app to start testing.
2. Keep build 9 and build 10 evidence apart. Use the same established Sideloadly process for `PureRAW-V0.6.1-Phase2A-unsigned.ipa`. The app identifier is unchanged, so installing can replace the earlier installation. Confirm 0.6.1 (10) in Settings.
3. Start cool, unplugged and with free storage. Use Files, RAW+JPEG, JSON logging on, Wide, Documentary, native G3.1, unqualified override off, recipe exposure 0.00 and the luma histogram on. Keep Reduce ISP tone mapping on, display brightness steady and the phone still. Avoid interval shooting.

## Smallest useful set

Use one steady, evenly lit wall with texture and a printed word, then a real daylight scene with a bright sky and shaded subject. Rest the phone on books. Wait for each setting to settle. Take a screenshot just before each important exposure. Keep the original screen captures separate.

| Shot | What to do |
| --- | --- |
| A | With **Collect Phase 2A evidence** off, shoot the wall in Standard Auto at EV 0. Screenshot Performance diagnostics after the queue drains. |
| B | Turn on **Settings → Observation → Collect Phase 2A evidence**. Repeat A in Standard Apple Preview. Open Settings and check that Preview says matched. A rejection is useful evidence too. If needed wait and repeat once. |
| C | Switch to Manual and match B's ISO and shutter. Hold WB fixed. Shoot, then switch only to Exposure-Aware Metal and shoot again. Record the meter and whether the screen looked brighter. |
| D | Outdoors use Standard Apple Preview. Shoot Standard Auto 0, then Balanced RAW 0, same framing. Note any assist badge. On the most useful dark shot, run **Check deterministic replay (4 renders)** before another shutter. Let the queue finish and cool as needed. |
| E | If convenient, capture one noisy indoor Wide Auto shot and one near or above ISO 800. Record the actual route from the packet. Do not enable the override. Do not chase a particular ISO in unsafe lighting. |

For more direct comparison repeat T01–T07 from the original checklist with observation enabled. To examine the bias issue, when assistance is nonzero save before/after screenshots and exposures around one small upward EV drag, then return to Standard and reset EV. Do not change recipe trim to compensate.

## Export

- **One shot** — Settings → Prepare latest evidence ZIP → Share evidence ZIP → Save to Files. Run replay first when needed. Preparing the ZIP again includes any new replay result. Only the latest shot has in-app replay controls.
- **Several shots** — Files → On My iPhone → PureRAW → Diagnostics → Phase2A. Copy complete UUID folders or compress the selected folders in Files. The original capture folders remain separate.
- Keep local copies outside Git under `%USERPROFILE%\Documents\PureRAW-Device-Tests\V061-B10\<date>\`. Use `Packets\<UUID>\` for each unpacked folder, `Screens\` for screenshots, `Off\` for the ordinary uninstrumented capture folders and `notes.txt` for shot order, ID prefixes, device, OS, build, scene, settings, intended top edge, observed brightness and heat. Do not upload photographs or diagnostic archives to GitHub.
- Turn collection off when finished. This setting also resets at process launch. A diagnostic packet keeps its own original even for JPEG-only or Photos-only captures. Deleting a gallery shot does not delete that packet. After verifying your PC copy, manage those extra copies in Files.
- If a photo is missing, an error occurs, the phone heats up, or replay reports a mismatch, stop the run and retain the evidence. Do not repeat until a passing result appears.

## Optional overhead check

Use identical fixed Manual settings, stable lighting and luma histogram on for both conditions. After one warm-up, take an off/on/on/off sequence, allowing the queue to drain after each shot. Repeat the block twice if cool. Screenshot the capture latency, last render, preview FPS, dropped frames, thermal state and packet timings. Note time until ready and failures. Run replay separately after normal captures. The first sequence is a screen for major regressions. Establishing sustained overhead needs more runs.

The ZIP contains sampled ISP video before the Metal preview shader. It cannot show the exact displayed brightness. This is why a screenshot and notes still help. No corrections are active in this build.
