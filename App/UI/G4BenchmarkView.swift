import SwiftUI

struct G4BenchmarkView: View {
    @State private var running = false
    @State private var report = ""

    var body: some View {
        Button(running ? "Testing G4…" : "Run G4 12 MP benchmark") {
            running = true
            report = ""
            DispatchQueue.global(qos: .userInitiated).async {
                let text: String
                do {
                    let rows = try G4Benchmark.run()
                    text = rows.map(\.summary).joined(separator: "\n")
                        + "\nSynthetic GPU development only. Peak samples app footprint during 8-bit tiles."
                } catch {
                    text = error.localizedDescription
                }
                DispatchQueue.main.async {
                    report = text
                    running = false
                }
            }
        }
        .disabled(running)
        if !report.isEmpty {
            Text(report).font(.caption.monospaced()).textSelection(.enabled)
            ShareLink(item: report) { Label("Share G4 measurements", systemImage: "square.and.arrow.up") }
        }
    }
}
