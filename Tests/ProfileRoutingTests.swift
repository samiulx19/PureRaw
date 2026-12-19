import XCTest
import CoreImage
import Metal
@testable import PureRAWCore

final class ProfileRoutingTests: XCTestCase {
    private func route(_ s: RenderSelection) -> EngineRoutingDecision {
        G31QualificationPolicy.route(requestedMode: s.engine, profile: s.profile,
            lensDeviceType: G31QualificationPolicy.wideDeviceType, iso: 100, allowUnqualifiedG31: false)
    }

    func testPickerRoundTripAndFrozenShutter() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Set(RenderSelection.choices.map(\.key)).count, 13)
        XCTAssertEqual(RenderSelection.restore(prefs).profile, .documentary)
        for selection in RenderSelection.choices {
            selection.persist(prefs)
            XCTAssertEqual(RenderSelection.restore(prefs), selection)
            let options = SaveOptions(destination: .files, format: .rawAndJPEG, selection: selection, logJSON: true)
            let next = selection.switching(to: selection.engine == .g4NativeMetal ? .g31NativeMetal : .g4NativeMetal)
            next.persist(prefs)
            XCTAssertEqual(RenderSelection.restore(prefs),next)
            XCTAssertEqual(options.selection, selection)
            let result = route(options.selection)
            if let look = options.recipe.profile.g4Look {
                XCTAssertEqual(selection.engine, .g4NativeMetal)
                XCTAssertEqual(result.native, .g4(look))
                XCTAssertFalse(result.useNativeG31)
            } else if let look = options.recipe.profile.g5Look {
                XCTAssertEqual(selection.engine, .g5ExperimentalMetal)
                XCTAssertEqual(result.native, .g5(look))
                XCTAssertFalse(result.useNativeG31)
            } else if selection.engine == .v1Legacy {
                XCTAssertNil(result.native)
            } else {
                XCTAssertEqual(selection.engine, .g31NativeMetal)
                XCTAssertEqual(result.native, .g31(try XCTUnwrap(selection.profile.g31ProfileID)))
            }
        }
        for id in G31ProfileID.allCases {
            let s = RenderSelection.profile(id.colorProfile)
            XCTAssertEqual(route(s).native, .g31(id))
        }
    }

    func testBuild12MigrationAndStaleRecipe() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        var old = ProcessingRecipe.defaultRecipe(for: .g4Cinema)
        old.exposure = -0.75
        RenderSelection(recipe: old).persist(prefs)
        prefs.set("G3.1 Native Metal (Beta)", forKey: "renderingEngineMode")
        let restored = RenderSelection.restore(prefs)
        XCTAssertEqual(restored.engine, .g4NativeMetal)
        XCTAssertEqual(restored.recipe, old)
        restored.persist(prefs)
        XCTAssertEqual(prefs.string(forKey: "renderingEngineMode"), "G4 Native Metal")
        prefs.set("G4 Natural", forKey: "colorProfile")
        XCTAssertEqual(RenderSelection.restore(prefs), .profile(.g4Natural))
        prefs.set("Classic", forKey: "colorProfile")
        XCTAssertEqual(RenderSelection.restore(prefs), .profile(.classic))
    }

    // Uncompressed 16-bit RGGB little-endian TIFF/DNG. Neutral one-stop patches.
    private func wedge(baseline: (Int, Int)? = nil) -> Data {
        let w = 640, h = 480
        var bytes = Data()
        func short(_ n: Int) {
            bytes.append(UInt8(truncatingIfNeeded:n))
            bytes.append(UInt8(truncatingIfNeeded:n >> 8))
        }
        func long(_ n: Int) { short(n); short(n >> 16) }
        func tag(_ key: Int, _ type: Int, _ n: Int, _ value: Int) {
            short(key); short(type); long(n); long(value)
        }
        let count = baseline == nil ? 24 : 25
        let model = Array("PureRAW Synthetic\0".utf8)
        let text = 8 + 2 + 12*count + 4
        let matrix = text + model.count
        let neutral = matrix + 72
        let pixels = neutral + 24 + (baseline == nil ? 0 : 8)
        short(0x4949); short(42); long(8); short(count)
        tag(254,4,1,0); tag(256,4,1,w); tag(257,4,1,h); tag(258,3,1,16)
        tag(259,3,1,1); tag(262,3,1,32803); tag(273,4,1,pixels); tag(274,3,1,1)
        tag(277,3,1,1); tag(278,4,1,h); tag(279,4,1,w*h*2); tag(284,3,1,1)
        tag(33421,3,2,0x00020002); tag(33422,1,4,0x02010100)
        tag(50706,1,4,0x0401); tag(50707,1,4,0x0101); tag(50708,2,model.count,text)
        tag(50710,1,3,0x020100); tag(50711,3,1,1); tag(50714,3,1,64)
        tag(50717,4,1,4095); tag(50721,10,9,matrix); tag(50728,5,3,neutral)
        if baseline != nil { tag(50730,10,1,neutral + 24) }
        tag(50778,3,1,21)
        long(0); bytes.append(contentsOf:model)
        for n in [1052,0,0,0,1000,0,0,0,918] { long(n); long(1000) }
        for _ in 0..<3 { long(1); long(1) }
        if let baseline { long(baseline.0); long(baseline.1) }
        XCTAssertEqual(bytes.count,pixels)
        var row = Data()
        for level in [128,256,512,1024,2048] {
            for _ in 0..<128 { row.append(UInt8(truncatingIfNeeded:level+64)); row.append(UInt8((level+64) >> 8)) }
        }
        for _ in 0..<h { bytes.append(row) }
        return bytes
    }

    func testFlatDNGCopyAndThumbnailIntegrity() throws {
        let source = wedge(baseline: (67055,41126))
        let flat = try XCTUnwrap(FlatRAW.export(source))
        XCTAssertEqual(source, wedge(baseline: (67055,41126)))
        XCTAssertEqual(flat.prefix(source.count).suffix(640*480*2), source.suffix(640*480*2))
        let raw = try XCTUnwrap(CIRAWFilter(imageData: flat, identifierHint: "com.adobe.raw-image"))
        XCTAssertEqual(raw.baselineExposure, 0, accuracy: 0.0001)
        let thumb = try XCTUnwrap(FlatRAW.thumbnail(flat, maxEdge: 320))
        XCTAssertEqual(thumb.width, 320)
        XCTAssertEqual(thumb.height, 240)
        XCTAssertEqual(thumb.bitsPerComponent,8)
        XCTAssertNil(FlatRAW.export(wedge()))
        XCTAssertNil(FlatRAW.export(Data(source.prefix(36))))
    }

    func testG4KeepsPerFileBaselineWithoutExtraExposure() throws {
        for tag in [(67055, 41126), (1931, 116668), (21753, 37187)] {
            let bytes = wedge(baseline: tag)
            for look in G4Look.allCases {
                let filter = try XCTUnwrap(CIRAWFilter(imageData: bytes, identifierHint: "com.adobe.raw-image"))
                let expected = Float(tag.0) / Float(tag.1)
                filter.exposure = 0.75
                NativeLinearPipeline.configure(filter, for: .g4(look))
                XCTAssertEqual(filter.baselineExposure, expected, accuracy: 0.0001)
                XCTAssertEqual(filter.exposure, 0)
                XCTAssertEqual(filter.shadowBias, 0)
                XCTAssertFalse(filter.isLensCorrectionEnabled)
                XCTAssertNotNil(filter.outputImage)
            }
        }
    }

    func testBayerToLinearMetalAndSingleSRGBEncoding() throws {
        let filter = try XCTUnwrap(CIRAWFilter(imageData:wedge(),identifierHint:"com.adobe.raw-image"))
        NativeLinearPipeline.configure(filter, for: .g4(.authentic))
        XCTAssertEqual(filter.shadowBias,0)
        let image = try XCTUnwrap(filter.outputImage)
        let w = Int(image.extent.width), h = Int(image.extent.height)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pool = G31MetalTilePool(device:device)
        for floats in [true,false] {
            try pool.ensureAllocated(width:w, stripHeight:h, outHeight:h, needMicro:true, needFloatOut:floats)
        }
        let input = try XCTUnwrap(pool.inRec2020)
        XCTAssertEqual(input.pixelFormat,.rgba32Float)
        let decode = try XCTUnwrap(queue.makeCommandBuffer())
        let dest = NativeLinearPipeline.destination(input,decode)
        XCTAssertEqual(dest.colorSpace?.name as String?, CGColorSpace.extendedLinearITUR_2020 as String)
        let ctx = NativeLinearPipeline.context(device)
        let task = try ctx.startTask(toRender:image,from:image.extent,to:dest,at:.zero)
        decode.commit()
        try task.waitUntilCompleted()
        decode.waitUntilCompleted()
        XCTAssertNil(decode.error)
        var line = [SIMD4<Float>](repeating:.zero,count:w)
        let region = MTLRegionMake2D(0,h/2,w,1)
        input.getBytes(&line,bytesPerRow:w*16,from:region,mipmapLevel:0)
        let centers = [1,3,5,7,9].map { w * $0 / 10 }
        let values = centers.map { line[$0].y }
        XCTAssertGreaterThan(values[0],0)
        for i in 1..<4 { XCTAssertEqual(values[i]/values[i-1],2,accuracy:0.05) }
        let renderer = try G4Metal(device:device)
        var results = Set<Data>()
        for profile in ColorProfile.g4Family {
            guard case .g4(let look) = route(.profile(profile)).native else {
                return XCTFail("Selected G4 profile missed its Metal route")
            }
            let counts = try XCTUnwrap(device.makeBuffer(length:8,options:.storageModeShared))
            counts.contents().initializeMemory(as:UInt32.self,repeating:0,count:2)
            for floats in [true,false] {
                let cmd = try XCTUnwrap(queue.makeCommandBuffer())
                try renderer.encode(cmd,pool:pool,look:look,strip:h,rows:h,top:0,fullHeight:h,ev:0,iso:100,
                                    counters:counts,floatOutput:floats)
                cmd.commit()
                cmd.waitUntilCompleted()
                XCTAssertNil(cmd.error)
            }
            let fp = try XCTUnwrap(pool.outF32)
            let u8 = try XCTUnwrap(pool.outU8)
            XCTAssertEqual(u8.pixelFormat,.rgba8Unorm)
            fp.getBytes(&line,bytesPerRow:w*16,from:region,mipmapLevel:0)
            var codes = [UInt8](repeating:0,count:w*4)
            u8.getBytes(&codes,bytesPerRow:w*4,from:region,mipmapLevel:0)
            for x in centers {
                for c in 0..<3 {
                    let l = Double(line[x][c])
                    let encoded = l <= 0.0031308 ? 12.92*l : 1.055*pow(l,1/2.4)-0.055
                    XCTAssertEqual(Double(codes[4*x+c]),255*encoded,accuracy:1)
                }
            }
            results.insert(Data(codes))
        }
        XCTAssertEqual(results.count,3)
        print("G4TRANSFER \(values) · \(results.count) distinct profiles")
    }
}
