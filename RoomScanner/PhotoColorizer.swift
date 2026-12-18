import Foundation
import simd

/// Photo colors per vertex plus the exposure gains that were applied to each keyframe.
struct PhotoColorResult: Sendable {
    /// sRGB 0...1, one per vertex.
    let colors: [SIMD3<Float>]
    /// Per-keyframe RGB gains (indexed like the KeyframeSet), reused for the texture atlas.
    let gains: [SIMD3<Float>]
}

/// Per-vertex colors blended from the camera keyframes.
///
/// Pass 1 (geometry and depth maps only) picks, for every vertex, the best few keyframes that see it:
/// inside the image, in front of the camera, facing it, and agreeing with the LiDAR depth (not occluded).
/// Pass 2 decodes each keyframe once, downsampled, and samples the vertices that chose it.
/// Pass 3 evens out exposure between photos (gains solved from vertices seen in several of them),
/// drops samples that disagree with the others (`PhotoConsistency`: something in front of the surface
/// that LiDAR missed), blends the rest weighted by facing / distance × sharpness, and fills vertices no
/// photo saw from their neighbors.
enum PhotoColorizer {
    static let viewsPerVertex = 4
    static let thumbnailSize = 640
    /// Minimum cosine between the vertex normal and the direction to the camera.
    static let minFacing: Float = 0.25
    /// Views weaker than this fraction of the best view are not blended in.
    static let minRelativeWeight: Float = 0.5
    static let gapColor = SIMD3<Float>(repeating: 0.5)

    /// Nil if no vertex is visible in any keyframe.
    static func colorize(_ mesh: CapturedMesh, views: KeyframeSet,
                         progress: @escaping @Sendable (Double) -> Void) -> PhotoColorResult? {
        let vertexCount = mesh.vertexCount
        let viewCount = views.count
        guard vertexCount > 0, viewCount > 0 else { return nil }
        let slotCount = vertexCount * viewsPerVertex

        let slotView = UnsafeMutableBufferPointer<Int32>.allocate(capacity: slotCount)
        let slotWeight = UnsafeMutableBufferPointer<Float>.allocate(capacity: slotCount)
        let slotPixel = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(capacity: slotCount)
        let slotColor = UnsafeMutableBufferPointer<SIMD3<Float>>.allocate(capacity: slotCount)
        slotView.initialize(repeating: -1)
        slotWeight.initialize(repeating: 0)
        slotPixel.initialize(repeating: .zero)
        slotColor.initialize(repeating: .zero)
        defer {
            slotView.deallocate()
            slotWeight.deallocate()
            slotPixel.deallocate()
            slotColor.deallocate()
        }

        // Pass 1: choose views per vertex, one anchor chunk per work item.
        let chunks = mesh.processingChunks
        let positions = mesh.vertices
        let normals = mesh.normals
        let sharpness: [Float] = views.keyframes.map { 1 / (1 + max(0, $0.motionBlur) / 4) }
        let pass1 = ProgressCounter(total: chunks.count, from: 0, to: 0.5, report: progress)
        DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
            let chunk = chunks[c]
            let candidates = (0..<viewCount).filter {
                views.intersects(view: $0, boundsMin: chunk.boundsMin, boundsMax: chunk.boundsMax)
            }
            if !candidates.isEmpty {
                for v in chunk.vertexRange {
                    selectViews(vertex: v, position: positions[v], normal: normals[v], candidates: candidates,
                                views: views, sharpness: sharpness,
                                slotView: slotView, slotWeight: slotWeight, slotPixel: slotPixel)
                }
            }
            pass1.advance()
        }

        // Bucket the chosen slots by keyframe so every photo is decoded only once.
        var starts = [Int](repeating: 0, count: viewCount + 1)
        for s in 0..<slotCount where slotView[s] >= 0 {
            starts[Int(slotView[s]) + 1] += 1
        }
        for k in 0..<viewCount {
            starts[k + 1] += starts[k]
        }
        var cursor = starts
        var bucketed = [Int32](repeating: 0, count: starts[viewCount])
        for s in 0..<slotCount where slotView[s] >= 0 {
            let k = Int(slotView[s])
            bucketed[cursor[k]] = Int32(s)
            cursor[k] += 1
        }

        // Pass 2: sample the photos.
        let bucketStarts = starts
        let bucketSlots = bucketed
        let keyframes = views.keyframes
        let pass2 = ProgressCounter(total: viewCount, from: 0.5, to: 0.95, report: progress)
        DispatchQueue.concurrentPerform(iterations: viewCount) { k in
            defer { pass2.advance() }
            let range = bucketStarts[k]..<bucketStarts[k + 1]
            guard !range.isEmpty else { return }
            let keyframe = keyframes[k]
            let image = autoreleasepool {
                RGBAImage.load(keyframe.imageURL, maxPixelSize: thumbnailSize)
            }
            guard let image else {
                for i in range {
                    slotWeight[Int(bucketSlots[i])] = 0
                }
                return
            }
            let sx = Float(image.width) / Float(keyframe.imageWidth)
            let sy = Float(image.height) / Float(keyframe.imageHeight)
            for i in range {
                let s = Int(bucketSlots[i])
                let q = slotPixel[s]
                slotColor[s] = image.sample(x: q.x * sx, y: q.y * sy)
            }
        }

        // Pass 3: exposure gains, then blend.
        var solver = ExposureGainSolver(keyframeCount: viewCount)
        for v in stride(from: 0, to: vertexCount, by: 2) {
            let base = v * viewsPerVertex
            guard slotView[base] >= 0, slotWeight[base] > 0 else { continue }
            for j in 1..<viewsPerVertex {
                let s = base + j
                if slotView[s] >= 0, slotWeight[s] > 0 {
                    solver.add(Int(slotView[base]), slotColor[base], Int(slotView[s]), slotColor[s])
                }
            }
        }
        let gains = solver.solve()
        let white = SIMD3<Float>(repeating: 1)

        var colors = [SIMD3<Float>](repeating: gapColor, count: vertexCount)
        var known = [Bool](repeating: false, count: vertexCount)
        var coloredCount = 0
        var samples = [SIMD3<Float>](repeating: .zero, count: viewsPerVertex)
        var sampleWeights = [Float](repeating: 0, count: viewsPerVertex)
        var scratch = [Float](repeating: 0, count: viewsPerVertex)
        for v in 0..<vertexCount {
            // The vertex's samples, best view first, exposure-corrected.
            var n = 0
            for j in 0..<viewsPerVertex {
                let s = v * viewsPerVertex + j
                let w = slotWeight[s]
                guard slotView[s] >= 0, w > 0 else { continue }
                samples[n] = simd_min(slotColor[s] * gains[Int(slotView[s])], white)
                sampleWeights[n] = w
                n += 1
            }
            guard n > 0 else { continue }
            if n == 2 {
                // Two photos that clearly disagree: a blend would match neither, so keep the better one.
                if PhotoConsistency.disagree(samples[0], samples[1]) {
                    sampleWeights[1] = 0
                }
            } else {
                PhotoConsistency.forEachOutlier(in: samples, count: n, scratch: &scratch) { i in
                    sampleWeights[i] = 0
                }
            }
            var sum = SIMD3<Float>.zero
            var total: Float = 0
            for i in 0..<n where sampleWeights[i] > 0 {
                sum += samples[i] * sampleWeights[i]
                total += sampleWeights[i]
            }
            guard total > 0 else { continue }
            colors[v] = sum / total
            known[v] = true
            coloredCount += 1
        }
        guard coloredCount > 0 else { return nil }

        fillGaps(colors: &colors, known: &known, indices: mesh.indices)
        progress(1)
        return PhotoColorResult(colors: colors, gains: gains)
    }

    /// Keeps the best `viewsPerVertex` keyframes for one vertex in its slots (best first), scored by
    /// facing / distance × sharpness; views weaker than `minRelativeWeight` of the best are left out.
    @inline(__always)
    private static func selectViews(vertex v: Int, position p: SIMD3<Float>, normal n: SIMD3<Float>,
                                    candidates: [Int], views: KeyframeSet, sharpness: [Float],
                                    slotView: UnsafeMutableBufferPointer<Int32>,
                                    slotWeight: UnsafeMutableBufferPointer<Float>,
                                    slotPixel: UnsafeMutableBufferPointer<SIMD2<Float>>) {
        let base = v * viewsPerVertex
        let last = base + viewsPerVertex - 1
        for k in candidates {
            let toCamera = views.cameras[k].position - p
            let distance = simd_length(toCamera)
            if distance < 0.05 { continue }
            let facing = simd_dot(n, toCamera) / distance
            if facing < minFacing { continue }
            let w = facing / distance * sharpness[k]
            // Cheap check first: skip the depth test for views that can't make the list.
            if slotView[last] >= 0 && w <= slotWeight[last] { continue }
            guard let q = views.visiblePixel(p, view: k, margin: 2) else { continue }
            var pos = last
            while pos > base && (slotView[pos - 1] < 0 || slotWeight[pos - 1] < w) {
                slotView[pos] = slotView[pos - 1]
                slotWeight[pos] = slotWeight[pos - 1]
                slotPixel[pos] = slotPixel[pos - 1]
                pos -= 1
            }
            slotView[pos] = Int32(k)
            slotWeight[pos] = w
            slotPixel[pos] = SIMD2<Float>(q.x, q.y)
        }

        guard slotView[base] >= 0 else { return }
        let cutoff = slotWeight[base] * minRelativeWeight
        for s in (base + 1)...last where slotView[s] >= 0 && slotWeight[s] < cutoff {
            slotView[s] = -1
            slotWeight[s] = 0
        }
    }

    /// Spreads colors into vertices no photo saw, one ring of neighbors per pass.
    /// Whatever is still unreached keeps the gray it started with.
    private static func fillGaps(colors: inout [SIMD3<Float>], known: inout [Bool], indices: [UInt32]) {
        let n = colors.count
        let faceCount = indices.count / 3
        var sums = [SIMD3<Float>](repeating: .zero, count: n)
        var counts = [Float](repeating: 0, count: n)
        for _ in 0..<24 {
            var touched: [Int] = []
            for f in 0..<faceCount {
                let a = Int(indices[f * 3])
                let b = Int(indices[f * 3 + 1])
                let c = Int(indices[f * 3 + 2])
                guard a < n, b < n, c < n else { continue }
                let ka = known[a], kb = known[b], kc = known[c]
                if ka == kb && kb == kc { continue }
                var sum = SIMD3<Float>.zero
                var m: Float = 0
                if ka { sum += colors[a]; m += 1 }
                if kb { sum += colors[b]; m += 1 }
                if kc { sum += colors[c]; m += 1 }
                let average = sum / m
                if !ka {
                    if counts[a] == 0 { touched.append(a) }
                    sums[a] += average
                    counts[a] += 1
                }
                if !kb {
                    if counts[b] == 0 { touched.append(b) }
                    sums[b] += average
                    counts[b] += 1
                }
                if !kc {
                    if counts[c] == 0 { touched.append(c) }
                    sums[c] += average
                    counts[c] += 1
                }
            }
            if touched.isEmpty { break }
            for v in touched {
                colors[v] = sums[v] / counts[v]
                known[v] = true
                sums[v] = .zero
                counts[v] = 0
            }
        }
    }
}
