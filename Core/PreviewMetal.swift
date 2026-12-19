import CoreImage
import Metal

struct PreviewSize: Equatable {
    let width: Int
    let height: Int

    // Preserve the sensor aspect, including after portrait rotation. Never upscale.
    static func fit(_ width: Int, _ height: Int) -> Self? {
        guard width > 0, height > 0 else { return nil }
        var a = width, b = height
        while b != 0 { (a,b) = (b,a % b) }
        let x = width / a, y = height / a
        let n = min(a, 1920 / max(x,y), 1080 / min(x,y)) & ~1
        guard n > 0 else { return nil }
        return Self(width: n*x, height: n*y)
    }
}

struct MonitorPolicy: Equatable {
    let lensDeviceType: String?
    let allowUnqualified: Bool
    let wideOnly: Bool

    func mode(format: CaptureFormat, selection: RenderSelection, iso: Double?) -> MonitorMode {
        guard format.rendersJPEG else { return .flat }
        let route = G31QualificationPolicy.route(requestedMode: selection.engine,
            profile: selection.profile, lensDeviceType: lensDeviceType, iso: iso,
            allowUnqualifiedG31: allowUnqualified, restrictG4ToWideOnly: wideOnly)
        guard let target = route.native else {
            return .legacy(selection.profile, selection.recipe.exposure)
        }
        return .native(target, selection.recipe.exposure)
    }
}

enum MonitorMode: Equatable {
    case flat
    case native(NativeProfile, Double)
    case legacy(ColorProfile, Double)

    init(format: CaptureFormat, selection: RenderSelection) {
        self = MonitorPolicy(lensDeviceType: nil, allowUnqualified: true, wideOnly: false)
            .mode(format: format, selection: selection, iso: nil)
    }
}

struct MonitorReading: Encodable {
    let stamp: PreviewStamp
    let format: CaptureFormat
    let recipe: ProcessingRecipe
    let engine: RenderingEngineMode
    let width, height: Int
    let iso, seconds, targetOffsetEV, zoom: Double
    let inputLinearY: Double
    let meanLinearY: Double
    var effectiveEngine: RenderingEngineMode?

    func matches(_ format: CaptureFormat, _ selection: RenderSelection) -> Bool {
        self.format == format && engine == selection.engine && recipe == selection.recipe
    }
}

struct MonitorPair {
    let reading: MonitorReading?
    let rejection: String?
    let ageMS: Double?

    static func select(_ candidate: MonitorReading?, options: SaveOptions, lens: String,
                       generation: UInt64, sessionNow: Double?, uptime: Double, validFrom: Double?) -> Self {
        guard let frame = candidate else {
            return Self(reading: nil, rejection: "noCompletedFrame", ageMS: nil)
        }
        let age = sessionNow.map { ($0 - frame.stamp.presentationSeconds) * 1000 }
        let reason = frame.matches(options.format, options.selection)
            ? frame.stamp.rejection(lens: lens, generation: generation, sessionNow: sessionNow,
                                    uptime: uptime, validFrom: validFrom)
            : "formatOrRecipeChanged"
        return Self(reading: reason == nil ? frame : nil, rejection: reason,
                    ageMS: age?.isFinite == true ? age : nil)
    }
}

enum MonitorLuma {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    static func average(_ image: CIImage) -> CIImage {
        image.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: image.extent)
        ])
    }

    static func mean(_ image: CIImage, context: CIContext) -> Double? {
        let avg = average(image)
        var pixel = SIMD4<Float>.zero
        context.render(avg, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: linear)
        return linearY(pixel)
    }

    static func linearY(_ pixel: SIMD4<Float>) -> Double? {
        let y = Double(pixel.x)*0.2126 + Double(pixel.y)*0.7152 + Double(pixel.z)*0.0722
        return y.isFinite && y >= 0 ? y : nil
    }

    static func delta(saved: Double, preview: Double) -> Double? {
        guard saved > 0, preview > 0, saved.isFinite, preview.isFinite else { return nil }
        return log2(saved) - log2(preview)
    }
}

/// Encode both reductions into the frame's command buffer. Only two RGBA
/// pixels cross back to the CPU. The serial worker reads them after completion.
final class MonitorMeter {
    private let pixel: MTLTexture
    private let results: MTLBuffer

    init?(device: MTLDevice) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
            width: 1, height: 1, mipmapped: false)
        d.storageMode = .private
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let pixel = device.makeTexture(descriptor: d),
              let buffer = device.makeBuffer(length: 512, options: .storageModeShared) else { return nil }
        self.pixel = pixel
        self.results = buffer
    }

    func encode(input: CIImage, output: MTLTexture, context: CIContext, command: MTLCommandBuffer) throws -> Bool {
        guard let display = CIImage(mtlTexture: output, options: [.colorSpace: MonitorLuma.srgb]) else { return false }
        for (index, source) in [input, display].enumerated() {
            let dest = CIRenderDestination(mtlTexture: pixel, commandBuffer: command)
            dest.colorSpace = MonitorLuma.linear
            dest.alphaMode = .none
            let avg = MonitorLuma.average(source)
            _ = try context.startTask(toRender: avg, from: avg.extent, to: dest, at: .zero)
            guard let blit = command.makeBlitCommandEncoder() else { return false }
            blit.copy(from: pixel, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: results,
                      destinationOffset: 256 * index, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            blit.endEncoding()
        }
        return true
    }

    func value(_ index: Int) -> Double? {
        MonitorLuma.linearY(results.contents().load(fromByteOffset: 256 * index, as: SIMD4<Float>.self))
    }
}

/// A serial, one-frame-at-a-time GPU pipeline. CI reads the pixel buffer's
/// YCbCr matrix, primaries and transfer attachments. No ISO or target-offset
/// multiplier is applied to already exposed video pixels.
final class PreviewMetal {
    let renderer: G31MetalRenderer
    let context: CIContext
    let meter: MonitorMeter?
    private var g4: G4Metal?
    private var g5: G5Metal?
    private let counters: MTLBuffer
    private var surface: MTLTexture?
    private let present: MTLRenderPipelineState

    init(device: MTLDevice) throws {
        renderer = try G31MetalRenderer(device: device)
        context = NativeLinearPipeline.context(device)
        meter = MonitorMeter(device: device)
        guard let counts = device.makeBuffer(length: 8, options: .storageModeShared) else {
            throw G31MetalError.textureAllocationFailed
        }
        counters = counts
        let library = try device.makeLibrary(source: Self.source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "monitorVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "monitorFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        present = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func encode(_ image: CIImage, mode: MonitorMode, iso: Double, command: MTLCommandBuffer) throws -> MTLTexture {
        guard let size = PreviewSize.fit(Int(image.extent.width), Int(image.extent.height)) else {
            throw G31MetalError.textureAllocationFailed
        }
        let scale = CGFloat(size.width) / image.extent.width
        return try develop(image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
                           size: size, mode: mode, iso: iso, command: command)
    }

    // The full-size entry is also used by the host resolution parity test.
    func develop(_ image: CIImage, size: PreviewSize, mode: MonitorMode, iso: Double,
                 command: MTLCommandBuffer) throws -> MTLTexture {
        let w = size.width, h = size.height
        if surface?.width != w || surface?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]
            d.storageMode = .private
            surface = renderer.device.makeTexture(descriptor: d)
        }
        guard let output = surface else { throw G31MetalError.textureAllocationFailed }
        guard case let .native(target, ev) = mode else {
            var monitor = image
            if case let .legacy(profile, ev) = mode {
                monitor = monitor.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
                if profile.isMonochrome { monitor = monitor.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]) }
            }
            // Neutral linear to sRGB monitor, with no profile or shadow modifier.
            let dest = CIRenderDestination(mtlTexture: output, commandBuffer: command)
            dest.colorSpace = MonitorLuma.srgb
            dest.isFlipped = true
            dest.alphaMode = .none
            _ = try context.startTask(toRender: monitor, from: monitor.extent, to: dest, at: .zero)
            return output
        }

        let pool = renderer.tilePool
        let halo: Int
        switch target {
        case .g4:
            if g4 == nil { g4 = try G4Metal(device: renderer.device) }
            halo = 2 * G4Metal.radius(max(w,h))
        case .g5:
            if g5 == nil { g5 = try G5Metal(device: renderer.device) }
            halo = 2 * G5Metal.radius(max(w,h))
        case .g31(let id):
            halo = G31CPUEngine.requiredHalo(for: .frozen(id), longEdge: max(w,h))
        }
        let rows = 360
        try pool.ensureAllocated(width: w, stripHeight: min(h,rows+2*halo), outHeight: min(rows,h),
                                 needMicro: true, needFloatOut: false)
        guard let input = pool.inRec2020, let tile = pool.outU8 else { throw G31MetalError.textureAllocationFailed }
        counters.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 2)
        for start in stride(from: 0, to: h, by: rows) {
            let stop = min(h,start+rows), low = max(0,start-halo), high = min(h,stop+halo)
            let strip = high-low, count = stop-start
            let rect = CGRect(x: image.extent.minX, y: image.extent.maxY - CGFloat(high),
                              width: CGFloat(w), height: CGFloat(strip))
            let destination = NativeLinearPipeline.destination(input, command)
            _ = try context.startTask(toRender: image, from: rect, to: destination,
                                      at: CGPoint(x: 0, y: CGFloat(input.height-strip)))
            switch target {
            case .g4(let look):
                guard let g4 else { throw G31MetalError.metalUnavailable }
                try g4.encode(command, pool: pool, look: look, strip: strip, rows: count, top: start-low,
                              fullHeight: h, ev: ev, iso: iso, counters: counters)
            case .g5(let look):
                guard let g5 else { throw G31MetalError.metalUnavailable }
                try g5.encode(command, pool: pool, look: look, strip: strip, rows: count, top: start-low,
                              fullHeight: h, ev: ev, iso: iso, counters: counters)
            case .g31(let id):
                try renderer.encodeTile(commandBuffer: command, profile: .frozen(id), width: w, stripH: strip,
                    outH: count, fullHeight: h, rowStart: start, haloTop: start-low, ev: ev, iso: iso,
                    apply2DEffects: true, outputFloat: false, outputEncodedSRGB: true, clipCounterBuffer: counters)
            }
            guard let blit = command.makeBlitCommandEncoder() else { throw G31MetalError.textureAllocationFailed }
            blit.copy(from: tile, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0,y: 0,z: 0),
                      sourceSize: MTLSize(width: w,height: count,depth: 1), to: output,
                      destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0,y: start,z: 0))
            blit.endEncoding()
        }
        return output
    }

    func display(_ image: MTLTexture, pass: MTLRenderPassDescriptor, command: MTLCommandBuffer) throws {
        guard let enc = command.makeRenderCommandEncoder(descriptor: pass) else { throw G31MetalError.textureAllocationFailed }
        enc.setRenderPipelineState(present)
        enc.setFragmentTexture(image, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct MonitorVertex { float4 position [[position]]; float2 uv; };
    vertex MonitorVertex monitorVertex(uint id [[vertex_id]]) {
        float2 uv = float2(float(id & 1u), float(id >> 1u));
        return {float4(uv * float2(2,-2) + float2(-1,1),0,1),uv};
    }
    fragment float4 monitorFragment(MonitorVertex v [[stage_in]], texture2d<float> src [[texture(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return src.sample(s,v.uv);
    }
    """
}
