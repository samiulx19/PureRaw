# PureRAW 0.9.2 field build

For the first comparison, choose **RAW+JPEG**, **Files** or **Both**, **G5 Street**, **Metal** and **Standard Auto**. Start with zero user bias and zero profile trim. Keep the same decoding path and texture mode for all comparisons. Fresh defaults are RAW+JPEG and Street. Existing stored settings take precedence.

Hold **JPEG** in the viewfinder after development to see a downscaled copy of the last finished JPEG. Release to return to video. This proof stays in memory. Photos-only saving still sends the photograph to Photos. With JSON logging on, the gallery can link to a Photos-only shot's sidecar in Reports.

## Rendering

- Street uses the G5 Metal path and the Authentic texture plan. The three G5A and three G4 assets are unchanged. Run `python research/field-v092/street.py` with the Lab dependencies to verify the table. Pass `--write` to rebake it. Update both hash locks after an intentional change.
- The point transform uses linear Rec.2020 D65, a monotone luminance spline, hue-dependent Oklab chroma, density and hue adjustments, and soft gamut compression toward neutral at the target luminance. The 33³ table stores linear sRGB on a logarithmic input grid. Metal applies bounded local detail before tetrahedral interpolation.
- For Street DNGs with baseline above +0.20 EV, measure mean decoded linear luminance before texture. When the mean exceeds 0.24, subtract the smallest of 1.10 EV, the baseline excess over 0.20 EV and 0.76 times log₂(mean / 0.24). Apply the user trim once. This is an experimental rendering choice. It can darken intentionally bright scenes. It does not change capture settings or the DNG.
- Video has no DNG baseline. The viewfinder uses the same profile and qualification policy with live ISO. The still uses delivered ISO. The ISP, white balance, texture processing and DNG exposure correction can cause differences. At a qualification boundary the delivered frame can still switch engines.
- Balanced RAW and Highlight Priority now test the size of a requested change before smoothing. Small persistent bright areas have a bounded influence. Recovery can release the last 0.1 EV. Standard Auto and manual metering are unchanged.

## Physical checks still needed

Record device model, iOS version, commit, physical lens, ISO, exposure time and settings. Keep the original DNG, JPEG and JSON together. Use fixed framing for the comparisons.

1. Compare Street with G4 Authentic and G5A Authentic from one original in the offline gallery. Inspect skin in shade, foliage, red signage, textured white walls, dark fabric and bright sky. Check for colour clipping, hue shifts, blocked shadows and lost texture.
2. With JSON logging enabled, take three stationary shots per lens. Check `metalFrameAgeMS`, `metalFrameRejection`, `metalPreview.effectiveEngine`, `jpegMinusPreviewEV`, `decodedMinusVideoSampleEV` and `deliveredMinusPreviewExposureEV`. Reject mismatched routes and moving scenes when estimating a systematic offset. A stale frame never populates the paired EV fields.
3. Repeat indoors with a positive DNG baseline. Compare `streetMeterLinearY`, `streetTrimEV` and the saved result. Measure shutter latency, render time, preview frame rate and peak memory on the phone.
4. In Balanced RAW and Highlight Priority, pan from a bright window to an evenly lit wall. Verify recovery to the user's requested bias. Check AE lock, manual mode, another physical lens, the ISO 800 boundary and a return to Standard Auto.
