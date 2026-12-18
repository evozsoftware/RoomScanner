import Foundation
import simd

/// The high-detail mesh: seeds a TSDF volume around ARKit's mesh (and around what several depth frames
/// saw that ARKit's mesh lacks) with that mesh, fuses the depth-frame stream into it, extracts the
/// surface, removes small floating pieces, closes small holes, simplifies flat areas, and copies ARKit's
/// surface types (wall, floor, …) onto it.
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
    /// Depth frames vote for these cells (m) where they saw surface with high confidence.
    static let supportCell: Float = 0.04
    /// A cell needs high-confidence depth from this many frames before it gets voxels of its own.
    static let minSupportFrames = 3
    /// At most this share of `maxBlocks` goes to surface only the depth frames saw.
    static let maxDepthBlockShare = 4
    /// A face counts as seen from the front when some camera position lies at least this far in front of
    /// its plane (m); others are inside-out and removed (see `removeBackFacing`).
    static let backFacingMargin: Float = 0.02
    /// Rounds of averaging face normals through their vertices (about one voxel each) for the same test:
    /// the ridges of an inside-out sheet tilt single faces toward the room, but not their surroundings.
    static let backFacingSmoothing = 3
    /// The averaged normal (a sum of three unit vectors) only counts where the normals around agree this
    /// much: on thin things like cords they cancel out, and the face's own normal decides alone.
    static let minSmoothedLength: Float = 1

    /// `corrections`: one per depth frame (nil = leave the frame out), or nil for none.
    static func build(scaffold: CapturedMesh, frames: DepthFrameFile, corrections: [simd_float4x4?]?,
                      detail: MeshDetail, progress: @escaping @Sendable (Double) -> Void) -> Output? {
        guard let requested = detail.voxelSize, frames.count > 0, !scaffold.isEmpty else { return nil }

        // Where several depth frames saw surface with high confidence (ARKit's mesh often misses thin
        // parts such as chair legs; without voxels there they could never appear).
        let seen = depthSupport(frames: frames, corrections: corrections)
        progress(0.03)

        // Allocate around ARKit's mesh and around what only the depth frames saw; coarser voxels if the
        // area is too large for the memory budget.
        var volume: TSDFVolume?
        var voxel = requested
        var depthBlocks = 0
        var candidates: [Float] = [requested]
        if requested < 0.02 { candidates.append(0.02) }
        if requested < 0.03 { candidates.append(0.03) }
        for candidate in candidates {
            voxel = candidate
            let truncation = max(0.04, 3 * candidate)
            let radius = truncation + 2 * candidate
            guard var list = TSDFVolume.BlockList.around(scaffold, voxelSize: candidate, radius: radius,
                                                         maxBlocks: maxBlocks)
            else { continue }
            let arkitBlocks = list.count
            let limit = min(maxBlocks, arkitBlocks + maxBlocks / maxDepthBlockShare)
            // Only cells outside ARKit's band add blocks; most-seen first, until the limit.
            let fresh = seen.filter { !list.contains($0.center) }
            for cell in fresh {
                if !list.cover(cell.center, radius: radius, limit: limit) { break }
            }
            depthBlocks = list.count - arkitBlocks
            volume = TSDFVolume(blocks: list.blocks, voxelSize: candidate, truncation: truncation)
            break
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
        var usedFrames = 0
        var cameraPositions: [SIMD3<Float>] = []
        cameraPositions.reserveCapacity(frameCount)
        var start = 0
        while start < frameCount {
            let end = min(start + framesPerBatch, frameCount)
            let first = start
            let decoded = UnsafeMutableBufferPointer<TSDFVolume.Frame?>.allocate(capacity: end - start)
            decoded.initialize(repeating: nil)
            DispatchQueue.concurrentPerform(iterations: end - start) { k in
                let i = first + k
                guard let map = frames.frame(i), let pose = correctedPose(of: map, frame: i, corrections) else { return }
                let position = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
                decoded[k] = TSDFVolume.Frame(map: map, worldToCamera: pose.inverse, position: position)
            }
            let batch = decoded.compactMap { $0 }
            usedFrames += batch.count
            cameraPositions.append(contentsOf: batch.map { $0.position })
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

        // Inside-out sheets behind the walls (left by frames that saw a wall in different places) face
        // away from every camera; nothing real does.
        let backFacing = removeBackFacing(&surface, cameras: cameraPositions)
        removeSmallPieces(&surface)
        guard surface.indices.count >= 300 else { return nil }
        let afterCleanup = surface.indices.count / 3
        // Small holes (spots no depth frame saw well enough) get closed; the scan's outer edge stays open.
        let filled = HoleFiller.fill(positions: surface.positions, indices: &surface.indices)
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
        let framesText = usedFrames < frameCount ? "\(usedFrames) of \(frameCount)" : "\(frameCount)"
        var note = "Detailed mesh from \(framesText) depth frames at \(size), with ARKit's mesh filling what they "
            + "barely saw: \(mesh.triangleCount.formatted()) triangles (\(extracted.formatted()) before simplifying)."
        if filled.holes > 0 {
            note += " Closed \(filled.holes.formatted()) small holes."
        }
        if backFacing.area >= 0.1 {
            let shown = String(format: "%.1f", Double(backFacing.area))
            note += " Removed \(shown) m² of ghost surface behind the walls (left by tracking drift)."
        }
        if voxel > requested {
            note += " The scanned area was too large for \(detail.title) detail, so a coarser grid was used."
        }
        let stats = ProcessingReport.Fusion(voxelSize: voxel, truncation: volume.truncation,
                                            blocks: volume.blocks.count, depthFrames: usedFrames,
                                            priorNormalSign: sign, extractedTriangles: extracted,
                                            afterCleanupTriangles: afterCleanup, finalTriangles: mesh.triangleCount,
                                            depthBlocks: depthBlocks, supportCells: seen.count,
                                            filledHoles: filled.holes, filledArea: filled.area,
                                            backFacingTriangles: backFacing.triangles,
                                            backFacingArea: backFacing.area)
        return Output(mesh: mesh, note: note, stats: stats)
    }

    // MARK: - Depth support

    struct SupportCell {
        let center: SIMD3<Float>
        let frames: Int
    }

    /// Centers of the `supportCell` cells where at least `minSupportFrames` depth frames saw surface with
    /// high confidence, most-seen first.
    private static func depthSupport(frames: DepthFrameFile, corrections: [simd_float4x4?]?) -> [SupportCell] {
        let count = frames.count
        guard count > 0 else { return [] }
        let perFrame = UnsafeMutableBufferPointer<[Int64]>.allocate(capacity: count)
        perFrame.initialize(repeating: [])
        defer {
            _ = perFrame.deinitialize()
            perFrame.deallocate()
        }
        DispatchQueue.concurrentPerform(iterations: count) { i in
            guard let map = frames.frame(i), let pose = correctedPose(of: map, frame: i, corrections) else { return }
            perFrame[i] = supportKeys(of: map, pose: pose)
        }
        var votes: [Int64: Int32] = [:]
        for i in 0..<count {
            for key in perFrame[i] {
                votes[key, default: 0] += 1
            }
        }
        var cells: [SupportCell] = []
        for (key, frameCount) in votes where Int(frameCount) >= minSupportFrames {
            let c = cellCoordinates(key)
            let corner = SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
            let center: SIMD3<Float> = (corner + 0.5) * supportCell
            cells.append(SupportCell(center: center, frames: Int(frameCount)))
        }
        cells.sort { $0.frames > $1.frames }
        return cells
    }

    /// The frame's camera-to-world after alignment; nil when alignment left the frame out.
    private static func correctedPose(of map: DepthMap, frame i: Int, _ corrections: [simd_float4x4?]?) -> simd_float4x4? {
        guard let corrections, i < corrections.count else { return map.transform }
        guard let correction = corrections[i] else { return nil }
        return correction * map.transform
    }

    /// The cells (keys) that one frame's high-confidence depth falls in, every second pixel.
    private static func supportKeys(of map: DepthMap, pose: simd_float4x4) -> [Int64] {
        var keys = Set<Int64>()
        let inverseCell = 1 / supportCell
        let width = map.width
        let height = map.height
        let fx = map.fx
        let fy = map.fy
        let cx = map.cx
        let cy = map.cy
        guard width > 0, height > 0, fx > 0, fy > 0, map.values.count >= width * height else { return [] }
        map.values.withUnsafeBufferPointer { values in
            for y in stride(from: 0, to: height, by: 2) {
                let v = Float(y) + 0.5
                for x in stride(from: 0, to: width, by: 2) {
                    let sample = values[y * width + x]
                    guard sample >> 14 >= 2 else { continue }
                    let d = Float(sample & DepthMap.millimeterMask) * 0.001
                    guard d > 0.1, d <= maxDepth else { continue }
                    let u = Float(x) + 0.5
                    let cameraX: Float = (u - cx) * d / fx
                    let cameraY: Float = (cy - v) * d / fy
                    let world = pose * SIMD4<Float>(cameraX, cameraY, -d, 1)
                    let p = SIMD3<Float>(world.x, world.y, world.z)
                    guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
                    keys.insert(TSDFVolume.key(TSDFVolume.cell(p, inverseCell)))
                }
            }
        }
        return Array(keys)
    }

    /// Inverse of `TSDFVolume.key` (21 bits per axis, two's complement).
    private static func cellCoordinates(_ key: Int64) -> SIMD3<Int32> {
        func axis(_ shift: Int) -> Int32 {
            var value = (key >> Int64(shift)) & 0x1F_FFFF
            if value >= 0x10_0000 {
                value -= 0x20_0000
            }
            return Int32(value)
        }
        return SIMD3<Int32>(axis(42), axis(21), axis(0))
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

        keepFaces(&surface) { area[Int(faceRoot[$0])] >= minComponentArea }
    }

    /// Removes faces whose free side points away from every camera position and returns how many there
    /// were and their area (m²). No depth frame can have seen such a face from the front. Fusion makes them
    /// where frames disagree about where a wall is: the few that saw it farther back (tracking drift) mark
    /// the space just behind the others' truncation band as free, and the zero crossing there is an
    /// inside-out sheet a few centimeters behind the wall. Seen from outside the room it stands in front of
    /// the walls (they are drawn front faces only) like a ghost wall, and no photo can color it. A face goes
    /// when its own normal or the normal averaged over the surface around it faces away from every camera.
    /// Call it on the extracted surface, before anything changes its winding.
    private static func removeBackFacing(_ surface: inout SurfaceNets.Surface, cameras: [SIMD3<Float>])
        -> (triangles: Int, area: Float) {
        let faceCount = surface.indices.count / 3
        let vertexCount = surface.positions.count
        guard faceCount > 0, !cameras.isEmpty else { return (0, 0) }
        let positions = surface.positions
        let normals = surface.normals
        let indices = surface.indices

        // Each face's normal from its winding (Surface Nets winds faces counter-clockwise seen from the free
        // side), as long as twice its area: the input of the averaging, so slivers weigh little.
        var faceNormals = [SIMD3<Float>](repeating: .zero, count: faceCount)
        for f in 0..<faceCount {
            let pa = positions[Int(indices[f * 3])]
            let edge1: SIMD3<Float> = positions[Int(indices[f * 3 + 1])] - pa
            let edge2: SIMD3<Float> = positions[Int(indices[f * 3 + 2])] - pa
            faceNormals[f] = simd_cross(edge1, edge2)
        }

        // Averaged over the surface around: faces → vertices (unit length) → faces, a few rounds.
        var smoothed = faceNormals
        var vertexNormals = [SIMD3<Float>](repeating: .zero, count: vertexCount)
        for _ in 0..<backFacingSmoothing {
            for v in 0..<vertexCount {
                vertexNormals[v] = .zero
            }
            for f in 0..<faceCount {
                let value = smoothed[f]
                vertexNormals[Int(indices[f * 3])] += value
                vertexNormals[Int(indices[f * 3 + 1])] += value
                vertexNormals[Int(indices[f * 3 + 2])] += value
            }
            for v in 0..<vertexCount {
                let length = simd_length(vertexNormals[v])
                vertexNormals[v] = length > 1e-12 ? vertexNormals[v] / length : .zero
            }
            for f in 0..<faceCount {
                let pair: SIMD3<Float> = vertexNormals[Int(indices[f * 3])] + vertexNormals[Int(indices[f * 3 + 1])]
                smoothed[f] = pair + vertexNormals[Int(indices[f * 3 + 2])]
            }
        }

        let extremes = extremeCameras(cameras)
        let margin = backFacingMargin
        let minSmoothed = minSmoothedLength
        let areaNormals = faceNormals
        let averagedNormals = smoothed
        /// Whether no camera lies in front of the plane through `center` with unit normal `n`. One of the
        /// extreme cameras nearly always settles it; all cameras decide when none does.
        func facesAway(_ n: SIMD3<Float>, _ center: SIMD3<Float>) -> Bool {
            let level = simd_dot(n, center) + margin
            if extremes.contains(where: { simd_dot(n, $0) > level }) { return false }
            return !cameras.contains(where: { simd_dot(n, $0) > level })
        }
        let keep = UnsafeMutableBufferPointer<Bool>.allocate(capacity: faceCount)
        keep.initialize(repeating: true)
        defer { keep.deallocate() }
        let chunkSize = 8192
        DispatchQueue.concurrentPerform(iterations: (faceCount + chunkSize - 1) / chunkSize) { chunk in
            let first = chunk * chunkSize
            let last = min(first + chunkSize, faceCount)
            for f in first..<last {
                let a = Int(indices[f * 3])
                let b = Int(indices[f * 3 + 1])
                let c = Int(indices[f * 3 + 2])
                let sum: SIMD3<Float> = positions[a] + positions[b]
                let center: SIMD3<Float> = (sum + positions[c]) / 3
                // Its own free side: the winding and the vertex normals (the volume's gradient) must agree,
                // so neither a tilted sliver nor a stray gradient removes a real face.
                let own = areaNormals[f]
                let ownLength = simd_length(own)
                let pair: SIMD3<Float> = normals[a] + normals[b]
                let gradient: SIMD3<Float> = pair + normals[c]
                let gradientLength = simd_length(gradient)
                if ownLength > 1e-12, gradientLength > 1e-6, facesAway(own / ownLength, center),
                   facesAway(gradient / gradientLength, center) {
                    keep[f] = false
                    continue
                }
                let averaged = averagedNormals[f]
                let averagedLength = simd_length(averaged)
                if averagedLength >= minSmoothed && facesAway(averaged / averagedLength, center) {
                    keep[f] = false
                }
            }
        }
        var removed = 0
        var area: Float = 0
        for f in 0..<faceCount where !keep[f] {
            area += 0.5 * simd_length(areaNormals[f])
            removed += 1
        }
        guard removed > 0 else { return (0, 0) }
        keepFaces(&surface) { keep[$0] }
        return (removed, area)
    }

    /// The cameras farthest out in 512 directions spread evenly over the sphere: if any camera lies in
    /// front of a face's plane, one of these nearly always does.
    private static func extremeCameras(_ cameras: [SIMD3<Float>]) -> [SIMD3<Float>] {
        guard !cameras.isEmpty else { return [] }
        let directions = 512
        let golden = Float.pi * (3 - Float(5).squareRoot())
        var chosen = Set<Int>()
        for i in 0..<directions {
            let y = 1 - (2 * Float(i) + 1) / Float(directions)
            let radius = max(0, 1 - y * y).squareRoot()
            let angle = golden * Float(i)
            let direction = SIMD3<Float>(radius * cos(angle), y, radius * sin(angle))
            var best = 0
            var bestValue = -Float.greatestFiniteMagnitude
            for k in 0..<cameras.count {
                let value = simd_dot(direction, cameras[k])
                if value > bestValue {
                    bestValue = value
                    best = k
                }
            }
            chosen.insert(best)
        }
        return chosen.sorted().map { cameras[$0] }
    }

    /// Keeps the faces `keep` says yes to and drops the vertices no face uses anymore.
    private static func keepFaces(_ surface: inout SurfaceNets.Surface, where keep: (Int) -> Bool) {
        let indices = surface.indices
        let faceCount = indices.count / 3
        var kept: [UInt32] = []
        kept.reserveCapacity(indices.count)
        for f in 0..<faceCount where keep(f) {
            kept.append(indices[f * 3])
            kept.append(indices[f * 3 + 1])
            kept.append(indices[f * 3 + 2])
        }
        guard kept.count < indices.count else { return }

        var remap = [Int32](repeating: -1, count: surface.positions.count)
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
