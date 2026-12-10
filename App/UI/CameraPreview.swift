import AVFoundation
import SwiftUI
import UIKit

final class PreviewSurface: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    private let frameBorder = CAShapeLayer()
    private let grid = CAShapeLayer()
    private let reticle = CAShapeLayer()
    private let lockOuterReticle = CAShapeLayer()

    var focusPoint: ((CGPoint) -> Void)?
    var lockPoint: ((CGPoint) -> Void)?
    var hapticsEnabled = true
    var showsGrid = false {
        didSet { if oldValue != showsGrid { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        frameBorder.strokeColor = UIColor.white.withAlphaComponent(0.16).cgColor
        frameBorder.lineWidth = 0.5
        frameBorder.fillColor = nil
        layer.addSublayer(frameBorder)

        grid.strokeColor = UIColor.white.withAlphaComponent(0.32).cgColor
        grid.lineWidth = 0.6
        grid.fillColor = nil
        layer.addSublayer(grid)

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
        tap.require(toFail: longPress)
        addGestureRecognizer(tap)
        addGestureRecognizer(longPress)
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

    override func layoutSubviews() {
        super.layoutSubviews()
        if let connection = previewLayer.connection, connection.isVideoOrientationSupported,
           connection.videoOrientation != .portrait {
            connection.videoOrientation = .portrait
        }
        let rect = imageRect
        let hasFrame = rect.width > 1 && rect.height > 1
        frameBorder.isHidden = !hasFrame
        if hasFrame {
            frameBorder.path = UIBezierPath(rect: rect).cgPath
        }

        grid.isHidden = !(showsGrid && hasFrame)
        if showsGrid && hasFrame {
            let path = UIBezierPath()
            for fraction: CGFloat in [1.0 / 3, 2.0 / 3] {
                let x = rect.minX + rect.width * fraction
                let y = rect.minY + rect.height * fraction
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            grid.path = path.cgPath
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let showsGrid: Bool
    let hapticsEnabled: Bool
    let focusPoint: ((CGPoint) -> Void)?
    let lockPoint: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewSurface {
        let view = PreviewSurface()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewSurface, context: Context) {
        uiView.showsGrid = showsGrid
        uiView.hapticsEnabled = hapticsEnabled
        uiView.focusPoint = focusPoint
        uiView.lockPoint = lockPoint
        uiView.setNeedsLayout()
    }
}
