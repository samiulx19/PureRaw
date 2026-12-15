import Foundation
import Metal
import simd
import Darwin

/// Same 12 MP synthetic Lab oracle on host and device. No camera or library access.
enum G4Benchmark {
    static let w = 4032, h = 3024
    struct Result {
        let name: String
        let p99: Float
        let maxCode: Int
        let gpuMS: Double
        let peakMB: Double
        let poolMB: Double

        var summary: String {
            String(format: "%@ p99 %.7f U8 %d GPU %.1fms peak %.1fMiB", name, p99, maxCode, gpuMS, peakMB)
        }
    }

    static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
    }

    private static func ok(_ c: SIMD3<Float>) -> SIMD3<Float> {
        typealias M = G31ColorMatrices
        let l = cbrtf(simd_dot(M.lms_r0,c))
        let m = cbrtf(simd_dot(M.lms_r1,c))
        let s = cbrtf(simd_dot(M.lms_r2,c))
        let v = SIMD3<Float>(l,m,s)
        return SIMD3(simd_dot(M.lab_r0,v),simd_dot(M.lab_r1,v),simd_dot(M.lab_r2,v))
    }

    private static let fixture = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void pattern(texture2d<float, access::write> dst [[texture(0)]],
                        constant uint& start [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        uint x=p.x, y=p.y+start;
        float gain=exp2(float(min(1,int((x/126)%16)-10)));
        float t=(float((x*17+y*29)%41)-20.0f)/512.0f;
        float3 c=float3((x/37+y/71)%32,(x/93+y/23)%32,(x/63+y/47)%32);
        dst.write(float4((.125f+c/32.0f+t)*gain,1.0f),p);
    }
    """

    static func run() throws -> [Result] {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw G31MetalError.metalUnavailable
        }
        let renderer = try G4Metal(device: device)
        let lib = try device.makeLibrary(source: fixture, options: nil)
        guard let fn = lib.makeFunction(name: "pattern") else { throw G31MetalError.pipelineCreationFailed("pattern") }
        let pattern = try device.makeComputePipelineState(function: fn)
        let xs = Array(stride(from: 0,to: w,by: 47)) + [w-1]
        var ySet = Set(stride(from: 0,to: h,by: 43))
        ySet.insert(h-1)
        for y in stride(from: 256,to: h,by: 256) { ySet.insert(y-1); ySet.insert(y) }
        let ys = ySet.sorted()
        let halo = 2*G4Metal.radius(w)
        var results = [Result]()
        for look in G4Look.allCases {
            let oracle = try look.asset("g4ref")
            let count = xs.count*ys.count
            guard oracle.count == count*15 else { throw G31MetalError.commandBufferFailed("Invalid oracle") }
            var errors = [Float]()
            var maxCode = 0
            var ms = 0.0, peak = -1.0, poolMB = 0.0
            for floats in [true,false] {
                try autoreleasepool {
                    let pool = G31MetalTilePool(device: device)
                    try pool.ensureAllocated(width: w, stripHeight: 256+2*halo, outHeight: 256,
                                             needMicro: true, needFloatOut: floats)
                    guard let input = pool.inRec2020, let output = floats ? pool.outF32 : pool.outU8,
                          let counters = device.makeBuffer(length: 8,options: .storageModeShared) else {
                        throw G31MetalError.textureAllocationFailed
                    }
                    counters.contents().initializeMemory(as: UInt32.self,repeating: 0,count: 2)
                    if !floats { poolMB = Double(pool.estimatedPoolBytes)/1048576 }
                    for row in stride(from: 0,to: h,by: 256) {
                        try autoreleasepool {
                            let lo = max(0,row-halo), rows = min(256,h-row)
                            let strip = min(h,row+rows+halo)-lo
                            guard let seed = queue.makeCommandBuffer(), let enc = seed.makeComputeCommandEncoder(),
                                  let cmd = queue.makeCommandBuffer() else { throw G31MetalError.metalUnavailable }
                            var first = UInt32(lo)
                            enc.setComputePipelineState(pattern)
                            enc.setBytes(&first,length: 4,index: 0)
                            enc.setTexture(input,index: 0)
                            enc.dispatchThreads(MTLSize(width:w,height:strip,depth:1),
                                                threadsPerThreadgroup:MTLSize(width:16,height:8,depth:1))
                            enc.endEncoding()
                            seed.commit()
                            try renderer.encode(cmd,pool:pool,look:look,strip:strip,rows:rows,top:row-lo,
                                                fullHeight:h,ev:0,iso:320,counters:counters,floatOutput:floats)
                            cmd.commit()
                            cmd.waitUntilCompleted()
                            if let error = seed.error ?? cmd.error { throw error }
                            if !floats {
                                ms += 1000*max(0,cmd.gpuEndTime-cmd.gpuStartTime)
                                peak = max(peak,footprint())
                            }
                            var line = [SIMD4<Float>](repeating:.zero,count:w)
                            for (iy,y) in ys.enumerated() where y >= row && y < row+rows {
                                line.withUnsafeMutableBytes { bytes in
                                    output.getBytes(bytes.baseAddress!,bytesPerRow:w*(floats ? 16 : 4),
                                                    from:MTLRegionMake2D(0,y-row,w,1),mipmapLevel:0)
                                    for (ix,x) in xs.enumerated() {
                                        let i = iy*xs.count+ix
                                        if floats {
                                            let v = bytes.load(fromByteOffset:16*x,as:SIMD4<Float>.self)
                                            let ref = oracle.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> SIMD3<Float> in
                                                func at(_ j: Int) -> Float {
                                                    p.loadUnaligned(fromByteOffset:12*i+j,as:Float.self)
                                                }
                                                return SIMD3(at(0),at(4),at(8))
                                            }
                                            errors.append(simd_distance(ok(SIMD3(v.x,v.y,v.z)),ref))
                                        } else {
                                            for c in 0..<3 {
                                                let delta = Int(bytes[x*4+c])-Int(oracle[count*12+3*i+c])
                                                maxCode = max(maxCode,abs(delta))
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            guard errors.count==count, errors.allSatisfy({ $0.isFinite }) else {
                throw G31MetalError.commandBufferFailed("Invalid G4 parity samples")
            }
            errors.sort()
            results.append(Result(name:look.rawValue,p99:errors[Int(Double(count-1)*0.99)],
                                  maxCode:maxCode,gpuMS:ms,peakMB:peak,poolMB:poolMB))
        }
        return results
    }
}
