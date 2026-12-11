import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Metal
import UniformTypeIdentifiers
import UIKit

/// Pure highlight-only C¹ shoulder roll-off in linear RGB (identity on [0.0, 0.85], smoothly compresses > 0.85 into [0.85, 1.0)).
/// Preserves CIRAWFilter EDR > 1.0 highlight headroom before sRGB display encoding without altering shadow/midtone exposure.
private final class LinearHighlightShoulderProcessor: CIImageProcessorKernel {
    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void highlight_shoulder(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 px = inTex.read(gid);
        float3 rgb = max(px.rgb, float3(0.0f));
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        const float knee = 0.85f;
        if (peak > knee) {
            float span = 1.0f - knee;
            float u = (peak - knee) / span;
            float mappedPeak = knee + span * (u / (1.0f + u));
            rgb *= (mappedPeak / peak);
        }
        outTex.write(float4(rgb, px.a), gid);
    }
    """

    private static let pipelineCache: (device: MTLDevice, pipeline: MTLComputePipelineState)? = {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "highlight_shoulder"),
              let pso = try? dev.makeComputePipelineState(function: fn) else { return nil }
        return (dev, pso)
    }()

    override class var outputFormat: CIFormat { .RGBAh }
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        guard let input = inputs?.first,
              let inTex = input.metalTexture,
              let outTex = output.metalTexture,
              let cmdBuf = output.metalCommandBuffer,
              let pso = pipelineCache?.pipeline,
              let enc = cmdBuf.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        let w = pso.threadExecutionWidth
        let h = max(1, pso.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadgroups = MTLSize(width: (outTex.width + w - 1) / w,
                                   height: (outTex.height + h - 1) / h,
                                   depth: 1)
        enc.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
        enc.endEncoding()
    }
}

struct RenderedJPEG {
    let data: Data
    let diagnostics: RenderDiagnostics
    let preview: UIImage?
}

// PureRAW Imaging Engine 1.0
// System RAW decoding via CIRAWFilter is an explicitly documented initial dependency;
// PureRAW owns the colour transform, tone curve, texture/grain, and JPEG export pipeline.
final class RawEngine {
    static let workingColorSpaceDescription = "kCGColorSpaceExtendedLinearSRGB (RGBAh)"

    private let workingColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context: CIContext = {
        CIContext(options: [
            .workingColorSpace: workingColorSpace,
            .workingFormat: CIFormat.RGBAh,
            .outputColorSpace: outputColorSpace,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false
        ])
    }()

    func render(dngData: Data, recipe: ProcessingRecipe) throws -> RenderedJPEG {
        let start = ProcessInfo.processInfo.systemUptime
        let clamped = recipe.clamped()

        return try autoreleasepool {
            guard let rawFilter = CIRAWFilter(imageData: dngData, identifierHint: AVFileType.dng.rawValue) else {
                throw CameraFailure("CIRAWFilter could not decode the Bayer DNG data.")
            }

            // Explicitly avoid Apple's RAW 9 CoreML decoder on iOS 27; select highest supported pre-9 decoder.
            let supported = rawFilter.supportedDecoderVersions
            let selectedDecoder: String
            if let chosenRaw = RawDecoderPolicy.selectPreVersion9(from: supported.map(\.rawValue)),
               let match = supported.first(where: { $0.rawValue == chosenRaw }) {
                rawFilter.decoderVersion = match
                selectedDecoder = match.rawValue
            } else {
                selectedDecoder = rawFilter.decoderVersion.rawValue
            }

            // Full native resolution; disable/minimize decoder-level sharpening, local tone mapping, and boost.
            // Qualified on physical iPhone 12 Pro (V0.5.2): extendedDynamicRangeAmount = 1.0 preserves linear highlight
            // headroom above 1.0 (up to ~1.84) instead of hard-clipping at 1.000, with 0.000% negative values.
            rawFilter.isDraftModeEnabled = false
            rawFilter.scaleFactor = 1.0
            rawFilter.boostAmount = 0.0
            rawFilter.boostShadowAmount = 0.0
            rawFilter.localToneMapAmount = 0.0
            rawFilter.sharpnessAmount = 0.0
            rawFilter.moireReductionAmount = 0.0
            rawFilter.extendedDynamicRangeAmount = 1.0
            rawFilter.luminanceNoiseReductionAmount = Float(clamped.noiseReduction * 0.25)
            rawFilter.colorNoiseReductionAmount = Float(0.08 + clamped.noiseReduction * 0.22)
            let appliedEDR = Double(rawFilter.extendedDynamicRangeAmount)
            let appliedBaselineExp = Double(rawFilter.baselineExposure)

            guard var image = rawFilter.outputImage else {
                throw CameraFailure("RAW decoder produced no image.")
            }

            let extent = image.extent.integral
            guard extent.width > 0, extent.height > 0 else {
                throw CameraFailure("RAW decoder produced an empty extent.")
            }

            // 1. Recipe exposure delta in linear space (does not duplicate camera exposure).
            if abs(clamped.exposure) > 0.001 {
                let exp = CIFilter.exposureAdjust()
                exp.inputImage = image
                exp.ev = Float(clamped.exposure)
                if let out = exp.outputImage { image = out }
            }

            // 2. Subtle warmth shift in linear RGB space.
            if abs(clamped.warmth) > 0.001 && !clamped.profile.isMonochrome {
                let w = CGFloat(clamped.warmth)
                let matrix = CIFilter.colorMatrix()
                matrix.inputImage = image
                matrix.rVector = CIVector(x: 1.0 + w * 0.09, y: 0, z: 0, w: 0)
                matrix.gVector = CIVector(x: 0, y: 1.0 + w * 0.01, z: 0, w: 0)
                matrix.bVector = CIVector(x: 0, y: 0, z: 1.0 - w * 0.10, w: 0)
                matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
                matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                if let out = matrix.outputImage { image = out }
            }

            // 3. Profile colour transformation (linear space).
            image = applyProfileColorTransform(to: image, recipe: clamped)

            // 4. Preserve EDR > 1.0 linear highlight headroom smoothly (identity below 0.85) before sRGB tone curve.
            if let rolled = try? LinearHighlightShoulderProcessor.apply(withExtent: extent, inputs: [image], arguments: [:]) {
                image = rolled
            }

            // 5. Photographic tone curve in perceptual sRGB tone space with gentle highlight compression.
            image = applyPhotographicToneCurve(to: image, recipe: clamped)

            // 5. Restrained saturation adjustment (skipped for monochrome).
            if !clamped.profile.isMonochrome && abs(clamped.saturation) > 0.001 {
                let controls = CIFilter.colorControls()
                controls.inputImage = image
                controls.saturation = Float(max(0.0, 1.0 + clamped.saturation))
                controls.contrast = 1.0
                controls.brightness = 0.0
                if let out = controls.outputImage { image = out }
            }

            // 6. Optional controlled luminance sharpening.
            if clamped.sharpness > 0.001 {
                let sharpen = CIFilter.sharpenLuminance()
                sharpen.inputImage = image
                sharpen.sharpness = Float(clamped.sharpness * 0.45)
                sharpen.radius = 1.2
                if let out = sharpen.outputImage { image = out }
            }

            // 7. Optional subtle monochrome photographic grain.
            if clamped.grain > 0.001 {
                image = applySubtleGrain(to: image, extent: extent, amount: clamped.grain)
            }

            image = image.cropped(to: extent)

            guard let cgImage = context.createCGImage(image, from: extent, format: .RGBA8, colorSpace: outputColorSpace) else {
                throw CameraFailure("Could not render final sRGB image.")
            }

            let metadata = buildExportMetadata(from: dngData)
            let jpegData = try encodeJPEG(cgImage: cgImage, metadata: metadata, quality: 0.94)
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - start)
            let diagnostics = RenderDiagnostics(
                decoderVersion: selectedDecoder,
                workingColorSpace: Self.workingColorSpaceDescription,
                renderDurationSeconds: elapsed,
                outputWidth: cgImage.width,
                outputHeight: cgImage.height,
                jpegByteCount: jpegData.count,
                extendedDynamicRangeAmount: appliedEDR,
                baselineExposureEV: appliedBaselineExp,
                recipe: clamped
            )
            let preview = ThumbnailCache.thumbnail(from: jpegData)
            return RenderedJPEG(data: jpegData, diagnostics: diagnostics, preview: preview)
        }
    }

    private func applyProfileColorTransform(to image: CIImage, recipe: ProcessingRecipe) -> CIImage {
        switch recipe.profile {
        case .neutral:
            return image
        case .authentic:
            // Restrained, organic cross-channel balance to tame harsh primaries while keeping skin tones natural.
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = image
            matrix.rVector = CIVector(x: 0.96, y: 0.03, z: 0.01, w: 0)
            matrix.gVector = CIVector(x: 0.02, y: 0.96, z: 0.02, w: 0)
            matrix.bVector = CIVector(x: 0.01, y: 0.04, z: 0.95, w: 0)
            matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            return matrix.outputImage ?? image
        case .monochrome:
            // Controlled panchromatic luminance conversion in linear space.
            let luma = CIVector(x: 0.30, y: 0.59, z: 0.11, w: 0)
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = image
            matrix.rVector = luma
            matrix.gVector = luma
            matrix.bVector = luma
            matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            return matrix.outputImage ?? image
        }
    }

    private func applyPhotographicToneCurve(to image: CIImage, recipe: ProcessingRecipe) -> CIImage {
        let toSRGB = CIFilter.linearToSRGBToneCurve()
        toSRGB.inputImage = image
        guard let encoded = toSRGB.outputImage else { return image }

        let pts = ToneCurve.points(for: recipe)
        let curve = CIFilter.toneCurve()
        curve.inputImage = encoded
        curve.point0 = CGPoint(x: pts[0].x, y: pts[0].y)
        curve.point1 = CGPoint(x: pts[1].x, y: pts[1].y)
        curve.point2 = CGPoint(x: pts[2].x, y: pts[2].y)
        curve.point3 = CGPoint(x: pts[3].x, y: pts[3].y)
        curve.point4 = CGPoint(x: pts[4].x, y: pts[4].y)
        guard let curved = curve.outputImage else { return image }

        let toLinear = CIFilter.sRGBToneCurveToLinear()
        toLinear.inputImage = curved
        return toLinear.outputImage ?? image
    }

    private func applySubtleGrain(to image: CIImage, extent: CGRect, amount: Double) -> CIImage {
        guard let random = CIFilter.randomGenerator().outputImage else { return image }
        let strength = CGFloat(amount * 0.035)
        let monoNoise = CIFilter.colorMatrix()
        monoNoise.inputImage = random
        // Map uniform [0, 1] luminance noise to symmetric [-strength, +strength] perturbation.
        let coeff = CIVector(x: 0.33 * 2 * strength, y: 0.34 * 2 * strength, z: 0.33 * 2 * strength, w: 0)
        monoNoise.rVector = coeff
        monoNoise.gVector = coeff
        monoNoise.bVector = coeff
        monoNoise.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        monoNoise.biasVector = CIVector(x: -strength, y: -strength, z: -strength, w: 0)
        guard let grain = monoNoise.outputImage?.cropped(to: extent) else { return image }

        let add = CIFilter.additionCompositing()
        add.inputImage = grain
        add.backgroundImage = image
        return add.outputImage?.cropped(to: extent) ?? image
    }

    private func buildExportMetadata(from dngData: Data) -> [CFString: Any] {
        var result: [CFString: Any] = [
            kCGImagePropertyOrientation: 1
        ]
        if let source = CGImageSourceCreateWithData(dngData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                result[kCGImagePropertyExifDictionary] = exif
            }
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                tiff[kCGImagePropertyTIFFSoftware] = "PureRAW 0.3"
                result[kCGImagePropertyTIFFDictionary] = tiff
            } else {
                result[kCGImagePropertyTIFFDictionary] = [
                    kCGImagePropertyTIFFOrientation: 1,
                    kCGImagePropertyTIFFSoftware: "PureRAW 0.3"
                ]
            }
        }
        return result
    }

    private func encodeJPEG(cgImage: CGImage, metadata: [CFString: Any], quality: Double) throws -> Data {
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable as CFMutableData,
                                                          UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CameraFailure("Could not create JPEG encoder destination.")
        }
        var options = metadata
        options[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CameraFailure("Could not finalize JPEG image data.")
        }
        return mutable as Data
    }
}
