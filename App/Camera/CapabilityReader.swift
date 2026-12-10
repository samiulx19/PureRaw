import AVFoundation

enum CapabilityReader {
    static func candidates(_ output: AVCapturePhotoOutput) -> [OSType] {
        guard output.availableRawPhotoFileTypes.contains(.dng) else { return [] }
        return RAWSelection.dngCandidates(
            advertised: output.availableRawPhotoPixelFormatTypes,
            dngCompatible: output.supportedRawPhotoPixelFormatTypes(for: .dng),
            isBayer: AVCapturePhotoOutput.isBayerRAWPixelFormat
        )
    }

    private static func describe(_ format: AVCaptureDevice.Format) -> FormatDescription {
        let description = format.formatDescription
        let size = CMVideoFormatDescriptionGetDimensions(description)
        return FormatDescription(width: size.width, height: size.height,
                                 mediaSubtype: PixelFormat(CMFormatDescriptionGetMediaSubType(description)))
    }

    // Caller owns the session queue. Both readings use committed graphs.
    static func probeVideo(session: AVCaptureSession, device: AVCaptureDevice) -> VideoProbe {
        let output = AVCaptureVideoDataOutput()
        session.beginConfiguration()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            return VideoProbe(activeFormat: nil, pixelFormats: [],
                              unavailableReason: "The session cannot attach a video data output on this lens.")
        }
        session.addOutput(output)
        session.commitConfiguration()
        defer {
            session.beginConfiguration()
            session.removeOutput(output)
            session.commitConfiguration()
        }
        guard output.connection(with: .video) != nil else {
            return VideoProbe(activeFormat: nil, pixelFormats: [],
                              unavailableReason: "The video probe has no camera connection.")
        }
        let formats = output.availableVideoPixelFormatTypes.map(PixelFormat.init)
        return VideoProbe(activeFormat: describe(device.activeFormat), pixelFormats: formats,
                          unavailableReason: formats.isEmpty ? "The video output advertised no pixel formats." : nil)
    }

    static func measure(device: AVCaptureDevice, lens: Lens, output: AVCapturePhotoOutput,
                        videoProbe: VideoProbe) -> LensCapabilities {
        let format = device.activeFormat
        func positiveBound(_ value: Double) -> Double? {
            value.isFinite && value > 0 ? value : nil
        }
        return LensCapabilities(
            measuredAt: Date(), lens: lens, activeFormat: describe(format),
            minISO: positiveBound(Double(format.minISO)), maxISO: positiveBound(Double(format.maxISO)),
            minExposureSeconds: positiveBound(format.minExposureDuration.seconds),
            maxExposureSeconds: positiveBound(format.maxExposureDuration.seconds),
            advertisedRAW: output.availableRawPhotoPixelFormatTypes.map(PixelFormat.init),
            bayerDNGFormats: candidates(output).map(PixelFormat.init), videoProbe: videoProbe
        )
    }
}
