import AVFoundation
import SwiftUI
import UIKit

final class PreviewSurface: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    private let overlayLayer = CALayer()
    private let frameBorder = CAShapeLayer()
    private let guideLayer = CAShapeLayer()
    private let reticle = CAShapeLayer()
    private let lockOuterReticle = CAShapeLayer()

    var focusPoint: ((CGPoint) -> Void)?
    var lockPoint: ((CGPoint) -> Void)?
    var verticalEVDrag: ((Double, Bool) -> Void)?
    var hapticsEnabled = true
    var interfaceOrientation: UIInterfaceOrientation = .portrait {
        didSet { if oldValue != interfaceOrientation { setNeedsLayout() } }
    }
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

    private var panStartY: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)

        overlayLayer.contentsGravity = .resize
        overlayLayer.magnificationFilter = .linear
        overlayLayer.isHidden = true
        layer.addSublayer(overlayLayer)

        frameBorder.strokeColor = UIColor.white.withAlphaComponent(0.16).cgColor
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
        previewLayer.layerRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        guard let focusPoint, imageRect.contains(point) else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        guard (0...1).contains(devicePoint.x), (0...1).contains(devicePoint.y) else { return }
        focusPoint(devicePoint)
        animateReticle(at: point, locked: false)
        if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
    }

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        guard let lockPoint, imageRect.contains(point) else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        guard (0...1).contains(devicePoint.x), (0...1).contains(devicePoint.y) else { return }
        lockPoint(devicePoint)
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
            // Only respond to predominantly vertical drags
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

        lockOuterReticle.removeAllAnimations()
        lockOuterReticle.opacity = 0

        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.62, 1.0]
        fade.duration = locked ? 1.1 : 0.85

        if !reduceMotion {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.18
            scale.toValue = 1.0
            scale.duration = 0.16
            scale.timingFunction = CAMediaTimingFunction(name: .easeOut)
            reticle.anchorPoint = CGPoint(x: point.x / max(1, bounds.width), y: point.y / max(1, bounds.height))
            reticle.position = point
            reticle.add(scale, forKey: "focusScale")
        }
        reticle.add(fade, forKey: "focusFade")

        if locked {
            let outerSize: CGFloat = 72
            let outerRect = CGRect(x: point.x - outerSize / 2, y: point.y - outerSize / 2,
                                   width: outerSize, height: outerSize)
            lockOuterReticle.frame = bounds
            lockOuterReticle.path = UIBezierPath(roundedRect: outerRect, cornerRadius: 7).cgPath
            lockOuterReticle.add(fade, forKey: "lockFade")
        }
    }

    private func applyPreviewRotation() {
        guard let connection = previewLayer.connection else { return }
        if #available(iOS 17.0, *) {
            let angle: CGFloat
            switch interfaceOrientation {
            case .landscapeLeft: angle = 180
            case .landscapeRight: angle = 0
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
                connection.videoRotationAngle = angle
            }
        } else if connection.isVideoOrientationSupported {
            let target: AVCaptureVideoOrientation
            switch interfaceOrientation {
            case .landscapeLeft: target = .landscapeLeft
            case .landscapeRight: target = .landscapeRight
            case .portraitUpsideDown: target = .portraitUpsideDown
            default: target = .portrait
            }
            if connection.videoOrientation != target {
                connection.videoOrientation = target
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyPreviewRotation()

        let rect = imageRect
        let hasFrame = rect.width > 1 && rect.height > 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlayLayer.frame = hasFrame ? rect : bounds
        CATransaction.commit()

        frameBorder.isHidden = !hasFrame
        if hasFrame {
            frameBorder.path = UIBezierPath(rect: rect).cgPath
        }

        guideLayer.isHidden = !(guide != .none && hasFrame)
        if guide != .none && hasFrame {
            let path = UIBezierPath()
            switch guide {
            case .none:
                break
            case .ruleOfThirds:
                for fraction: CGFloat in [1.0 / 3, 2.0 / 3] {
                    let x = rect.minX + rect.width * fraction
                    let y = rect.minY + rect.height * fraction
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            case .goldenRatio:
                for fraction: CGFloat in [0.382, 0.618] {
                    let x = rect.minX + rect.width * fraction
                    let y = rect.minY + rect.height * fraction
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            case .crosshair:
                let cx = rect.midX, cy = rect.midY
                let arm: CGFloat = 14
                path.move(to: CGPoint(x: cx - arm, y: cy))
                path.addLine(to: CGPoint(x: cx + arm, y: cy))
                path.move(to: CGPoint(x: cx, y: cy - arm))
                path.addLine(to: CGPoint(x: cx, y: cy + arm))
            }
            guideLayer.path = path.cgPath
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let guide: CompositionGuide
    let overlayImage: CGImage?
    let interfaceOrientation: UIInterfaceOrientation
    let hapticsEnabled: Bool
    let focusPoint: ((CGPoint) -> Void)?
    let lockPoint: ((CGPoint) -> Void)?
    let verticalEVDrag: ((Double, Bool) -> Void)?

    func makeUIView(context: Context) -> PreviewSurface {
        let view = PreviewSurface()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewSurface, context: Context) {
        uiView.guide = guide
        uiView.overlayImage = overlayImage
        uiView.interfaceOrientation = interfaceOrientation
        uiView.hapticsEnabled = hapticsEnabled
        uiView.focusPoint = focusPoint
        uiView.lockPoint = lockPoint
        uiView.verticalEVDrag = verticalEVDrag
        uiView.setNeedsLayout()
    }
}
