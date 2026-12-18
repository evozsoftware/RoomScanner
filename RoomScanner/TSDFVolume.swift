import Foundation
import simd

/// A truncated signed distance field (TSDF) in sparse blocks of 8×8×8 voxels, the core of the
/// high-detail mesh. Blocks exist only in a band around ARKit's mesh and around what several depth
/// frames saw with high confidence (thin parts like chair legs that ARKit's mesh misses), which bounds
/// memory and keeps stray depth pixels floating in the air out of the model.
///
/// Voxel (i, j, k) has its center at ((i, j, k) + 0.5) · voxelSize. Distances are stored as a fraction
/// of the truncation distance (positive = in front of the surface, toward the camera) and weights in
/// units of 1/16 of one close, high-confidence observation.
final class TSDFVolume: @unchecked Sendable {
    static let side = 8
    static let voxelsPerBlock = 512
    static let distanceScale: Float = 32767
    /// Observation weight of a close, high-confidence depth sample.
    static let fullWeight: Float = 16
    static let maxWeight: Float = 16 * 48

    let voxelSize: Float
    let truncation: Float
    /// Block coordinates of every block (block (a, b, c) holds voxels 8a..<8a+8 etc.).
    let blocks: [SIMD3<Int32>]
    /// Block key (see `key`) → index into `blocks`.
    let blockIndex: [Int64: Int32]
    /// Block-major voxel storage: voxel (x, y, z) of block b is at b · 512 + x + 8y + 64z.
    let distances: UnsafeMutableBufferPointer<Int16>
    let weights: UnsafeMutableBufferPointer<UInt16>

    var blockSize: Float { voxelSize * Float(Self.side) }

    /// Block coordinates under construction: ARKit's mesh first, then what only depth frames saw.
    struct BlockList {
        let voxelSize: Float
        private(set) var blocks: [SIMD3<Int32>] = []
        private var keys = Set<Int64>()

        init(voxelSize: Float) {
            self.voxelSize = voxelSize
        }

        var count: Int { blocks.count }

        private var inverseBlockSize: Float { 1 / (voxelSize * Float(TSDFVolume.side)) }

        /// Whether the block that contains `p` is in the list.
        func contains(_ p: SIMD3<Float>) -> Bool {
            keys.contains(TSDFVolume.key(TSDFVolume.cell(p, inverseBlockSize)))
        }

        /// Adds every block within `radius` of `p` (a box test). False once the list holds more than
        /// `limit` blocks.
        mutating func cover(_ p: SIMD3<Float>, radius: Float, limit: Int) -> Bool {
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return true }
            let inverse = inverseBlockSize
            let reach = SIMD3<Float>(repeating: radius)
            let lo = TSDFVolume.cell(p - reach, inverse)
            let hi = TSDFVolume.cell(p + reach, inverse)
            for z in lo.z...hi.z {
                for y in lo.y...hi.y {
                    for x in lo.x...hi.x {
                        let c = SIMD3<Int32>(x, y, z)
                        if keys.insert(TSDFVolume.key(c)).inserted {
                            blocks.append(c)
                            if blocks.count > limit { return false }
                        }
                    }
                }
            }
            return true
        }

        /// The blocks within `radius` of the mesh's vertices and face centers. Nil when that takes more
        /// than `maxBlocks` blocks (the caller can try a coarser voxel size).
        static func around(_ mesh: CapturedMesh, voxelSize: Float, radius: Float, maxBlocks: Int) -> BlockList? {
            var list = BlockList(voxelSize: voxelSize)
            for v in mesh.vertices {
                if !list.cover(v, radius: radius, limit: maxBlocks) { return nil }
            }
            let indices = mesh.indices
            var f = 0
            while f + 2 < indices.count {
                let a = mesh.vertices[Int(indices[f])]
                let b = mesh.vertices[Int(indices[f + 1])]
                let c = mesh.vertices[Int(indices[f + 2])]
                if !list.cover((a + b + c) / 3, radius: radius, limit: maxBlocks) { return nil }
                f += 3
            }
            return list.count > 0 ? list : nil
        }
    }

    /// An empty volume (zero weight everywhere) over the given blocks.
    init(blocks list: [SIMD3<Int32>], voxelSize: Float, truncation: Float) {
        var index: [Int64: Int32] = [:]
        index.reserveCapacity(list.count)
        for (i, c) in list.enumerated() {
            index[TSDFVolume.key(c)] = Int32(i)
        }
        let voxelCount = max(1, list.count * TSDFVolume.voxelsPerBlock)
        let distances = UnsafeMutableBufferPointer<Int16>.allocate(capacity: voxelCount)
        distances.initialize(repeating: 0)
        let weights = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: voxelCount)
        weights.initialize(repeating: 0)

        self.voxelSize = voxelSize
        self.truncation = truncation
        self.blocks = list
        self.blockIndex = index
        self.distances = distances
        self.weights = weights
    }

    deinit {
        distances.deallocate()
        weights.deallocate()
    }

    /// Bytes of voxel storage for a block count (to estimate memory before allocating).
    static func bytes(forBlocks count: Int) -> Int {
        count * voxelsPerBlock * 4
    }

    // MARK: - Prior from ARKit's mesh

    /// Seeds the volume with ARKit's mesh as one weak observation: every voxel within the truncation band
    /// of a mesh triangle whose foot point lies on that triangle (give or take one voxel) gets its signed
    /// distance to the triangle's plane at `weight`; the nearest triangle wins. Depth frames fused
    /// afterwards outweigh it wherever they saw the surface. Where they barely did (far walls and
    /// ceilings, dark or shiny things), the fused mesh keeps ARKit's surface instead of a hole.
    /// `normalSign` is +1 when the mesh's vertex normals point into free space, −1 when they point the
    /// other way. Call it on a fresh volume, before `integrate`.
    func addPrior(from mesh: CapturedMesh, normalSign: Float, weight: Float) {
        let faceCount = mesh.triangleCount
        let blockCount = blocks.count
        guard faceCount > 0, blockCount > 0, weight > 0 else { return }
        let positions = mesh.vertices
        let normals = mesh.normals
        let indices = mesh.indices
        let vertexCount = positions.count
        guard normals.count == vertexCount else { return }
        let blockSize = self.blockSize
        let inverseBlock = 1 / blockSize
        let reach = SIMD3<Float>(repeating: truncation + voxelSize)

        /// Range of block coordinates the face's expanded bounding box touches; nil for broken faces.
        func blockRange(ofFace f: Int) -> (lo: SIMD3<Int32>, hi: SIMD3<Int32>)? {
            let ia = Int(indices[f * 3])
            let ib = Int(indices[f * 3 + 1])
            let ic = Int(indices[f * 3 + 2])
            guard ia < vertexCount, ib < vertexCount, ic < vertexCount else { return nil }
            let pa = positions[ia]
            let pb = positions[ib]
            let pc = positions[ic]
            let lo = simd_min(simd_min(pa, pb), pc) - reach
            let hi = simd_max(simd_max(pa, pb), pc) + reach
            guard lo.x.isFinite, lo.y.isFinite, lo.z.isFinite, hi.x.isFinite, hi.y.isFinite, hi.z.isFinite
            else { return nil }
            let first = TSDFVolume.cell(lo, inverseBlock)
            let last = TSDFVolume.cell(hi, inverseBlock)
            // ARKit's triangles are a few centimeters; anything spanning many blocks is broken data.
            let span = last &- first
            guard span.x <= 8, span.y <= 8, span.z <= 8 else { return nil }
            return (first, last)
        }

        // Bin the faces by block: count, prefix sum, fill.
        var starts = [Int32](repeating: 0, count: blockCount + 1)
        for f in 0..<faceCount {
            guard let range = blockRange(ofFace: f) else { continue }
            for z in range.lo.z...range.hi.z {
                for y in range.lo.y...range.hi.y {
                    for x in range.lo.x...range.hi.x {
                        if let b = blockIndex[TSDFVolume.key(SIMD3<Int32>(x, y, z))] {
                            starts[Int(b) + 1] += 1
                        }
                    }
                }
            }
        }
        for b in 0..<blockCount {
            starts[b + 1] += starts[b]
        }
        var cursor = starts
        var faceList = [Int32](repeating: 0, count: Int(starts[blockCount]))
        for f in 0..<faceCount {
            guard let range = blockRange(ofFace: f) else { continue }
            for z in range.lo.z...range.hi.z {
                for y in range.lo.y...range.hi.y {
                    for x in range.lo.x...range.hi.x {
                        if let b = blockIndex[TSDFVolume.key(SIMD3<Int32>(x, y, z))] {
                            faceList[Int(cursor[Int(b)])] = Int32(f)
                            cursor[Int(b)] += 1
                        }
                    }
                }
            }
        }

        let blockStarts = starts
        let faces = faceList
        let voxelSize = self.voxelSize
        let truncation = self.truncation
        let margin = voxelSize
        let storedWeight = UInt16(min(max(weight, 1), Self.maxWeight))
        let lowest = SIMD3<Float>(repeating: -1)
        let highest = SIMD3<Float>(repeating: 8)
        DispatchQueue.concurrentPerform(iterations: blockCount) { b in
            let first = Int(blockStarts[b])
            let last = Int(blockStarts[b + 1])
            guard first < last else { return }
            let corner = SIMD3<Float>(self.blocks[b]) * blockSize
            var nearest = [Float](repeating: .greatestFiniteMagnitude, count: Self.voxelsPerBlock)
            var signed = [Float](repeating: 0, count: Self.voxelsPerBlock)

            for t in first..<last {
                let f = Int(faces[t])
                let ia = Int(indices[f * 3])
                let ib = Int(indices[f * 3 + 1])
                let ic = Int(indices[f * 3 + 2])
                let pa = positions[ia]
                let pb = positions[ib]
                let pc = positions[ic]
                let cross = simd_cross(pb - pa, pc - pa)
                let length = simd_length(cross)
                guard length > 1e-10 else { continue }
                let geometric = cross / length
                // In-plane normals of the edges, pointing into the triangle.
                let insideAB = simd_normalize(simd_cross(geometric, pb - pa))
                let insideBC = simd_normalize(simd_cross(geometric, pc - pb))
                let insideCA = simd_normalize(simd_cross(geometric, pa - pc))
                // Positive distances on the free-space side.
                let vertexNormals: SIMD3<Float> = (normals[ia] + normals[ib] + normals[ic]) * normalSign
                let normal = simd_dot(geometric, vertexNormals) >= 0 ? geometric : -geometric

                // The block's voxels whose centers lie in the face's expanded bounding box.
                let boxLo = simd_min(simd_min(pa, pb), pc) - reach
                let boxHi = simd_max(simd_max(pa, pb), pc) + reach
                let lo = ((boxLo - corner) / voxelSize - 0.5).clamped(lowerBound: lowest, upperBound: highest)
                let hi = ((boxHi - corner) / voxelSize - 0.5).clamped(lowerBound: lowest, upperBound: highest)
                let x0 = max(0, Int(lo.x.rounded(.up)))
                let y0 = max(0, Int(lo.y.rounded(.up)))
                let z0 = max(0, Int(lo.z.rounded(.up)))
                let x1 = min(7, Int(hi.x.rounded(.down)))
                let y1 = min(7, Int(hi.y.rounded(.down)))
                let z1 = min(7, Int(hi.z.rounded(.down)))
                guard x0 <= x1, y0 <= y1, z0 <= z1 else { continue }

                for z in z0...z1 {
                    for y in y0...y1 {
                        for x in x0...x1 {
                            let cell = SIMD3<Float>(Float(x), Float(y), Float(z)) + 0.5
                            let p: SIMD3<Float> = corner + cell * voxelSize
                            let offset = p - pa
                            let d = simd_dot(offset, normal)
                            let magnitude = abs(d)
                            let i = x + y * 8 + z * 64
                            guard magnitude <= truncation, magnitude < nearest[i] else { continue }
                            guard simd_dot(offset, insideAB) >= -margin,
                                  simd_dot(p - pb, insideBC) >= -margin,
                                  simd_dot(p - pc, insideCA) >= -margin
                            else { continue }
                            nearest[i] = magnitude
                            signed[i] = d
                        }
                    }
                }
            }

            let base = b * Self.voxelsPerBlock
            for i in 0..<Self.voxelsPerBlock where nearest[i] <= truncation {
                let value = max(-1, min(1, signed[i] / truncation))
                self.distances[base + i] = Int16((value * Self.distanceScale).rounded())
                self.weights[base + i] = storedWeight
            }
        }
    }

    // MARK: - Integration

    /// One depth frame, prepared for integration.
    struct Frame {
        let map: DepthMap
        let worldToCamera: simd_float4x4
        let position: SIMD3<Float>
    }

    /// Fuses depth frames into the volume. Frames are applied in order to each block; blocks are spread
    /// over all cores (each block is touched by one thread only).
    func integrate(_ frames: [Frame], fullWeightDepth: Float, maxDepth: Float) {
        guard !frames.isEmpty else { return }
        let groupSize = 32
        let groups = (blocks.count + groupSize - 1) / groupSize
        DispatchQueue.concurrentPerform(iterations: groups) { g in
            let first = g * groupSize
            let last = min(first + groupSize, blocks.count)
            for b in first..<last {
                for frame in frames {
                    integrate(frame, block: b, fullWeightDepth: fullWeightDepth, maxDepth: maxDepth)
                }
            }
        }
    }

    private func integrate(_ frame: Frame, block b: Int, fullWeightDepth: Float, maxDepth: Float) {
        let map = frame.map
        let blockSize = self.blockSize
        let corner = SIMD3<Float>(blocks[b]) * blockSize
        let halfBlock = SIMD3<Float>(repeating: blockSize * 0.5)
        let radius = blockSize * 0.87
        let toCamera = frame.worldToCamera

        // Skip blocks clearly outside the view or the depth range.
        let center4 = toCamera * SIMD4<Float>(corner + halfBlock, 1)
        let centerZ = -center4.z
        guard centerZ > -radius, centerZ < maxDepth + truncation + radius else { return }
        if centerZ > radius + 0.05 {
            let u = map.fx * center4.x / centerZ + map.cx
            let v = map.cy - map.fy * center4.y / centerZ
            let margin = map.fx * radius / (centerZ - radius)
            guard u > -margin, u < Float(map.width) + margin, v > -margin, v < Float(map.height) + margin else {
                return
            }
        }

        // Camera-space position of the block's first voxel center and the steps between voxels.
        let firstCenter = corner + SIMD3<Float>(repeating: voxelSize * 0.5)
        let origin4 = toCamera * SIMD4<Float>(firstCenter, 1)
        let origin = SIMD3<Float>(origin4.x, origin4.y, origin4.z)
        let stepX = SIMD3<Float>(toCamera.columns.0.x, toCamera.columns.0.y, toCamera.columns.0.z) * voxelSize
        let stepY = SIMD3<Float>(toCamera.columns.1.x, toCamera.columns.1.y, toCamera.columns.1.z) * voxelSize
        let stepZ = SIMD3<Float>(toCamera.columns.2.x, toCamera.columns.2.y, toCamera.columns.2.z) * voxelSize

        let width = map.width
        let height = map.height
        let fx = map.fx
        let fy = map.fy
        let cx = map.cx
        let cy = map.cy
        let truncation = self.truncation
        let inverseTruncation = 1 / truncation
        let base = b * Self.voxelsPerBlock
        let values = map.values

        values.withUnsafeBufferPointer { depth in
            for z in 0..<Self.side {
                let planeZ = origin + stepZ * Float(z)
                for y in 0..<Self.side {
                    let row = planeZ + stepY * Float(y)
                    for x in 0..<Self.side {
                        let p = row + stepX * Float(x)
                        let voxelZ = -p.z
                        guard voxelZ > 0.1 else { continue }
                        let u = fx * p.x / voxelZ + cx
                        let v = cy - fy * p.y / voxelZ
                        guard u >= 0, v >= 0, u < Float(width), v < Float(height) else { continue }
                        let sample = depth[Int(v) * width + Int(u)]
                        let confidence = sample >> 14
                        guard confidence > 0 else { continue }
                        let d = Float(sample & DepthMap.millimeterMask) * 0.001
                        guard d > 0.1, d <= maxDepth else { continue }
                        let sdf = d - voxelZ
                        guard sdf > -truncation else { continue }
                        let observed = min(1, sdf * inverseTruncation)

                        var w = confidence >= 2 ? Self.fullWeight : Self.fullWeight * 0.25
                        if d > fullWeightDepth {
                            let falloff = fullWeightDepth / d
                            w *= falloff * falloff
                        }
                        w = max(w, 1)

                        let index = base + x + y * 8 + z * 64
                        let oldWeight = Float(weights[index])
                        let oldDistance = Float(distances[index]) / Self.distanceScale
                        let newWeight = oldWeight + w
                        let fused = (oldDistance * oldWeight + observed * w) / newWeight
                        distances[index] = Int16(max(-Self.distanceScale, min(Self.distanceScale,
                                                                              (fused * Self.distanceScale).rounded())))
                        weights[index] = UInt16(min(newWeight, Self.maxWeight))
                    }
                }
            }
        }
    }

    // MARK: - Keys

    @inline(__always)
    static func cell(_ p: SIMD3<Float>, _ inverse: Float) -> SIMD3<Int32> {
        let q = p * inverse
        return SIMD3<Int32>(Int32(clamping: Int(floor(q.x))), Int32(clamping: Int(floor(q.y))),
                            Int32(clamping: Int(floor(q.z))))
    }

    /// Packs block coordinates into one key (21 bits per axis).
    @inline(__always)
    static func key(_ c: SIMD3<Int32>) -> Int64 {
        let x = Int64(c.x) & 0x1F_FFFF
        let y = Int64(c.y) & 0x1F_FFFF
        let z = Int64(c.z) & 0x1F_FFFF
        return (x << 42) | (y << 21) | z
    }
}
