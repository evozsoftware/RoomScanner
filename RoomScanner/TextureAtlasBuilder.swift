import CoreGraphics
import Foundation
import ImageIO
import simd

/// Builds a photo texture atlas for the scan from the keyframes.
///
/// 1. Vertices at the same position are welded (ARKit's mesh chunks don't share vertices), so
///    neighboring triangles in different chunks count as neighbors.
/// 2. `TextureViewSelection` picks one keyframe per triangle: a good view that agrees with the other
///    photos of the triangle and that the neighbors use too, with seams where the photos match and tiny
///    patches merged into their surroundings.
/// 3. Charts are connected triangles with the same keyframe; their UVs are the triangles' projected
///    pixel positions in that photo.
/// 4. The chart boxes are shelf-packed with gutters into one square atlas, at a global scale found by
///    binary search (full resolution if it fits 4096², otherwise up to 8192²), and each box is copied
///    from its photo with the photo's exposure gain applied.
/// 5. `SeamLeveler` evens out the color steps where charts from different photos meet.
/// 6. Triangles no photo sees get a small patch of their vertex color.
enum TextureAtlasBuilder {
    /// Atlas pixels of real photo kept around every chart so filtering and mipmaps don't bleed.
    static let gutter = 3
    static let minScale: Float = 0.05
    /// When the charts fit 4096² at this scale or more, 4096² is used instead of 8192².
    static let preferredMinScale: Float = 0.85
    static let maxAtlasSize = 8192
    /// Size of one color patch for faces no photo sees.
    static let paletteBlock = 4
    /// Color levels per channel of those patches.
    static let paletteLevels = 31
    static let jpegQuality = 0.85
    /// Vertices closer than this (meters) count as the same point.
    static let weldTolerance: Float = 0.008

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

        // 1–2. Welded neighbors, then one keyframe per face.
        let adjacency = WeldedAdjacency(positions: positions, indices: indices, tolerance: weldTolerance)
        let labels = TextureViewSelection.select(mesh, views: views, adjacency: adjacency, gains: gains,
                                                 vertexColors: vertexColors) { value in
            progress(value * 0.45)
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
                chartFaces.append(g)
                adjacency.forEachNeighbor(of: Int(g)) { h in
                    if chartOf[h] < 0 && labels[h] == k {
                        chartOf[h] = id
                        stack.append(Int32(h))
                    }
                }
            }
            charts.append(Chart(keyframe: Int(k), faceStart: start, faceEnd: chartFaces.count))
        }

        // Corner positions in the chosen photo (full-resolution pixels).
        let cornerUV = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(capacity: faceCount * 3)
        cornerUV.initialize(repeating: .zero)
        defer { cornerUV.deallocate() }
        DispatchQueue.concurrentPerform(iterations: chunks.count) { c in
            for f in chunks[c].faceRange {
                let k = Int(labels[f])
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
        progress(0.47)

        // 6 (prepared here). Faces no photo sees: one small patch per (quantized) vertex color.
        var paletteSlots: [Int: Int] = [:]
        var paletteColors: [SIMD3<Float>] = []
        var unassigned: [(slot: Int, face: Int)] = []
        let colors = vertexColors?.count == vertexCount ? vertexColors : nil
        let levels = Float(paletteLevels)
        for f in 0..<faceCount where labels[f] < 0 {
            var color = SIMD3<Float>(repeating: 0.5)
            if let colors {
                let ca = colors[Int(indices[f * 3])]
                let cb = colors[Int(indices[f * 3 + 1])]
                let cc = colors[Int(indices[f * 3 + 2])]
                color = (ca + cb + cc) / 3
            }
            let r = min(max(Int((color.x * levels).rounded()), 0), paletteLevels)
            let g = min(max(Int((color.y * levels).rounded()), 0), paletteLevels)
            let b = min(max(Int((color.z * levels).rounded()), 0), paletteLevels)
            let key = r << 16 | g << 8 | b
            let slot: Int
            if let existing = paletteSlots[key] {
                slot = existing
            } else {
                slot = paletteColors.count
                paletteSlots[key] = slot
                paletteColors.append(SIMD3<Float>(Float(r), Float(g), Float(b)) / levels)
            }
            unassigned.append((slot: slot, face: f))
        }
        guard !charts.isEmpty else { return nil }
        unassigned.sort { $0.slot < $1.slot }

        // 4. Pack.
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
        progress(0.5)

        // Copy the chart boxes from their photos.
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
        let copying = ProgressCounter(total: usedKeyframes.count, from: 0.5, to: 0.8, report: progress)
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

        // Output mesh: vertices re-indexed per chart (duplicated only where charts meet).
        var outPositions: [SIMD3<Float>] = []
        var outNormals: [SIMD3<Float>] = []
        var outUVs: [SIMD2<Float>] = []
        var outIndices: [UInt32] = []
        var outClasses: [SurfaceType] = []
        var outKeyframes: [Int32] = []
        // For seam leveling: chart (−1 = palette) and position id of every output vertex,
        // atlas rect and output triangles of every chart.
        var outChart: [Int32] = []
        var outWelded: [Int32] = []
        var chartRects: [SeamLeveler.Rect] = []
        var chartTriangles: [Range<Int>] = []
        let reserve = vertexCount + vertexCount / 2
        outPositions.reserveCapacity(reserve)
        outNormals.reserveCapacity(reserve)
        outUVs.reserveCapacity(reserve)
        outChart.reserveCapacity(reserve)
        outWelded.reserveCapacity(reserve)
        outIndices.reserveCapacity(indices.count)
        outClasses.reserveCapacity(faceCount)
        outKeyframes.reserveCapacity(faceCount)
        chartRects.reserveCapacity(charts.count)
        chartTriangles.reserveCapacity(charts.count)
        var stamp = [Int32](repeating: -1, count: vertexCount)
        var remap = [UInt32](repeating: 0, count: vertexCount)
        let inverseSize = 1 / Float(atlasSize)
        let g = Float(gutter)

        for (i, chart) in charts.enumerated() {
            let ox = Float(origins[i].x) + g
            let oy = Float(origins[i].y) + g
            let firstTriangle = outIndices.count / 3
            let keyframeID = Int32(views.keyframes[chart.keyframe].id)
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
                        outChart.append(Int32(i))
                        outWelded.append(adjacency.ids[v])
                    }
                    outIndices.append(remap[v])
                }
                outClasses.append(mesh.faceClasses[f])
                outKeyframes.append(keyframeID)
            }
            chartTriangles.append(firstTriangle..<(outIndices.count / 3))
            let rect = rectSize(items[i], scale: scale)
            chartRects.append(SeamLeveler.Rect(x: Int(origins[i].x), y: Int(origins[i].y),
                                               width: rect.width, height: rect.height))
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
                        outChart.append(-1)
                        outWelded.append(adjacency.ids[v])
                    }
                    outIndices.append(remap[v])
                }
                outClasses.append(mesh.faceClasses[entry.face])
                outKeyframes.append(-1)
            }
        }
        progress(0.82)

        // 5. Even out the seams between charts.
        SeamLeveler.level(atlas: atlas, atlasSize: atlasSize, uvs: outUVs, indices: outIndices,
                          vertexPatch: outChart, vertexWelded: outWelded, weldedCount: adjacency.count,
                          rects: chartRects, triangles: chartTriangles) { value in
            progress(0.82 + value * 0.13)
        }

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
            atlasJPEG: jpeg,
            faceKeyframes: outKeyframes
        )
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
