import Foundation
import simd

/// Finds vertices that sit at the same position. ARKit's mesh chunks don't share vertices, so
/// without this every chunk border would look like an edge of the surface to the texture builder.
enum VertexWelder {
    /// One id per vertex; vertices closer than `tolerance` meters share an id. Ids run 0..<count.
    static func weld(_ positions: [SIMD3<Float>], tolerance: Float) -> (ids: [Int32], count: Int) {
        let cell = tolerance * 4
        let inverseCell = 1 / cell
        let toleranceSquared = tolerance * tolerance
        let reach = SIMD3<Float>(repeating: tolerance)
        var heads = [Int64: Int32](minimumCapacity: positions.count)
        // Representatives (first vertex of each id) chained per grid cell.
        var nextInCell = [Int32](repeating: -1, count: positions.count)
        var ids = [Int32](repeating: -1, count: positions.count)
        var count: Int32 = 0

        for i in 0..<positions.count {
            let p = positions[i]
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else {
                ids[i] = count
                count += 1
                continue
            }
            let lo = cellIndex(p - reach, inverseCell)
            let hi = cellIndex(p + reach, inverseCell)
            var found: Int32 = -1
            search: for x in lo.x...hi.x {
                for y in lo.y...hi.y {
                    for z in lo.z...hi.z {
                        var r = heads[key(x, y, z)] ?? -1
                        while r >= 0 {
                            if simd_distance_squared(positions[Int(r)], p) <= toleranceSquared {
                                found = ids[Int(r)]
                                break search
                            }
                            r = nextInCell[Int(r)]
                        }
                    }
                }
            }
            if found >= 0 {
                ids[i] = found
            } else {
                ids[i] = count
                count += 1
                let own = cellIndex(p, inverseCell)
                let k = key(own.x, own.y, own.z)
                nextInCell[i] = heads[k] ?? -1
                heads[k] = Int32(i)
            }
        }
        return (ids, Int(count))
    }

    @inline(__always)
    private static func cellIndex(_ p: SIMD3<Float>, _ inverseCell: Float) -> SIMD3<Int32> {
        let q = (p * inverseCell).rounded(.down)
        return SIMD3<Int32>(Int32(q.x), Int32(q.y), Int32(q.z))
    }

    @inline(__always)
    private static func key(_ x: Int32, _ y: Int32, _ z: Int32) -> Int64 {
        let mask: Int64 = (1 << 21) - 1
        let kx = (Int64(x) & mask) << 42
        let ky = (Int64(y) & mask) << 21
        let kz = Int64(z) & mask
        return kx | ky | kz
    }
}

/// The faces around every welded vertex, so faces in different ARKit chunks that touch count as
/// neighbors.
struct WeldedAdjacency: Sendable {
    /// Welded id per mesh vertex.
    let ids: [Int32]
    /// Number of welded ids.
    let count: Int
    /// Welded id of every face corner (3 per face).
    let cornerIDs: [Int32]
    /// Faces around welded vertex w: `faces[start[w]..<start[w + 1]]`.
    let start: [Int32]
    let faces: [Int32]

    init(positions: [SIMD3<Float>], indices: [UInt32], tolerance: Float = 0.003) {
        let weld = VertexWelder.weld(positions, tolerance: tolerance)
        var corners = [Int32](repeating: 0, count: indices.count)
        var start = [Int32](repeating: 0, count: weld.count + 1)
        for i in 0..<indices.count {
            let w = weld.ids[Int(indices[i])]
            corners[i] = w
            start[Int(w) + 1] += 1
        }
        for w in 0..<weld.count {
            start[w + 1] += start[w]
        }
        var faces = [Int32](repeating: 0, count: indices.count)
        var cursor = start
        for i in 0..<indices.count {
            let w = Int(corners[i])
            faces[Int(cursor[w])] = Int32(i / 3)
            cursor[w] += 1
        }
        self.ids = weld.ids
        self.count = weld.count
        self.cornerIDs = corners
        self.start = start
        self.faces = faces
    }

    /// Calls `body` with every face sharing a vertex position with face `f` (faces sharing an
    /// edge come twice, which weighs them more).
    @inline(__always)
    func forEachNeighbor(of f: Int, _ body: (Int) -> Void) {
        for corner in 0..<3 {
            let w = Int(cornerIDs[f * 3 + corner])
            for t in Int(start[w])..<Int(start[w + 1]) {
                let g = Int(faces[t])
                if g != f { body(g) }
            }
        }
    }
}
