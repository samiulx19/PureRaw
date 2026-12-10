import SwiftUI
import UIKit

private enum Dial: String, CaseIterable {
    case iso = "ISO", shutter = "TIME", focus = "FOCUS", balance = "WB", bias = "EV"
}

struct ControlStrip: View {
    @ObservedObject var readout: Readout
    let mode: CameraMode
    let limits: LensControlLimits
    let onModeChange: (CameraMode) -> Void
    let apply: (ControlCommand) -> Void

    @State private var selected: Dial?
    @State private var draggingFraction: Double?
    @State private var heldDial: Dial?
    @State private var heldFraction: Double?
    @State private var heldUntil: TimeInterval = 0
    @State private var lastLiveSend: TimeInterval = 0

    var body: some View {
        if let r = readout.values {
            VStack(spacing: 6) {
                if let dial = activeDial(for: r) {
                    sliderBar(dial, r)
                }

                if mode == .manual {
                    HStack(spacing: 2) {
                        ForEach([Dial.iso, .shutter, .focus, .balance], id: \.self) { dial in
                            dialButton(dial, r)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        autoReadout("ISO", display(.iso, r.iso))
                        autoReadout("TIME", display(.shutter, r.seconds))
                        autoReadout("WB", display(.balance, r.kelvin))
                        if limits.bias != nil {
                            dialButton(.bias, r)
                                .frame(maxWidth: 74)
                        }
                    }
                }

                HStack(spacing: 6) {
                    ForEach(CameraMode.allCases) { candidate in
                        let active = mode == candidate
                        Button(candidate.rawValue) {
                            guard !active else { return }
                            clearPending()
                            selected = nil
                            UISelectionFeedbackGenerator().selectionChanged()
                            onModeChange(candidate)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(active ? Color.black : Color.white.opacity(0.85))
                        .padding(.horizontal, 14).frame(height: 28)
                        .background(active ? CameraStyle.accent : Color.white.opacity(0.10), in: Capsule())
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func activeDial(for r: CameraReadings) -> Dial? {
        guard let selected else { return nil }
        if mode == .auto { return selected == .bias && limits.bias != nil ? .bias : nil }
        return selected != .bias && supported(selected, r) ? selected : nil
    }

    private func autoReadout(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.55))
            Text(value).font(.system(.footnote, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, minHeight: 38)
    }

    private func dialButton(_ dial: Dial, _ r: CameraReadings) -> some View {
        let isSelected = selected == dial
        let isSupported = supported(dial, r)
        let displayedText = dialLabelValue(dial, r)
        return Button {
            draggingFraction = nil
            selected = isSelected ? nil : dial
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            VStack(spacing: 3) {
                Text(dial == .focus && !r.lockedFocus ? "AF" : dial.rawValue)
                    .font(.caption2.weight(.semibold))
                Text(displayedText)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .foregroundStyle(isSelected ? CameraStyle.accent : Color.white)
            .background(isSelected ? Color.white.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!isSupported)
        .opacity(isSupported ? 1 : 0.38)
    }

    private func dialLabelValue(_ dial: Dial, _ r: CameraReadings) -> String {
        if selected == dial, let range = rangeFor(dial) {
            let logScale = dial == .iso || dial == .shutter
            if let draggingFraction {
                return display(dial, range.value(at: draggingFraction, logarithmic: logScale))
            }
            if heldDial == dial, let heldFraction, ProcessInfo.processInfo.systemUptime < heldUntil {
                return display(dial, range.value(at: heldFraction, logarithmic: logScale))
            }
        }
        return display(dial, value(dial, r))
    }

    private func supported(_ dial: Dial, _ r: CameraReadings) -> Bool {
        switch dial {
        case .iso: return limits.iso != nil && limits.seconds != nil
        case .shutter: return limits.iso != nil && limits.seconds != nil
        case .focus: return limits.manualFocus || limits.autoFocus
        case .balance: return limits.kelvin != nil
        case .bias: return limits.bias != nil && mode == .auto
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

    @ViewBuilder private func sliderBar(_ dial: Dial, _ r: CameraReadings) -> some View {
        let range = rangeFor(dial)
        HStack(spacing: 10) {
            if dial == .focus && limits.autoFocus {
                Button("AF") {
                    clearPending()
                    apply(.autofocus)
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(!r.lockedFocus ? Color.black : Color.white)
                .padding(.horizontal, 10).frame(height: 30)
                .background(!r.lockedFocus ? CameraStyle.accent : Color.white.opacity(0.14), in: Capsule())
                .buttonStyle(.plain)
                .accessibilityLabel("Autofocus without changing manual exposure")
            } else if dial == .bias {
                Button("0.0") {
                    if let range {
                        let zeroFraction = range.fraction(of: 0, logarithmic: false)
                        heldDial = .bias
                        heldFraction = zeroFraction
                        heldUntil = ProcessInfo.processInfo.systemUptime + 0.65
                    }
                    draggingFraction = nil
                    apply(.bias(0))
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 10).frame(height: 30)
                .background(Color.white.opacity(0.12), in: Capsule())
                .buttonStyle(.plain)
                .accessibilityLabel("Reset exposure compensation to zero")
            }

            if let range, let actual = value(dial, r) ?? (dial == .balance ? (range.low + range.high) / 2 : nil) {
                let logScale = dial == .iso || dial == .shutter
                let fraction = Binding<Double>(
                    get: {
                        if let draggingFraction { return draggingFraction }
                        if heldDial == dial, let heldFraction,
                           ProcessInfo.processInfo.systemUptime < heldUntil {
                            return heldFraction
                        }
                        return range.fraction(of: actual, logarithmic: logScale)
                    },
                    set: { newValue in
                        draggingFraction = newValue
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - lastLiveSend >= 0.09 {
                            lastLiveSend = now
                            commit(dial, range.value(at: newValue, logarithmic: logScale))
                        }
                    }
                )
                Slider(value: fraction, in: 0...1, onEditingChanged: { editing in
                    if !editing, let finalFraction = draggingFraction {
                        let finalValue = range.value(at: finalFraction, logarithmic: logScale)
                        commit(dial, finalValue)
                        heldDial = dial
                        heldFraction = finalFraction
                        heldUntil = ProcessInfo.processInfo.systemUptime + 0.65
                        draggingFraction = nil
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                })
                .accessibilityLabel(dial.rawValue)
                .accessibilityValue(dialLabelValue(dial, r))
            }
        }
        .padding(.horizontal, 4)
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

    private func commit(_ dial: Dial, _ v: Double) {
        switch dial {
        case .iso: apply(.manualExposure(iso: v, seconds: nil))
        case .shutter: apply(.manualExposure(iso: nil, seconds: v))
        case .focus: apply(.focus(v))
        case .balance: apply(.kelvin(v))
        case .bias: apply(.bias(v))
        }
    }

    private func clearPending() {
        draggingFraction = nil
        heldDial = nil
        heldFraction = nil
        heldUntil = 0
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
