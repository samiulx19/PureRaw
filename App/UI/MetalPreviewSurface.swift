import AVFoundation
import CoreVideo
import CoreImage
import Metal
import MetalKit
import SwiftUI
import UIKit

// The worker owns all command encoding and reusable textures. The main
// thread owns the MTKView and snapshots format/profile before submission.
private final class MonitorWorker {
    let queue = DispatchQueue(label: "org.pureraw.preview.gpu", qos: .userInteractive)
    let gate = DispatchSemaphore(value: 1)
    private var pipeline: PreviewMetal?

    func render(_ buffer: CVPixelBuffer, stamp: PreviewStamp, readings: CameraReadings,
                selection: RenderSelection, format: CaptureFormat, policy: MonitorPolicy, drawable: CAMetalDrawable,
                pass: MTLRenderPassDescriptor, analyzer: PreviewAnalyzer, failure: @escaping () -> Void) {
        queue.async {
            defer { self.gate.signal() }
            autoreleasepool {
                do {
                    if self.pipeline == nil { self.pipeline = try PreviewMetal(device: drawable.texture.device) }
                    guard let pipeline = self.pipeline, let cmd = pipeline.renderer.commandQueue.makeCommandBuffer() else {
                        throw G31MetalError.metalUnavailable
                    }
                    let mode = policy.mode(format: format, selection: selection, iso: readings.iso)
                    let effective: RenderingEngineMode?
                    switch mode {
                    case .native(let target, _): effective = target.engine
                    case .legacy: effective = .v1Legacy
                    case .flat: effective = nil
                    }
                    let image = CIImage(cvPixelBuffer: buffer)
                    let out = try pipeline.encode(image, mode: mode, iso: readings.iso, command: cmd)
                    try pipeline.display(out, pass: pass, command: cmd)
                    let metered = try? pipeline.meter?.encode(input: image, output: out,
                                                              context: pipeline.context, command: cmd)
                    cmd.present(drawable)
                    cmd.commit()
                    cmd.waitUntilCompleted()
                    if let error = cmd.error { throw error }
                    guard metered == true, let inputY = pipeline.meter?.value(0),
                          let y = pipeline.meter?.value(1) else { return }
                    analyzer.displayed(MonitorReading(stamp: stamp, format: format, recipe: selection.recipe,
                        engine: selection.engine, width: out.width, height: out.height, iso: readings.iso,
                        seconds: readings.seconds, targetOffsetEV: readings.exposureTargetOffset,
                        zoom: readings.videoZoomFactor ?? 1, inputLinearY: inputY, meanLinearY: y, effectiveEngine: effective))
                } catch {
                    DispatchQueue.main.async { failure() }
                }
            }
        }
    }
}

final class MetalPreviewContainer: UIView {
    private let mtkView: MTKView
    private let worker = MonitorWorker()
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
    var selection = RenderSelection.profile(.neutral)
    var format = CaptureFormat.raw
    var policy = MonitorPolicy(lensDeviceType: nil, allowUnqualified: false, wideOnly: false)
    var failure: () -> Void = {}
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

    override init(frame: CGRect) {
        self.mtkView = MTKView(frame: frame, device: MTLCreateSystemDefaultDevice())
        super.init(frame: frame)
        backgroundColor = .black
        mtkView.autoResizeDrawable = false
        (mtkView.layer as? CAMetalLayer)?.colorspace = MonitorLuma.srgb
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

    func bind(_ analyzer: PreviewAnalyzer) {
        let gate = worker.gate
        analyzer.setFrameHandler { [weak self, weak analyzer] buffer, stamp, readings in
            guard gate.wait(timeout: .now()) == .success else { return }
            DispatchQueue.main.async {
                guard let self, let analyzer, self.window != nil else { gate.signal(); return }
                guard self.mtkView.device != nil else { gate.signal(); self.failure(); return }
                let aspect = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
                if abs(aspect - self.frameAspect) > 0.001 {
                    self.frameAspect = aspect
                    self.setNeedsLayout()
                    self.layoutIfNeeded()
                }
                // Manual presentation outside MTKView.draw(in:) needs a fresh drawable each frame.
                guard let layer = self.mtkView.layer as? CAMetalLayer,
                      let drawable = layer.nextDrawable() else { gate.signal(); return }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .dontCare
                pass.colorAttachments[0].storeAction = .store
                self.worker.render(buffer, stamp: stamp, readings: readings, selection: self.selection,
                    format: self.format, policy: self.policy, drawable: drawable, pass: pass, analyzer: analyzer, failure: self.failure)
            }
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
        let cap = min(scale, 1920 / max(1, max(rect.width, rect.height)), 1080 / max(1, min(rect.width, rect.height)))
        mtkView.drawableSize = CGSize(width: max(1, floor(rect.width * cap)), height: max(1, floor(rect.height * cap)))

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
    let selection: RenderSelection
    let format: CaptureFormat
    let policy: MonitorPolicy
    let failure: () -> Void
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
        view.bind(analyzer)
        return view
    }

    func updateUIView(_ uiView: MetalPreviewContainer, context: Context) {
        uiView.selection = selection
        uiView.format = format
        uiView.policy = policy
        uiView.failure = failure
        uiView.guide = guide
        uiView.overlayImage = overlayImage
        uiView.interfaceOrientation = interfaceOrientation
        uiView.hapticsEnabled = hapticsEnabled
        uiView.focusPoint = focusPoint
        uiView.lockPoint = lockPoint
        uiView.verticalEVDrag = verticalEVDrag
        uiView.setNeedsLayout()
    }

    static func dismantleUIView(_ uiView: MetalPreviewContainer, coordinator: ()) {
        // Handler clears automatically via weak capture.
    }
}
