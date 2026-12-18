import Foundation
import simd

/// Closes holes in the fused surface: loops of open edges (edges with one face) with surface around them,
/// up to `maxPerimeter` long, or up to `maxFlatPerimeter` when they are flat (a gap in a wall or the
/// ceiling that no depth frame saw), are triangulated without new vertices and wound like their
/// neighbors. The outer edge of what was scanned, long or uneven gaps, and edges that touch other open
/// edges at a vertex stay open.
enum HoleFiller {
    struct Result {
        var holes = 0
        /// Area of the new triangles (m²).
        var area: Float = 0
    }

    /// Longest hole outline that is closed whatever its shape (m) …
    static let maxPerimeter: Float = 1.5
    /// … and the longest when it is flat: its outline within `maxFlatRMS` (and `maxFlatDeviation` at
    /// most) of a plane, and the surface around it clearly facing the same way.
    static let maxFlatPerimeter: Float = 4.0
    static let maxFlatRMS: Float = 0.02
    static let maxFlatDeviation: Float = 0.05
    static let minFlatAlignment: Float = 0.5
    /// Most edges around one hole (the triangulation takes n³ steps).
    static let maxEdges = 600
    /// The new surface may lean against its neighbors' normals by at most this much (cosine): the outer
    /// edge of a flat sheet would get a fill that folds back over the sheet (−1) and stays open.
    static let minAlignment: Float = -0.25

    private struct OpenEdge {
        let from: UInt32
        let to: UInt32
        let face: Int32
    }

    /// Adds the fill triangles to `indices`; positions stay as they are.
    static func fill(positions: [SIMD3<Float>], indices: inout [UInt32]) -> Result {
        let vertexCount = positions.count
        let faceCount = indices.count / 3
        guard vertexCount >= 3, faceCount > 0 else { return Result() }
        let open = openEdges(vertexCount: vertexCount, indices: indices)
        guard open.count >= 3 else { return Result() }

        // Where each open edge leads; vertices with more than one open edge out or in are pinch points.
        var outgoing: [UInt32: Int32] = [:]
        var incoming: [UInt32: Int32] = [:]
        var pinched = Set<UInt32>()
        for (e, edge) in open.enumerated() {
            if outgoing[edge.from] != nil {
                pinched.insert(edge.from)
            } else {
                outgoing[edge.from] = Int32(e)
            }
            if incoming[edge.to] != nil {
                pinched.insert(edge.to)
            } else {
                incoming[edge.to] = Int32(e)
            }
        }

        var result = Result()
        var added: [UInt32] = []
        var used = [Bool](repeating: false, count: open.count)
        for start in 0..<open.count where !used[start] {
            // Follow the open edges until the loop closes.
            var loop: [Int] = []
            var e = start
            var closed = false
            var simple = true
            let first = open[start].from
            while loop.count <= maxEdges, !used[e] {
                used[e] = true
                loop.append(e)
                let next = open[e].to
                if pinched.contains(next) {
                    simple = false
                }
                if next == first {
                    closed = true
                    break
                }
                guard let following = outgoing[next] else { break }
                e = Int(following)
            }
            guard closed, simple, loop.count >= 3, loop.count <= maxEdges else { continue }

            let points = loop.map { positions[Int(open[$0].from)] }
            guard let triangles = fillTriangles(points: points, faces: loop.map { Int(open[$0].face) },
                                                positions: positions, indices: indices)
            else { continue }
            for t in triangles {
                // The fill runs against the loop (which follows its neighbors' edges), so it is wound like
                // the faces around it.
                let a = open[loop[Int(t.z)]].from
                let b = open[loop[Int(t.y)]].from
                let c = open[loop[Int(t.x)]].from
                added.append(a)
                added.append(b)
                added.append(c)
                let pa = positions[Int(a)]
                let pb = positions[Int(b)]
                let pc = positions[Int(c)]
                result.area += 0.5 * simd_length(simd_cross(pb - pa, pc - pa))
            }
            result.holes += 1
        }
        indices.append(contentsOf: added)
        return result
    }

    /// The open edges, each directed as in its face. Edges are sorted by their vertex pair (with the edge
    /// number in the low bits), so a pair that occurs once is open; no hash table over all edges.
    private static func openEdges(vertexCount: Int, indices: [UInt32]) -> [OpenEdge] {
        let faceCount = indices.count / 3
        let edgeCount = faceCount * 3
        let vertexBits = bitWidth(vertexCount)
        let edgeBits = bitWidth(edgeCount)
        guard 2 * vertexBits + edgeBits <= 64 else { return [] }
        let edgeShift = UInt64(edgeBits)
        let highShift = UInt64(vertexBits + edgeBits)
        let edgeMask: UInt64 = (UInt64(1) << edgeShift) - 1

        var keys = [UInt64](repeating: 0, count: edgeCount)
        for f in 0..<faceCount {
            for k in 0..<3 {
                let u = UInt64(indices[f * 3 + k])
                let v = UInt64(indices[f * 3 + (k + 1) % 3])
                let low = min(u, v)
                let high = max(u, v)
                keys[f * 3 + k] = (low << highShift) | (high << edgeShift) | UInt64(f * 3 + k)
            }
        }
        keys.sort()

        var open: [OpenEdge] = []
        var i = 0
        while i < edgeCount {
            let pair = keys[i] >> edgeShift
            var j = i + 1
            while j < edgeCount, keys[j] >> edgeShift == pair {
                j += 1
            }
            if j == i + 1 {
                let e = Int(keys[i] & edgeMask)
                let f = e / 3
                let k = e % 3
                let u = indices[f * 3 + k]
                let v = indices[f * 3 + (k + 1) % 3]
                if u != v {
                    open.append(OpenEdge(from: u, to: v, face: Int32(f)))
                }
            }
            i = j
        }
        return open
    }

    /// Bits needed for the numbers 0..<n.
    private static func bitWidth(_ n: Int) -> Int {
        max(1, Int.bitWidth - max(n - 1, 1).leadingZeroBitCount)
    }

    /// Triangles (loop positions i < m < j) that close the loop, or nil when the loop is too long, too
    /// uneven for its length, or the outer edge of a sheet rather than a hole.
    private static func fillTriangles(points: [SIMD3<Float>], faces: [Int], positions: [SIMD3<Float>],
                                      indices: [UInt32]) -> [SIMD3<Int32>]? {
        let n = points.count
        var perimeter: Float = 0
        var centroid = SIMD3<Float>(repeating: 0)
        for k in 0..<n {
            perimeter += simd_distance(points[k], points[(k + 1) % n])
            centroid += points[k]
        }
        guard perimeter <= maxFlatPerimeter else { return nil }
        centroid /= Float(n)

        // Area vector of the loop as it runs (relative to its centroid for precision); the fill runs the
        // other way, so its normal is the opposite.
        var areaVector = SIMD3<Float>(repeating: 0)
        for k in 0..<n {
            let a = points[k] - centroid
            let b = points[(k + 1) % n] - centroid
            areaVector += simd_cross(a, b)
        }
        let fillNormal = -areaVector
        let fillLength = simd_length(fillNormal)
        guard fillLength > 1e-10 else { return nil }

        // Average normal of the faces along the loop.
        var around = SIMD3<Float>(repeating: 0)
        for f in faces {
            let a = positions[Int(indices[f * 3])]
            let b = positions[Int(indices[f * 3 + 1])]
            let c = positions[Int(indices[f * 3 + 2])]
            let cross = simd_cross(b - a, c - a)
            let length = simd_length(cross)
            if length > 1e-12 {
                around += cross / length
            }
        }
        around /= Float(max(faces.count, 1))
        // A hole in a sheet: the fill faces the same way as the sheet (≈ +1). The end of a tube: the
        // neighbors' normals cancel out (≈ 0), and a cap is right. The outer edge of a sheet: ≈ −1.
        let unit = fillNormal / fillLength
        let alignment = simd_dot(unit, around)
        guard alignment > minAlignment else { return nil }

        if perimeter > maxPerimeter {
            // Long outlines only when flat and clearly a hole in the surface around them.
            guard alignment > minFlatAlignment else { return nil }
            var squares: Float = 0
            var deviation: Float = 0
            for p in points {
                let d = abs(simd_dot(p - centroid, unit))
                squares += d * d
                deviation = max(deviation, d)
            }
            let rms = (squares / Float(n)).squareRoot()
            guard rms <= maxFlatRMS, deviation <= maxFlatDeviation else { return nil }
        }
        return triangulate(points)
    }

    /// Minimum-weight triangulation of the polygon points[0…n−1] (dynamic programming over
    /// sub-polygons i…j). Weight: triangle area plus a share of its squared edge lengths, so flat holes
    /// get well-shaped triangles instead of slivers and bent holes the smallest surface.
    private static func triangulate(_ p: [SIMD3<Float>]) -> [SIMD3<Int32>] {
        let n = p.count
        guard n >= 3 else { return [] }
        var cost = [Float](repeating: 0, count: n * n)
        var split = [Int32](repeating: -1, count: n * n)
        for gap in 2..<n {
            for i in 0..<(n - gap) {
                let j = i + gap
                var best = Float.greatestFiniteMagnitude
                var bestSplit = -1
                for m in (i + 1)..<j {
                    let w = cost[i * n + m] + cost[m * n + j] + weight(p[i], p[m], p[j])
                    if w < best {
                        best = w
                        bestSplit = m
                    }
                }
                cost[i * n + j] = best
                split[i * n + j] = Int32(bestSplit)
            }
        }

        var triangles: [SIMD3<Int32>] = []
        triangles.reserveCapacity(n - 2)
        var stack: [SIMD2<Int32>] = [SIMD2<Int32>(0, Int32(n - 1))]
        while let range = stack.popLast() {
            let i = Int(range.x)
            let j = Int(range.y)
            guard j - i >= 2 else { continue }
            let m = Int(split[i * n + j])
            guard m > i, m < j else { continue }
            triangles.append(SIMD3<Int32>(Int32(i), Int32(m), Int32(j)))
            stack.append(SIMD2<Int32>(Int32(i), Int32(m)))
            stack.append(SIMD2<Int32>(Int32(m), Int32(j)))
        }
        return triangles
    }

    @inline(__always)
    private static func weight(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Float {
        let ab = b - a
        let ac = c - a
        let bc = c - b
        let area = 0.5 * simd_length(simd_cross(ab, ac))
        let edges = simd_length_squared(ab) + simd_length_squared(ac) + simd_length_squared(bc)
        return area + 0.1 * edges
    }
}
