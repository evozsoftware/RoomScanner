import Foundation
import simd

/// Turns the zero crossing of a TSDFVolume into triangles (naive Surface Nets): one vertex in every voxel
/// cube the surface passes through, at the mean of its edge crossings, and one quad for every voxel edge
/// that crosses the surface, joining the four cubes around that edge. Faces are wound counter-clockwise
/// seen from the free-space side; normals point there too.
enum SurfaceNets {
    struct Surface {
        var positions: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        var indices: [UInt32]
    }

    /// Neighbors whose distances differ by more than this (in truncation units) are a depth jump, not a
    /// surface. A real surface changes by about voxel / truncation per voxel (more where it was only seen
    /// at a steep angle); free space next to the back of an object jumps from +1 to below 0.
    static let maxJump: Float = 1.2

    /// Corner k of a voxel cube is offset by (k & 1, k >> 1 & 1, k >> 2 & 1).
    private static let edges: [(Int, Int)] = {
        var list: [(Int, Int)] = []
        for k in 0..<8 {
            for bit in [1, 2, 4] where k & bit == 0 {
                list.append((k, k | bit))
            }
        }
        return list
    }()

    static func extract(_ volume: TSDFVolume, minWeight: Float,
                        progress: @escaping @Sendable (Double) -> Void) -> Surface {
        let blockCount = volume.blocks.count
        let neighbors = makeNeighborTable(volume)
        defer { neighbors.deallocate() }

        // Pass 1: one vertex per crossed cube. cellVertex holds, per voxel, the vertex of the cube whose
        // lowest corner it is (block-local numbers first, global after the prefix sum).
        let cellVertex = UnsafeMutableBufferPointer<Int32>.allocate(capacity: blockCount * TSDFVolume.voxelsPerBlock)
        cellVertex.initialize(repeating: -1)
        defer { cellVertex.deallocate() }
        let blockPositions = UnsafeMutableBufferPointer<[SIMD3<Float>]>.allocate(capacity: blockCount)
        blockPositions.initialize(repeating: [])
        let blockNormals = UnsafeMutableBufferPointer<[SIMD3<Float>]>.allocate(capacity: blockCount)
        blockNormals.initialize(repeating: [])
        defer {
            blockPositions.deinitialize()
            blockPositions.deallocate()
            blockNormals.deinitialize()
            blockNormals.deallocate()
        }

        let vertexCounter = ProgressCounter(total: blockCount, from: 0, to: 0.5, report: progress)
        DispatchQueue.concurrentPerform(iterations: blockCount) { b in
            defer { vertexCounter.advance() }
            let result = makeVertices(volume, block: b, neighbors: neighbors, minWeight: minWeight,
                                      cellVertex: cellVertex)
            blockPositions[b] = result.positions
            blockNormals[b] = result.normals
        }

        var offsets = [Int](repeating: 0, count: blockCount)
        var total = 0
        for b in 0..<blockCount {
            offsets[b] = total
            total += blockPositions[b].count
        }
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        positions.reserveCapacity(total)
        normals.reserveCapacity(total)
        for b in 0..<blockCount {
            positions.append(contentsOf: blockPositions[b])
            normals.append(contentsOf: blockNormals[b])
            blockPositions[b] = []
            blockNormals[b] = []
        }
        DispatchQueue.concurrentPerform(iterations: blockCount) { b in
            let offset = Int32(offsets[b])
            guard offset > 0 else { return }
            let base = b * TSDFVolume.voxelsPerBlock
            for i in base..<(base + TSDFVolume.voxelsPerBlock) where cellVertex[i] >= 0 {
                cellVertex[i] += offset
            }
        }

        // Pass 2: one quad per crossed voxel edge (owned by the edge's lower voxel).
        let blockFaces = UnsafeMutableBufferPointer<[UInt32]>.allocate(capacity: blockCount)
        blockFaces.initialize(repeating: [])
        defer {
            blockFaces.deinitialize()
            blockFaces.deallocate()
        }
        let faceCounter = ProgressCounter(total: blockCount, from: 0.5, to: 1, report: progress)
        let positionsCopy = positions
        DispatchQueue.concurrentPerform(iterations: blockCount) { b in
            defer { faceCounter.advance() }
            blockFaces[b] = makeFaces(volume, block: b, neighbors: neighbors, minWeight: minWeight,
                                      cellVertex: cellVertex, positions: positionsCopy)
        }
        var indices: [UInt32] = []
        indices.reserveCapacity((0..<blockCount).reduce(0) { $0 + blockFaces[$1].count })
        for b in 0..<blockCount {
            indices.append(contentsOf: blockFaces[b])
        }
        return Surface(positions: positions, normals: normals, indices: indices)
    }

    // MARK: - Neighborhood

    /// For every block, the indices of the 27 blocks around it (itself included), −1 where missing.
    /// Slot (dx + 1) + 3 (dy + 1) + 9 (dz + 1).
    private static func makeNeighborTable(_ volume: TSDFVolume) -> UnsafeMutableBufferPointer<Int32> {
        let count = volume.blocks.count
        let table = UnsafeMutableBufferPointer<Int32>.allocate(capacity: count * 27)
        table.initialize(repeating: -1)
        DispatchQueue.concurrentPerform(iterations: count) { b in
            let c = volume.blocks[b]
            for dz in Int32(-1)...Int32(1) {
                for dy in Int32(-1)...Int32(1) {
                    for dx in Int32(-1)...Int32(1) {
                        let key = TSDFVolume.key(SIMD3<Int32>(c.x &+ dx, c.y &+ dy, c.z &+ dz))
                        let slot = Int(dx + 1) + 3 * Int(dy + 1) + 9 * Int(dz + 1)
                        table[b * 27 + slot] = volume.blockIndex[key] ?? -1
                    }
                }
            }
        }
        return table
    }

    /// Global voxel index of block-local coordinates in −1...8 (reaching into neighbor blocks), or −1.
    @inline(__always)
    private static func voxel(_ neighbors: UnsafeMutableBufferPointer<Int32>, block b: Int,
                              _ x: Int, _ y: Int, _ z: Int) -> Int {
        let ox = x < 0 ? 0 : (x >= 8 ? 2 : 1)
        let oy = y < 0 ? 0 : (y >= 8 ? 2 : 1)
        let oz = z < 0 ? 0 : (z >= 8 ? 2 : 1)
        let n = neighbors[b * 27 + ox + 3 * oy + 9 * oz]
        guard n >= 0 else { return -1 }
        return Int(n) * TSDFVolume.voxelsPerBlock + (x & 7) + (y & 7) * 8 + (z & 7) * 64
    }

    // MARK: - Passes

    private static func makeVertices(_ volume: TSDFVolume, block b: Int, neighbors: UnsafeMutableBufferPointer<Int32>,
                                     minWeight: Float, cellVertex: UnsafeMutableBufferPointer<Int32>)
        -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>]) {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        let origin = SIMD3<Float>(volume.blocks[b]) * Float(TSDFVolume.side)
        let voxelSize = volume.voxelSize
        let base = b * TSDFVolume.voxelsPerBlock
        var d = [Float](repeating: 0, count: 8)

        for z in 0..<8 {
            for y in 0..<8 {
                cells: for x in 0..<8 {
                    for k in 0..<8 {
                        let v = voxel(neighbors, block: b, x + (k & 1), y + (k >> 1 & 1), z + (k >> 2 & 1))
                        guard v >= 0, Float(volume.weights[v]) >= minWeight else { continue cells }
                        d[k] = Float(volume.distances[v]) / TSDFVolume.distanceScale
                    }
                    var inside = 0
                    for k in 0..<8 where d[k] < 0 {
                        inside += 1
                    }
                    guard inside > 0, inside < 8 else { continue }

                    var sum = SIMD3<Float>.zero
                    var crossings: Float = 0
                    for (a, c) in edges {
                        let da = d[a]
                        let dc = d[c]
                        guard (da < 0) != (dc < 0) else { continue }
                        guard abs(da - dc) <= maxJump else { continue cells }
                        let t = da / (da - dc)
                        let pa = SIMD3<Float>(Float(a & 1), Float(a >> 1 & 1), Float(a >> 2 & 1))
                        let pc = SIMD3<Float>(Float(c & 1), Float(c >> 1 & 1), Float(c >> 2 & 1))
                        sum += pa + (pc - pa) * t
                        crossings += 1
                    }
                    guard crossings > 0 else { continue }
                    let local = sum / crossings
                    let cell = SIMD3<Float>(Float(x) + 0.5, Float(y) + 0.5, Float(z) + 0.5)
                    let voxelCoordinate: SIMD3<Float> = origin + cell
                    let position: SIMD3<Float> = (voxelCoordinate + local) * voxelSize

                    let gx = (d[1] + d[3] + d[5] + d[7]) - (d[0] + d[2] + d[4] + d[6])
                    let gy = (d[2] + d[3] + d[6] + d[7]) - (d[0] + d[1] + d[4] + d[5])
                    let gz = (d[4] + d[5] + d[6] + d[7]) - (d[0] + d[1] + d[2] + d[3])
                    let gradient = SIMD3<Float>(gx, gy, gz)
                    let length = simd_length(gradient)
                    let normal = length > 1e-12 ? gradient / length : SIMD3<Float>(0, 1, 0)

                    cellVertex[base + x + y * 8 + z * 64] = Int32(positions.count)
                    positions.append(position)
                    normals.append(normal)
                }
            }
        }
        return (positions, normals)
    }

    private static func makeFaces(_ volume: TSDFVolume, block b: Int, neighbors: UnsafeMutableBufferPointer<Int32>,
                                  minWeight: Float, cellVertex: UnsafeMutableBufferPointer<Int32>,
                                  positions: [SIMD3<Float>]) -> [UInt32] {
        var faces: [UInt32] = []
        for z in 0..<8 {
            for y in 0..<8 {
                for x in 0..<8 {
                    let v0 = voxel(neighbors, block: b, x, y, z)
                    guard v0 >= 0, Float(volume.weights[v0]) >= minWeight else { continue }
                    let d0 = Float(volume.distances[v0]) / TSDFVolume.distanceScale
                    for axis in 0..<3 {
                        // (a, b, c) cyclic: the quad around an edge along a lies in the b–c plane.
                        let ea = unit(axis)
                        let eb = unit((axis + 1) % 3)
                        let ec = unit((axis + 2) % 3)
                        let v1 = voxel(neighbors, block: b, x + ea.0, y + ea.1, z + ea.2)
                        guard v1 >= 0, Float(volume.weights[v1]) >= minWeight else { continue }
                        let d1 = Float(volume.distances[v1]) / TSDFVolume.distanceScale
                        guard (d0 < 0) != (d1 < 0), abs(d0 - d1) <= maxJump else { continue }

                        let c0 = voxel(neighbors, block: b, x, y, z)
                        let c1 = voxel(neighbors, block: b, x - eb.0, y - eb.1, z - eb.2)
                        let c2 = voxel(neighbors, block: b, x - eb.0 - ec.0, y - eb.1 - ec.1, z - eb.2 - ec.2)
                        let c3 = voxel(neighbors, block: b, x - ec.0, y - ec.1, z - ec.2)
                        guard c0 >= 0, c1 >= 0, c2 >= 0, c3 >= 0 else { continue }
                        let q0 = cellVertex[c0]
                        let q1 = cellVertex[c1]
                        let q2 = cellVertex[c2]
                        let q3 = cellVertex[c3]
                        guard q0 >= 0, q1 >= 0, q2 >= 0, q3 >= 0 else { continue }

                        // Counter-clockwise around +a; the surface faces +a when the lower voxel is inside.
                        let quad: (UInt32, UInt32, UInt32, UInt32) = d0 < 0
                            ? (UInt32(q0), UInt32(q1), UInt32(q2), UInt32(q3))
                            : (UInt32(q0), UInt32(q3), UInt32(q2), UInt32(q1))
                        let p0 = positions[Int(quad.0)]
                        let p1 = positions[Int(quad.1)]
                        let p2 = positions[Int(quad.2)]
                        let p3 = positions[Int(quad.3)]
                        if simd_distance_squared(p0, p2) <= simd_distance_squared(p1, p3) {
                            faces.append(contentsOf: [quad.0, quad.1, quad.2, quad.0, quad.2, quad.3])
                        } else {
                            faces.append(contentsOf: [quad.0, quad.1, quad.3, quad.1, quad.2, quad.3])
                        }
                    }
                }
            }
        }
        return faces
    }

    @inline(__always)
    private static func unit(_ axis: Int) -> (Int, Int, Int) {
        switch axis {
        case 0: return (1, 0, 0)
        case 1: return (0, 1, 0)
        default: return (0, 0, 1)
        }
    }
}
