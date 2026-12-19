import Foundation
import CryptoKit
import Metal

/// Isolated Signature Generation 5 experimental looks.
/// Strictly separate from frozen `G4Look` and `Core/G4Assets/`.
enum G5Look: String, CaseIterable, Codable {
    case street = "G5_Street"
    case natural = "G5A_Natural"
    case authentic = "G5A_Authentic"
    case cinema = "G5A_Cinema"

    var id: String {
        switch self {
        case .street: return "pureraw.g5.street.v1"
        case .natural: return "pureraw.g5a.exp.natural"
        case .authentic: return "pureraw.g5a.exp.authentic"
        case .cinema: return "pureraw.g5a.exp.cinema"
        }
    }

    var displayName: String {
        switch self {
        case .street: return "G5 Street"
        case .natural: return "G5A Natural"
        case .authentic: return "G5A Authentic"
        case .cinema: return "G5A Cinema"
        }
    }

    var matchingG4Look: G4Look {
        switch self {
        case .natural: return .natural
        case .street, .authentic: return .authentic
        case .cinema: return .cinema
        }
    }

    var hash: String {
        switch self {
        case .street: return "59a5046f596691517031fee76d7af52d5e5457e22c023e1445b23aee1e6be346"
        case .natural: return "cda3e15ea5064587470bb384e4179b047c29ca2ecad0ba0bf4b4da96e9c32efe"
        case .authentic: return "d6edf4f08a5c05eef14d059e2dfdf3731eb393dbce4d0be27f7837c306d56bd6"
        case .cinema: return "46c34a1e4e4c9e98f3f823ef6b091a95f390416968a7d7fa36fdf81eb5d3d164"
        }
    }

    /// Frozen G4 spatial microcontrast weights preserved unchanged in G5A Candidate A.
    var strengths: SIMD2<Float> {
        switch self {
        case .street: return SIMD2(0.25, 0.030)
        case .natural: return SIMD2(0.12, 0.022)
        case .authentic: return SIMD2(0.29, 0.042)
        case .cinema: return SIMD2(0.16, 0.014)
        }
    }

    func assetData() throws -> Data {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: rawValue, withExtension: "g5lut") else {
            throw G31MetalError.commandBufferFailed("Missing \(rawValue).g5lut")
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard data.count == 33 * 33 * 33 * 12, digest == hash else {
            throw G31MetalError.commandBufferFailed("G5 experimental LUT integrity check failed for \(rawValue)")
        }
        return data
    }
}

/// Experimental G5 Metal renderer sharing `G31MetalTilePool` and the reflect-101
/// guided-filter kernels while keeping frozen `G4Metal.swift` and `Core/G4Assets/` untouched.
final class G5Metal {
    private let extract, horizontal, vertical, coefficients, guided, finish: MTLComputePipelineState
    private let tables: [G5Look: MTLBuffer]

    static func radius(_ longEdge: Int) -> Int {
        max(3, Int((14 * Double(longEdge) / 4032).rounded(.toNearestOrEven)))
    }

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: G31MetalRenderer.metalSource + "\n" + Self.source, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let f = library.makeFunction(name: name) else { throw G31MetalError.pipelineCreationFailed(name) }
            return try device.makeComputePipelineState(function: f)
        }
        extract = try pipeline("g5_extract")
        horizontal = try pipeline("g31_box_rg_h")
        vertical = try pipeline("g31_box_rg_v")
        coefficients = try pipeline("g31_guided_ab")
        guided = try pipeline("g31_guided_apply")
        finish = try pipeline("g5_finish")

        var loaded = [G5Look: MTLBuffer]()
        for look in G5Look.allCases {
            let data = try look.assetData()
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

    func encode(_ cmd: MTLCommandBuffer, pool: G31MetalTilePool, look: G5Look,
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
                       authentic: (look == .authentic || look == .street) ? 1 : 0, encode: floatOutput ? 0 : 1)

        func dispatch(_ ps: MTLComputePipelineState, _ textures: [MTLTexture], _ h: Int) {
            enc.setComputePipelineState(ps)
            for (i, tex) in textures.enumerated() { enc.setTexture(tex, index: i) }
            let x = ps.threadExecutionWidth
            let y = min(8, ps.maxTotalThreadsPerThreadgroup / x)
            enc.dispatchThreadgroups(MTLSize(width: (w + x - 1) / x, height: (h + y - 1) / y, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: x, height: y, depth: 1))
        }

        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        dispatch(extract, [input, z], strip)

        func filter(_ radius: Int, _ eps: Float, _ output: MTLTexture) {
            var box = Box(w: Int32(w), h: Int32(strip), radius: Int32(radius), eps: eps)
            enc.setBytes(&box, length: MemoryLayout<Box>.stride, index: 0)
            dispatch(horizontal, [z, a], strip)
            dispatch(vertical, [a, b], strip)
            dispatch(coefficients, [b, c], strip)
            dispatch(horizontal, [c, a], strip)
            dispatch(vertical, [a, b], strip)
            dispatch(guided, [z, b, output], strip)
        }
        filter(2, 0.045 * 0.045, near)
        filter(Self.radius(max(w, fullHeight)), 0.22 * 0.22, wide)

        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(lut, offset: 0, index: 1)
        enc.setBuffer(counters, offset: 0, index: 2)
        dispatch(finish, [input, z, near, wide, dst], rows)
    }

    private static let source = """
    struct G5Params {
        int width, height, rows, top;
        float evScale, noiseGate, medium, fine;
        int authentic, encode;
    };

    kernel void g5_extract(texture2d<float,access::read> input [[texture(0)]],
                           texture2d<float,access::write> dst [[texture(1)]],
                           constant G5Params& u [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= uint(u.width) || p.y >= uint(u.height)) return;
        float y = dot(max(input.read(p).rgb * u.evScale, 0.0f), REC_XYZ_Y);
        float z = log2(y + 0.002f);
        dst.write(float4(z, z * z, 0, 1), p);
    }

    inline float3 g5_sample(float3 rgb, device const packed_float3* table) {
        float3 uv = log2(1.0f + 64.0f * clamp(rgb, 0.0f, 4.0f)) * (32.0f / log2(257.0f));
        int3 cell = min(int3(uv), int3(31));
        float3 f = uv - float3(cell);
        int start = cell.x * 1089 + cell.y * 33 + cell.z;
        int3 s = int3(1089, 33, 1);
        if (f.x < f.y) { f.xy = f.yx; s.xy = s.yx; }
        if (f.y < f.z) { f.yz = f.zy; s.yz = s.zy; }
        if (f.x < f.y) { f.xy = f.yx; s.xy = s.yx; }
        return float3(table[start]) * (1.0f - f.x)
             + float3(table[start + s.x]) * (f.x - f.y)
             + float3(table[start + 1123 - s.z]) * (f.y - f.z)
             + float3(table[start + 1123]) * f.z;
    }

    kernel void g5_finish(texture2d<float,access::read> input [[texture(0)]],
                          texture2d<float,access::read> zTex [[texture(1)]],
                          texture2d<float,access::read> smallBand [[texture(2)]],
                          texture2d<float,access::read> largeBand [[texture(3)]],
                          texture2d<float,access::write> dst [[texture(4)]],
                          constant G5Params& u [[buffer(0)]],
                          device const packed_float3* table [[buffer(1)]],
                          device atomic_uint* counters [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= uint(u.width) || gid.y >= uint(u.rows)) return;
        uint2 p = gid + uint2(0, u.top);
        float3 rgb = max(input.read(p).rgb * u.evScale, 0.0f);
        float y = dot(rgb, REC_XYZ_Y);
        float z = zTex.read(p).x, lo = z, hi = z;
        for (int dy = -1; dy <= 1; ++dy) for (int dx = -1; dx <= 1; ++dx) {
            int2 q = clamp(int2(p) + int2(dx, dy), int2(0), int2(u.width - 1, u.height - 1));
            float v = zTex.read(uint2(q)).x;
            lo = min(lo, v); hi = max(hi, v);
        }
        float gate = ramp_g3(y, 0.008f, 0.065f) * (1.0f - ramp_g3(y, 0.48f, 1.4f))
                   * (1.0f - ramp_g3(hi - lo, 0.38f, 1.15f)) * u.noiseGate;
        float window = u.authentic ? ramp_g3(y, 0.065f, 0.18f) * (1.0f - ramp_g3(y, 0.50f, 0.78f)) : 0.0f;
        float smallZ = smallBand.read(p).x;
        float detail = u.medium * (1.0f + 0.55f * window) * (smallZ - largeBand.read(p).x) + u.fine * (z - smallZ);
        float stops = clamp(0.09f * tanh(gate * detail / 0.09f), lo - z, hi - z);
        rgb *= exp2(stops);
        rgb *= 4.0f / max(4.0f, max(rgb.x, max(rgb.y, rgb.z)));
        float3 result = g5_sample(rgb, table);
        if (u.encode) {
            result = srgb_encode_v2(result);
            if (all(result >= float3(0.99f))) atomic_fetch_add_explicit(&counters[0], 1u, memory_order_relaxed);
            if (all(result <= float3(4.0f / 255.0f))) atomic_fetch_add_explicit(&counters[1], 1u, memory_order_relaxed);
        }
        dst.write(float4(result, 1.0f), gid);
    }
    """
}
