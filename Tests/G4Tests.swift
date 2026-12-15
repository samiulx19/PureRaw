import XCTest
@testable import PureRAWCore

final class G4Tests: XCTestCase {
    func testG4Routing() {
        for profile in ColorProfile.g4Family {
            XCTAssertNotNil(profile.g4Look)
            func native(_ mode: RenderingEngineMode, _ iso: Double, _ lens: String, _ override: Bool) -> Bool {
                G31QualificationPolicy.route(requestedMode: mode, profile: profile,
                    lensDeviceType: lens, iso: iso, allowUnqualifiedG31: override).native == .g4(profile.g4Look!)
            }
            let wide = G31QualificationPolicy.wideDeviceType
            XCTAssertTrue(native(.g4NativeMetal,800,wide,false))
            XCTAssertTrue(native(.g31NativeMetal,800,wide,false))
            XCTAssertFalse(native(.g31NativeMetal,801,wide,false))
            XCTAssertFalse(native(.g31NativeMetal,100,G31QualificationPolicy.telephotoDeviceType,false))
            XCTAssertTrue(native(.g31NativeMetal,801,wide,true))
            XCTAssertFalse(native(.v1Legacy,100,wide,true))
        }
    }

    func testG4Metal() throws {
        do {
            let rows = try G4Benchmark.run()
            XCTAssertEqual(rows.count,3)
            for r in rows {
                print("G4RESULT \(r.summary)")
                XCTAssertLessThan(r.p99,0.0002)
                XCTAssertLessThanOrEqual(r.maxCode,2)
                XCTAssertGreaterThan(r.peakMB,0)
                XCTAssertGreaterThan(r.gpuMS,0)
                XCTAssertLessThan(r.poolMB,85)
            }
        } catch {
            print("G4ERROR \(error.localizedDescription)")
            throw error
        }
    }
}
