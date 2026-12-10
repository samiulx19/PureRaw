import AVKit
import SwiftUI
import UIKit

// Uses Apple's public AVCaptureEventInteraction (iOS 17.2+) for hardware volume / capture button shutter support.
// No private APIs or audio-volume interception hacks. Gracefully unavailable on iOS < 17.2.
enum HardwareShutterSupport {
    static var isAvailable: Bool {
        if #available(iOS 17.2, *) { return true }
        return false
    }

    static var statusDescription: String {
        isAvailable ? "Supported (AVCaptureEventInteraction)" : "Requires iOS 17.2 or later"
    }
}

struct HardwareShutterHost: UIViewRepresentable {
    let enabled: Bool
    let onShutter: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onShutter: onShutter) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { event in
                if event.phase == .ended {
                    context.coordinator.onShutter()
                }
            }
            interaction.isEnabled = enabled
            view.addInteraction(interaction)
            context.coordinator.interaction = interaction
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onShutter = onShutter
        if #available(iOS 17.2, *) {
            if let interaction = context.coordinator.interaction as? AVCaptureEventInteraction {
                interaction.isEnabled = enabled
            }
        }
    }

    final class Coordinator {
        var onShutter: () -> Void
        var interaction: AnyObject?
        init(onShutter: @escaping () -> Void) { self.onShutter = onShutter }
    }
}
