import SwiftUI

struct QuickToolsSheet: View {
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss

    @Binding var peakingColor: PeakingColor
    @Binding var peakingSensitivity: Double
    @Binding var zebraThreshold: ZebraThreshold
    @Binding var shadowWarning: Bool
    @Binding var histogramMode: HistogramMode
    @Binding var levelEnabled: Bool
    @Binding var guide: CompositionGuide
    @Binding var selfTimer: SelfTimerOption

    let captureOptions: SaveOptions
    let activeLensID: String?

    @State private var intervalSeconds: Double = 5
    @State private var frameLimitIndex: Int = 1 // 0=5, 1=10, 2=20, 3=50, 4=Continuous
    @State private var initialDelay: Int = 0
    @State private var lockAEAF: Bool = true
    @State private var showAstroGuide = false

    private let frameLimitChoices: [(label: String, value: Int?)] = [
        ("5", 5), ("10", 10), ("20", 20), ("50", 50), ("∞", nil)
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Peaking overlay", selection: $peakingColor) {
                        ForEach(PeakingColor.allCases) { c in Text(c.rawValue).tag(c) }
                    }
                    .pickerStyle(.segmented)

                    if peakingColor.isEnabled {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Sensitivity").font(.caption)
                                Spacer()
                                Text("\(Int((peakingSensitivity * 100).rounded()))%").font(.caption.monospacedDigit())
                            }
                            Slider(value: $peakingSensitivity, in: 0.1...1.0)
                        }
                    }
                } header: {
                    Text("Focus Peaking")
                } footer: {
                    Text("Estimated focus aid based on preview luminance edges, not direct measurement of optical focus. Never baked into saved photos.")
                }

                Section {
                    Picker("Highlight zebras", selection: $zebraThreshold) {
                        ForEach(ZebraThreshold.allCases) { z in Text(z.label).tag(z) }
                    }
                    .pickerStyle(.segmented)
                    Toggle("Shadow warning (≤ 3% preview luma)", isOn: $shadowWarning)
                } header: {
                    Text("Exposure Zebras")
                } footer: {
                    Text("Preview-based warnings reflect display-referred preview brightness, not exact Bayer RAW highlight headroom.")
                }

                Section("Guides & Telemetry") {
                    Picker("Histogram", selection: $histogramMode) {
                        ForEach(HistogramMode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)

                    Picker("Composition guide", selection: $guide) {
                        ForEach(CompositionGuide.allCases) { g in Text(g.rawValue).tag(g) }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Electronic level (Core Motion)", isOn: $levelEnabled)

                    Picker("Self-timer", selection: $selfTimer) {
                        ForEach(SelfTimerOption.allCases) { t in Text(t.label).tag(t) }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Picker("Auto exposure strategy", selection: Binding(
                        get: { camera.state.exposureStrategy },
                        set: { camera.setExposureStrategy($0, lensID: activeLensID) }
                    )) {
                        ForEach(ExposureStrategy.allCases) { s in Text(s.shortLabel).tag(s) }
                    }
                    .pickerStyle(.segmented)

                    Picker("Preview pipeline", selection: Binding(
                        get: { camera.state.previewMode },
                        set: { camera.setPreviewMode($0) }
                    )) {
                        ForEach(PreviewPipelineMode.allCases) { p in Text(p.shortLabel).tag(p) }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Reduce ISP local tone mapping", isOn: Binding(
                        get: { camera.state.reduceISPToneMapping },
                        set: { camera.setReduceISPToneMapping($0) }
                    ))
                } header: {
                    Text("Exposure & Preview Reliability")
                } footer: {
                    Text(camera.state.g4Metering ? "G4 Auto offsets before user EV · Standard −0.45 EV · Balanced RAW −0.80 EV · Highlight Priority −1.20 EV." : "Balanced RAW (RAW) guards midtone visibility while bounding highlight clipping. Highlight Priority (HL) protects large bright regions with a midtone floor. Exposure-Aware Metal (Beta) renders ISP YCbCr frames with reduced shadow lifting; it is a validated preview approximation, not exact linear sensor RAW.")
                }

                Section {
                    if camera.state.intervalState.isRunning {
                        LabeledContent("Captured frames", value: "\(camera.state.intervalState.capturedFrames)")
                        LabeledContent("Effective interval", value: String(format: "%.1fs", camera.state.intervalState.effectiveInterval))
                        Button("Stop intervalometer", role: .destructive) {
                            camera.stopIntervalometer()
                            dismiss()
                        }
                    } else {
                        Stepper("Interval: \(Int(intervalSeconds))s", value: $intervalSeconds, in: 2...60, step: 1)
                        Picker("Frames", selection: $frameLimitIndex) {
                            ForEach(0..<frameLimitChoices.count, id: \.self) { i in
                                Text(frameLimitChoices[i].label).tag(i)
                            }
                        }
                        .pickerStyle(.segmented)
                        Picker("Initial delay", selection: $initialDelay) {
                            Text("0s").tag(0); Text("3s").tag(3); Text("5s").tag(5); Text("10s").tag(10)
                        }
                        .pickerStyle(.segmented)
                        Toggle("Lock AE/AF before series", isOn: $lockAEAF)

                        Button {
                            guard let id = activeLensID else { return }
                            let cfg = IntervalometerConfig(
                                intervalSeconds: intervalSeconds,
                                frameLimit: frameLimitChoices[frameLimitIndex].value,
                                initialDelaySeconds: initialDelay,
                                lockAEAF: lockAEAF
                            )
                            camera.startIntervalometer(lensID: id, options: captureOptions, config: cfg)
                            dismiss()
                        } label: {
                            Label("Start Intervalometer (\(captureOptions.format.rawValue))", systemImage: "timer.circle.fill")
                        }
                        .disabled(activeLensID == nil || !camera.state.canCapture)
                    }

                    if let reportURL = camera.state.lastIntervalReport {
                        ShareLink(item: reportURL) {
                            Label("Share last interval session JSON", systemImage: "square.and.arrow.up")
                        }
                    }

                    DisclosureGroup("Astrophotography guidance", isExpanded: $showAstroGuide) {
                        Text("Mount the iPhone securely on a tripod, switch to MANUAL mode, set Focus near 0.90–1.00 using Focus Peaking on a bright star, and use RAW format with a 3–5s initial delay to avoid tripod shake. PureRAW uses only the lens’s actual hardware exposure limits and preserves every original DNG.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Intervalometer & Astrophotography")
                }
            }
            .navigationTitle("Pro Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(CameraStyle.accent)
    }
}
