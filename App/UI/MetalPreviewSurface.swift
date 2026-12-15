import AVFoundation
import CoreVideo
import Metal
import MetalKit
import SwiftUI
import UIKit

/// GPU-accelerated exposure-aware live preview prototype driven directly by AVCaptureVideoDataOutput
/// via CVMetalTextureCache (zero CPU pixel copies, bounded 1-frame in-flight semaphore).
///
/// Limitation documented explicitly:
/// Upstream AVCaptureVideoDataOutput delivers Apple ISP-processed YCbCr frames (reduced via
/// isGlobalToneMappingEnabled=true and isVideoHDREnabled=false where supported), NOT raw Bayer sensor counts.
/// This shader provides a validated exposure-honest tonal approximation (avoiding artificial shadow boost)
/// and optional profile cue, not exact sensor RAW inversion.
final class MetalPreviewContainer: UIView {
    private let mtkView: MTKView
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private let renderSemaphore = DispatchSemaphore(value: 1)

    private let overlayLayer = CALayer()
    private let frameBorder = CAShapeLayer()
    private let guideLayer = CAShapeLayer()
    private let reticle = CAShapeLayer()
    private let lockOuterReticle = CAShapeLayer()

    private var frameAspect: CGFloat = 3.0 / 4.0 // Updated live from incoming CVPixelBuffer dimensions
    private var panStartY: CGFloat = 0

    var focusPoint: ((CGPoint) -> Void)?
    var lockPoint: ((CGPoint) -> Void)?
    var verticalEVDrag: ((Double, Bool) -> Void)?
    var hapticsEnabled = true
    var activeProfile: ColorProfile = .neutral
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var guide: CompositionGuide = .none {
        didSet { if oldValue != guide { setNeedsLayout() } }
    }
    var overlayImage: CGImage? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            overlayLayer.contents = overlayImage
            overlayLayer.isHidden = (overlayImage == nil)
            CATransaction.commit()
        }
    }

    private struct Uniforms {
        var videoRange: Int32
        var profileMode: Int32 // 0 = neutral, 1 = authentic cue, 2 = monochrome
        var shadowLinearize: Float
        var padding: Float
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct PreviewUniforms {
        int videoRange;
        int profileMode;
        float shadowLinearize;
        float padding;
    };

    vertex VertexOut preview_vertex(uint vid [[vertex_id]]) {
        const float2 pos[4] = {
            float2(-1.0, -1.0), float2(1.0, -1.0),
            float2(-1.0,  1.0), float2(1.0,  1.0)
        };
        const float2 uv[4] = {
            float2(0.0, 1.0), float2(1.0, 1.0),
            float2(0.0, 0.0), float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.texCoord = uv[vid];
        return out;
    }

    fragment float4 preview_fragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> yTex [[texture(0)]],
        texture2d<float, access::sample> uvTex [[texture(1)]],
        constant PreviewUniforms& u [[buffer(0)]]) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float y = yTex.sample(s, in.texCoord).r;
        float2 uv = uvTex.sample(s, in.texCoord).rg;

        if (u.videoRange != 0) {
            y = clamp((y - (16.0f / 255.0f)) * (255.0f / 219.0f), 0.0f, 1.0f);
            uv = (uv - float2(128.0f / 255.0f)) * (255.0f / 224.0f);
        } else {
            uv = uv - float2(0.5f);
        }

        // Rec.709 YCbCr -> sRGB
        float3 rgb;
        rgb.r = y + 1.5748f * uv.y;
        rgb.g = y - 0.1873f * uv.x - 0.4681f * uv.y;
        rgb.b = y + 1.8556f * uv.x;
        rgb = clamp(rgb, 0.0f, 1.0f);

        // Exposure-honest tonal toe: gently counteracts residual Apple ISP shadow lift
        // so genuinely underexposed dark areas remain visibly dark rather than artificially brightened.
        float3 lin = pow(rgb, float3(2.2f));
        float luma = dot(lin, float3(0.2126f, 0.7152f, 0.0722f));
        float shadowFactor = mix(u.shadowLinearize, 1.0f, smoothstep(0.01f, 0.22f, luma));
        lin = pow(max(lin, float3(0.0f)), float3(shadowFactor));

        if (u.profileMode == 2) {
            // Monochrome cue
            float m = dot(lin, float3(0.30f, 0.59f, 0.11f));
            lin = float3(m);
        } else if (u.profileMode == 1) {
            // Legacy Authentic cue (restrained saturation)
            float m = dot(lin, float3(0.2126f, 0.7152f, 0.0722f));
            lin = mix(float3(m), lin, 0.92f);
        } else if (u.profileMode == 3) {
            // G3.1 Documentary lightweight preview cue (subtle midtone presence & clean colour; approximate only)
            float m = dot(lin, float3(0.2126f, 0.7152f, 0.0722f));
            lin = mix(float3(m), lin, 1.04f);
            lin = pow(max(lin, float3(0.0f)), float3(1.03f));
        } else if (u.profileMode == 4) {
            // G3.1 Classic lightweight preview cue (richer colour density & deeper contrast; approximate only)
            float m = dot(lin, float3(0.2126f, 0.7152f, 0.0722f));
            lin = mix(float3(m), lin, 1.10f);
            lin = pow(max(lin, float3(0.0f)), float3(1.08f));
        } else if (u.profileMode == 5) {
            // G3.1 Character lightweight preview cue (subtle warm highlight bias; approximate only)
            lin *= float3(1.03f, 1.01f, 0.97f);
            lin = pow(max(lin, float3(0.0f)), float3(1.02f));
        }

        float3 outSRGB = pow(clamp(lin, 0.0f, 1.0f), float3(1.0f / 2.2f));
        return float4(outSRGB, 1.0f);
    }
    """

    override init(frame: CGRect) {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        self.mtkView = MTKView(frame: frame, device: dev)

        if let dev,
           let lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
           let vfn = lib.makeFunction(name: "preview_vertex"),
           let ffn = lib.makeFunction(name: "preview_fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try? dev.makeRenderPipelineState(descriptor: desc)
        } else {
            self.pipelineState = nil
        }

        super.init(frame: frame)
        backgroundColor = .black

        if let dev {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        }

        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.backgroundColor = .black
        addSubview(mtkView)

        overlayLayer.contentsGravity = .resize
        overlayLayer.magnificationFilter = .linear
        overlayLayer.isHidden = true
        layer.addSublayer(overlayLayer)

        frameBorder.strokeColor = UIColor.white.withAlphaComponent(0.18).cgColor
        frameBorder.lineWidth = 0.5
        frameBorder.fillColor = nil
        layer.addSublayer(frameBorder)

        guideLayer.strokeColor = UIColor.white.withAlphaComponent(0.32).cgColor
        guideLayer.lineWidth = 0.6
        guideLayer.fillColor = nil
        layer.addSublayer(guideLayer)

        let accent = UIColor(red: 0.88, green: 0.72, blue: 0.44, alpha: 1).cgColor
        reticle.strokeColor = accent
        reticle.lineWidth = 1.4
        reticle.fillColor = nil
        reticle.opacity = 0
        layer.addSublayer(reticle)

        lockOuterReticle.strokeColor = accent
        lockOuterReticle.lineWidth = 1.0
        lockOuterReticle.fillColor = nil
        lockOuterReticle.opacity = 0
        layer.addSublayer(lockOuterReticle)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        longPress.minimumPressDuration = 0.45
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        tap.require(toFail: longPress)
        tap.require(toFail: pan)
        addGestureRecognizer(tap)
        addGestureRecognizer(longPress)
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { nil }

    private var imageRect: CGRect {
        guard bounds.width > 1, bounds.height > 1 else { return bounds }
        let viewAspect = bounds.width / bounds.height
        if frameAspect > viewAspect {
            let h = bounds.width / frameAspect
            return CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        } else {
            let w = bounds.height * frameAspect
            return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
        }
    }

    func enqueueFrame(_ pixelBuffer: CVPixelBuffer) {
        guard renderSemaphore.wait(timeout: .now()) == .success else { return }
        guard let cache = textureCache,
              let queue = commandQueue,
              let pso = pipelineState else {
            renderSemaphore.signal()
            return
        }

        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        guard w > 0, h > 0 else {
            renderSemaphore.signal()
            return
        }

        let newAspect = CGFloat(w) / CGFloat(h)
        if abs(newAspect - frameAspect) > 0.02 {
            DispatchQueue.main.async { [weak self] in
                self?.frameAspect = newAspect
                self?.setNeedsLayout()
            }
        }

        var yTexRef: CVMetalTexture?
        var uvTexRef: CVMetalTexture?
        let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        let s1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, w, h, 0, &yTexRef)
        let s2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, uvW, uvH, 1, &uvTexRef)
        guard s1 == kCVReturnSuccess, s2 == kCVReturnSuccess,
              let yTex = yTexRef.flatMap({ CVMetalTextureGetTexture($0) }),
              let uvTex = uvTexRef.flatMap({ CVMetalTextureGetTexture($0) }) else {
            renderSemaphore.signal()
            return
        }

        let isVideoRange: Int32 = (CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ? 1 : 0
        let profCode: Int32
        switch activeProfile {
        case .neutral, .g4Natural, .g4Authentic, .g4Cinema: profCode = 0
        case .authentic: profCode = 1
        case .monochrome: profCode = 2
        case .documentary: profCode = 3
        case .classic: profCode = 4
        case .character: profCode = 5
        }

        // Retain pixelBuffer and CVMetalTexture handles until GPU command buffer completion
        // so CoreVideo cannot recycle the underlying IOSurface mid-draw.
        let retainedY = yTexRef
        let retainedUV = uvTexRef
        let retainedBuffer = pixelBuffer

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let drawable = self.mtkView.currentDrawable,
                  let rpd = self.mtkView.currentRenderPassDescriptor,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
                _ = (retainedY, retainedUV, retainedBuffer)
                self.renderSemaphore.signal()
                return
            }
            var u = Uniforms(videoRange: isVideoRange, profileMode: profCode, shadowLinearize: 1.18, padding: 0)
            enc.setRenderPipelineState(pso)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.addCompletedHandler { [weak self] _ in
                _ = (retainedY, retainedUV, retainedBuffer)
                self?.renderSemaphore.signal()
            }
            cmd.commit()
        }
    }

    private func sensorPoint(for viewPoint: CGPoint, in rect: CGRect) -> CGPoint {
        let nx = min(1, max(0, (viewPoint.x - rect.minX) / rect.width))
        let ny = min(1, max(0, (viewPoint.y - rect.minY) / rect.height))
        switch interfaceOrientation {
        case .landscapeRight:
            return CGPoint(x: nx, y: ny)
        case .landscapeLeft:
            return CGPoint(x: 1.0 - nx, y: 1.0 - ny)
        case .portraitUpsideDown:
            return CGPoint(x: 1.0 - ny, y: nx)
        default: // .portrait
            return CGPoint(x: ny, y: 1.0 - nx)
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        let rect = imageRect
        guard let focusPoint, rect.contains(point), rect.width > 1, rect.height > 1 else { return }
        focusPoint(sensorPoint(for: point, in: rect))
        animateReticle(at: point, locked: false)
        if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
    }

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        let rect = imageRect
        guard let lockPoint, rect.contains(point), rect.width > 1, rect.height > 1 else { return }
        lockPoint(sensorPoint(for: point, in: rect))
        animateReticle(at: point, locked: true)
        if hapticsEnabled { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard let verticalEVDrag else { return }
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            panStartY = translation.y
        case .changed:
            guard abs(translation.y) >= abs(translation.x) * 0.8 else { return }
            let deltaEV = Double(-(translation.y - panStartY) / 95.0)
            verticalEVDrag(deltaEV, false)
        case .ended, .cancelled:
            let deltaEV = Double(-(translation.y - panStartY) / 95.0)
            verticalEVDrag(deltaEV, true)
        default:
            break
        }
    }

    private func animateReticle(at point: CGPoint, locked: Bool) {
        let size: CGFloat = locked ? 58 : 62
        let rect = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
        reticle.frame = bounds
        reticle.path = UIBezierPath(roundedRect: rect, cornerRadius: 5).cgPath
        reticle.removeAllAnimations()
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.62, 1.0]
        fade.duration = locked ? 1.1 : 0.85
        reticle.add(fade, forKey: "focusFade")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rect = imageRect
        mtkView.frame = rect
        let scale = window?.screen.scale ?? UIScreen.main.scale
        mtkView.drawableSize = CGSize(width: max(1, rect.width * scale), height: max(1, rect.height * scale))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.frame = rect
        CATransaction.commit()

        frameBorder.path = UIBezierPath(rect: rect).cgPath
        guideLayer.isHidden = (guide == .none)
        if guide != .none {
            let path = UIBezierPath()
            switch guide {
            case .none: break
            case .ruleOfThirds:
                for fraction: CGFloat in [1.0 / 3, 2.0 / 3] {
                    let x = rect.minX + rect.width * fraction
                    let y = rect.minY + rect.height * fraction
                    path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            case .goldenRatio:
                for fraction: CGFloat in [0.382, 0.618] {
                    let x = rect.minX + rect.width * fraction
                    let y = rect.minY + rect.height * fraction
                    path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            case .crosshair:
                let cx = rect.midX, cy = rect.midY, arm: CGFloat = 14
                path.move(to: CGPoint(x: cx - arm, y: cy)); path.addLine(to: CGPoint(x: cx + arm, y: cy))
                path.move(to: CGPoint(x: cx, y: cy - arm)); path.addLine(to: CGPoint(x: cx, y: cy + arm))
            }
            guideLayer.path = path.cgPath
        }
    }
}

struct MetalCameraPreview: UIViewRepresentable {
    let analyzer: PreviewAnalyzer
    let activeProfile: ColorProfile
    let guide: CompositionGuide
    let overlayImage: CGImage?
    let interfaceOrientation: UIInterfaceOrientation
    let hapticsEnabled: Bool
    let focusPoint: ((CGPoint) -> Void)?
    let lockPoint: ((CGPoint) -> Void)?
    let verticalEVDrag: ((Double, Bool) -> Void)?

    func makeUIView(context: Context) -> MetalPreviewContainer {
        let view = MetalPreviewContainer()
        view.interfaceOrientation = interfaceOrientation
        analyzer.onPreviewFrame = { [weak view] buffer in
            view?.enqueueFrame(buffer)
        }
        return view
    }

    func updateUIView(_ uiView: MetalPreviewContainer, context: Context) {
        uiView.activeProfile = activeProfile
        uiView.guide = guide
        uiView.overlayImage = overlayImage
        uiView.interfaceOrientation = interfaceOrientation
        uiView.hapticsEnabled = hapticsEnabled
        uiView.focusPoint = focusPoint
        uiView.lockPoint = lockPoint
        uiView.verticalEVDrag = verticalEVDrag
        analyzer.onPreviewFrame = { [weak uiView] buffer in
            uiView?.enqueueFrame(buffer)
        }
        uiView.setNeedsLayout()
    }

    static func dismantleUIView(_ uiView: MetalPreviewContainer, coordinator: ()) {
        // Handler clears automatically via weak capture.
    }
}
