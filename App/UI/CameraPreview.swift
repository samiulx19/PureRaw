import AVFoundation
import SwiftUI

final class PreviewSurface: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    private let grid = CAShapeLayer()
    var focusPoint: ((CGPoint) -> Void)?
    var showsGrid = false {
        didSet { if oldValue != showsGrid { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        grid.strokeColor = UIColor.white.withAlphaComponent(0.40).cgColor
        grid.lineWidth = 0.6
        grid.fillColor = nil
        layer.addSublayer(grid)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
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
        UISelectionFeedbackGenerator().selectionChanged()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let connection = previewLayer.connection, connection.isVideoOrientationSupported,
           connection.videoOrientation != .portrait {
            connection.videoOrientation = .portrait
        }
        grid.isHidden = !showsGrid
        if showsGrid {
            let rect = imageRect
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
    let focusPoint: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewSurface {
        let view = PreviewSurface()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewSurface, context: Context) {
        uiView.showsGrid = showsGrid
        uiView.focusPoint = focusPoint
    }
}
