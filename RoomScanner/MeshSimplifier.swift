import Foundation
import simd

/// Reduces the triangle count with quadric-error (Garland–Heckbert) half-edge collapses: a vertex
/// merges into a neighbor that stays where it is, so every surviving vertex keeps its position,
/// normal, color, and UV. Boundary vertices (holes, anchor borders, texture chart borders) never
/// move, so outlines and texture seams stay intact. Collapses that would fold a triangle over (in
/// 3D or in texture space) or make the surface non-manifold are skipped.
struct MeshSimplifier {
    struct Result {
        /// For each new vertex, the index of the original vertex it is.
        let vertexSources: [Int]
        /// Triangle list into the new vertices.
        let indices: [UInt32]
        /// For each new face, the index of the original face (for per-face data).
        let faceSources: [Int]
    }

    /// Simplifies to about `targetFaceCount` triangles (fewer collapses happen when the mesh is
    /// mostly boundary, e.g. many small texture charts).
    static func simplify(positions: [SIMD3<Float>], indices: [UInt32], uvs: [SIMD2<Float>]? = nil,
                         targetFaceCount: Int, progress: (Double) -> Void = { _ in }) -> Result {
        var simplifier = MeshSimplifier(positions: positions, indices: indices, uvs: uvs)
        simplifier.run(targetFaceCount: max(targetFaceCount, 1), progress: progress)
        return simplifier.makeResult()
    }

    // MARK: - State

    private let positions: [SIMD3<Float>]
    private let uvs: [SIMD2<Float>]?
    /// 3 vertex indices per face; updated in place as vertices collapse.
    private var faces: [UInt32]
    private var faceAlive: [Bool]
    /// Faces around each vertex. May still list faces that were removed (check `faceAlive`).
    private var vertexFaces: [[Int32]]
    private var quadrics: [Quadric]
    private var locked: [Bool]
    private var vertexAlive: [Bool]
    /// Bumped whenever a vertex's neighborhood or quadric changes; older queue entries are stale.
    private var stamps: [UInt32]
    private var queue = CandidateQueue()
    private var liveFaceCount = 0

    private init(positions: [SIMD3<Float>], indices: [UInt32], uvs: [SIMD2<Float>]?) {
        let vertexCount = positions.count
        let faceCount = indices.count / 3
        self.positions = positions
        self.uvs = uvs?.count == vertexCount ? uvs : nil
        faces = Array(indices.prefix(faceCount * 3))
        faceAlive = [Bool](repeating: true, count: faceCount)
        vertexFaces = [[Int32]](repeating: [], count: vertexCount)
        quadrics = [Quadric](repeating: Quadric(), count: vertexCount)
        locked = [Bool](repeating: false, count: vertexCount)
        vertexAlive = [Bool](repeating: true, count: vertexCount)
        stamps = [UInt32](repeating: 0, count: vertexCount)

        buildAdjacency()
        buildQuadrics()
        lockBoundaries()
    }

    // MARK: - Setup

    private mutating func buildAdjacency() {
        let vertexCount = positions.count
        var degree = [Int32](repeating: 0, count: vertexCount)
        for f in 0..<faceAlive.count {
            let a = Int(faces[3 * f]), b = Int(faces[3 * f + 1]), c = Int(faces[3 * f + 2])
            if a >= vertexCount || b >= vertexCount || c >= vertexCount || a == b || b == c || a == c {
                faceAlive[f] = false
                continue
            }
            degree[a] += 1
            degree[b] += 1
            degree[c] += 1
            liveFaceCount += 1
        }
        for v in 0..<vertexCount where degree[v] > 0 {
            vertexFaces[v].reserveCapacity(Int(degree[v]))
        }
        for f in 0..<faceAlive.count where faceAlive[f] {
            for k in 0..<3 {
                vertexFaces[Int(faces[3 * f + k])].append(Int32(f))
            }
        }
    }

    private mutating func buildQuadrics() {
        for f in 0..<faceAlive.count where faceAlive[f] {
            let a = Int(faces[3 * f]), b = Int(faces[3 * f + 1]), c = Int(faces[3 * f + 2])
            let pa = positions[a]
            let n = simd_cross(positions[b] - pa, positions[c] - pa)
            let length = simd_length(n)
            guard length > 1e-12 else { continue }
            let unit = n / length
            let q = Quadric(normal: unit, distance: -simd_dot(unit, pa), weight: Double(length) * 0.5)
            quadrics[a].add(q)
            quadrics[b].add(q)
            quadrics[c].add(q)
        }
    }

    /// Locks vertices on boundary edges (one face) and non-manifold edges (more than two faces).
    private mutating func lockBoundaries() {
        var ring: [Int32] = []
        var counts: [Int32] = []
        for v in 0..<positions.count {
            let list = vertexFaces[v]
            if list.isEmpty { continue }
            ring.removeAll(keepingCapacity: true)
            counts.removeAll(keepingCapacity: true)
            for f in list {
                let base = Int(f) * 3
                for k in 0..<3 {
                    let w = Int32(faces[base + k])
                    if Int(w) == v { continue }
                    if let i = ring.firstIndex(of: w) {
                        counts[i] += 1
                    } else {
                        ring.append(w)
                        counts.append(1)
                    }
                }
            }
            if counts.contains(where: { $0 != 2 }) {
                locked[v] = true
            }
        }
    }

    // MARK: - Collapsing

    private mutating func run(targetFaceCount: Int, progress: (Double) -> Void) {
        let startFaces = liveFaceCount
        guard startFaces > targetFaceCount else { return }
        let toRemove = Double(startFaces - targetFaceCount)

        for v in 0..<positions.count {
            pushBest(for: v)
        }

        var collapses = 0
        while liveFaceCount > targetFaceCount, let candidate = queue.pop() {
            let u = Int(candidate.from)
            let v = Int(candidate.to)
            guard vertexAlive[u], candidate.stamp == stamps[u] else { continue }
            guard vertexAlive[v], canCollapse(u, into: v) else {
                pushFirstValid(for: u)
                continue
            }
            collapse(u, into: v)

            // v's quadric and the neighborhoods around it changed: requeue them.
            for w in neighbors(of: v) {
                stamps[Int(w)] &+= 1
                pushBest(for: Int(w))
            }
            pushBest(for: v)

            collapses += 1
            if collapses % 4096 == 0 {
                progress(min(Double(startFaces - liveFaceCount) / toRemove, 1))
            }
        }
        progress(1)
    }

    /// Queues the cheapest collapse of `u` into a neighbor (validity is checked when it is popped).
    private mutating func pushBest(for u: Int) {
        guard vertexAlive[u], !locked[u] else { return }
        var best: Int32 = -1
        var bestCost = Float.greatestFiniteMagnitude
        for w in neighbors(of: u) {
            let c = collapseCost(u, into: Int(w))
            if c < bestCost {
                bestCost = c
                best = w
            }
        }
        guard best >= 0 else { return }
        let entry = Candidate(cost: bestCost, from: Int32(u), to: best, stamp: stamps[u])
        queue.push(entry)
    }

    /// After the best collapse of `u` turned out invalid: queues the cheapest valid one, if any.
    private mutating func pushFirstValid(for u: Int) {
        guard vertexAlive[u], !locked[u] else { return }
        var options: [(cost: Float, target: Int32)] = []
        for w in neighbors(of: u) {
            options.append((cost: collapseCost(u, into: Int(w)), target: w))
        }
        options.sort { $0.cost < $1.cost }
        for option in options where canCollapse(u, into: Int(option.target)) {
            let entry = Candidate(cost: option.cost, from: Int32(u), to: option.target, stamp: stamps[u])
            queue.push(entry)
            return
        }
    }

    private func collapseCost(_ u: Int, into v: Int) -> Float {
        let p = positions[v]
        let error = quadrics[u].error(at: p) + quadrics[v].error(at: p)
        // Small tie-breaker for flat areas (zero error): prefer short edges, which keeps the
        // remaining triangles evenly sized instead of long slivers.
        // (Much smaller than the error of rounding off a real corner.)
        let edgeSquared = simd_length_squared(p - positions[u])
        return Float(max(error, 0)) + 1e-6 * edgeSquared
    }

    /// Distinct vertices sharing a live face with `v`.
    private func neighbors(of v: Int) -> [Int32] {
        var result: [Int32] = []
        result.reserveCapacity(12)
        for f in vertexFaces[v] where faceAlive[Int(f)] {
            let base = Int(f) * 3
            for k in 0..<3 {
                let w = Int32(faces[base + k])
                if Int(w) != v && !result.contains(w) {
                    result.append(w)
                }
            }
        }
        return result
    }

    private func canCollapse(_ u: Int, into v: Int) -> Bool {
        var shared = 0
        var opposite: [Int32] = []
        for f in vertexFaces[u] where faceAlive[Int(f)] {
            let base = Int(f) * 3
            let a = Int(faces[base]), b = Int(faces[base + 1]), c = Int(faces[base + 2])
            if a == v || b == v || c == v {
                shared += 1
                let other = (a != u && a != v) ? a : ((b != u && b != v) ? b : c)
                opposite.append(Int32(other))
            } else if foldsOver(a, b, c, moving: u, to: v) {
                return false
            }
        }
        guard shared >= 1, shared <= 2 else { return false }

        // Link condition: u and v may only share the neighbors opposite their common edge,
        // otherwise the collapse pinches the surface.
        let nv = neighbors(of: v)
        var common = 0
        for w in neighbors(of: u) where nv.contains(w) {
            common += 1
        }
        return common == opposite.count
    }

    /// True when moving vertex `u` of triangle (a, b, c) onto `v` flips or squashes the triangle,
    /// in 3D or in texture space.
    private func foldsOver(_ a: Int, _ b: Int, _ c: Int, moving u: Int, to v: Int) -> Bool {
        let pv = positions[v]
        let p0 = positions[a], p1 = positions[b], p2 = positions[c]
        let q0 = a == u ? pv : p0
        let q1 = b == u ? pv : p1
        let q2 = c == u ? pv : p2
        let before = simd_cross(p1 - p0, p2 - p0)
        let after = simd_cross(q1 - q0, q2 - q0)
        let lengthBefore = simd_length_squared(before)
        if lengthBefore > 1e-20 {
            let lengthAfter = simd_length_squared(after)
            // Reject when the normal turns by more than about 75 degrees (or the triangle collapses).
            if simd_dot(before, after) <= 0.25 * (lengthBefore * lengthAfter).squareRoot() {
                return true
            }
        }
        if let uvs {
            let uv = uvs[v]
            let t0 = uvs[a], t1 = uvs[b], t2 = uvs[c]
            let s0 = a == u ? uv : t0
            let s1 = b == u ? uv : t1
            let s2 = c == u ? uv : t2
            let areaBefore = Self.cross2(t1 - t0, t2 - t0)
            let areaAfter = Self.cross2(s1 - s0, s2 - s0)
            if areaBefore != 0 && areaBefore * areaAfter <= 0 {
                return true
            }
        }
        return false
    }

    private mutating func collapse(_ u: Int, into v: Int) {
        let qu = quadrics[u]
        quadrics[v].add(qu)
        vertexAlive[u] = false

        let moved = vertexFaces[u]
        vertexFaces[u] = []
        var transferred: [Int32] = []
        transferred.reserveCapacity(moved.count)
        for f in moved where faceAlive[Int(f)] {
            let base = Int(f) * 3
            let a = Int(faces[base]), b = Int(faces[base + 1]), c = Int(faces[base + 2])
            if a == v || b == v || c == v {
                // The faces on the collapsed edge disappear.
                faceAlive[Int(f)] = false
                liveFaceCount -= 1
                continue
            }
            if a == u { faces[base] = UInt32(v) }
            if b == u { faces[base + 1] = UInt32(v) }
            if c == u { faces[base + 2] = UInt32(v) }
            transferred.append(f)
        }

        let previous = vertexFaces[v]
        var merged: [Int32] = []
        merged.reserveCapacity(previous.count + transferred.count)
        for f in previous where faceAlive[Int(f)] {
            merged.append(f)
        }
        merged.append(contentsOf: transferred)
        vertexFaces[v] = merged
        stamps[v] &+= 1
    }

    // MARK: - Output

    private func makeResult() -> Result {
        var newIndex = [Int32](repeating: -1, count: positions.count)
        var vertexSources: [Int] = []
        var indices: [UInt32] = []
        var faceSources: [Int] = []
        indices.reserveCapacity(liveFaceCount * 3)
        faceSources.reserveCapacity(liveFaceCount)
        for f in 0..<faceAlive.count where faceAlive[f] {
            for k in 0..<3 {
                let old = Int(faces[3 * f + k])
                if newIndex[old] < 0 {
                    newIndex[old] = Int32(vertexSources.count)
                    vertexSources.append(old)
                }
                indices.append(UInt32(newIndex[old]))
            }
            faceSources.append(f)
        }
        return Result(vertexSources: vertexSources, indices: indices, faceSources: faceSources)
    }

    @inline(__always)
    private static func cross2(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        a.x * b.y - a.y * b.x
    }
}

// MARK: - Quadric

/// Sum of squared distances to a set of planes, as a symmetric 4×4 matrix (10 values).
private struct Quadric {
    var a2 = 0.0, ab = 0.0, ac = 0.0, ad = 0.0
    var b2 = 0.0, bc = 0.0, bd = 0.0
    var c2 = 0.0, cd = 0.0
    var d2 = 0.0

    init() {}

    /// Plane n·p + d = 0 (n unit length), weighted by triangle area.
    init(normal n: SIMD3<Float>, distance: Float, weight w: Double) {
        let a = Double(n.x), b = Double(n.y), c = Double(n.z), d = Double(distance)
        a2 = w * a * a
        ab = w * a * b
        ac = w * a * c
        ad = w * a * d
        b2 = w * b * b
        bc = w * b * c
        bd = w * b * d
        c2 = w * c * c
        cd = w * c * d
        d2 = w * d * d
    }

    mutating func add(_ q: Quadric) {
        a2 += q.a2
        ab += q.ab
        ac += q.ac
        ad += q.ad
        b2 += q.b2
        bc += q.bc
        bd += q.bd
        c2 += q.c2
        cd += q.cd
        d2 += q.d2
    }

    /// pᵀ Q p for p = (x, y, z, 1).
    func error(at p: SIMD3<Float>) -> Double {
        let x = Double(p.x), y = Double(p.y), z = Double(p.z)
        let qx = a2 * x + ab * y + ac * z + ad
        let qy = ab * x + b2 * y + bc * z + bd
        let qz = ac * x + bc * y + c2 * z + cd
        let qw = ad * x + bd * y + cd * z + d2
        return qx * x + qy * y + qz * z + qw
    }
}

// MARK: - Priority queue

private struct Candidate {
    var cost: Float
    var from: Int32
    var to: Int32
    var stamp: UInt32
}

/// Binary min-heap on cost.
private struct CandidateQueue {
    private var items: [Candidate] = []

    mutating func push(_ item: Candidate) {
        items.append(item)
        var i = items.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if items[parent].cost <= items[i].cost { break }
            items.swapAt(parent, i)
            i = parent
        }
    }

    mutating func pop() -> Candidate? {
        guard let first = items.first else { return nil }
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            let n = items.count
            var i = 0
            while true {
                let left = 2 * i + 1
                if left >= n { break }
                let right = left + 1
                var smallest = left
                if right < n && items[right].cost < items[left].cost { smallest = right }
                if items[i].cost <= items[smallest].cost { break }
                items.swapAt(i, smallest)
                i = smallest
            }
        }
        return first
    }
}

// MARK: - Scan meshes

extension CapturedMesh {
    /// A copy with about `ratio` of the triangles. `simplifyBase` reduces the vertex-colored mesh,
    /// `simplifyTexture` the textured one; the other is passed through unchanged.
    func simplified(ratio: Float, simplifyBase: Bool, simplifyTexture: Bool,
                    progress: (Double) -> Void) -> CapturedMesh {
        let doTexture = simplifyTexture && textured != nil
        let parts = (simplifyBase ? 1 : 0) + (doTexture ? 1 : 0)
        guard ratio < 1, parts > 0 else { return self }
        let share = 1 / Double(parts)

        var result = self
        if simplifyBase {
            result = simplifiedBase(ratio: ratio) { value in progress(value * share) }
        }
        if doTexture, let textured {
            let offset = simplifyBase ? share : 0
            result.textured = textured.simplified(ratio: ratio) { value in progress(offset + value * share) }
        }
        return result
    }

    private func simplifiedBase(ratio: Float, progress: (Double) -> Void) -> CapturedMesh {
        let target = Int((Float(triangleCount) * ratio).rounded())
        let r = MeshSimplifier.simplify(positions: vertices, indices: indices, targetFaceCount: target,
                                        progress: progress)
        let sources = r.vertexSources
        let newVertices = sources.map { vertices[$0] }

        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in newVertices {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        if newVertices.isEmpty {
            lo = .zero
            hi = .zero
        }

        let newNormals: [SIMD3<Float>]
        if normals.count == vertices.count {
            newNormals = sources.map { normals[$0] }
        } else {
            newNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: sources.count)
        }
        let newVertexClasses: [SurfaceType]
        if vertexClasses.count == vertices.count {
            newVertexClasses = sources.map { vertexClasses[$0] }
        } else {
            newVertexClasses = [SurfaceType](repeating: .none, count: sources.count)
        }
        var newColors: [SIMD3<Float>]? = nil
        if let photoColors, photoColors.count == vertices.count {
            newColors = sources.map { photoColors[$0] }
        }
        let classes = faceClasses
        let newFaceClasses = r.faceSources.map { $0 < classes.count ? classes[$0] : SurfaceType.none }

        return CapturedMesh(
            vertices: newVertices,
            normals: newNormals,
            indices: r.indices,
            faceClasses: newFaceClasses,
            vertexClasses: newVertexClasses,
            boundsMin: lo,
            boundsMax: hi,
            photoColors: newColors,
            chunks: [],
            textured: textured
        )
    }
}

extension TexturedMesh {
    /// A copy with about `ratio` of the triangles; UVs are respected so the texture stays in place.
    func simplified(ratio: Float, progress: (Double) -> Void) -> TexturedMesh {
        let target = Int((Float(triangleCount) * ratio).rounded())
        let r = MeshSimplifier.simplify(positions: positions, indices: indices, uvs: uvs,
                                        targetFaceCount: target, progress: progress)
        let sources = r.vertexSources
        let classes = faceClasses
        let newNormals: [SIMD3<Float>]
        if normals.count == positions.count {
            newNormals = sources.map { normals[$0] }
        } else {
            newNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: sources.count)
        }
        return TexturedMesh(
            positions: sources.map { positions[$0] },
            normals: newNormals,
            uvs: sources.map { uvs[$0] },
            indices: r.indices,
            faceClasses: r.faceSources.map { $0 < classes.count ? classes[$0] : SurfaceType.none },
            atlasWidth: atlasWidth,
            atlasHeight: atlasHeight,
            atlasJPEG: atlasJPEG
        )
    }
}
