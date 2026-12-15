import Foundation
import CryptoKit
import Metal

enum G4Look: String, CaseIterable {
    case natural = "Natural", authentic = "Authentic", cinema = "Cinema"

    var id: String { "pureraw.g4." + rawValue.lowercased() }
    var hash: String {
        switch self {
        case .natural: return "c4c3ecd3cc58686232a49d0219e55dcd692e2a9d5be649bac28c192f3bbe66fa"
        case .authentic: return "7b5a2f4e9f071f4c9f7b4e0e39e5ca2dcd50881c6fc7c28f13f734f3eb05a659"
        case .cinema: return "40fd8651167384d625695e4b5670856d24e6948149a18fd12545ed0328c47502"
        }
    }

    func asset(_ ext: String) throws -> Data {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: rawValue, withExtension: ext) else {
            throw G31MetalError.commandBufferFailed("Missing \(rawValue).\(ext)")
        }
        let data = try Data(contentsOf: url)
        if ext == "g4lut" {
            guard data.count == 33*33*33*12,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else {
                throw G31MetalError.commandBufferFailed("G4 table integrity check failed")
            }
        }
        return data
    }

    var strengths: SIMD2<Float> {
        switch self {
        case .natural: return SIMD2(0.12, 0.022)
        case .authentic: return SIMD2(0.29, 0.042)
        case .cinema: return SIMD2(0.16, 0.014)
        }
    }
}

// Compiled only on first G4 use. Share the existing reflect-101 box and guided
// kernels and the tile pool, leaving the four G3.1 paths independent of G4.
final class G4Metal {
    private let extract, horizontal, vertical, coefficients, guided, finish: MTLComputePipelineState
    private let tables: [G4Look: MTLBuffer]

    static func radius(_ longEdge: Int) -> Int {
        max(3, Int((14 * Double(longEdge) / 4032).rounded(.toNearestOrEven)))
    }

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: G31MetalRenderer.metalSource + "\n" + Self.source, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let f = library.makeFunction(name: name) else { throw G31MetalError.pipelineCreationFailed(name) }
            return try device.makeComputePipelineState(function: f)
        }
        extract = try pipeline("g4_extract")
        horizontal = try pipeline("g31_box_rg_h")
        vertical = try pipeline("g31_box_rg_v")
        coefficients = try pipeline("g31_guided_ab")
        guided = try pipeline("g31_guided_apply")
        finish = try pipeline("g4_finish")
        var loaded = [G4Look: MTLBuffer]()
        for look in G4Look.allCases {
            let data = try look.asset("g4lut")
            guard let buffer = data.withUnsafeBytes({ bytes in
                device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }) else { throw G31MetalError.textureAllocationFailed }
            loaded[look] = buffer
        }
        tables = loaded
    }

    private struct Box { var w, h, radius: Int32; var eps: Float }
    private struct Params {
        var width, height, rows, top: Int32
        var evScale, noiseGate, medium, fine: Float
        var authentic, encode: Int32
    }

    func encode(_ cmd: MTLCommandBuffer, pool: G31MetalTilePool, look: G4Look,
                strip: Int, rows: Int, top: Int, fullHeight: Int, ev: Double, iso: Double,
                counters: MTLBuffer, floatOutput: Bool = false) throws {
        guard let input = pool.inRec2020, let z = pool.zTex, let a = pool.rgScratchA,
              let b = pool.rgScratchB, let c = pool.rgScratchC,
              let near = pool.zFine, let wide = pool.zBase, let lut = tables[look],
              let dst = floatOutput ? pool.outF32 : pool.outU8,
              let enc = cmd.makeComputeCommandEncoder() else { throw G31MetalError.textureAllocationFailed }
        defer { enc.endEncoding() }
        let w = input.width
        var p = Params(width: Int32(w), height: Int32(strip), rows: Int32(rows), top: Int32(top),
                       evScale: Float(exp2(ev)), noiseGate: Float(min(1, sqrt(160 / max(1, iso)))),
                       medium: look.strengths.x, fine: look.strengths.y,
                       authentic: look == .authentic ? 1 : 0, encode: floatOutput ? 0 : 1)
        func dispatch(_ ps: MTLComputePipelineState, _ textures: [MTLTexture], _ h: Int) {
            enc.setComputePipelineState(ps)
            for (i, tex) in textures.enumerated() { enc.setTexture(tex, index: i) }
            let x = ps.threadExecutionWidth
            let y = min(8, ps.maxTotalThreadsPerThreadgroup / x)
            enc.dispatchThreadgroups(MTLSize(width: (w+x-1)/x, height: (h+y-1)/y, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: x, height: y, depth: 1))
        }
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(extract, [input,z], strip)
        func filter(_ radius: Int, _ eps: Float, _ output: MTLTexture) {
            var box = Box(w: Int32(w), h: Int32(strip), radius: Int32(radius), eps: eps)
            enc.setBytes(&box, length: MemoryLayout<Box>.stride, index: 0)
            dispatch(horizontal,[z,a],strip)
            dispatch(vertical,[a,b],strip)
            dispatch(coefficients,[b,c],strip)
            dispatch(horizontal,[c,a],strip)
            dispatch(vertical,[a,b],strip)
            dispatch(guided,[z,b,output],strip)
        }
        filter(2, 0.045*0.045, near)
        filter(Self.radius(max(w,fullHeight)), 0.22*0.22, wide)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(lut, offset: 0, index: 1)
        enc.setBuffer(counters, offset: 0, index: 2)
        dispatch(finish,[input,z,near,wide,dst],rows)
    }

    private static let source = """
    struct G4Params {
        int width, height, rows, top;
        float evScale, noiseGate, medium, fine;
        int authentic, encode;
    };
    kernel void g4_extract(texture2d<float,access::read> input [[texture(0)]],
                           texture2d<float,access::write> dst [[texture(1)]],
                           constant G4Params& u [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= uint(u.width) || p.y >= uint(u.height)) return;
        float y = dot(max(input.read(p).rgb*u.evScale,0.0f),REC_XYZ_Y);
        float z = log2(y+0.002f);
        dst.write(float4(z,z*z,0,1),p);
    }

    // Stable descending simplex order. R varies slowest in the Lab table.
    inline float3 g4_sample(float3 rgb, device const packed_float3* table) {
        float3 uv = log2(1.0f+64.0f*clamp(rgb,0.0f,4.0f))*(32.0f/log2(257.0f));
        int3 cell = min(int3(uv),int3(31));
        float3 f = uv-float3(cell);
        int start = cell.x*1089+cell.y*33+cell.z;
        int3 s = int3(1089,33,1);
        if (f.x<f.y) { f.xy=f.yx; s.xy=s.yx; }
        if (f.y<f.z) { f.yz=f.zy; s.yz=s.zy; }
        if (f.x<f.y) { f.xy=f.yx; s.xy=s.yx; }
        return float3(table[start])*(1-f.x) + float3(table[start+s.x])*(f.x-f.y)
             + float3(table[start+1123-s.z])*(f.y-f.z) + float3(table[start+1123])*f.z;
    }

    kernel void g4_finish(texture2d<float,access::read> input [[texture(0)]],
                          texture2d<float,access::read> zTex [[texture(1)]],
                          texture2d<float,access::read> smallBand [[texture(2)]],
                          texture2d<float,access::read> largeBand [[texture(3)]],
                          texture2d<float,access::write> dst [[texture(4)]],
                          constant G4Params& u [[buffer(0)]],
                          device const packed_float3* table [[buffer(1)]],
                          device atomic_uint* counters [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x>=uint(u.width) || gid.y>=uint(u.rows)) return;
        uint2 p = gid + uint2(0,u.top);
        float3 rgb = max(input.read(p).rgb*u.evScale,0.0f);
        float y = dot(rgb,REC_XYZ_Y);
        float z = zTex.read(p).x, lo=z, hi=z;
        for (int dy=-1; dy<=1; ++dy) for (int dx=-1; dx<=1; ++dx) {
            int2 q = clamp(int2(p)+int2(dx,dy),int2(0),int2(u.width-1,u.height-1));
            float v = zTex.read(uint2(q)).x;
            lo=min(lo,v); hi=max(hi,v);
        }
        float gate = ramp_g3(y,.008f,.065f)*(1-ramp_g3(y,.48f,1.4f))
                     *(1-ramp_g3(hi-lo,.38f,1.15f))*u.noiseGate;
        float window = u.authentic ? ramp_g3(y,.065f,.18f)*(1-ramp_g3(y,.50f,.78f)) : 0.0f;
        float smallZ = smallBand.read(p).x;
        float detail = u.medium*(1+.55f*window)*(smallZ-largeBand.read(p).x)+u.fine*(z-smallZ);
        float stops = clamp(.09f*tanh(gate*detail/.09f),lo-z,hi-z);
        rgb *= exp2(stops);
        // Post-acuity linear Rec.2020 shoulder. Scale all channels together.
        // Unit slope at Y=0.65, asymptotic white, no change below the join.
        float sceneY = dot(rgb, REC_XYZ_Y);
        if (sceneY > 0.65f) {
            float t = (sceneY - 0.65f) / 0.35f;
            float mappedY = 0.65f + 0.35f * t * rsqrt(1.0f + t*t);
            rgb *= mappedY / sceneY;
        }
        // Preserve chromaticity for out-of-table positive EV excursions.
        rgb *= 4.0f/max(4.0f,max(rgb.x,max(rgb.y,rgb.z)));
        float3 result = g4_sample(rgb,table);
        if (u.encode) {
            result = srgb_encode_v2(result);
            if (all(result>=float3(.99f))) atomic_fetch_add_explicit(&counters[0],1u,memory_order_relaxed);
            if (all(result<=float3(4.0f/255))) atomic_fetch_add_explicit(&counters[1],1u,memory_order_relaxed);
        }
        dst.write(float4(result,1),gid);
    }
    """
}
