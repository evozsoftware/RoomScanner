import Foundation
import simd

/// Chooses one keyframe per triangle for the photo texture.
///
/// 1. Every triangle lists the keyframes that see all three corners (inside the photo with a margin,
///    consistent with the LiDAR depth) and face it, scored by facing × resolution × sharpness × nearness,
///    and less where a corner lies next to an object's outline in that photo's depth map (there the photo
///    may show the object in front instead). Resolution counts only up to about 1.3 mm per pixel (more
///    than the atlas can usually hold), so a slightly closer photo doesn't win by default and break a wall
///    into many patches. Nearness: what is left of a photo's pose error (a fraction of a degree) moves it
///    farther on a far surface, so a photo from 3 m counts half as much as one from right in front.
///    Triangles that no photo passes this test for (object edges where the depth is unreliable) get a
///    relaxed test with a penalty, and as a last resort photos that see them at a grazing angle.
/// 2. Photo consistency: the triangle's mean color is measured in every candidate photo (small,
///    exposure-corrected thumbnails, averaged over a few pixels), together with how sharply the color
///    changes there (contrast). Photos far from the consensus of the others are dropped: they show
///    something in front of the surface that LiDAR missed (a black chair, a person walking by), a
///    reflection, or are misaligned there. On edges (blind slats, frames) the allowed difference grows
///    with the contrast, since a few millimeters of misalignment change the color a lot there.
/// 3. Several passes move each triangle to the photo its neighbors use when that photo is nearly as good
///    (a Potts smoothness term, solved by iterated conditional modes). A seam costs more where the two
///    photos disagree about the triangle's color and where the color changes sharply (an edge, where a
///    seam would show as a step), so seams end up in plain areas where they don't show.
/// 4. Patches that are still tiny, or thin (a chain of single triangles along an edge, where a photo that
///    puts the edge a little elsewhere won), are merged into a neighboring patch whose photo sees them.
enum TextureViewSelection {
    static let candidatesPerFace = 8
    /// Corners must project at least this many pixels inside the photo.
    static let cornerMargin: Float = 6
    static let minFacing: Float = 0.3
    /// Pixels² per m² beyond which more resolution doesn't count (about 1.3 mm per pixel).
    static let maxTexelDensity: Float = 600_000
    /// Score factor when a corner lies next to an object's outline in the photo's depth map.
    static let edgePenalty: Float = 0.4
    /// How far around a corner (depth-map pixels) to look for an outline.
    static let edgeRadius = 3
    /// Weight of agreeing with the neighbors' photo against view quality (0…1).
    static let smoothness: Float = 1.0
    static let passes = 10
    /// While smoothing, a face never moves to a view worse than this fraction of its best one.
    static let minRelativeScore: Float = 0.45
    /// Patches with fewer faces are merged into a neighboring patch when its photo sees them.
    static let minPatchFaces = 24
    static let mergeRelativeScore: Float = 0.15
    /// Patches up to this many faces are merged too when they are thin: at least `thinPatchBorder` of
    /// their faces' neighbors use other photos (a strip one triangle wide has about half; a strip two
    /// rows wide a quarter, a compact patch of 400 faces about a tenth).
    static let maxThinPatchFaces = 400
    static let thinPatchBorder: Float = 0.4
    /// A view from this far (meters) counts half as much as one from right in front.
    static let halfWeightDistance: Float = 3
    /// Score factor for views that only pass the relaxed visibility test.
    static let relaxedPenalty: Float = 0.25
    /// Last resort for faces no photo sees at `minFacing` or better: photos that see them at least this
    /// squarely (about 84° off the normal), with `grazingPenalty`. A stretched texture beats a flat color.
    static let minGrazingFacing: Float = 0.1
    static let grazingPenalty: Float = 0.1
    /// Longer side of the thumbnails the face colors are measured in.
    static let thumbnailSize = 512
    /// A seam costs one neighbor agreement, plus up to this much more when the photos on its two sides
    /// disagree about the face's color …
    static let seamColorWeight: Float = 1.0
    /// … reached at this color difference (sRGB distance) …
    static let seamColorScale: Float = 0.2
    /// … and up to this much more on an edge in either photo (a seam along or across an edge shows as a
    /// step when the photos are a few millimeters apart) …
    static let seamEdgeWeight: Float = 1.0
    /// … reached at this contrast (sRGB distance within `contrastRadius`).
    static let seamEdgeScale: Float = 0.3
    /// Thumbnail pixels between the face center and the samples that measure its contrast (and that
    /// its color is averaged over).
    static let contrastRadius: Float = 2

    /// One keyframe index per face, −1 where no photo sees the face. `gains` are the per-keyframe exposure
    /// gains; `vertexColors` (sRGB, optional) settle disagreements between only two photos.
    static func select(_ mesh: CapturedMesh, views: KeyframeSet, adjacency: WeldedAdjacency,
                       gains: [SIMD3<Float>], vertexColors: [SIMD3<Float>]?,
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
        let candColor = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: faceCount * m)
        candView.initialize(repeating: -1)
        candScore.initialize(repeating: 0)
        candColor.initialize(repeating: 0)
        defer {
            candView.deallocate()
            candScore.deallocate()
            candColor.deallocate()
        }

        let scoring = ProgressCounter(total: chunks.count, from: 0, to: 0.55, report: progress)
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

        measureColors(mesh, views: views, gains: gains, candView: candView, candColor: candColor) { fraction in
            progress(0.55 + 0.3 * fraction)
        }
        let reference = vertexColors?.count == mesh.vertexCount ? vertexColors : nil
        dropInconsistentViews(faceCount: faceCount, indices: indices, candView: candView, candScore: candScore,
                              candColor: candColor, reference: reference)
        progress(0.87)

        var labels = [Int32](repeating: -1, count: faceCount)
        for f in 0..<faceCount {
            labels[f] = candView[f * m]
        }
        smooth(&labels, candView: candView, candScore: candScore, candColor: candColor, adjacency: adjacency)
        progress(0.96)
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

        // Where every chunk vertex lands in every candidate photo; x < 0 = not visible there. And whether
        // it lies next to an object's outline in that photo's depth map.
        var table = [SIMD2<Float>](repeating: SIMD2<Float>(-1, -1), count: n * l)
        var nearEdge = [Bool](repeating: false, count: n * l)
        for i in 0..<n {
            let p = positions[first + i]
            for j in 0..<l {
                if let q = views.visiblePixel(p, view: candidates[j], margin: cornerMargin) {
                    table[i * l + j] = SIMD2<Float>(q.x, q.y)
                    nearEdge[i * l + j] = views.nearDepthEdge(p, view: candidates[j], radius: edgeRadius)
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
            var grazing = false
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
                if facing < minFacing {
                    if facing >= minGrazingFacing {
                        grazing = true
                    }
                    continue
                }
                let e1 = qb - qa
                let e2 = qc - qa
                let pixelArea = abs(e1.x * e2.y - e1.y * e2.x) * 0.5
                let resolution = max(min(pixelArea, densityCap), 0.01)
                var score = facing * resolution * sharpness[k] * nearness(distance)
                if nearEdge[ia * l + j] || nearEdge[ib * l + j] || nearEdge[ic * l + j] {
                    score *= edgePenalty
                }
                insert(Int32(k), score: score, at: base, candView: candView, candScore: candScore)
            }

            let seenSquarely = candView[base] >= 0
            if !seenSquarely {
                for j in 0..<l {
                    let k = candidates[j]
                    guard let score = relaxedScore(view: k, corners: (pa, pb, pc), normal: normal,
                                                   centroid: centroid, densityCap: densityCap, views: views)
                    else { continue }
                    insert(Int32(k), score: score * sharpness[k], at: base, candView: candView, candScore: candScore)
                }
            }

            // Last resort (they score far lower than the relaxed views): photos that see the face, depth
            // test passed, at a grazing angle.
            if grazing && !seenSquarely {
                for j in 0..<l {
                    let qa = table[ia * l + j]
                    let qb = table[ib * l + j]
                    let qc = table[ic * l + j]
                    if qa.x < 0 || qb.x < 0 || qc.x < 0 { continue }
                    let k = candidates[j]
                    let toCamera = views.cameras[k].position - centroid
                    let distance = simd_length(toCamera)
                    if distance < 0.05 { continue }
                    let facing = simd_dot(normal, toCamera) / distance
                    if facing < minGrazingFacing { continue }
                    let e1 = qb - qa
                    let e2 = qc - qa
                    let pixelArea = abs(e1.x * e2.y - e1.y * e2.x) * 0.5
                    let resolution = max(min(pixelArea, densityCap), 0.01)
                    let score = facing * resolution * sharpness[k] * nearness(distance) * grazingPenalty
                    insert(Int32(k), score: score, at: base, candView: candView, candScore: candScore)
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
        if let sample = views.depthSample(centroid, view: k),
           abs(sample.z - sample.depth) > 3 * KeyframeSet.depthTolerance(sample.z) {
            return nil
        }
        let e1x = qb.x - qa.x
        let e1y = qb.y - qa.y
        let e2x = qc.x - qa.x
        let e2y = qc.y - qa.y
        let pixelArea = abs(e1x * e2y - e1y * e2x) * 0.5
        return facing * max(min(pixelArea, densityCap), 0.01) * nearness(distance) * relaxedPenalty
    }

    /// 1 right in front of the surface, ½ at `halfWeightDistance`.
    @inline(__always)
    private static func nearness(_ distance: Float) -> Float {
        let d = distance / halfWeightDistance
        return 1 / (1 + d * d)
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

    // MARK: - Photo consistency

    /// Measures the mean color (sRGB, exposure-corrected, see `pack`) of every face in each of its
    /// candidate photos, in small thumbnails: at the face's center, halfway to each corner, and
    /// `contrastRadius` pixels around the center. The contrast is how far those four samples around the
    /// center differ from it at most (high on an edge or a line). Every photo is decoded once. Slots that
    /// can't be measured stay 0.
    private static func measureColors(_ mesh: CapturedMesh, views: KeyframeSet, gains: [SIMD3<Float>],
                                      candView: UnsafeMutableBufferPointer<Int32>,
                                      candColor: UnsafeMutableBufferPointer<UInt32>,
                                      progress: @escaping @Sendable (Double) -> Void) {
        let viewCount = views.count
        let slotCount = candView.count
        let m = candidatesPerFace

        // Bucket the candidate slots by photo.
        var starts = [Int](repeating: 0, count: viewCount + 1)
        for s in 0..<slotCount where candView[s] >= 0 {
            starts[Int(candView[s]) + 1] += 1
        }
        for k in 0..<viewCount {
            starts[k + 1] += starts[k]
        }
        var cursor = starts
        var bucketed = [Int32](repeating: 0, count: starts[viewCount])
        for s in 0..<slotCount where candView[s] >= 0 {
            let k = Int(candView[s])
            bucketed[cursor[k]] = Int32(s)
            cursor[k] += 1
        }

        let bucketStarts = starts
        let slots = bucketed
        let positions = mesh.vertices
        let indices = mesh.indices
        let one = SIMD3<Float>(repeating: 1)
        let r = contrastRadius
        let offsets: [SIMD2<Float>] = [SIMD2<Float>(r, 0), SIMD2<Float>(-r, 0), SIMD2<Float>(0, r), SIMD2<Float>(0, -r)]
        let counter = ProgressCounter(total: viewCount, from: 0, to: 1, report: progress)
        DispatchQueue.concurrentPerform(iterations: viewCount) { k in
            defer { counter.advance() }
            let range = bucketStarts[k]..<bucketStarts[k + 1]
            guard !range.isEmpty else { return }
            let keyframe = views.keyframes[k]
            let image = autoreleasepool {
                RGBAImage.load(keyframe.imageURL, maxPixelSize: thumbnailSize)
            }
            guard let image else { return }
            let scale = SIMD2<Float>(Float(image.width) / Float(keyframe.imageWidth),
                                     Float(image.height) / Float(keyframe.imageHeight))
            let gain = k < gains.count ? gains[k] : one
            for i in range {
                let s = Int(slots[i])
                let f = s / m
                let pa = positions[Int(indices[f * 3])]
                let pb = positions[Int(indices[f * 3 + 1])]
                let pc = positions[Int(indices[f * 3 + 2])]
                let center: SIMD3<Float> = (pa + pb + pc) / 3
                guard let q = views.project(center, view: k) else { continue }
                let x = q.x * scale.x
                let y = q.y * scale.y
                let middle = image.sample(x: x, y: y)
                var sum = middle
                var count: Float = 1
                var contrast: Float = 0
                for offset in offsets {
                    let color = image.sample(x: x + offset.x, y: y + offset.y)
                    sum += color
                    count += 1
                    contrast = max(contrast, simd_distance(color, middle))
                }
                accumulate((center + pa) * 0.5, view: k, views: views, image: image, scale: scale,
                           sum: &sum, count: &count)
                accumulate((center + pb) * 0.5, view: k, views: views, image: image, scale: scale,
                           sum: &sum, count: &count)
                accumulate((center + pc) * 0.5, view: k, views: views, image: image, scale: scale,
                           sum: &sum, count: &count)
                let mean = sum / count
                let average = (gain.x + gain.y + gain.z) / 3
                candColor[s] = pack(simd_min(mean * gain, one), contrast: contrast * average)
            }
        }
    }

    @inline(__always)
    private static func accumulate(_ p: SIMD3<Float>, view k: Int, views: KeyframeSet, image: RGBAImage,
                                   scale: SIMD2<Float>, sum: inout SIMD3<Float>, count: inout Float) {
        guard let q = views.project(p, view: k) else { return }
        sum += image.sample(x: q.x * scale.x, y: q.y * scale.y)
        count += 1
    }

    /// Removes the candidate photos whose color of the face is far from the consensus of its photos
    /// (`PhotoConsistency`). With only two measured photos that disagree, the one far from the face's
    /// vertex color goes when the other one matches it. The best remaining photo moves to the front.
    private static func dropInconsistentViews(faceCount: Int, indices: [UInt32],
                                              candView: UnsafeMutableBufferPointer<Int32>,
                                              candScore: UnsafeMutableBufferPointer<Float>,
                                              candColor: UnsafeMutableBufferPointer<UInt32>,
                                              reference: [SIMD3<Float>]?) {
        let m = candidatesPerFace
        let batch = 4096
        let batches = (faceCount + batch - 1) / batch
        let close = 1.5 * PhotoConsistency.minOutlierDistance
        DispatchQueue.concurrentPerform(iterations: batches) { b in
            // The measured colors of one face, packed to the front, and the slot each came from.
            var colors = [SIMD3<Float>](repeating: .zero, count: m)
            var contrasts = [Float](repeating: 0, count: m)
            var slotOf = [Int](repeating: 0, count: m)
            var keep = [Bool](repeating: true, count: m)
            var scratch = [Float](repeating: 0, count: m)
            let first = b * batch
            let last = min(first + batch, faceCount)
            guard first < last else { return }
            for f in first..<last {
                let base = f * m
                var count = 0
                var measured = 0
                while count < m && candView[base + count] >= 0 {
                    keep[count] = true
                    let packed = candColor[base + count]
                    if packed != 0 {
                        colors[measured] = unpack(packed)
                        contrasts[measured] = unpackContrast(packed)
                        slotOf[measured] = count
                        measured += 1
                    }
                    count += 1
                }
                guard measured >= 2 else { continue }

                var dropped = false
                if measured >= 3 {
                    PhotoConsistency.forEachOutlier(in: colors, count: measured, scratch: &scratch,
                                                    contrast: contrasts) { i in
                        keep[slotOf[i]] = false
                        dropped = true
                    }
                } else if let reference,
                          PhotoConsistency.disagree(colors[0], colors[1],
                                                    contrast: min(contrasts[0], contrasts[1])) {
                    let va = Int(indices[f * 3])
                    let vb = Int(indices[f * 3 + 1])
                    let vc = Int(indices[f * 3 + 2])
                    guard va < reference.count, vb < reference.count, vc < reference.count else { continue }
                    let expected: SIMD3<Float> = (reference[va] + reference[vb] + reference[vc]) / 3
                    let d0 = simd_distance(colors[0], expected)
                    let d1 = simd_distance(colors[1], expected)
                    if d0 < close && d1 > d0 + PhotoConsistency.minOutlierDistance {
                        keep[slotOf[1]] = false
                        dropped = true
                    } else if d1 < close && d0 > d1 + PhotoConsistency.minOutlierDistance {
                        keep[slotOf[0]] = false
                        dropped = true
                    }
                }
                guard dropped else { continue }

                // Compact the list, keeping the score order.
                var write = base
                for j in 0..<count where keep[j] {
                    let read = base + j
                    if write != read {
                        candView[write] = candView[read]
                        candScore[write] = candScore[read]
                        candColor[write] = candColor[read]
                    }
                    write += 1
                }
                while write < base + count {
                    candView[write] = -1
                    candScore[write] = 0
                    candColor[write] = 0
                    write += 1
                }
            }
        }
    }

    /// sRGB 0…1 as 8 bits per channel, and the contrast (0…1) in the top byte as 1…255, so that 0 means
    /// "not measured".
    @inline(__always)
    private static func pack(_ c: SIMD3<Float>, contrast: Float) -> UInt32 {
        let r = UInt32(max(0, min(255, c.x * 255 + 0.5)))
        let g = UInt32(max(0, min(255, c.y * 255 + 0.5)))
        let b = UInt32(max(0, min(255, c.z * 255 + 0.5)))
        let e = 1 + UInt32(max(0, min(254, contrast * 254 + 0.5)))
        return (e << 24) | (r << 16) | (g << 8) | b
    }

    @inline(__always)
    private static func unpackContrast(_ value: UInt32) -> Float {
        guard value != 0 else { return 0 }
        return Float((value >> 24) &- 1) / 254
    }

    @inline(__always)
    private static func unpack(_ value: UInt32) -> SIMD3<Float> {
        let r = Float((value >> 16) & 0xFF)
        let g = Float((value >> 8) & 0xFF)
        let b = Float(value & 0xFF)
        return SIMD3<Float>(r, g, b) / 255
    }

    // MARK: - Smoothing

    /// Iterated conditional modes: each face takes the candidate that maximizes
    /// quality − smoothness × (cost of the seams to neighbors that use another photo) / neighbors.
    /// A seam costs 1, plus up to `seamColorWeight` when the two photos disagree about this face's color
    /// (or one of them doesn't see it), plus up to `seamEdgeWeight` on an edge: seams move to plain areas
    /// where the photos match.
    private static func smooth(_ labels: inout [Int32], candView: UnsafeMutableBufferPointer<Int32>,
                               candScore: UnsafeMutableBufferPointer<Float>,
                               candColor: UnsafeMutableBufferPointer<UInt32>, adjacency: WeldedAdjacency) {
        let m = candidatesPerFace
        let faceCount = labels.count
        var seen: [Int32] = []
        var counts: [Int32] = []
        var seenColors: [UInt32] = []
        seen.reserveCapacity(32)
        counts.reserveCapacity(32)
        seenColors.reserveCapacity(32)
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
                // This face's color in each photo its neighbors use (0 where it has none).
                seenColors.removeAll(keepingCapacity: true)
                for label in seen {
                    seenColors.append(color(at: base, in: label, candView: candView, candColor: candColor))
                }

                var bestValue = -Float.greatestFiniteMagnitude
                var bestLabel = labels[f]
                for j in 0..<m {
                    let k = candView[base + j]
                    if k < 0 { break }
                    let quality = candScore[base + j] / best
                    if quality < minRelativeScore { break }
                    let own = candColor[base + j]
                    var seams: Float = 0
                    for i in 0..<seen.count where seen[i] != k {
                        seams += Float(counts[i]) * seamCost(own, seenColors[i])
                    }
                    let value = quality - smoothness * seams / Float(total)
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

    /// Cost of a seam at a face whose colors in the photos on its two sides are `a` and `b` (packed,
    /// 0 = unknown).
    @inline(__always)
    private static func seamCost(_ a: UInt32, _ b: UInt32) -> Float {
        guard a != 0, b != 0 else { return 1 + seamColorWeight + seamEdgeWeight }
        let difference = simd_distance(unpack(a), unpack(b))
        let edge = max(unpackContrast(a), unpackContrast(b))
        let colorCost = seamColorWeight * min(1, difference / seamColorScale)
        let edgeCost = seamEdgeWeight * min(1, edge / seamEdgeScale)
        return 1 + colorCost + edgeCost
    }

    /// The packed color of the face whose candidate list starts at `base` in photo k; 0 if k isn't one
    /// of its candidates.
    @inline(__always)
    private static func color(at base: Int, in k: Int32, candView: UnsafeMutableBufferPointer<Int32>,
                              candColor: UnsafeMutableBufferPointer<UInt32>) -> UInt32 {
        for j in 0..<candidatesPerFace {
            let view = candView[base + j]
            if view < 0 { break }
            if view == k { return candColor[base + j] }
        }
        return 0
    }

    /// Merges patches with fewer than `minPatchFaces` faces, and thin ones up to `maxThinPatchFaces`, into
    /// the neighboring photo most of their border touches, face by face where that photo sees the face well
    /// enough.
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
                guard members.count < minPatchFaces
                        || (members.count <= maxThinPatchFaces
                            && isThin(members, label: k, labels: labels, adjacency: adjacency))
                else { continue }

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

    /// Whether at least `thinPatchBorder` of the patch's face neighbors (faces sharing a corner, those
    /// sharing an edge twice) use another photo: a strip one or two triangles wide.
    private static func isThin(_ members: [Int32], label k: Int32, labels: [Int32],
                               adjacency: WeldedAdjacency) -> Bool {
        var outside = 0
        var total = 0
        for g in members {
            adjacency.forEachNeighbor(of: Int(g)) { h in
                total += 1
                if labels[h] != k {
                    outside += 1
                }
            }
        }
        return total > 0 && Float(outside) >= thinPatchBorder * Float(total)
    }
}
