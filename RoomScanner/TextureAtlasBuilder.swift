import CoreGraphics
import Foundation
import ImageIO
import simd

/// Builds a photo texture atlas for the scan from the keyframes.
///
/// 1. Every triangle lists the keyframes that see all three corners (inside the photo with a margin,
///    consistent with the LiDAR depth) and face it, scored by facing × projected pixel area × sharpness.
/// 2. A few smoothing passes move triangles to a keyframe their neighbors use when it is nearly as
///    good, so neighbors share photos and there are fewer seams.
/// 3. Charts are connected triangles (sharing a vertex) with the same keyframe; their UVs are the
///    triangles' projected pixel positions in that photo.
/// 4. The chart boxes are shelf-packed with gutters into one square atlas, at a global scale found by
///    binary search (full resolution if it fits 4096², otherwise up to 8192²), and each box is copied
///    from its photo with the photo's exposure gain applied.
/// 5. Triangles no photo sees get a small patch of their vertex color.
enum TextureAtlasBuilder {
    static let candidatesPerFace = 4
    /// Corners must project at least this many pixels inside the photo.
    static let cornerMargin: Float = 6
    static let minFacing: Float = 0.3
    /// Atlas pixels of real photo kept around every chart so filtering and mipmaps don't bleed.
    static let gutter = 3
    static let smoothingPasses = 3
    /// Weight of agreeing with the neighbors' keyframe against view quality (0 = no smoothing).
    static let smoothness: Float = 0.6
    /// While smoothing, a face never moves to a view worse than this fraction of its best one.
    static let minRelativeScore: Float = 0.35
    static let minScale: Float = 0.05
    /// When the charts fit 4096² at this scale or more, 4096² is used instead of 8192².
    static let preferredMinScale: Float = 0.85
    static let maxAtlasSize = 8192
    /// Size of one color patch for faces no photo sees.
    static let paletteBlock = 4
    static let jpegQuality = 0.85

    private struct Chart {
        let keyframe: Int
        /// Range in `chartFaces`.
        let faceStart: Int
        let faceEnd: Int
        var minUV = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var maxUV = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
    }

    private struct PackItem {
        /// Content size: keyframe pixels for charts (scaled when packing), atlas pixels when `fixed`.
        let width: Float
        let height: Float
        let fixed: Bool
    }

    /// Returns nil when nothing could be textured (the caller keeps the vertex colors).
    static func build(_ mesh: CapturedMesh, views: KeyframeSet, vertexColors: [SIMD3<Float>]?,
                      gains: [SIMD3<Float>], progress: @escaping @Sendable (Double) -> Void) -> TexturedMesh? {
        let faceCount = mesh.triangleCount
        let vertexCount = mesh.vertexCount
        let viewCount = views.count
        guard faceCount > 0, viewCount > 0 else { return nil }
        let positions = mesh.vertices
        let normals = mesh.normals
        let indices = mesh.indices
        guard normals.count == vertexCount, indices.allSatisfy({ Int($0) < vertexCount }) else { return nil }
        let chunks = mesh.processingChunks
        let m = candidatesPerFace
        let sharpness: [Float] = views.keyframes.map { 1 / (1 + max(0, $0.motionBlur) / 4) }

        // 1. Candidate keyframes per face, best first.
        let candView = UnsafeMutableBufferPointer<Int32>.allocate(capacity: faceCount * m)
        let candScore = UnsafeMutableBufferPointer<Float>.allocate(capacity: faceCount * m)
        candView.initialize(repeating: -1)
        candScore.initialize(repeating: 0)
        defer {
            candView.deallocate()
            candScore.deallocate()
        }
        let selection = ProgressCounter(total: chunks.count, from: 0, to: 0.4, report: progress)
        DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
            defer { selection.advance() }
            let chunk = chunks[c]
            guard !chunk.faceRange.isEmpty else { return }
            let candidates = (0..<viewCount).filter {
                views.intersects(view: $0, boundsMin: chunk.boundsMin, boundsMax: chunk.boundsMax)
            }
            guard !candidates.isEmpty else { return }
            scoreFaces(in: chunk, candidates: candidates, views: views, positions: positions, normals: normals,
                       indices: indices, sharpness: sharpness, candView: candView, candScore: candScore)
        }

        // 2. Vertex → faces adjacency, then smoothing.
        var adjacencyStartBuilder = [Int32](repeating: 0, count: vertexCount + 1)
        for index in indices {
            adjacencyStartBuilder[Int(index) + 1] += 1
        }
        for v in 0..<vertexCount {
            adjacencyStartBuilder[v + 1] += adjacencyStartBuilder[v]
        }
        var adjacencyBuilder = [Int32](repeating: 0, count: indices.count)
        var cursor = adjacencyStartBuilder
        for f in 0..<faceCount {
            for corner in 0..<3 {
                let v = Int(indices[f * 3 + corner])
                adjacencyBuilder[Int(cursor[v])] = Int32(f)
                cursor[v] += 1
            }
        }
        let adjacencyStart = adjacencyStartBuilder
        let adjacency = adjacencyBuilder

        var labels = [Int32](repeating: -1, count: faceCount)
        for f in 0..<faceCount {
            labels[f] = candView[f * m]
        }
        let next = UnsafeMutableBufferPointer<Int32>.allocate(capacity: faceCount)
        next.initialize(repeating: -1)
        defer { next.deallocate() }
        let smoothing = ProgressCounter(total: smoothingPasses * chunks.count, from: 0.4, to: 0.5, report: progress)
        for _ in 0..<smoothingPasses {
            let current = labels
            for f in 0..<faceCount {
                next[f] = current[f]
            }
            DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
                defer { smoothing.advance() }
                var neighborLabels: [Int32] = []
                neighborLabels.reserveCapacity(64)
                for f in chunks[c].faceRange where current[f] >= 0 {
                    neighborLabels.removeAll(keepingCapacity: true)
                    for corner in 0..<3 {
                        let v = Int(indices[f * 3 + corner])
                        for t in Int(adjacencyStart[v])..<Int(adjacencyStart[v + 1]) {
                            let g = Int(adjacency[t])
                            if g != f, current[g] >= 0 {
                                neighborLabels.append(current[g])
                            }
                        }
                    }
                    guard !neighborLabels.isEmpty else { continue }
                    let base = f * m
                    let best = candScore[base]
                    guard best > 0 else { continue }
                    var bestValue = -Float.greatestFiniteMagnitude
                    var bestLabel = current[f]
                    for j in 0..<m {
                        let k = candView[base + j]
                        if k < 0 { break }
                        let quality = candScore[base + j] / best
                        if quality < minRelativeScore { break }
                        var agree = 0
                        for label in neighborLabels where label == k {
                            agree += 1
                        }
                        let value = quality + smoothness * Float(agree) / Float(neighborLabels.count)
                        if value > bestValue {
                            bestValue = value
                            bestLabel = k
                        }
                    }
                    next[f] = bestLabel
                }
            }
            labels = Array(next)
        }

        // 3. Charts: connected faces with the same keyframe.
        var chartOf = [Int32](repeating: -1, count: faceCount)
        var chartFaces: [Int32] = []
        chartFaces.reserveCapacity(faceCount)
        var charts: [Chart] = []
        var stack: [Int32] = []
        for f in 0..<faceCount where labels[f] >= 0 && chartOf[f] < 0 {
            let k = labels[f]
            let id = Int32(charts.count)
            let start = chartFaces.count
            chartOf[f] = id
            stack.append(Int32(f))
            while let g = stack.popLast() {
                let face = Int(g)
                chartFaces.append(g)
                for corner in 0..<3 {
                    let v = Int(indices[face * 3 + corner])
                    for t in Int(adjacencyStart[v])..<Int(adjacencyStart[v + 1]) {
                        let h = Int(adjacency[t])
                        if chartOf[h] < 0, labels[h] == k {
                            chartOf[h] = id
                            stack.append(Int32(h))
                        }
                    }
                }
            }
            charts.append(Chart(keyframe: Int(k), faceStart: start, faceEnd: chartFaces.count))
        }

        // Corner positions in the chosen photo (full-resolution pixels).
        let finalLabels = labels
        let cornerUV = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(capacity: faceCount * 3)
        cornerUV.initialize(repeating: .zero)
        defer { cornerUV.deallocate() }
        DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
            for f in chunks[c].faceRange {
                let k = Int(finalLabels[f])
                guard k >= 0 else { continue }
                for corner in 0..<3 {
                    let p = positions[Int(indices[f * 3 + corner])]
                    if let q = views.project(p, view: k) {
                        cornerUV[f * 3 + corner] = SIMD2<Float>(q.x, q.y)
                    }
                }
            }
        }
        for i in charts.indices {
            var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
            var hi = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
            for t in charts[i].faceStart..<charts[i].faceEnd {
                let f = Int(chartFaces[t])
                for corner in 0..<3 {
                    let q = cornerUV[f * 3 + corner]
                    lo = simd_min(lo, q)
                    hi = simd_max(hi, q)
                }
            }
            charts[i].minUV = lo
            charts[i].maxUV = hi
        }
        progress(0.52)

        // 4. Faces no photo sees: one small patch per (quantized) vertex color.
        var paletteSlots: [Int: Int] = [:]
        var paletteColors: [SIMD3<Float>] = []
        var unassigned: [(slot: Int, face: Int)] = []
        let colors = vertexColors?.count == vertexCount ? vertexColors : nil
        for f in 0..<faceCount where finalLabels[f] < 0 {
            var color = SIMD3<Float>(repeating: 0.5)
            if let colors {
                color = (colors[Int(indices[f * 3])] + colors[Int(indices[f * 3 + 1])]
                         + colors[Int(indices[f * 3 + 2])]) / 3
            }
            let r = min(max(Int((color.x * 15).rounded()), 0), 15)
            let g = min(max(Int((color.y * 15).rounded()), 0), 15)
            let b = min(max(Int((color.z * 15).rounded()), 0), 15)
            let key = r << 8 | g << 4 | b
            let slot: Int
            if let existing = paletteSlots[key] {
                slot = existing
            } else {
                slot = paletteColors.count
                paletteSlots[key] = slot
                paletteColors.append(SIMD3<Float>(Float(r), Float(g), Float(b)) / 15)
            }
            unassigned.append((slot: slot, face: f))
        }
        guard !charts.isEmpty else { return nil }
        unassigned.sort { $0.slot < $1.slot }

        // 5. Pack.
        var items = charts.map {
            PackItem(width: $0.maxUV.x - $0.minUV.x, height: $0.maxUV.y - $0.minUV.y, fixed: false)
        }
        var paletteColumns = 0
        if !paletteColors.isEmpty {
            paletteColumns = Int(Float(paletteColors.count).squareRoot().rounded(.up))
            let rows = (paletteColors.count + paletteColumns - 1) / paletteColumns
            items.append(PackItem(width: Float(paletteColumns * paletteBlock),
                                  height: Float(rows * paletteBlock), fixed: true))
        }
        let order = items.indices.sorted { items[$0].height > items[$1].height }

        var atlasSize = 0
        var scale: Float = 1
        for size in [1024, 2048, 4096] where pack(items, order: order, size: size, scale: 1) != nil {
            atlasSize = size
            break
        }
        if atlasSize == 0 {
            let scale4096 = largestScale(items, order: order, size: 4096)
            if let scale4096, scale4096 >= preferredMinScale {
                atlasSize = 4096
                scale = scale4096
            } else if let scale8192 = largestScale(items, order: order, size: maxAtlasSize) {
                atlasSize = maxAtlasSize
                scale = scale8192
            } else {
                return nil
            }
        }
        guard let origins = pack(items, order: order, size: atlasSize, scale: scale) else { return nil }
        progress(0.55)

        // 6. Copy the chart boxes from their photos.
        let atlas = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: atlasSize * atlasSize * 4)
        atlas.initialize(repeating: 128)
        defer { atlas.deallocate() }

        var chartsByKeyframe = [[Int]](repeating: [], count: viewCount)
        for (i, chart) in charts.enumerated() {
            chartsByKeyframe[chart.keyframe].append(i)
        }
        let groups = chartsByKeyframe
        let usedKeyframes = (0..<viewCount).filter { !groups[$0].isEmpty }
        let decodeFactor: Float = scale >= 0.75 ? 1 : (scale >= 0.375 ? 0.5 : 0.25)
        let finalCharts = charts
        let finalItems = items
        let chartScale = scale
        let size = atlasSize
        let copying = ProgressCounter(total: usedKeyframes.count, from: 0.55, to: 0.9, report: progress)
        DispatchQueue.concurrentPerform(iterations: usedKeyframes.count) { i in
            defer { copying.advance() }
            let k = usedKeyframes[i]
            let keyframe = views.keyframes[k]
            let maxSide: Int? = decodeFactor < 1
                ? Int((Float(max(keyframe.imageWidth, keyframe.imageHeight)) * decodeFactor).rounded())
                : nil
            let image = autoreleasepool {
                RGBAImage.load(keyframe.imageURL, maxPixelSize: maxSide)
            }
            guard let image else { return }
            let decode = SIMD2<Float>(Float(image.width) / Float(keyframe.imageWidth),
                                      Float(image.height) / Float(keyframe.imageHeight))
            let gain = gains.count == viewCount ? gains[k] : SIMD3<Float>(repeating: 1)
            for c in groups[k] {
                copyChart(finalCharts[c], item: finalItems[c], origin: origins[c], scale: chartScale,
                          image: image, decode: decode, gain: gain, atlas: atlas, atlasSize: size)
            }
        }
        if !paletteColors.isEmpty {
            let origin = origins[charts.count]
            for (slot, color) in paletteColors.enumerated() {
                let x0 = Int(origin.x) + gutter + (slot % paletteColumns) * paletteBlock
                let y0 = Int(origin.y) + gutter + (slot / paletteColumns) * paletteBlock
                let rgb = color * 255
                for y in y0..<(y0 + paletteBlock) {
                    for x in x0..<(x0 + paletteBlock) {
                        let o = (y * atlasSize + x) * 4
                        atlas[o] = byte(rgb.x)
                        atlas[o + 1] = byte(rgb.y)
                        atlas[o + 2] = byte(rgb.z)
                    }
                }
            }
        }

        // 7. Output mesh: vertices re-indexed per chart (duplicated only where charts meet).
        var outPositions: [SIMD3<Float>] = []
        var outNormals: [SIMD3<Float>] = []
        var outUVs: [SIMD2<Float>] = []
        var outIndices: [UInt32] = []
        var outClasses: [SurfaceType] = []
        outPositions.reserveCapacity(vertexCount + vertexCount / 2)
        outNormals.reserveCapacity(vertexCount + vertexCount / 2)
        outUVs.reserveCapacity(vertexCount + vertexCount / 2)
        outIndices.reserveCapacity(indices.count)
        outClasses.reserveCapacity(faceCount)
        var stamp = [Int32](repeating: -1, count: vertexCount)
        var remap = [UInt32](repeating: 0, count: vertexCount)
        let inverseSize = 1 / Float(atlasSize)
        let g = Float(gutter)

        for (i, chart) in charts.enumerated() {
            let ox = Float(origins[i].x) + g
            let oy = Float(origins[i].y) + g
            for t in chart.faceStart..<chart.faceEnd {
                let f = Int(chartFaces[t])
                for corner in 0..<3 {
                    let v = Int(indices[f * 3 + corner])
                    if stamp[v] != Int32(i) {
                        stamp[v] = Int32(i)
                        remap[v] = UInt32(outPositions.count)
                        let q = cornerUV[f * 3 + corner]
                        outPositions.append(positions[v])
                        outNormals.append(normals[v])
                        outUVs.append(SIMD2<Float>((ox + (q.x - chart.minUV.x) * scale) * inverseSize,
                                                   (oy + (q.y - chart.minUV.y) * scale) * inverseSize))
                    }
                    outIndices.append(remap[v])
                }
                outClasses.append(mesh.faceClasses[f])
            }
        }
        if !unassigned.isEmpty {
            let origin = origins[charts.count]
            let half = Float(paletteBlock) / 2
            for entry in unassigned {
                let id = Int32(charts.count + entry.slot)
                let center = SIMD2<Float>(
                    (Float(origin.x) + g + Float((entry.slot % paletteColumns) * paletteBlock) + half) * inverseSize,
                    (Float(origin.y) + g + Float((entry.slot / paletteColumns) * paletteBlock) + half) * inverseSize)
                for corner in 0..<3 {
                    let v = Int(indices[entry.face * 3 + corner])
                    if stamp[v] != id {
                        stamp[v] = id
                        remap[v] = UInt32(outPositions.count)
                        outPositions.append(positions[v])
                        outNormals.append(normals[v])
                        outUVs.append(center)
                    }
                    outIndices.append(remap[v])
                }
                outClasses.append(mesh.faceClasses[entry.face])
            }
        }
        progress(0.93)

        guard let jpeg = encodeJPEG(atlas, size: atlasSize) else { return nil }
        progress(1)
        return TexturedMesh(
            positions: outPositions,
            normals: outNormals,
            uvs: outUVs,
            indices: outIndices,
            faceClasses: outClasses,
            atlasWidth: atlasSize,
            atlasHeight: atlasSize,
            atlasJPEG: jpeg
        )
    }

    // MARK: - Face scoring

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
            if simd_dot(normal, normals[first + ia] + normals[first + ib] + normals[first + ic]) < 0 {
                normal = -normal
            }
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
                let area = abs(e1.x * e2.y - e1.y * e2.x) * 0.5
                let score = facing * max(area, 0.01) * sharpness[k]
                insert(Int32(k), score: score, at: base, candView: candView, candScore: candScore)
            }
        }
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

    // MARK: - Packing

    /// Rect size in atlas pixels, gutters included.
    private static func rectSize(_ item: PackItem, scale: Float) -> (width: Int, height: Int) {
        if item.fixed {
            return (Int(item.width) + 2 * gutter, Int(item.height) + 2 * gutter)
        }
        return (Int((item.width * scale).rounded(.up)) + 1 + 2 * gutter,
                Int((item.height * scale).rounded(.up)) + 1 + 2 * gutter)
    }

    /// Shelf packing in the given order (tallest first). Returns the rect origins, or nil if they
    /// don't fit into size × size.
    private static func pack(_ items: [PackItem], order: [Int], size: Int, scale: Float) -> [SIMD2<Int32>]? {
        var origins = [SIMD2<Int32>](repeating: .zero, count: items.count)
        var x = 0
        var y = 0
        var shelf = 0
        for i in order {
            let rect = rectSize(items[i], scale: scale)
            if rect.width > size { return nil }
            if x + rect.width > size {
                y += shelf
                x = 0
                shelf = 0
            }
            if y + rect.height > size { return nil }
            origins[i] = SIMD2<Int32>(Int32(x), Int32(y))
            x += rect.width
            shelf = max(shelf, rect.height)
        }
        return origins
    }

    /// The largest scale (at most 1) at which everything fits, or nil if it doesn't fit even at `minScale`.
    private static func largestScale(_ items: [PackItem], order: [Int], size: Int) -> Float? {
        guard pack(items, order: order, size: size, scale: minScale) != nil else { return nil }
        if pack(items, order: order, size: size, scale: 1) != nil { return 1 }
        var lo = minScale
        var hi: Float = 1
        for _ in 0..<18 {
            let mid = (lo + hi) / 2
            if pack(items, order: order, size: size, scale: mid) != nil {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    // MARK: - Pixels

    /// Copies a chart's box (plus gutter) from its photo into the atlas, resampling by `scale`.
    private static func copyChart(_ chart: Chart, item: PackItem, origin: SIMD2<Int32>, scale: Float,
                                  image: RGBAImage, decode: SIMD2<Float>, gain: SIMD3<Float>,
                                  atlas: UnsafeMutableBufferPointer<UInt8>, atlasSize: Int) {
        let rect = rectSize(item, scale: scale)
        let g = Float(gutter)
        let ox = Int(origin.x)
        let oy = Int(origin.y)
        for y in 0..<rect.height {
            let sourceV = (chart.minUV.y + (Float(y) + 0.5 - g) / scale) * decode.y
            var o = ((oy + y) * atlasSize + ox) * 4
            for x in 0..<rect.width {
                let sourceU = (chart.minUV.x + (Float(x) + 0.5 - g) / scale) * decode.x
                let c = image.sample255(x: sourceU, y: sourceV) * gain
                atlas[o] = byte(c.x)
                atlas[o + 1] = byte(c.y)
                atlas[o + 2] = byte(c.z)
                o += 4
            }
        }
    }

    @inline(__always)
    private static func byte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, v + 0.5)))
    }

    private static func encodeJPEG(_ pixels: UnsafeMutableBufferPointer<UInt8>, size: Int) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: pixels.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage()
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: jpegQuality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
