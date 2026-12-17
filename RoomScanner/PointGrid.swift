import Foundation
import simd

/// Points with normals bucketed in a uniform grid, for nearest-point queries up to one cell size away
/// (aligning frames to ARKit's mesh, copying surface types onto the fused mesh). Read-only after init.
struct PointGrid: Sendable {
    let cellSize: Float
    private let inverseCell: Float
    /// Points and normals sorted by cell.
    private let points: [SIMD3<Float>]
    private let normals: [SIMD3<Float>]
    /// Index of every sorted point in the input arrays.
    private let sources: [Int32]
    /// Cell key → (first index in the sorted arrays, point count).
    private let cells: [Int64: SIMD2<Int32>]

    struct Match {
        let point: SIMD3<Float>
        let normal: SIMD3<Float>
        /// Index of the point in the arrays the grid was built from.
        let source: Int
        let distanceSquared: Float
    }

    init(points input: [SIMD3<Float>], normals inputNormals: [SIMD3<Float>], cellSize: Float) {
        let inverse = 1 / cellSize
        let count = min(input.count, inputNormals.count)
        var keyed: [(key: Int64, index: Int32)] = []
        keyed.reserveCapacity(count)
        for i in 0..<count {
            let p = input[i]
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
            keyed.append((key: Self.key(Self.cell(p, inverse)), index: Int32(i)))
        }
        keyed.sort { $0.key < $1.key }

        var points: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var sources: [Int32] = []
        var cells: [Int64: SIMD2<Int32>] = [:]
        points.reserveCapacity(keyed.count)
        normals.reserveCapacity(keyed.count)
        sources.reserveCapacity(keyed.count)
        var start = 0
        while start < keyed.count {
            let key = keyed[start].key
            var end = start
            while end < keyed.count && keyed[end].key == key {
                let index = Int(keyed[end].index)
                points.append(input[index])
                normals.append(inputNormals[index])
                sources.append(keyed[end].index)
                end += 1
            }
            cells[key] = SIMD2<Int32>(Int32(start), Int32(end - start))
            start = end
        }

        self.cellSize = cellSize
        self.inverseCell = inverse
        self.points = points
        self.normals = normals
        self.sources = sources
        self.cells = cells
    }

    var isEmpty: Bool { points.isEmpty }

    /// The nearest point within `maxDistance`, which must not exceed the cell size (at most the 2×2×2
    /// cells the search sphere's bounding box touches are searched).
    func nearest(to p: SIMD3<Float>, within maxDistance: Float) -> Match? {
        guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return nil }
        let reach = SIMD3<Float>(repeating: min(maxDistance, cellSize))
        let lo = Self.cell(p - reach, inverseCell)
        let hi = Self.cell(p + reach, inverseCell)
        var best = -1
        var bestDistance = maxDistance * maxDistance
        for z in lo.z...hi.z {
            for y in lo.y...hi.y {
                for x in lo.x...hi.x {
                    guard let range = cells[Self.key(SIMD3<Int32>(x, y, z))] else { continue }
                    let first = Int(range.x)
                    let last = first + Int(range.y)
                    for i in first..<last {
                        let d = simd_distance_squared(points[i], p)
                        if d < bestDistance {
                            bestDistance = d
                            best = i
                        }
                    }
                }
            }
        }
        guard best >= 0 else { return nil }
        return Match(point: points[best], normal: normals[best], source: Int(sources[best]),
                     distanceSquared: bestDistance)
    }

    @inline(__always)
    static func cell(_ p: SIMD3<Float>, _ inverse: Float) -> SIMD3<Int32> {
        let q = p * inverse
        return SIMD3<Int32>(Int32(clamping: Int(floor(q.x))), Int32(clamping: Int(floor(q.y))),
                            Int32(clamping: Int(floor(q.z))))
    }

    /// Packs a cell into one key (21 bits per axis).
    @inline(__always)
    static func key(_ c: SIMD3<Int32>) -> Int64 {
        let x = Int64(c.x) & 0x1F_FFFF
        let y = Int64(c.y) & 0x1F_FFFF
        let z = Int64(c.z) & 0x1F_FFFF
        return (x << 42) | (y << 21) | z
    }
}
