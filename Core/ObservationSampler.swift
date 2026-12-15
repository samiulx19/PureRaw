import Foundation
#if canImport(Metal)
import Metal

// Read the completed shared CI texture before pool reuse. Never write the source,
// read overlapping halo rows twice, or change the production compute dispatch.
struct LinearTileSampler {
    let grid: ObservationGrid
    private(set) var rgb = [Float]()
    private var row: [Float]

    init(width: Int, height: Int) {
        grid = ObservationGrid(width: width, height: height)
        row = [Float](repeating: 0, count: width * 4)
        rgb.reserveCapacity(grid.rows * grid.columns * 3)
    }

    mutating func append(_ texture: MTLTexture, start: Int, count: Int, haloTop: Int) {
        guard texture.pixelFormat == .rgba32Float, texture.storageMode == .shared,
              texture.width == grid.width, count + haloTop <= texture.height else { return }
        let pitch = grid.width * 16
        for r in 0..<grid.rows {
            let local = grid.y(r) - start
            guard local >= 0 && local < count else { continue }
            let region = MTLRegionMake2D(0, local + haloTop, grid.width, 1)
            row.withUnsafeMutableBytes { bytes in
                if let base = bytes.baseAddress {
                    texture.getBytes(base, bytesPerRow: pitch, from: region, mipmapLevel: 0)
                }
            }
            for c in 0..<grid.columns {
                let i = 4 * grid.x(c)
                rgb.append(row[i])
                rgb.append(row[i+1])
                rgb.append(row[i+2])
            }
        }
    }
}
#endif
