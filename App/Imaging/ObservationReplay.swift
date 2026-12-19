import Foundation

// No library writes or live controls. Replay the same delivered bytes in the same
// execution context as the live render, alternating off/on to expose warm-up bias.
struct ObservationReplay {
    let folder: URL
    let recipe: ProcessingRecipe
    let mode: RenderingEngineMode
    let lens: String
    let iso: Double?
    let overrideEnabled: Bool
    var restrictG4ToWideOnly: Bool = false
    var textureMode: TextureNoiseMode = .leicaOrganic
    var decodingPolicy: RawDecodingPolicy = .g4Legacy
    let dngHash: String

    struct Pass: Encodable {
        let tapped: Bool
        let wallMS: Double
        let tapMS: Double
        let jpegSHA256: String
        let actualEngine: String?
        let profile: String?
    }

    struct Report: Encodable {
        let capture: String
        let dngSHA256: String
        let savedJPEGHash: String
        let passes: [Pass]
        let identical: Bool
        let deltaMS: Double
        let deltaPercent: Double
    }

    func run(engine: RawEngine) throws -> (URL, String) {
        let source = try Data(contentsOf: folder.appendingPathComponent("original.dng"))
        guard DecoderQualificationCodec.sha256Hex(source) == dngHash else {
            throw CameraFailure("Original DNG changed since capture.")
        }
        let saved = try Data(contentsOf: folder.appendingPathComponent("rendered.jpg"))
        let hash = DecoderQualificationCodec.sha256Hex(saved)
        var results = [Pass]()
        for tapped in [false, true, true, false] {
            let thermal = ProcessInfo.processInfo.thermalState
            guard thermal != .serious && thermal != .critical else {
                throw CameraFailure("Replay stopped for heat. Let the device cool.")
            }
            let pass = try autoreleasepool { () throws -> Pass in
                let tap = tapped ? RenderObservation() : nil
                let context = RenderContext(engineMode: mode, lensDeviceType: lens, captureISO: iso,
                                            allowUnqualifiedG31: overrideEnabled,
                                            restrictG4ToWideOnly: restrictG4ToWideOnly,
                                            textureMode: textureMode,
                                            decodingPolicy: decodingPolicy,
                                            observation: tap)
                let start = ProcessInfo.processInfo.systemUptime
                let result = try engine.render(dngData: source, recipe: recipe, context: context)
                let wall = (ProcessInfo.processInfo.systemUptime - start) * 1000
                if let tap, tap.encodedRGB == nil || (tap.linear?.rgb ?? tap.legacyRGB ?? []).isEmpty {
                    throw CameraFailure("Missing diagnostic samples during replay.")
                }
                return Pass(tapped: tapped, wallMS: wall, tapMS: tap?.tapMS ?? 0,
                    jpegSHA256: DecoderQualificationCodec.sha256Hex(result.data),
                    actualEngine: result.diagnostics.renderingEngine, profile: result.diagnostics.profileID)
            }
            results.append(pass)
        }
        let off = (results[0].wallMS + results[3].wallMS) / 2
        let delta = (results[1].wallMS + results[2].wallMS) / 2 - off
        let identical = results.allSatisfy { $0.jpegSHA256 == hash }
        let report = Report(capture: folder.lastPathComponent, dngSHA256: dngHash, savedJPEGHash: hash,
            passes: results, identical: identical, deltaMS: delta, deltaPercent: 100 * delta / max(0.001, off))
        let url = folder.appendingPathComponent("replay-\(UUID().uuidString).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: url, options: .atomic)
        let verdict = identical ? "All JPEG hashes match" : "JPEG mismatch — investigate"
        return (url, verdict + String(format: " · tap delta %+.1f ms", delta))
    }
}
