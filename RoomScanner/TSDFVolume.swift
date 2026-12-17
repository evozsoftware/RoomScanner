import Foundation
import simd

/// A truncated signed distance field (TSDF) in sparse blocks of 8×8×8 voxels, the core of the
/// high-detail mesh. Blocks exist only in a band around ARKit's mesh, which bounds memory and keeps
/// stray depth pixels floating in the air out of the model.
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

    /// Allocates the blocks within `radius` of the mesh's vertices and face centers. Nil when that
    /// takes more than `maxBlocks` blocks (the caller can try a coarser voxel size).
    init?(around mesh: CapturedMesh, voxelSize: Float, truncation: Float, radius: Float, maxBlocks: Int) {
        let blockSize = voxelSize * Float(TSDFVolume.side)
        let inverse = 1 / blockSize
        var keys = Set<Int64>()
        var list: [SIMD3<Int32>] = []

        func cover(_ p: SIMD3<Float>) -> Bool {
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { return true }
            let lo = TSDFVolume.cell(p - SIMD3<Float>(repeating: radius), inverse)
            let hi = TSDFVolume.cell(p + SIMD3<Float>(repeating: radius), inverse)
            for z in lo.z...hi.z {
                for y in lo.y...hi.y {
                    for x in lo.x...hi.x {
                        let c = SIMD3<Int32>(x, y, z)
                        if keys.insert(TSDFVolume.key(c)).inserted {
                            list.append(c)
                            if list.count > maxBlocks { return false }
                        }
                    }
                }
            }
            return true
        }

        for v in mesh.vertices {
            if !cover(v) { return nil }
        }
        let indices = mesh.indices
        var f = 0
        while f + 2 < indices.count {
            let a = mesh.vertices[Int(indices[f])]
            let b = mesh.vertices[Int(indices[f + 1])]
            let c = mesh.vertices[Int(indices[f + 2])]
            if !cover((a + b + c) / 3) { return nil }
            f += 3
        }
        guard !list.isEmpty else { return nil }

        var index: [Int64: Int32] = [:]
        index.reserveCapacity(list.count)
        for (i, c) in list.enumerated() {
            index[TSDFVolume.key(c)] = Int32(i)
        }
        let voxelCount = list.count * TSDFVolume.voxelsPerBlock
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
