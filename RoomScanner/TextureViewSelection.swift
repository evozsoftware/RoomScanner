import Foundation
import simd

/// Chooses one keyframe per triangle for the photo texture.
///
/// 1. Every triangle lists the keyframes that see all three corners (inside the photo with a margin,
///    consistent with the LiDAR depth) and face it, scored by facing × resolution × sharpness.
///    Resolution counts only up to about 1.3 mm per pixel (more than the atlas can usually hold), so
///    a slightly closer photo doesn't win by default and break a wall into many patches. Triangles
///    that no photo passes this test for
///    (object edges where the depth is unreliable) get a relaxed test with a penalty.
/// 2. Several passes move each triangle to the photo its neighbors use when that photo is nearly as
///    good (a Potts smoothness term, solved by iterated conditional modes).
/// 3. Patches that are still tiny are merged into a neighboring patch whose photo sees them.
enum TextureViewSelection {
    static let candidatesPerFace = 8
    /// Corners must project at least this many pixels inside the photo.
    static let cornerMargin: Float = 6
    static let minFacing: Float = 0.3
    /// Pixels² per m² beyond which more resolution doesn't count (about 1.3 mm per pixel).
    static let maxTexelDensity: Float = 600_000
    /// Weight of agreeing with the neighbors' photo against view quality (0…1).
    static let smoothness: Float = 1.0
    static let passes = 10
    /// While smoothing, a face never moves to a view worse than this fraction of its best one.
    static let minRelativeScore: Float = 0.45
    /// Patches with fewer faces are merged into a neighboring patch when its photo sees them.
    static let minPatchFaces = 24
    static let mergeRelativeScore: Float = 0.15
    /// Score factor for views that only pass the relaxed visibility test.
    static let relaxedPenalty: Float = 0.25

    /// One keyframe index per face, −1 where no photo sees the face.
    static func select(_ mesh: CapturedMesh, views: KeyframeSet, adjacency: WeldedAdjacency,
                       progress: @escaping @Sendable (Double) -> Void) -> [Int32] {
        let faceCount = mesh.triangleCount
        let viewCount = views.count
        let positions = mesh.vertices
        let normals = mesh.normals
        let indices = mesh.indices
        let chunks = mesh.processingChunks
        let m = candidatesPerFace
        let sharpness: [Float] = views.keyframes.map { 1 / (1 + max(0, $0.motionBlur) / 4) }

        let candView = UnsafeMutableBufferPointer<Int32>.allocate(capacity: faceCount * m)
        let candScore = UnsafeMutableBufferPointer<Float>.allocate(capacity: faceCount * m)
        candView.initialize(repeating: -1)
        candScore.initialize(repeating: 0)
        defer {
            candView.deallocate()
            candScore.deallocate()
        }

        let scoring = ProgressCounter(total: chunks.count, from: 0, to: 0.8, report: progress)
        DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
            defer { scoring.advance() }
            let chunk = chunks[c]
            guard !chunk.faceRange.isEmpty else { return }
            let candidates = (0..<viewCount).filter {
                views.intersects(view: $0, boundsMin: chunk.boundsMin, boundsMax: chunk.boundsMax)
            }
            guard !candidates.isEmpty else { return }
            scoreFaces(in: chunk, candidates: candidates, views: views, positions: positions, normals: normals,
                       indices: indices, sharpness: sharpness, candView: candView, candScore: candScore)
        }

        var labels = [Int32](repeating: -1, count: faceCount)
        for f in 0..<faceCount {
            labels[f] = candView[f * m]
        }
        smooth(&labels, candView: candView, candScore: candScore, adjacency: adjacency)
        progress(0.95)
        mergeSmallPatches(&labels, candView: candView, candScore: candScore, adjacency: adjacency)
        progress(1)
        return labels
    }

    // MARK: - Scoring

    /// Fills the candidate lists of the chunk's faces.
    private static func scoreFaces(in chunk: MeshChunk, candidates: [Int], views: KeyframeSet,
                                   positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32],
                                   sharpness: [Float],
                                   candView: UnsafeMutableBufferPointer<Int32>,
                                   candScore: UnsafeMutableBufferPointer<Float>) {
        let first = chunk.vertexRange.lowerBound
        let n = chunk.vertexRange.count
        let l = candidates.count
        let m = candidatesPerFace

        // Where every chunk vertex lands in every candidate photo; x < 0 = not visible there.
        var table = [SIMD2<Float>](repeating: SIMD2<Float>(-1, -1), count: n * l)
        for i in 0..<n {
            let p = positions[first + i]
            for j in 0..<l {
                if let q = views.visiblePixel(p, view: candidates[j], margin: cornerMargin) {
                    table[i * l + j] = SIMD2<Float>(q.x, q.y)
                }
            }
        }

        for f in chunk.faceRange {
            let ia = Int(indices[f * 3]) - first
            let ib = Int(indices[f * 3 + 1]) - first
            let ic = Int(indices[f * 3 + 2]) - first
            guard ia >= 0, ia < n, ib >= 0, ib < n, ic >= 0, ic < n else { continue }
            let pa = positions[first + ia]
            let pb = positions[first + ib]
            let pc = positions[first + ic]
            var normal = simd_cross(pb - pa, pc - pa)
            let length = simd_length(normal)
            guard length > 1e-10 else { continue }
            normal /= length
            let normalSum = normals[first + ia] + normals[first + ib] + normals[first + ic]
            if simd_dot(normal, normalSum) < 0 {
                normal = -normal
            }
            let densityCap = length * 0.5 * maxTexelDensity
            let centroid = (pa + pb + pc) / 3
            let base = f * m
            for j in 0..<l {
                let qa = table[ia * l + j]
                if qa.x < 0 { continue }
                let qb = table[ib * l + j]
                if qb.x < 0 { continue }
                let qc = table[ic * l + j]
                if qc.x < 0 { continue }
                let k = candidates[j]
                let toCamera = views.cameras[k].position - centroid
                let distance = simd_length(toCamera)
                if distance < 0.05 { continue }
                let facing = simd_dot(normal, toCamera) / distance
                if facing < minFacing { continue }
                let e1 = qb - qa
                let e2 = qc - qa
                let pixelArea = abs(e1.x * e2.y - e1.y * e2.x) * 0.5
                let resolution = max(min(pixelArea, densityCap), 0.01)
                insert(Int32(k), score: facing * resolution * sharpness[k], at: base,
                       candView: candView, candScore: candScore)
            }

            if candView[base] < 0 {
                for j in 0..<l {
                    let k = candidates[j]
                    guard let score = relaxedScore(view: k, corners: (pa, pb, pc), normal: normal,
                                                   centroid: centroid, densityCap: densityCap, views: views)
                    else { continue }
                    insert(Int32(k), score: score * sharpness[k], at: base, candView: candView, candScore: candScore)
                }
            }
        }
    }

    /// Score for a face whose corners don't all pass the depth test in any photo: all corners inside
    /// the photo, facing it, and the face center not clearly hidden behind something.
    private static func relaxedScore(view k: Int, corners: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
                                     normal: SIMD3<Float>, centroid: SIMD3<Float>, densityCap: Float,
                                     views: KeyframeSet) -> Float? {
        let camera = views.cameras[k]
        guard let qa = views.project(corners.0, view: k), inImage(qa, camera),
              let qb = views.project(corners.1, view: k), inImage(qb, camera),
              let qc = views.project(corners.2, view: k), inImage(qc, camera)
        else { return nil }
        let toCamera = camera.position - centroid
        let distance = simd_length(toCamera)
        guard distance >= 0.05 else { return nil }
        let facing = simd_dot(normal, toCamera) / distance
        guard facing >= minFacing else { return nil }
        if let q = views.project(centroid, view: k) {
            let depth = views.depth(view: k, u: q.x, v: q.y)
            if depth > 0 && abs(q.z - depth) > 3 * KeyframeSet.depthTolerance(q.z) {
                return nil
            }
        }
        let e1x = qb.x - qa.x
        let e1y = qb.y - qa.y
        let e2x = qc.x - qa.x
        let e2y = qc.y - qa.y
        let pixelArea = abs(e1x * e2y - e1y * e2x) * 0.5
        return facing * max(min(pixelArea, densityCap), 0.01) * relaxedPenalty
    }

    @inline(__always)
    private static func inImage(_ q: SIMD3<Float>, _ camera: KeyframeCamera) -> Bool {
        q.x >= cornerMargin && q.y >= cornerMargin
            && q.x <= camera.width - cornerMargin && q.y <= camera.height - cornerMargin
    }

    /// Inserts a candidate into a face's list, which is sorted by score (best first) and padded with -1.
    @inline(__always)
    private static func insert(_ k: Int32, score: Float, at base: Int,
                               candView: UnsafeMutableBufferPointer<Int32>,
                               candScore: UnsafeMutableBufferPointer<Float>) {
        let last = base + candidatesPerFace - 1
        if candView[last] >= 0, score <= candScore[last] { return }
        var pos = last
        while pos > base, candView[pos - 1] < 0 || candScore[pos - 1] < score {
            candView[pos] = candView[pos - 1]
            candScore[pos] = candScore[pos - 1]
            pos -= 1
        }
        candView[pos] = k
        candScore[pos] = score
    }

    // MARK: - Smoothing

    /// Iterated conditional modes: each face takes the candidate that maximizes
    /// quality + smoothness × (share of neighbors using that photo).
    private static func smooth(_ labels: inout [Int32], candView: UnsafeMutableBufferPointer<Int32>,
                               candScore: UnsafeMutableBufferPointer<Float>, adjacency: WeldedAdjacency) {
        let m = candidatesPerFace
        let faceCount = labels.count
        var seen: [Int32] = []
        var counts: [Int32] = []
        seen.reserveCapacity(32)
        counts.reserveCapacity(32)
        for _ in 0..<passes {
            var changed = 0
            for f in 0..<faceCount {
                let base = f * m
                let best = candScore[base]
                guard candView[base] >= 0, best > 0 else { continue }
                seen.removeAll(keepingCapacity: true)
                counts.removeAll(keepingCapacity: true)
                var total: Int32 = 0
                adjacency.forEachNeighbor(of: f) { g in
                    let label = labels[g]
                    guard label >= 0 else { return }
                    total += 1
                    if let i = seen.firstIndex(of: label) {
                        counts[i] += 1
                    } else {
                        seen.append(label)
                        counts.append(1)
                    }
                }
                guard total > 0 else { continue }
                var bestValue = -Float.greatestFiniteMagnitude
                var bestLabel = labels[f]
                for j in 0..<m {
                    let k = candView[base + j]
                    if k < 0 { break }
                    let quality = candScore[base + j] / best
                    if quality < minRelativeScore { break }
                    var agree: Int32 = 0
                    if let i = seen.firstIndex(of: k) {
                        agree = counts[i]
                    }
                    let value = quality + smoothness * Float(agree) / Float(total)
                    if value > bestValue {
                        bestValue = value
                        bestLabel = k
                    }
                }
                if bestLabel != labels[f] {
                    labels[f] = bestLabel
                    changed += 1
                }
            }
            if changed == 0 { break }
        }
    }

    /// Merges patches with fewer than `minPatchFaces` faces into the neighboring photo most of their
    /// border touches, face by face where that photo sees the face well enough.
    private static func mergeSmallPatches(_ labels: inout [Int32], candView: UnsafeMutableBufferPointer<Int32>,
                                          candScore: UnsafeMutableBufferPointer<Float>,
                                          adjacency: WeldedAdjacency) {
        let m = candidatesPerFace
        let faceCount = labels.count
        var members: [Int32] = []
        var stack: [Int32] = []
        var around: [Int32] = []
        var aroundCounts: [Int32] = []
        for _ in 0..<2 {
            var visited = [Bool](repeating: false, count: faceCount)
            for seed in 0..<faceCount where labels[seed] >= 0 && !visited[seed] {
                let k = labels[seed]
                members.removeAll(keepingCapacity: true)
                visited[seed] = true
                stack.append(Int32(seed))
                while let g = stack.popLast() {
                    members.append(g)
                    adjacency.forEachNeighbor(of: Int(g)) { h in
                        if !visited[h] && labels[h] == k {
                            visited[h] = true
                            stack.append(Int32(h))
                        }
                    }
                }
                guard members.count < minPatchFaces else { continue }

                around.removeAll(keepingCapacity: true)
                aroundCounts.removeAll(keepingCapacity: true)
                for g in members {
                    adjacency.forEachNeighbor(of: Int(g)) { h in
                        let label = labels[h]
                        guard label >= 0, label != k else { return }
                        if let i = around.firstIndex(of: label) {
                            aroundCounts[i] += 1
                        } else {
                            around.append(label)
                            aroundCounts.append(1)
                        }
                    }
                }
                guard let top = aroundCounts.indices.max(by: { aroundCounts[$0] < aroundCounts[$1] }) else { continue }
                let target = around[top]
                for g in members {
                    let base = Int(g) * m
                    let best = candScore[base]
                    for j in 0..<m {
                        let view = candView[base + j]
                        if view < 0 { break }
                        if view == target {
                            if candScore[base + j] >= mergeRelativeScore * best {
                                labels[Int(g)] = target
                            }
                            break
                        }
                    }
                }
            }
        }
    }
}
