import Foundation
import simd

/// The high-detail mesh: seeds a TSDF volume around ARKit's mesh with that mesh, fuses the depth-frame
/// stream into it, extracts the surface, removes small floating pieces, simplifies flat areas, and
/// copies ARKit's surface types (wall, floor, …) onto it.
enum FusedMeshBuilder {
    struct Output {
        let mesh: CapturedMesh
        /// One line for the processing summary.
        let note: String
        /// Numbers for the processing report (debug packages).
        let stats: ProcessingReport.Fusion
    }

    /// Blocks are capped at about 100 MB of voxels; a larger area falls back to a coarser voxel size.
    static let maxBlocks = 48_000
    /// Depth beyond this distance is not fused at all (the LiDAR's range); farther depth counts less.
    static let maxDepth: Float = 5.0
    /// Surfaces need at least this much observation weight (1/16 units of one close, confident view).
    static let minWeight: Float = 6
    /// Weight of ARKit's mesh in the volume: enough on its own to keep a surface the depth frames barely
    /// saw, while a single close, confident depth frame (16) already outweighs it.
    static let priorWeight: Float = 6
    /// Pieces of the surface smaller than this (m²) are removed as noise.
    static let minComponentArea: Float = 0.01
    static let framesPerBatch = 24

    static func build(scaffold: CapturedMesh, frames: DepthFrameFile, corrections: [simd_float4x4]?,
                      detail: MeshDetail, progress: @escaping @Sendable (Double) -> Void) -> Output? {
        guard let requested = detail.voxelSize, frames.count > 0, !scaffold.isEmpty else { return nil }

        // Allocate around ARKit's mesh; coarser voxels if the area is too large for the memory budget.
        var volume: TSDFVolume?
        var voxel = requested
        var candidates: [Float] = [requested]
        if requested < 0.02 { candidates.append(0.02) }
        if requested < 0.03 { candidates.append(0.03) }
        for candidate in candidates {
            voxel = candidate
            let truncation = max(0.04, 3 * candidate)
            volume = TSDFVolume(around: scaffold, voxelSize: candidate, truncation: truncation,
                                radius: truncation + 2 * candidate, maxBlocks: maxBlocks)
            if volume != nil { break }
        }
        guard let volume else { return nil }

        // ARKit's mesh first, as a weak observation, so its surface survives where depth is thin.
        let cameras = stride(from: 0, to: frames.count, by: max(1, frames.count / 300)).compactMap {
            frames.position($0)
        }
        let sign = normalSign(of: scaffold, cameras: cameras)
        volume.addPrior(from: scaffold, normalSign: sign, weight: priorWeight)
        progress(0.05)

        // Integrate in batches: decode a batch in parallel, then fuse it into all blocks in parallel.
        let frameCount = frames.count
        var start = 0
        while start < frameCount {
            let end = min(start + framesPerBatch, frameCount)
            let first = start
            let decoded = UnsafeMutableBufferPointer<TSDFVolume.Frame?>.allocate(capacity: end - start)
            decoded.initialize(repeating: nil)
            DispatchQueue.concurrentPerform(iterations: end - start) { k in
                let i = first + k
                guard let map = frames.frame(i) else { return }
                var pose = map.transform
                if let corrections, i < corrections.count {
                    pose = corrections[i] * pose
                }
                let position = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
                decoded[k] = TSDFVolume.Frame(map: map, worldToCamera: pose.inverse, position: position)
            }
            let batch = decoded.compactMap { $0 }
            decoded.deinitialize()
            decoded.deallocate()
            volume.integrate(batch, fullWeightDepth: detail.fullWeightDepth, maxDepth: maxDepth)
            start = end
            progress(0.05 + 0.55 * Double(end) / Double(frameCount))
        }

        var surface = SurfaceNets.extract(volume, minWeight: minWeight) { fraction in
            progress(0.6 + 0.1 * fraction)
        }
        guard surface.indices.count >= 300 else { return nil }
        let extracted = surface.indices.count / 3

        removeSmallPieces(&surface)
        guard surface.indices.count >= 300 else { return nil }
        let afterCleanup = surface.indices.count / 3
        matchWinding(&surface, to: scaffold)

        // Simplify: flat areas need far fewer triangles than the voxel grid makes.
        let faceCount = surface.indices.count / 3
        let target = min(faceCount / 2, detail.triangleBudget)
        if target > 0 && target < faceCount {
            let positions = surface.positions
            let normals = surface.normals
            let result = MeshSimplifier.simplify(positions: positions, indices: surface.indices,
                                                 targetFaceCount: target) { fraction in
                progress(0.7 + 0.25 * fraction)
            }
            surface = SurfaceNets.Surface(positions: result.vertexSources.map { positions[$0] },
                                          normals: result.vertexSources.map { normals[$0] },
                                          indices: result.indices)
        }

        let classes = transferClasses(from: scaffold, to: surface)
        progress(0.98)
        let mesh = CapturedMesh.chunked(vertices: surface.positions, normals: surface.normals,
                                        indices: surface.indices, faceClasses: classes, cellSize: 1.0)
        progress(1)

        let size = voxel < 0.015 ? "1 cm" : (voxel < 0.025 ? "2 cm" : "3 cm")
        var note = "Detailed mesh from \(frameCount) depth frames at \(size), with ARKit's mesh filling what they "
            + "barely saw: \(mesh.triangleCount.formatted()) triangles (\(extracted.formatted()) before simplifying)."
        if voxel > requested {
            note += " The scanned area was too large for \(detail.title) detail, so a coarser grid was used."
        }
        let stats = ProcessingReport.Fusion(voxelSize: voxel, truncation: volume.truncation,
                                            blocks: volume.blocks.count, depthFrames: frameCount,
                                            priorNormalSign: sign, extractedTriangles: extracted,
                                            afterCleanupTriangles: afterCleanup, finalTriangles: mesh.triangleCount)
        return Output(mesh: mesh, note: note, stats: stats)
    }

    /// +1 when the mesh's vertex normals point into free space, −1 otherwise: for sampled vertices, does
    /// the normal point toward the nearest camera position? (The cameras moved through the free space.)
    private static func normalSign(of mesh: CapturedMesh, cameras: [SIMD3<Float>]) -> Float {
        let vertexCount = mesh.vertexCount
        guard !cameras.isEmpty, vertexCount > 0, mesh.normals.count == vertexCount else { return 1 }
        let step = max(1, vertexCount / 2000)
        var agree = 0
        var disagree = 0
        var v = 0
        while v < vertexCount {
            let p = mesh.vertices[v]
            var nearest = cameras[0]
            var closest = Float.greatestFiniteMagnitude
            for camera in cameras {
                let d = simd_distance_squared(camera, p)
                if d < closest {
                    closest = d
                    nearest = camera
                }
            }
            let dot = simd_dot(mesh.normals[v], nearest - p)
            if dot > 0 {
                agree += 1
            } else if dot < 0 {
                disagree += 1
            }
            v += step
        }
        return agree >= disagree ? 1 : -1
    }

    // MARK: - Cleanup

    /// Removes connected pieces with less than `minComponentArea` of surface (floating noise).
    private static func removeSmallPieces(_ surface: inout SurfaceNets.Surface) {
        let vertexCount = surface.positions.count
        let indices = surface.indices
        var parent = [Int32](repeating: 0, count: vertexCount)
        for i in 0..<vertexCount { parent[i] = Int32(i) }

        func find(_ x: Int) -> Int {
            var root = x
            while Int(parent[root]) != root { root = Int(parent[root]) }
            var node = x
            while Int(parent[node]) != root {
                let next = Int(parent[node])
                parent[node] = Int32(root)
                node = next
            }
            return root
        }

        let faceCount = indices.count / 3
        for f in 0..<faceCount {
            let a = find(Int(indices[f * 3]))
            let b = find(Int(indices[f * 3 + 1]))
            let c = find(Int(indices[f * 3 + 2]))
            if a != b { parent[b] = Int32(a) }
            let ac = find(c)
            let root = find(a)
            if ac != root { parent[ac] = Int32(root) }
        }

        var area = [Float](repeating: 0, count: vertexCount)
        var faceRoot = [Int32](repeating: 0, count: faceCount)
        for f in 0..<faceCount {
            let pa = surface.positions[Int(indices[f * 3])]
            let pb = surface.positions[Int(indices[f * 3 + 1])]
            let pc = surface.positions[Int(indices[f * 3 + 2])]
            let root = find(Int(indices[f * 3]))
            faceRoot[f] = Int32(root)
            area[root] += 0.5 * simd_length(simd_cross(pb - pa, pc - pa))
        }

        var kept: [UInt32] = []
        kept.reserveCapacity(indices.count)
        for f in 0..<faceCount where area[Int(faceRoot[f])] >= minComponentArea {
            kept.append(indices[f * 3])
            kept.append(indices[f * 3 + 1])
            kept.append(indices[f * 3 + 2])
        }
        guard kept.count < indices.count else { return }

        // Drop vertices no face uses anymore.
        var remap = [Int32](repeating: -1, count: vertexCount)
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        for i in 0..<kept.count {
            let v = Int(kept[i])
            if remap[v] < 0 {
                remap[v] = Int32(positions.count)
                positions.append(surface.positions[v])
                normals.append(surface.normals[v])
            }
            kept[i] = UInt32(remap[v])
        }
        surface = SurfaceNets.Surface(positions: positions, normals: normals, indices: kept)
    }

    /// Faces are made counter-clockwise around normals that point into free space. If ARKit's mesh is
    /// wound the other way, flip ours so both render and export the same.
    private static func matchWinding(_ surface: inout SurfaceNets.Surface, to scaffold: CapturedMesh) {
        guard windingSign(positions: scaffold.vertices, normals: scaffold.normals, indices: scaffold.indices)
                != windingSign(positions: surface.positions, normals: surface.normals, indices: surface.indices)
        else { return }
        var f = 0
        while f + 2 < surface.indices.count {
            surface.indices.swapAt(f + 1, f + 2)
            f += 3
        }
    }

    /// +1 when most faces turn counter-clockwise around their vertex normals, −1 otherwise.
    private static func windingSign(positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) -> Int {
        let faceCount = indices.count / 3
        let step = max(1, faceCount / 5000)
        var agree = 0
        var disagree = 0
        var f = 0
        while f < faceCount {
            let a = Int(indices[f * 3])
            let b = Int(indices[f * 3 + 1])
            let c = Int(indices[f * 3 + 2])
            let cross = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            let normal = normals[a] + normals[b] + normals[c]
            let dot = simd_dot(cross, normal)
            if dot > 0 { agree += 1 } else if dot < 0 { disagree += 1 }
            f += step
        }
        return agree >= disagree ? 1 : -1
    }

    /// Each fused face takes the surface type of the nearest ARKit face (within 10 cm).
    private static func transferClasses(from scaffold: CapturedMesh, to surface: SurfaceNets.Surface) -> [SurfaceType] {
        let scaffoldFaces = scaffold.triangleCount
        var centers: [SIMD3<Float>] = []
        var faceNormals: [SIMD3<Float>] = []
        centers.reserveCapacity(scaffoldFaces)
        faceNormals.reserveCapacity(scaffoldFaces)
        for f in 0..<scaffoldFaces {
            let a = scaffold.vertices[Int(scaffold.indices[f * 3])]
            let b = scaffold.vertices[Int(scaffold.indices[f * 3 + 1])]
            let c = scaffold.vertices[Int(scaffold.indices[f * 3 + 2])]
            centers.append((a + b + c) / 3)
            faceNormals.append(simd_normalize(simd_cross(b - a, c - a)))
        }
        let grid = PointGrid(points: centers, normals: faceNormals, cellSize: 0.1)
        let faceCount = surface.indices.count / 3
        let positions = surface.positions
        let indices = surface.indices
        let scaffoldClasses = scaffold.faceClasses
        let out = UnsafeMutableBufferPointer<SurfaceType>.allocate(capacity: max(faceCount, 1))
        out.initialize(repeating: .none)
        defer { out.deallocate() }
        DispatchQueue.concurrentPerform(iterations: max(1, (faceCount + 4095) / 4096)) { chunk in
            let first = chunk * 4096
            let last = min(first + 4096, faceCount)
            guard first < last else { return }
            for f in first..<last {
                let a = positions[Int(indices[f * 3])]
                let b = positions[Int(indices[f * 3 + 1])]
                let c = positions[Int(indices[f * 3 + 2])]
                let center: SIMD3<Float> = (a + b + c) / 3
                if let match = grid.nearest(to: center, within: 0.1), match.source < scaffoldClasses.count {
                    out[f] = scaffoldClasses[match.source]
                }
            }
        }
        return Array(out.prefix(faceCount))
    }
}
