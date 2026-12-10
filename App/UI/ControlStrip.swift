import SwiftUI
import UIKit

private enum Dial: String, CaseIterable {
    case iso = "ISO", shutter = "TIME", focus = "FOCUS", balance = "WB", bias = "EV"
}

struct ControlStrip: View {
    @ObservedObject var readout: Readout
    let limits: LensControlLimits
    let apply: (Adjustment) -> Void
    @State private var selected: Dial?
    @State private var drag: Double?

    var body: some View {
        if let r = readout.values {
            VStack(spacing: 4) {
                if let dial = selected {
                    adjustment(dial, r)
                }
                HStack(spacing: 2) {
                    ForEach(Dial.allCases, id: \.self) { dial in
                        Button {
                            drag = nil
                            selected = selected == dial ? nil : dial
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            VStack(spacing: 3) {
                                Text(dial.rawValue).font(.caption2.weight(.semibold))
                                Text(display(dial, value(dial, r))).font(.system(.footnote, design: .monospaced))
                                    .lineLimit(1).minimumScaleFactor(0.7)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selected == dial ? CameraStyle.accent : Color.white)
                        }
                        .disabled(!supported(dial, r))
                        .opacity(supported(dial, r) ? 1 : 0.42)
                    }
                }
            }
        }
    }

    private func supported(_ dial: Dial, _ r: CameraReadings) -> Bool {
        switch dial {
        case .iso, .shutter: return limits.iso != nil && limits.seconds != nil
        case .focus: return limits.manualFocus || limits.autoFocus
        case .balance: return limits.kelvin != nil || limits.autoWB
        case .bias: return limits.bias != nil && r.automaticExposure
        }
    }

    private func value(_ dial: Dial, _ r: CameraReadings) -> Double? {
        switch dial {
        case .iso: return r.iso
        case .shutter: return r.seconds
        case .focus: return limits.manualFocus || limits.autoFocus ? r.position : nil
        case .balance: return r.kelvin
        case .bias: return r.bias
        }
    }

    private func display(_ dial: Dial, _ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        switch dial {
        case .iso: return String(format: "%.0f", v)
        case .shutter: return CameraStyle.exposure(v)
        case .focus: return String(format: "%.2f", v)
        case .balance: return String(format: "%.0f K", v)
        case .bias: return String(format: "%+.1f", v)
        }
    }

    @ViewBuilder private func adjustment(_ dial: Dial, _ r: CameraReadings) -> some View {
        let range = rangeFor(dial)
        let automatic = isAuto(dial, r)
        HStack(spacing: 12) {
            if dial != .bias {
                Button(automatic ? "Auto" : "Manual") {
                    changeMode(dial, r, auto: !automatic)
                }
                .font(.caption.weight(.semibold))
                .frame(minWidth: 54, minHeight: 44)
                .disabled(automatic ? range == nil : !canAuto(dial))
                .accessibilityHint(automatic ? "Switch to manual" : "Switch to automatic")
            }
            if let range, let actual = value(dial, r) ?? (dial == .balance ? range.low : nil) {
                let logScale = dial == .iso || dial == .shutter
                let fraction = Binding<Double>(
                    get: { drag ?? range.fraction(of: actual, logarithmic: logScale) },
                    set: { drag = $0 }
                )
                Slider(value: fraction, in: 0...1, onEditingChanged: { editing in
                    if !editing, let input = drag {
                        commit(dial, range.value(at: input, logarithmic: logScale), r)
                        drag = nil
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                })
                .disabled(dial == .bias ? !r.automaticExposure : automatic)
                .accessibilityLabel(dial.rawValue)
                .accessibilityValue(display(dial, actual))
                if let drag {
                    Text(display(dial, range.value(at: drag, logarithmic: logScale)))
                        .font(.caption.monospacedDigit())
                }
            }
        }
    }

    private func rangeFor(_ dial: Dial) -> AdjustmentRange? {
        switch dial {
        case .iso: return limits.iso
        case .shutter: return limits.seconds
        case .focus: return limits.manualFocus ? AdjustmentRange(0, 1) : nil
        case .balance: return limits.kelvin
        case .bias: return limits.bias
        }
    }
    private func canAuto(_ dial: Dial) -> Bool {
        switch dial {
        case .iso, .shutter: return limits.autoExposure
        case .focus: return limits.autoFocus
        case .balance: return limits.autoWB
        case .bias: return false
        }
    }
    private func isAuto(_ dial: Dial, _ r: CameraReadings) -> Bool {
        switch dial {
        case .iso, .shutter: return !r.customExposure
        case .focus: return !r.lockedFocus
        case .balance: return !r.lockedWB
        case .bias: return false
        }
    }
    private func changeMode(_ dial: Dial, _ r: CameraReadings, auto: Bool) {
        drag = nil
        if auto {
            switch dial {
            case .iso, .shutter: apply(.automaticExposure)
            case .focus: apply(.autofocus)
            case .balance: apply(.automaticWB)
            case .bias: break
            }
        } else if let range = rangeFor(dial) {
            let seed = value(dial, r) ?? (range.low + range.high) / 2
            commit(dial, range.clamp(seed), r)
        }
    }
    private func commit(_ dial: Dial, _ v: Double, _ r: CameraReadings) {
        switch dial {
        case .iso: apply(.manualExposure(iso: v, seconds: r.seconds))
        case .shutter: apply(.manualExposure(iso: r.iso, seconds: v))
        case .focus: apply(.focus(v))
        case .balance: apply(.kelvin(v))
        case .bias: apply(.bias(v))
        }
    }
}

struct HistogramView: View {
    @ObservedObject var feed: HistogramFeed

    var body: some View {
        Canvas { context, size in
            let bins = feed.bins
            guard let peak = bins.max(), peak > 0 else { return }
            let width = size.width / CGFloat(bins.count)
            var path = Path()
            for (index, count) in bins.enumerated() {
                let height = size.height * CGFloat(count) / CGFloat(peak)
                path.addRect(CGRect(x: CGFloat(index) * width, y: size.height - height, width: width, height: height))
            }
            context.fill(path, with: .color(.white.opacity(0.86)))
        }
        .frame(width: 100, height: 34).padding(5)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityLabel("Live preview luminance histogram")
        .allowsHitTesting(false)
    }
}
