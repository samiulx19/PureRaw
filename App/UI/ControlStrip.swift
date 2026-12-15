import SwiftUI
import UIKit

private enum Dial: String, CaseIterable {
    case iso = "ISO", shutter = "TIME", focus = "FOCUS", balance = "WB", bias = "EV"
}

// Tactile horizontal ruler wheel with fine-adjustment vertical damping, center needle, and haptic detents.
private struct AdjustmentWheel: View {
    let value: Double // Normalized 0...1
    let tickCount: Int
    let hapticsEnabled: Bool
    let onDragChanged: (Double) -> Void
    let onDragEnded: (Double) -> Void

    @State private var dragStartFraction: Double?
    @State private var lastHapticTick: Int = -1

    private let pixelsPerFullTravel: CGFloat = 240

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let centerX = width / 2
            let spacing = pixelsPerFullTravel / CGFloat(max(1, tickCount))

            ZStack {
                Canvas { context, size in
                    let activeOffset = CGFloat(value) * pixelsPerFullTravel
                    for i in 0...tickCount {
                        let x = centerX + CGFloat(i) * spacing - activeOffset
                        guard x >= 4 && x <= size.width - 4 else { continue }
                        let isMajor = i % 5 == 0
                        let h: CGFloat = isMajor ? 16 : 9
                        let dist = abs(x - centerX) / max(1, size.width / 2)
                        let alpha = max(0.12, 1.0 - dist * 0.85)
                        let rect = CGRect(x: x - 0.6, y: (size.height - h) / 2, width: 1.2, height: h)
                        context.fill(Path(rect), with: .color(.white.opacity(isMajor ? alpha * 0.85 : alpha * 0.45)))
                    }
                }

                Capsule()
                    .fill(CameraStyle.accent)
                    .frame(width: 2.2, height: 22)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { gesture in
                        let start = dragStartFraction ?? value
                        if dragStartFraction == nil {
                            dragStartFraction = start
                            lastHapticTick = Int((start * Double(tickCount)).rounded())
                        }
                        // Pulling slightly vertically enables finer precision (down to 0.35x speed).
                        let fineScale = max(0.35, 1.0 - min(0.65, Double(abs(gesture.translation.height)) / 140.0))
                        let delta = Double(-gesture.translation.width / pixelsPerFullTravel) * fineScale
                        let next = min(1.0, max(0.0, start + delta))
                        let currentTick = Int((next * Double(tickCount)).rounded())
                        if hapticsEnabled && currentTick != lastHapticTick {
                            lastHapticTick = currentTick
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                        onDragChanged(next)
                    }
                    .onEnded { gesture in
                        let start = dragStartFraction ?? value
                        let fineScale = max(0.35, 1.0 - min(0.65, Double(abs(gesture.translation.height)) / 140.0))
                        let delta = Double(-gesture.translation.width / pixelsPerFullTravel) * fineScale
                        let finalVal = min(1.0, max(0.0, start + delta))
                        dragStartFraction = nil
                        onDragEnded(finalVal)
                    }
            )
        }
        .frame(height: 36)
    }
}

struct ControlStrip: View {
    @ObservedObject var readout: Readout
    let mode: CameraMode
    let userBiasEV: Double
    let limits: LensControlLimits
    let hapticsEnabled: Bool
    let onModeChange: (CameraMode) -> Void
    let onMatchMeter: () -> Void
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
                    dialBar(dial, r)
                }

                if mode == .manual {
                    manualExposureMeterBar(r)
                    HStack(spacing: 4) {
                        ForEach([Dial.iso, .shutter, .focus, .balance], id: \.self) { dial in
                            dialButton(dial, r)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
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
                        Button(candidate.rawValue.uppercased()) {
                            guard !active else { return }
                            clearPending()
                            selected = nil
                            if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                            onModeChange(candidate)
                        }
                        .font(.caption2.weight(.bold))
                        .tracking(0.6)
                        .foregroundStyle(active ? Color.black : Color.white.opacity(0.75))
                        .padding(.horizontal, 14).frame(height: 26)
                        .background(active ? CameraStyle.accent : Color.white.opacity(0.08), in: Capsule())
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func manualExposureMeterBar(_ r: CameraReadings) -> some View {
        let meter = ExposureMeterReading.from(exposureTargetOffset: r.exposureTargetOffset)
        let accentColor: Color = {
            switch meter.severity {
            case .balanced: return .white.opacity(0.85)
            case .underexposed, .overexposed: return CameraStyle.accent
            case .underexposedSevere, .overexposedSevere: return Color(red: 1.0, green: 0.36, blue: 0.30)
            }
        }()

        return HStack(spacing: 8) {
            Text("MM")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))

            GeometryReader { geo in
                let w = geo.size.width
                let mid = w / 2
                let needleX = mid + CGFloat(meter.clampedFraction) * (w / 2 - 4)
                ZStack(alignment: .leading) {
                    // Baseline track
                    Rectangle()
                        .fill(.white.opacity(0.16))
                        .frame(height: 1.5)
                        .position(x: mid, y: geo.size.height / 2)

                    // Major EV ticks (-3, -2, -1, 0, +1, +2, +3)
                    ForEach(-3...3, id: \.self) { stop in
                        let tx = mid + CGFloat(stop) / 3.0 * (w / 2 - 4)
                        Rectangle()
                            .fill(stop == 0 ? .white.opacity(0.85) : .white.opacity(0.35))
                            .frame(width: stop == 0 ? 1.5 : 1, height: stop == 0 ? 10 : 6)
                            .position(x: tx, y: geo.size.height / 2)
                    }

                    // Active fill from 0 to needle
                    let barX = min(mid, needleX)
                    let barW = max(2, abs(needleX - mid))
                    Rectangle()
                        .fill(accentColor.opacity(0.75))
                        .frame(width: barW, height: 3)
                        .position(x: barX + barW / 2, y: geo.size.height / 2)

                    // Indicator dot
                    Circle()
                        .fill(accentColor)
                        .frame(width: 7, height: 7)
                        .position(x: needleX, y: geo.size.height / 2)
                }
            }
            .frame(height: 14)

            Text(meter.label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(accentColor)
                .frame(minWidth: 50, alignment: .trailing)

            Button {
                clearPending()
                if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                onMatchMeter()
            } label: {
                Text("0 EV")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(abs(meter.offsetEV) >= 0.35 ? Color.black : Color.white.opacity(0.6))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(abs(meter.offsetEV) >= 0.35 ? CameraStyle.accent : Color.white.opacity(0.08),
                                in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(abs(meter.offsetEV) < 0.08)
            .accessibilityLabel("Match manual exposure to hardware meter zero EV")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Manual exposure meter, \(meter.label)")
    }

    private func activeDial(for r: CameraReadings) -> Dial? {
        guard let selected else { return nil }
        if mode == .auto { return selected == .bias && limits.bias != nil ? .bias : nil }
        return selected != .bias && supported(selected, r) ? selected : nil
    }

    private func autoReadout(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.45))
            Text(value).font(.system(.caption, design: .monospaced).weight(.medium))
                .foregroundStyle(.white.opacity(0.82))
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
            if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
        } label: {
            VStack(spacing: 2) {
                Text(dial == .focus && !r.lockedFocus ? "AF" : dial.rawValue)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isSelected ? CameraStyle.accent : Color.white.opacity(0.55))
                Text(displayedText)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(isSelected ? CameraStyle.accent : Color.white)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(isSelected ? Color.white.opacity(0.10) : Color.white.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!isSupported)
        .opacity(isSupported ? 1 : 0.32)
    }

    private func dialLabelValue(_ dial: Dial, _ r: CameraReadings) -> String {
        if selected == dial, let range = rangeFor(dial) {
            let logScale = dial == .iso || dial == .shutter
            if let draggingFraction {
                return display(dial, mappedValue(dial, fraction: draggingFraction, range: range, logScale: logScale))
            }
            if heldDial == dial, let heldFraction, ProcessInfo.processInfo.systemUptime < heldUntil {
                return display(dial, mappedValue(dial, fraction: heldFraction, range: range, logScale: logScale))
            }
        }
        return display(dial, value(dial, r))
    }

    private func mappedValue(_ dial: Dial, fraction: Double, range: AdjustmentRange, logScale: Bool) -> Double {
        let raw = range.value(at: fraction, logarithmic: logScale)
        if dial == .shutter {
            return ShutterSpeedScale.snapIfClose(raw, in: range)
        }
        return raw
    }

    private func supported(_ dial: Dial, _ r: CameraReadings) -> Bool {
        switch dial {
        case .iso, .shutter: return limits.iso != nil && limits.seconds != nil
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
        case .bias: return userBiasEV
        }
    }

    private func display(_ dial: Dial, _ v: Double?) -> String {
        guard let v, v.isFinite else { return "—" }
        switch dial {
        case .iso: return String(format: "%.0f", v)
        case .shutter: return ShutterSpeedScale.format(v)
        case .focus: return String(format: "%.2f", v)
        case .balance: return String(format: "%.0fK", v)
        case .bias: return String(format: "%+.1f", v)
        }
    }

    @ViewBuilder private func dialBar(_ dial: Dial, _ r: CameraReadings) -> some View {
        let range = rangeFor(dial)
        HStack(spacing: 8) {
            if dial == .focus && limits.autoFocus {
                Button("AF") {
                    clearPending()
                    apply(.autofocus)
                    if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                }
                .font(.caption2.weight(.bold))
                .foregroundStyle(!r.lockedFocus ? Color.black : Color.white)
                .padding(.horizontal, 10).frame(height: 32)
                .background(!r.lockedFocus ? CameraStyle.accent : Color.white.opacity(0.12), in: Capsule())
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
                    if hapticsEnabled { UISelectionFeedbackGenerator().selectionChanged() }
                }
                .font(.caption2.monospacedDigit().weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 10).frame(height: 32)
                .background(Color.white.opacity(0.10), in: Capsule())
                .buttonStyle(.plain)
                .accessibilityLabel("Reset exposure compensation to zero")
            }

            if let range, let actual = value(dial, r) ?? (dial == .balance ? (range.low + range.high) / 2 : nil) {
                let logScale = dial == .iso || dial == .shutter
                let currentFraction: Double = {
                    if let draggingFraction { return draggingFraction }
                    if heldDial == dial, let heldFraction, ProcessInfo.processInfo.systemUptime < heldUntil {
                        return heldFraction
                    }
                    return range.fraction(of: actual, logarithmic: logScale)
                }()

                AdjustmentWheel(
                    value: currentFraction,
                    tickCount: dial == .bias ? 30 : 40,
                    hapticsEnabled: hapticsEnabled,
                    onDragChanged: { next in
                        draggingFraction = next
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - lastLiveSend >= 0.09 {
                            lastLiveSend = now
                            commit(dial, mappedValue(dial, fraction: next, range: range, logScale: logScale))
                        }
                    },
                    onDragEnded: { finalFraction in
                        let finalValue = mappedValue(dial, fraction: finalFraction, range: range, logScale: logScale)
                        commit(dial, finalValue)
                        heldDial = dial
                        heldFraction = range.fraction(of: finalValue, logarithmic: logScale)
                        heldUntil = ProcessInfo.processInfo.systemUptime + 0.65
                        draggingFraction = nil
                    }
                )
                .accessibilityLabel("\(dial.rawValue) adjustment dial")
                .accessibilityValue(dialLabelValue(dial, r))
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
    @ObservedObject var analyzer: PreviewAnalyzer
    let mode: HistogramMode

    var body: some View {
        Canvas { context, size in
            let data = analyzer.histogram
            if mode == .luma {
                drawBars(data.luma, in: context, size: size, color: .white.opacity(0.84))
            } else if mode == .rgb {
                let peak = max(data.red.max() ?? 0, max(data.green.max() ?? 0, data.blue.max() ?? 0))
                guard peak > 0 else { return }
                drawChannel(data.red, peak: peak, in: context, size: size, color: Color(red: 1.0, green: 0.30, blue: 0.25).opacity(0.55))
                drawChannel(data.green, peak: peak, in: context, size: size, color: Color(red: 0.25, green: 0.90, blue: 0.42).opacity(0.55))
                drawChannel(data.blue, peak: peak, in: context, size: size, color: Color(red: 0.28, green: 0.58, blue: 1.0).opacity(0.55))
            }
        }
        .frame(width: 102, height: 34).padding(5)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .accessibilityLabel(mode == .rgb ? "Live preview RGB histogram" : "Live preview luminance histogram")
        .allowsHitTesting(false)
    }

    private func drawBars(_ bins: [Int], in context: GraphicsContext, size: CGSize, color: Color) {
        guard let peak = bins.max(), peak > 0 else { return }
        drawChannel(bins, peak: peak, in: context, size: size, color: color)
    }

    private func drawChannel(_ bins: [Int], peak: Int, in context: GraphicsContext, size: CGSize, color: Color) {
        guard !bins.isEmpty, peak > 0 else { return }
        let width = size.width / CGFloat(bins.count)
        var path = Path()
        for (index, count) in bins.enumerated() {
            let h = size.height * CGFloat(count) / CGFloat(peak)
            path.addRect(CGRect(x: CGFloat(index) * width, y: size.height - h, width: width, height: h))
        }
        context.fill(path, with: .color(color))
    }
}

struct ElectronicLevelView: View {
    @ObservedObject var monitor: LevelMonitor

    var body: some View {
        ZStack {
            // Fixed subtle horizon ticks
            HStack(spacing: 48) {
                Rectangle().fill(.white.opacity(0.45)).frame(width: 12, height: 1)
                Rectangle().fill(.white.opacity(0.45)).frame(width: 12, height: 1)
            }
            // Rotating center indicator
            Rectangle()
                .fill(monitor.isLevel ? CameraStyle.accent : .white.opacity(0.85))
                .frame(width: 44, height: monitor.isLevel ? 2.0 : 1.2)
                .rotationEffect(.radians(-monitor.rollRadians))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
