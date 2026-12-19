import XCTest
import Metal
import CoreImage
@testable import PureRAWCore

final class PreviewMetalTests: XCTestCase {
    func testStreetTrimIsBoundedAndIndependentOfISO() {
        XCTAssertEqual(StreetExposure.trimEV(baseline: 0, meanLinearY: 1), 0)
        XCTAssertEqual(StreetExposure.trimEV(baseline: -1, meanLinearY: 1), 0)
        XCTAssertEqual(StreetExposure.trimEV(baseline: 1.6, meanLinearY: 0.20), 0)
        XCTAssertEqual(StreetExposure.trimEV(baseline: 1.6, meanLinearY: .nan), 0)
        XCTAssertEqual(StreetExposure.trimEV(baseline: 1.6, meanLinearY: nil), 0)
        XCTAssertEqual(StreetExposure.trimEV(baseline: 1.6, meanLinearY: 0.48), -0.76, accuracy: 1e-6)
        XCTAssertEqual(StreetExposure.trimEV(baseline: 0.40, meanLinearY: 1), -0.20, accuracy: 1e-6)
        XCTAssertEqual(StreetExposure.trimEV(baseline: 1.63, meanLinearY: 0.75), -1.10)
    }

    func testLivePolicyAndPairing() {
        let policy = MonitorPolicy(lensDeviceType: G31QualificationPolicy.telephotoDeviceType,
                                   allowUnqualified: false, wideOnly: false)
        let selection = RenderSelection.profile(.g5Street)
        let legacy = MonitorMode.legacy(.g5Street, 0)
        XCTAssertEqual(policy.mode(format: .jpeg, selection: selection, iso: 800), .native(.g5(.street), 0))
        XCTAssertEqual(policy.mode(format: .jpeg, selection: selection, iso: 801), legacy)
        let restricted = MonitorPolicy(lensDeviceType: policy.lensDeviceType, allowUnqualified: false, wideOnly: true)
        XCTAssertEqual(restricted.mode(format: .jpeg, selection: selection, iso: 100), legacy)
        let options = SaveOptions(destination: .files, format: .jpeg, selection: selection, logJSON: true)
        let reading = MonitorReading(stamp: PreviewStamp(lensID: "1", generation: 1,
            presentationSeconds: 10, arrivalUptime: 2), format: .jpeg, recipe: options.recipe,
            engine: selection.engine, width: 1080, height: 1440, iso: 100, seconds: 0.01,
            targetOffsetEV: 0, zoom: 1, inputLinearY: 0.18, meanLinearY: 0.20)
        func pair(_ age: Double) -> MonitorPair {
            MonitorPair.select(reading, options: options, lens: "1", generation: 1,
                               sessionNow: 10 + age, uptime: 2 + age, validFrom: 9)
        }
        XCTAssertNotNil(pair(0.055).reading)
        XCTAssertNil(pair(0.155).reading)
        XCTAssertEqual(pair(0.155).rejection, "stale")
        XCTAssertEqual(pair(0.155).ageMS ?? 0, 155, accuracy: 0.001)
    }

    func testBoundsAndRoutes() {
        XCTAssertEqual(PreviewSize.fit(4032,3024), PreviewSize(width:1440,height:1080))
        XCTAssertEqual(PreviewSize.fit(3024,4032), PreviewSize(width:1080,height:1440))
        XCTAssertEqual(PreviewSize.fit(3840,2160), PreviewSize(width:1920,height:1080))
        XCTAssertEqual(PreviewSize.fit(640,480), PreviewSize(width:640,height:480))
        XCTAssertNil(PreviewSize.fit(0,1080))
        for p in ColorProfile.g4Family + ColorProfile.g5Family + ColorProfile.g31Family {
            let selection = RenderSelection.profile(p)
            XCTAssertEqual(MonitorMode(format:.raw, selection:selection), .flat)
            for format in [CaptureFormat.jpeg, .rawAndJPEG] {
                let mode = MonitorMode(format:format, selection:selection)
                if let look = p.g4Look { XCTAssertEqual(mode, .native(.g4(look), selection.recipe.exposure)) }
                if let look = p.g5Look { XCTAssertEqual(mode, .native(.g5(look), selection.recipe.exposure)) }
                if let id = p.g31ProfileID { XCTAssertEqual(mode, .native(.g31(id), selection.recipe.exposure)) }
            }
        }
        XCTAssertNil(MonitorLuma.delta(saved:0,preview:0))
        XCTAssertEqual(MonitorLuma.delta(saved:0.25,preview:0.125),1)
    }

    // Same linear scene at two resolutions. This tests the GPU path and JPEG
    // transfer, without claiming to simulate Apple's video ISP or still AE.
    func test1080MonitorAgainstFullResolutionJPEG() throws {
        let gpu = try PreviewMetal(device: XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let full = PreviewSize(width:4032,height:3024)
        func mean(_ scene: CIImage, _ mode: MonitorMode, _ preview: Bool) throws -> Double {
            let cmd = try XCTUnwrap(gpu.renderer.commandQueue.makeCommandBuffer())
            let tex: MTLTexture
            if preview {
                tex = try gpu.encode(scene, mode:mode, iso:320, command:cmd)
                XCTAssertEqual(tex.width, scene.extent.width == 4032 ? 1440 : 1920)
                XCTAssertEqual(tex.height,1080)
            } else {
                tex = try gpu.develop(scene, size:full, mode:mode, iso:320, command:cmd)
            }
            let meter = try XCTUnwrap(gpu.meter)
            if preview {
                XCTAssertTrue(try meter.encode(input: scene, output: tex, context: gpu.context, command: cmd))
            }
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertNil(cmd.error)
            var image = try XCTUnwrap(CIImage(mtlTexture:tex, options:[.colorSpace:MonitorLuma.srgb]))
            if !preview {
                let bytes = try XCTUnwrap(gpu.context.jpegRepresentation(of:image,colorSpace:MonitorLuma.srgb))
                image = try XCTUnwrap(CIImage(data:bytes))
            }
            let mean = try XCTUnwrap(MonitorLuma.mean(image, context:gpu.context))
            if preview {
                let source = try XCTUnwrap(MonitorLuma.mean(scene, context:gpu.context))
                XCTAssertEqual(try XCTUnwrap(meter.value(0)), source, accuracy: 0.001)
                XCTAssertEqual(try XCTUnwrap(meter.value(1)), mean, accuracy: 0.001)
            }
            return mean
        }
        let colors: [CGFloat] = [0.014,0.06,0.18,0.4,0.8,1.5]
        var chart = CIImage(color: .black).cropped(to: CGRect(x:0,y:0,width:4032,height:3024))
        for (i,y) in colors.enumerated() {
            let color = CIColor(red:y,green:y*0.93,blue:y*0.85,alpha:1,colorSpace:NativeLinearPipeline.rec2020LinearSpace)!
            let patch = CIImage(color:color).cropped(to:CGRect(x:i*672,y:0,width:672,height:3024))
            chart = patch.composited(over:chart)
        }
        var outputs = Set<Int>()
        for p in ColorProfile.g4Family + ColorProfile.g5Family + ColorProfile.g31Family {
            try autoreleasepool {
                let mode = MonitorMode(format:.jpeg,selection:.profile(p))
                let live = try mean(chart,mode,true)
                let jpeg = try mean(chart,mode,false)
                let delta = try XCTUnwrap(MonitorLuma.delta(saved:jpeg,preview:live))
                print("MONITOR \(p.rawValue) live=\(live) jpeg=\(jpeg) deltaEV=\(delta)")
                XCTAssertLessThanOrEqual(abs(delta),0.05)
                if p.g4Look != nil { outputs.insert(Int(live*100000)) }
            }
        }
        XCTAssertEqual(outputs.count,3)
        let gray = CIImage(color:CIColor(red:0.18,green:0.18,blue:0.18,alpha:1,
                                         colorSpace:NativeLinearPipeline.rec2020LinearSpace)!)
            .cropped(to:CGRect(x:0,y:0,width:1920,height:1080))
        XCTAssertEqual(try mean(gray,.flat,true),0.18,accuracy:0.004)
    }
}
