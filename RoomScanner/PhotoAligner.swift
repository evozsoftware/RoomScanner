import Foundation
import simd

/// Lines the photos up with each other by what they show, after `PoseRefiner` matched each one to the mesh
/// by its depth.
///
/// Depth matching leaves a photo up to a few centimeters or about a degree off (LiDAR depth is coarse, and
/// a plain wall gives little grip along itself). Neighboring photos then put an edge (a door frame, a cable
/// channel, the skirting) a few centimeters apart, and the texture shows teeth where it switches photos.
///
/// Photometric alignment after Zhou & Koltun, "Color Map Optimization for 3D Reconstruction with Consumer
/// Depth Cameras" (2014):
/// 1. Every photo as a small gray pyramid (640 px on the longer side, 320, 160).
/// 2. Points on the model's surface, about one per 1.5 × 1.5 cm, with the photos that see them (inside the
///    photo, facing it, agreeing with its depth map, not next to an object's outline). Only points on
///    detail are kept (the gray level changes around them in their best photo): a plain wall can't tell a
///    photo where it belongs.
/// 3. Coarse to fine, a few rounds per level: every point's gray value is the mean of what the photos show
///    there, each photo's exposure evened out by a gain. Every photo then turns and shifts (one damped
///    Gauss-Newton step on its six degrees of freedom) so that it agrees better with the other photos' mean
///    at its points, and its gain is updated. Differences are weighed robustly (Huber), a pull toward the
///    depth-aligned pose keeps a photo with little detail in place, and a photo counts at most one point
///    per pixel of the level.
/// 4. A photo that would move implausibly far, or that agrees worse with the others afterward, keeps its
///    depth-aligned pose.
/// 5. Bending: a pose moves a photo only as a whole, and what is left differs across the photo (a door frame
///    or a cable channel stands out of the model's flat wall and every photo sees it from another side;
///    lenses bend lines a little toward the corners). So every photo also gets a grid of small offsets
///    (`PhotoWarp`, 20 × 16 points over the photo, bilinear in between), fitted the same way with the poses
///    fixed, pulled toward no offset and toward smooth changes between neighbors. A photo whose grid would
///    move too far, or that agrees worse afterward, stays unbent. As in the paper, this lines up what the
///    rigid poses can't.
///
/// The depth camera of every keyframe moves with its photo (`Keyframe.corrected(by:)`); the warp only moves
/// where the photo is sampled (`KeyframeSet.project`).
enum PhotoAligner {
    /// Longer side of the working photos (level 0); every further level halves it.
    static let workingSize = 640
    static let levelCount = 3
    /// Rounds per level, coarsest level first.
    static let rounds = [8, 6, 5]
    /// Distance between the surface points (meters).
    static let spacing: Float = 0.015
    static let minFacing: Float = 0.3
    /// Depth-map pixels around a point checked for an object's outline.
    static let edgeRadius = 3
    static let maxViewsPerPoint = 12
    /// A point needs this many photos: one photo's value is compared with the mean of at least two others.
    static let minViewsPerPoint = 3
    /// Gray levels per pixel (level 1) by which a point's best photo must change around it to count as
    /// detail.
    static let minGradient: Float = 4
    /// Level pixels kept clear of a photo's border.
    static let margin: Float = 3
    /// Differences beyond this (gray levels) get less weight (Huber) …
    static let huber: Float = 15
    /// … and this is the difference expected between aligned photos, which weighs the photos against the
    /// pull toward the depth-aligned pose.
    static let intensityNoise: Float = 15
    /// How far the depth-aligned pose is trusted (the pull toward it).
    static let poseShiftSigma: Float = 0.04
    static let poseAngleSigma: Float = 1 * .pi / 180
    /// Levenberg-Marquardt damping of every step.
    static let damping = 0.1
    /// A photo moves at most this much per round …
    static let maxStepShift: Float = 0.02
    static let maxStepAngle: Float = 0.4 * .pi / 180
    /// … and in all; a photo that would move more keeps its depth-aligned pose.
    static let maxShift: Float = 0.10
    static let maxAngle: Float = 2.5 * .pi / 180
    /// A photo moves only with at least this many points on detail at the level.
    static let minObservations = 200
    /// More point-photo pairs than this are thinned out (time and memory on very large scans).
    static let maxObservations = 3_000_000
    static let minGain: Float = 0.5
    static let maxGain: Float = 2
    /// A photo whose difference to the others grows by more than this (gray levels) is put back.
    static let worseTolerance: Float = 0.25
    /// Faces per block when sampling the surface.
    static let blockFaces = 4096
    /// Warp grid points across and down every photo (on the working image) …
    static let warpColumns = 20
    static let warpRows = 16
    static let warpCount = warpColumns * warpRows
    /// … fitted in these rounds at these levels, after the poses.
    static let warpRounds = [4, 4]
    static let warpLevels = [1, 0]
    /// How far grid points are expected to move, and to differ from their neighbors (working-image pixels).
    static let warpSigma: Float = 4
    static let warpSmoothness: Float = 1.5
    /// A grid point moves at most this much per round (working-image pixels) …
    static let maxWarpStep: Float = 2
    /// … and in all; a photo whose grid would move more stays unbent.
    static let maxWarp: Float = 12

    struct Result: Sendable {
        /// The keyframes at their new poses (same order, sharing the depth maps).
        let views: KeyframeSet
        /// Per keyframe: how far photo alignment moved and turned its camera (meters, radians).
        let shifts: [Float]
        let angles: [Float]
        /// Photos that moved, and photos put back (too far, or a worse fit).
        let moved: Int
        let reverted: Int
        /// Surface points on detail and their photo observations.
        let points: Int
        let observations: Int
        /// Root mean square difference (gray levels, 0–255) between each photo and the other photos' mean at
        /// its points: before, after the poses alone, and at the end (poses and warps).
        let errorBefore: Float
        let errorRigid: Float
        let errorAfter: Float
        /// Per keyframe: its warp grid (full-resolution pixels), nil for a photo that stays unbent.
        let warps: [PhotoWarp?]
        /// Photos with a warp, and photos whose warp was dropped (it would move too far, or fit worse).
        let warped: Int
        let unbent: Int

        /// Median and largest over the warped photos of their largest offset (full-resolution pixels).
        var medianWarp: Float { Self.median(warps.compactMap { $0?.largestOffset }) }
        var largestWarp: Float { warps.compactMap { $0?.largestOffset }.max() ?? 0 }

        /// Median over the photos that moved (meters, radians).
        var medianShift: Float { Self.median(shifts.filter { $0 > 0 }) }
        var medianAngle: Float { Self.median(zip(shifts, angles).filter { $0.0 > 0 }.map { $0.1 }) }

        private static func median(_ values: [Float]) -> Float {
            guard !values.isEmpty else { return 0 }
            return values.sorted()[values.count / 2]
        }
    }

    /// Nil when there is nothing to align (too few photos, no photo that could be read, no surface point
    /// that three photos see on detail).
    static func align(_ mesh: CapturedMesh, views: KeyframeSet,
                      progress: @escaping @Sendable (Double) -> Void) -> Result? {
        let viewCount = views.count
        guard viewCount >= minViewsPerPoint, mesh.triangleCount > 0, mesh.normals.count == mesh.vertexCount
        else { return nil }

        let pyramids = loadPyramids(views) { progress(0.3 * $0) }
        guard pyramids.filter({ $0 != nil }).count >= minViewsPerPoint,
              let samples = samplePoints(mesh, views: views, pyramids: pyramids, progress: { progress(0.3 + 0.15 * $0) })
        else { return nil }

        let solver = Solver(samples: samples, keyframes: views.keyframes, pyramids: pyramids)

        // Exposure first, so the starting difference is a fair one.
        solver.select(level: 0)
        for _ in 0..<3 {
            solver.measure(level: 0)
            solver.updateGains(solver.statistics())
        }
        solver.measure(level: 0)
        let before = solver.statistics()

        let totalRounds = rounds.reduce(0, +)
        var done = 0
        for (index, roundCount) in rounds.enumerated() {
            let level = levelCount - 1 - index
            solver.select(level: level)
            for _ in 0..<roundCount {
                solver.measure(level: level)
                let steps = solver.steps(level: level)
                var largestShift: Float = 0
                var largestAngle: Float = 0
                for k in 0..<viewCount {
                    guard let step = steps[k] else { continue }
                    solver.poses[k] = step.pose
                    solver.gains[k] = step.gain
                    largestShift = max(largestShift, step.shift)
                    largestAngle = max(largestAngle, step.angle)
                }
                solver.normalizeGains()
                done += 1
                progress(0.45 + 0.35 * Double(done) / Double(totalRounds))
                // Settled: nothing moves by more than a third of a millimeter or 0.005°.
                if largestShift < 0.0003 && largestAngle < 0.0001 { break }
            }
        }

        // Put back photos that moved too far or now fit worse.
        solver.select(level: 0)
        solver.measure(level: 0)
        let after = solver.statistics()
        var reverted = 0
        for k in 0..<viewCount {
            let motion = solver.motion(of: k)
            guard motion.shift > 0 || motion.angle > 0 else { continue }
            var worse = false
            if let b = before[k].rms, let a = after[k].rms {
                worse = a > b + worseTolerance
            }
            if motion.shift > maxShift || motion.angle > maxAngle || worse {
                solver.poses[k] = solver.icp[k]
                reverted += 1
            }
        }
        var last = after
        if reverted > 0 {
            solver.select(level: 0)
            solver.measure(level: 0)
            last = solver.statistics()
        }

        // Bend: a grid of offsets per photo takes up what the poses can't (rounds per level, coarser first).
        let rigid = last
        let totalWarpRounds = warpRounds.reduce(0, +)
        var warpDone = 0
        for (index, roundCount) in warpRounds.enumerated() {
            let level = min(warpLevels[index], levelCount - 1)
            solver.select(level: level)
            for _ in 0..<roundCount {
                solver.measure(level: level)
                let steps = solver.warpSteps(level: level)
                var largestStep: Float = 0
                for k in 0..<viewCount {
                    guard let step = steps[k] else { continue }
                    solver.setWarp(k, step.offsets)
                    solver.gains[k] = step.gain
                    largestStep = max(largestStep, step.largest)
                }
                solver.normalizeGains()
                warpDone += 1
                progress(0.8 + 0.18 * Double(warpDone) / Double(totalWarpRounds))
                // Settled: no grid point moves by more than a twentieth of a pixel.
                if largestStep < 0.05 { break }
            }
        }
        solver.select(level: 0)
        solver.measure(level: 0)
        let bent = solver.statistics()
        var unbent = 0
        for k in 0..<viewCount {
            let largest = solver.largestWarp(k)
            guard largest > 0 else { continue }
            var worse = false
            if let b = rigid[k].rms, let a = bent[k].rms {
                worse = a > b + worseTolerance
            }
            if largest > maxWarp || worse {
                solver.clearWarp(k)
                unbent += 1
            }
        }
        last = bent
        if unbent > 0 {
            solver.select(level: 0)
            solver.measure(level: 0)
            last = solver.statistics()
        }

        var warps = [PhotoWarp?](repeating: nil, count: viewCount)
        var warped = 0
        for k in 0..<viewCount {
            guard let pyramid = pyramids[k], solver.largestWarp(k) > 0 else { continue }
            warps[k] = solver.photoWarp(k, pyramid: pyramid)
            warped += 1
        }

        var keyframes = views.keyframes
        var shifts = [Float](repeating: 0, count: viewCount)
        var angles = [Float](repeating: 0, count: viewCount)
        var moved = 0
        for k in 0..<viewCount {
            let motion = solver.motion(of: k)
            guard motion.shift > 0.0001 || motion.angle > 0.00002 else { continue }
            keyframes[k] = keyframes[k].corrected(by: solver.poses[k] * solver.icp[k].inverse)
            shifts[k] = motion.shift
            angles[k] = motion.angle
            moved += 1
        }
        progress(1)
        return Result(views: views.moved(to: keyframes, warps: warps), shifts: shifts, angles: angles,
                      moved: moved, reverted: reverted, points: samples.points.count,
                      observations: samples.obsPoint.count, errorBefore: ViewStatistics.overall(before),
                      errorRigid: ViewStatistics.overall(rigid), errorAfter: ViewStatistics.overall(last),
                      warps: warps, warped: warped, unbent: unbent)
    }

    // MARK: - Photos

    /// Gray pyramids of all photos, decoded in parallel; nil where a photo can't be read.
    private static func loadPyramids(_ views: KeyframeSet,
                                     progress: @escaping @Sendable (Double) -> Void) -> [GrayPyramid?] {
        let count = views.count
        let keyframes = views.keyframes
        let slots = UnsafeMutablePointer<GrayPyramid?>.allocate(capacity: count)
        slots.initialize(repeating: nil, count: count)
        defer {
            slots.deinitialize(count: count)
            slots.deallocate()
        }
        let counter = ProgressCounter(total: count, from: 0, to: 1, report: progress)
        DispatchQueue.concurrentPerform(iterations: count) { k in
            defer { counter.advance() }
            let keyframe = keyframes[k]
            slots[k] = autoreleasepool {
                GrayPyramid.load(keyframe.imageURL, fullWidth: keyframe.imageWidth, fullHeight: keyframe.imageHeight,
                                 maxPixelSize: workingSize, levelCount: levelCount)
            }
        }
        return Array(UnsafeBufferPointer(start: slots, count: count))
    }

    // MARK: - Surface points

    /// Points on detail with the photos that see them, grouped by photo.
    private struct Samples {
        let points: [SIMD3<Float>]
        /// The observations of photo k are `obsPoint[viewStart[k]..<viewStart[k + 1]]` (point indices).
        let viewStart: [Int]
        let obsPoint: [Int32]
    }

    /// One block's points and, per point, the photos that see it (best first).
    private struct BlockSamples {
        var points: [SIMD3<Float>] = []
        var viewCounts: [UInt8] = []
        var views: [Int32] = []
    }

    private static func samplePoints(_ mesh: CapturedMesh, views: KeyframeSet, pyramids: [GrayPyramid?],
                                     progress: @escaping @Sendable (Double) -> Void) -> Samples? {
        let viewCount = views.count
        let faceCount = mesh.triangleCount
        let blockCount = (faceCount + blockFaces - 1) / blockFaces
        // Full-resolution pixels kept clear of the border (level 0's margin).
        var margins = [Float](repeating: .infinity, count: viewCount)
        for k in 0..<viewCount {
            if let pyramid = pyramids[k] {
                margins[k] = margin / pyramid.baseScale.x
            }
        }
        let borders = margins
        let positions = mesh.vertices
        let normals = mesh.normals
        let indices = mesh.indices

        let found = UnsafeMutablePointer<BlockSamples>.allocate(capacity: blockCount)
        found.initialize(repeating: BlockSamples(), count: blockCount)
        defer {
            found.deinitialize(count: blockCount)
            found.deallocate()
        }
        let counter = ProgressCounter(total: blockCount, from: 0, to: 1, report: progress)
        DispatchQueue.concurrentPerform(iterations: blockCount) { b in
            defer { counter.advance() }
            let faces = (b * blockFaces)..<min((b + 1) * blockFaces, faceCount)
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            for f in faces {
                for corner in 0..<3 {
                    let p = positions[Int(indices[f * 3 + corner])]
                    lo = simd_min(lo, p)
                    hi = simd_max(hi, p)
                }
            }
            let candidates = (0..<viewCount).filter {
                pyramids[$0] != nil && views.intersects(view: $0, boundsMin: lo, boundsMax: hi)
            }
            guard candidates.count >= minViewsPerPoint else { return }
            found[b] = sampleBlock(faces, candidates: candidates, positions: positions, normals: normals,
                                   indices: indices, views: views, pyramids: pyramids, margins: borders)
        }

        // Group by photo, thinning the points out evenly when there are too many observations.
        var totalObservations = 0
        for b in 0..<blockCount {
            totalObservations += found[b].views.count
        }
        guard totalObservations > 0 else { return nil }
        let keepEvery = max(1, (totalObservations + maxObservations - 1) / maxObservations)
        var viewStart = [Int](repeating: 0, count: viewCount + 1)
        var running = 0
        for b in 0..<blockCount {
            let block = found[b]
            var cursor = 0
            for i in 0..<block.points.count {
                let n = Int(block.viewCounts[i])
                if running % keepEvery == 0 {
                    for j in 0..<n {
                        viewStart[Int(block.views[cursor + j]) + 1] += 1
                    }
                }
                cursor += n
                running += 1
            }
        }
        for k in 0..<viewCount {
            viewStart[k + 1] += viewStart[k]
        }
        var obsPoint = [Int32](repeating: 0, count: viewStart[viewCount])
        var fill = viewStart
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(running / keepEvery + 1)
        running = 0
        for b in 0..<blockCount {
            let block = found[b]
            var cursor = 0
            for i in 0..<block.points.count {
                let n = Int(block.viewCounts[i])
                if running % keepEvery == 0 {
                    let index = Int32(points.count)
                    points.append(block.points[i])
                    for j in 0..<n {
                        let k = Int(block.views[cursor + j])
                        obsPoint[fill[k]] = index
                        fill[k] += 1
                    }
                }
                cursor += n
                running += 1
            }
        }
        guard !points.isEmpty else { return nil }
        return Samples(points: points, viewStart: viewStart, obsPoint: obsPoint)
    }

    /// The points of one block of faces that at least `minViewsPerPoint` photos see and whose best photo
    /// shows detail there.
    private static func sampleBlock(_ faces: Range<Int>, candidates: [Int], positions: [SIMD3<Float>],
                                    normals: [SIMD3<Float>], indices: [UInt32], views: KeyframeSet,
                                    pyramids: [GrayPyramid?], margins: [Float]) -> BlockSamples {
        var out = BlockSamples()
        let m = maxViewsPerPoint
        var slotView = [Int32](repeating: -1, count: m)
        var slotScore = [Float](repeating: 0, count: m)
        var slotPixel = [SIMD2<Float>](repeating: .zero, count: m)
        var spots: [SIMD3<Float>] = []
        for f in faces {
            let ia = Int(indices[f * 3])
            let ib = Int(indices[f * 3 + 1])
            let ic = Int(indices[f * 3 + 2])
            let pa = positions[ia]
            let pb = positions[ib]
            let pc = positions[ic]
            let edge1 = pb - pa
            let edge2 = pc - pa
            let cross = simd_cross(edge1, edge2)
            let doubleArea = simd_length(cross)
            guard doubleArea > 1e-10 else { continue }
            var normal = cross / doubleArea
            let normalSum = normals[ia] + normals[ib] + normals[ic]
            if simd_dot(normal, normalSum) < 0 {
                normal = -normal
            }
            surfacePoints(pa, edge1, edge2, doubleArea: doubleArea, face: f, into: &spots)
            for p in spots {
                var count = 0
                for k in candidates {
                    let toCamera = views.cameras[k].position - p
                    let squared = simd_length_squared(toCamera)
                    if squared < 0.01 { continue }
                    let distance = squared.squareRoot()
                    let facing = simd_dot(normal, toCamera) / distance
                    if facing < minFacing { continue }
                    let score = facing / squared
                    if count == m && score <= slotScore[m - 1] { continue }
                    guard let q = views.visiblePixel(p, view: k, margin: margins[k]),
                          !views.nearDepthEdge(p, view: k, radius: edgeRadius)
                    else { continue }
                    // Insert, best first; a full list drops its last entry.
                    var position = min(count, m - 1)
                    while position > 0 && slotScore[position - 1] < score {
                        slotView[position] = slotView[position - 1]
                        slotScore[position] = slotScore[position - 1]
                        slotPixel[position] = slotPixel[position - 1]
                        position -= 1
                    }
                    slotView[position] = Int32(k)
                    slotScore[position] = score
                    slotPixel[position] = SIMD2<Float>(q.x, q.y)
                    count = min(count + 1, m)
                }
                guard count >= minViewsPerPoint,
                      let pyramid = pyramids[Int(slotView[0])],
                      hasDetail(pyramid, at: slotPixel[0])
                else { continue }
                out.points.append(p)
                out.viewCounts.append(UInt8(count))
                for j in 0..<count {
                    out.views.append(slotView[j])
                }
            }
        }
        return out
    }

    /// Points spread over a triangle about `spacing` apart (a triangular grid inside it). A triangle much
    /// smaller than that gets its center, or by chance in proportion to its area nothing, so small and
    /// large triangles are sampled alike.
    private static func surfacePoints(_ a: SIMD3<Float>, _ edge1: SIMD3<Float>, _ edge2: SIMD3<Float>,
                                      doubleArea: Float, face: Int, into points: inout [SIMD3<Float>]) {
        points.removeAll(keepingCapacity: true)
        let k = max(1, Int((doubleArea.squareRoot() / spacing).rounded(.up)))
        let third: Float = 1.0 / 3.0
        if k == 1 {
            let share = 0.5 * doubleArea / (spacing * spacing)
            if share < 1 {
                let hash = (UInt32(truncatingIfNeeded: face) &* 2_654_435_761) >> 8
                if Float(hash % 1000) / 1000 >= share { return }
            }
            let toCenter = (edge1 + edge2) * third
            points.append(a + toCenter)
            return
        }
        let inverse = 1 / Float(k)
        for i in 0..<k {
            let s = (Float(i) + third) * inverse
            let alongFirst = edge1 * s
            for j in 0..<(k - i) {
                let t = (Float(j) + third) * inverse
                let alongSecond = edge2 * t
                points.append(a + alongFirst + alongSecond)
            }
        }
    }

    /// Whether the photo's gray level changes enough around a full-resolution pixel (level 1).
    private static func hasDetail(_ pyramid: GrayPyramid, at q: SIMD2<Float>) -> Bool {
        let level = min(1, pyramid.levels.count - 1)
        let image = pyramid.levels[level]
        let scale = pyramid.scale(level)
        let x = q.x * scale.x
        let y = q.y * scale.y
        let sample = image.pixels.withUnsafeBufferPointer { pixels in
            GrayPyramid.sampleWithGradient(pixels, width: image.width, height: image.height, x: x, y: y)
        }
        return sample.y * sample.y + sample.z * sample.z >= minGradient * minGradient
    }

    // MARK: - Projection

    /// A photo's camera at one pyramid level: pose, axes in world space, intrinsics, and its warp grid.
    private struct LevelCamera {
        let worldToCamera: simd_float4x4
        let position: SIMD3<Float>
        let right: SIMD3<Float>
        let up: SIMD3<Float>
        let back: SIMD3<Float>
        /// Focal lengths at this level (level pixels).
        let fx: Float
        let fy: Float
        /// Intrinsics on the working image (level 0), where the warp grid lives.
        let fx0: Float
        let fy0: Float
        let cx0: Float
        let cy0: Float
        /// Level pixels per working-image pixel (1, ½, ¼).
        let toLevel: Float
        let width: Int
        let height: Int
        /// The photo's warp grid (working-image pixels) and grid units per working-image pixel.
        let warp: UnsafePointer<SIMD2<Float>>
        let warpScale: SIMD2<Float>

        init(pose: simd_float4x4, intrinsics k: simd_float3x3, baseScale: SIMD2<Float>, level: Int,
             width: Int, height: Int, warp: UnsafePointer<SIMD2<Float>>, warpScale: SIMD2<Float>) {
            worldToCamera = pose.inverse
            position = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
            right = SIMD3<Float>(pose.columns.0.x, pose.columns.0.y, pose.columns.0.z)
            up = SIMD3<Float>(pose.columns.1.x, pose.columns.1.y, pose.columns.1.z)
            back = SIMD3<Float>(pose.columns.2.x, pose.columns.2.y, pose.columns.2.z)
            fx0 = k[0][0] * baseScale.x
            fy0 = k[1][1] * baseScale.y
            cx0 = k[2][0] * baseScale.x
            cy0 = k[2][1] * baseScale.y
            toLevel = 1 / Float(1 << level)
            fx = fx0 * toLevel
            fy = fy0 * toLevel
            self.width = width
            self.height = height
            self.warp = warp
            self.warpScale = warpScale
        }
    }

    /// Where a point lands in a photo at one level (level pixels, warped), the point in camera space, and the
    /// warp grid cell (index of its top-left grid point) with the position inside it.
    private struct Projection {
        let pixel: SIMD2<Float>
        let c: SIMD3<Float>
        let cell: Int
        let tx: Float
        let ty: Float
    }

    /// What a photo shows at a point: gray value and gradient (x, y, z of `sample`), where (level pixels),
    /// the point in camera space (x right, y up, z = depth along the view axis), and the warp grid cell.
    private struct Look {
        let sample: SIMD3<Float>
        let pixel: SIMD2<Float>
        let x: Float
        let y: Float
        let z: Float
        let cell: Int
        let tx: Float
        let ty: Float
    }

    /// Nil when the point is behind the camera or outside the level's image (minus the margin). The warp
    /// offset is looked up where the pose alone projects the point.
    @inline(__always)
    private static func project(_ p: SIMD3<Float>, _ camera: LevelCamera) -> Projection? {
        let c = camera.worldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
        let z = -c.z
        guard z > KeyframeSet.near else { return nil }
        let u0 = camera.fx0 * c.x / z + camera.cx0
        let v0 = camera.cy0 - camera.fy0 * c.y / z
        let cell = PhotoWarp.locate(gridX: u0 * camera.warpScale.x, gridY: v0 * camera.warpScale.y,
                                    columns: warpColumns, rows: warpRows)
        let offset = PhotoWarp.interpolate(camera.warp, columns: warpColumns, cell: cell)
        let u = (u0 + offset.x) * camera.toLevel
        let v = (v0 + offset.y) * camera.toLevel
        let maxU = Float(camera.width) - margin
        let maxV = Float(camera.height) - margin
        guard u >= margin, v >= margin, u <= maxU, v <= maxV else { return nil }
        return Projection(pixel: SIMD2<Float>(u, v), c: SIMD3<Float>(c.x, c.y, z), cell: cell.index,
                          tx: cell.tx, ty: cell.ty)
    }

    @inline(__always)
    private static func look(at p: SIMD3<Float>, _ camera: LevelCamera, _ pixels: UnsafeBufferPointer<UInt8>) -> Look? {
        guard let projected = project(p, camera) else { return nil }
        let sample = GrayPyramid.sampleWithGradient(pixels, width: camera.width, height: camera.height,
                                                    x: projected.pixel.x, y: projected.pixel.y)
        return Look(sample: sample, pixel: projected.pixel, x: projected.c.x, y: projected.c.y, z: projected.c.z,
                    cell: projected.cell, tx: projected.tx, ty: projected.ty)
    }

    @inline(__always)
    private static func value(at p: SIMD3<Float>, _ camera: LevelCamera, _ pixels: UnsafeBufferPointer<UInt8>) -> Float? {
        guard let projected = project(p, camera) else { return nil }
        return GrayPyramid.sample(pixels, width: camera.width, height: camera.height,
                                  x: projected.pixel.x, y: projected.pixel.y)
    }

    /// Adds one observation to a photo's warp equations: its value changes by `ex`, `ey` per working-image
    /// pixel of offset in x and y, spread over the cell's four grid points by their bilinear weights.
    @inline(__always)
    private static func addWarpObservation(_ system: inout BandedSystem, cell: Int, weights: SIMD4<Float>,
                                           ex: Float, ey: Float, residual r: Float, weight: Double) {
        // The eight unknowns, in increasing order: x and y of the cell's top two grid points, then of the
        // bottom two.
        let first = 2 * cell
        let second = 2 * (cell + warpColumns)
        let row = SIMD8<Double>(Double(ex * weights[0]), Double(ey * weights[0]),
                                Double(ex * weights[1]), Double(ey * weights[1]),
                                Double(ex * weights[2]), Double(ey * weights[2]),
                                Double(ex * weights[3]), Double(ey * weights[3]))
        let residual = Double(r)
        for a in 0..<8 {
            let ia = (a < 4 ? first : second) + (a & 3)
            let wa = weight * row[a]
            system.rhs[ia] -= wa * residual
            for b in a..<8 {
                let ib = (b < 4 ? first : second) + (b & 3)
                system.add(ia, ib, wa * row[b])
            }
        }
    }

    /// Adds the pull of two neighboring grid points toward the same offset (`grid` in working-image pixels).
    @inline(__always)
    private static func addSmoothness(_ system: inout BandedSystem, grid: UnsafePointer<SIMD2<Float>>,
                                      _ a: Int, _ b: Int, weight: Double) {
        let difference = grid[a] - grid[b]
        for axis in 0..<2 {
            let ia = 2 * a + axis
            let ib = 2 * b + axis
            system.add(ia, ia, weight)
            system.add(ib, ib, weight)
            system.add(ia, ib, -weight)
            system.rhs[ia] -= weight * Double(difference[axis])
            system.rhs[ib] += weight * Double(difference[axis])
        }
    }

    /// How a photo's exposure-corrected value at a point changes as the photo's camera turns about its own
    /// center (rotation vector, lanes 0–2) and shifts (lanes 3–5). The point moves relative to the camera
    /// opposite to the camera's motion: −(shift) − turn × (point − center).
    @inline(__always)
    private static func jacobian(_ look: Look, camera: LevelCamera, point: SIMD3<Float>, gain: Float) -> SIMD8<Double> {
        let inverseZ = 1 / look.z
        // Value change per camera-space motion of the point: image gradient × projection derivative.
        let du = gain * look.sample.y * camera.fx * inverseZ
        let dv = gain * look.sample.z * camera.fy * inverseZ
        let towardX = du * look.x
        let towardY = dv * look.y
        let dz = (towardX - towardY) * inverseZ
        // The same per world-space motion of the point (camera axes: right, up, back).
        let alongRight = camera.right * du
        let alongUp = camera.up * (-dv)
        let alongBack = camera.back * dz
        let world = alongRight + alongUp + alongBack
        let arm = point - camera.position
        let turn = simd_cross(world, arm)
        return SIMD8<Double>(Double(turn.x), Double(turn.y), Double(turn.z),
                             Double(-world.x), Double(-world.y), Double(-world.z), 0, 0)
    }

    // MARK: - Solving

    /// Per photo, from one `measure`: squared differences to the other photos' mean and their count, and
    /// the sums for its least-squares gain.
    private struct ViewStatistics {
        var squares: Double = 0
        var count = 0
        var gainNumerator: Double = 0
        var gainDenominator: Double = 0

        var rms: Float? {
            count > 0 ? Float((squares / Double(count)).squareRoot()) : nil
        }

        /// Root mean square over all photos together.
        static func overall(_ all: [ViewStatistics]) -> Float {
            var squares: Double = 0
            var count = 0
            for s in all {
                squares += s.squares
                count += s.count
            }
            return count > 0 ? Float((squares / Double(count)).squareRoot()) : 0
        }
    }

    /// One photo's step: its new pose and gain, and how far this step moved and turned it.
    private struct Step {
        let pose: simd_float4x4
        let gain: Float
        let shift: Float
        let angle: Float
    }

    /// One photo's warp step: its new grid (working-image pixels) and gain, and the largest move of a point.
    private struct WarpStep {
        let offsets: [SIMD2<Float>]
        let gain: Float
        let largest: Float
    }

    /// The state of the alignment: points, observations, poses and gains, and per-observation buffers.
    private final class Solver {
        let points: [SIMD3<Float>]
        let viewStart: [Int]
        let obsPoint: [Int32]
        let keyframes: [Keyframe]
        let pyramids: [GrayPyramid?]
        /// The depth-aligned poses (camera to world).
        let icp: [simd_float4x4]
        var poses: [simd_float4x4]
        var gains: [Float]
        /// Observations used at the current level (at most one per photo pixel).
        let selected: UnsafeMutableBufferPointer<Bool>
        /// Exposure-corrected gray value of every selected observation at the current poses, −1 for none.
        let values: UnsafeMutableBufferPointer<Float>
        /// Per point: sum and number of `values`.
        let sums: UnsafeMutableBufferPointer<Float>
        let counts: UnsafeMutableBufferPointer<Int32>
        /// Every photo's warp grid (`warpCount` points each, working-image pixels).
        let warps: UnsafeMutableBufferPointer<SIMD2<Float>>

        var viewCount: Int { keyframes.count }

        init(samples: Samples, keyframes: [Keyframe], pyramids: [GrayPyramid?]) {
            points = samples.points
            viewStart = samples.viewStart
            obsPoint = samples.obsPoint
            self.keyframes = keyframes
            self.pyramids = pyramids
            let start = keyframes.map { $0.cameraTransform }
            icp = start
            poses = start
            gains = [Float](repeating: 1, count: keyframes.count)
            let observationCount = max(1, samples.obsPoint.count)
            let pointCount = max(1, samples.points.count)
            let selected = UnsafeMutableBufferPointer<Bool>.allocate(capacity: observationCount)
            selected.initialize(repeating: true)
            let values = UnsafeMutableBufferPointer<Float>.allocate(capacity: observationCount)
            values.initialize(repeating: -1)
            let sums = UnsafeMutableBufferPointer<Float>.allocate(capacity: pointCount)
            sums.initialize(repeating: 0)
            let counts = UnsafeMutableBufferPointer<Int32>.allocate(capacity: pointCount)
            counts.initialize(repeating: 0)
            let warps = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(
                capacity: max(1, keyframes.count * PhotoAligner.warpCount))
            warps.initialize(repeating: .zero)
            self.selected = selected
            self.values = values
            self.sums = sums
            self.counts = counts
            self.warps = warps
        }

        deinit {
            selected.deallocate()
            values.deallocate()
            sums.deallocate()
            counts.deallocate()
            warps.deallocate()
        }

        /// How far photo k's camera is from its depth-aligned pose (meters, radians).
        func motion(of k: Int) -> (shift: Float, angle: Float) {
            ProcessingReport.change(from: icp[k], to: poses[k])
        }

        private func levelCamera(_ k: Int, pyramid: GrayPyramid, level: Int, pose: simd_float4x4) -> LevelCamera {
            let image = pyramid.levels[level]
            let working = pyramid.levels[0]
            let warpScale = SIMD2<Float>(Float(PhotoAligner.warpColumns - 1) / Float(working.width),
                                         Float(PhotoAligner.warpRows - 1) / Float(working.height))
            return LevelCamera(pose: pose, intrinsics: keyframes[k].intrinsics, baseScale: pyramid.baseScale,
                               level: level, width: image.width, height: image.height,
                               warp: UnsafePointer(warps.baseAddress! + k * PhotoAligner.warpCount),
                               warpScale: warpScale)
        }

        /// The largest offset of photo k's warp grid (working-image pixels).
        func largestWarp(_ k: Int) -> Float {
            var largest: Float = 0
            let start = k * PhotoAligner.warpCount
            for n in start..<(start + PhotoAligner.warpCount) {
                largest = max(largest, simd_length(warps[n]))
            }
            return largest
        }

        func setWarp(_ k: Int, _ offsets: [SIMD2<Float>]) {
            let start = k * PhotoAligner.warpCount
            for n in 0..<min(offsets.count, PhotoAligner.warpCount) {
                warps[start + n] = offsets[n]
            }
        }

        func clearWarp(_ k: Int) {
            let start = k * PhotoAligner.warpCount
            for n in start..<(start + PhotoAligner.warpCount) {
                warps[n] = .zero
            }
        }

        /// Photo k's warp grid in full-resolution pixels.
        func photoWarp(_ k: Int, pyramid: GrayPyramid) -> PhotoWarp {
            let working = pyramid.levels[0]
            let base = pyramid.baseScale
            let start = k * PhotoAligner.warpCount
            var offsets = [SIMD2<Float>](repeating: .zero, count: PhotoAligner.warpCount)
            for n in 0..<PhotoAligner.warpCount {
                let o = warps[start + n]
                offsets[n] = SIMD2<Float>(o.x / base.x, o.y / base.y)
            }
            let cellWidth = Float(working.width) / Float(PhotoAligner.warpColumns - 1) / base.x
            let cellHeight = Float(working.height) / Float(PhotoAligner.warpRows - 1) / base.y
            return PhotoWarp(columns: PhotoAligner.warpColumns, rows: PhotoAligner.warpRows,
                             cellWidth: cellWidth, cellHeight: cellHeight, offsets: offsets)
        }

        /// Chooses, per photo, at most one observation per pixel of the level: the one on the strongest
        /// detail. Neighboring points share a coarse pixel, and counting them all would overweight it.
        func select(level: Int) {
            let poses = self.poses
            DispatchQueue.concurrentPerform(iterations: viewCount) { k in
                let range = viewStart[k]..<viewStart[k + 1]
                guard !range.isEmpty else { return }
                for o in range {
                    selected[o] = false
                }
                guard let pyramid = pyramids[k] else { return }
                let image = pyramid.levels[level]
                let camera = levelCamera(k, pyramid: pyramid, level: level, pose: poses[k])
                let cellCount = image.width * image.height
                let owner = UnsafeMutableBufferPointer<Int32>.allocate(capacity: cellCount)
                let strength = UnsafeMutableBufferPointer<Float>.allocate(capacity: cellCount)
                owner.initialize(repeating: -1)
                strength.initialize(repeating: 0)
                defer {
                    owner.deallocate()
                    strength.deallocate()
                }
                image.pixels.withUnsafeBufferPointer { pixels in
                    for o in range {
                        guard let look = PhotoAligner.look(at: points[Int(obsPoint[o])], camera, pixels) else { continue }
                        let cell = Int(look.pixel.y) * image.width + Int(look.pixel.x)
                        let gradient = look.sample.y * look.sample.y + look.sample.z * look.sample.z
                        let previous = owner[cell]
                        if previous >= 0 {
                            if strength[cell] >= gradient { continue }
                            selected[Int(previous)] = false
                        }
                        owner[cell] = Int32(o)
                        strength[cell] = gradient
                        selected[o] = true
                    }
                }
            }
        }

        /// Every selected observation's exposure-corrected value at the current poses, then every point's
        /// sum and count over its photos.
        func measure(level: Int) {
            let poses = self.poses
            let gains = self.gains
            DispatchQueue.concurrentPerform(iterations: viewCount) { k in
                let range = viewStart[k]..<viewStart[k + 1]
                guard !range.isEmpty else { return }
                for o in range {
                    values[o] = -1
                }
                guard let pyramid = pyramids[k] else { return }
                let image = pyramid.levels[level]
                let camera = levelCamera(k, pyramid: pyramid, level: level, pose: poses[k])
                let gain = gains[k]
                image.pixels.withUnsafeBufferPointer { pixels in
                    for o in range where selected[o] {
                        if let value = PhotoAligner.value(at: points[Int(obsPoint[o])], camera, pixels) {
                            values[o] = gain * value
                        }
                    }
                }
            }
            for i in 0..<points.count {
                sums[i] = 0
                counts[i] = 0
            }
            for o in 0..<obsPoint.count where values[o] >= 0 {
                let p = Int(obsPoint[o])
                sums[p] += values[o]
                counts[p] += 1
            }
        }

        /// Differences to the other photos' mean and gain sums per photo (after `measure`).
        func statistics() -> [ViewStatistics] {
            let gains = self.gains
            let out = UnsafeMutableBufferPointer<ViewStatistics>.allocate(capacity: viewCount)
            out.initialize(repeating: ViewStatistics())
            defer { out.deallocate() }
            let limit = 4 * PhotoAligner.huber * PhotoAligner.huber
            DispatchQueue.concurrentPerform(iterations: viewCount) { k in
                let gain = gains[k]
                guard gain > 0 else { return }
                var s = ViewStatistics()
                for o in viewStart[k]..<viewStart[k + 1] {
                    let own = values[o]
                    if own < 0 { continue }
                    let p = Int(obsPoint[o])
                    let n = counts[p]
                    if n < Int32(PhotoAligner.minViewsPerPoint) { continue }
                    let mean = (sums[p] - own) / Float(n - 1)
                    let r = own - mean
                    let size = abs(r)
                    let w: Float = size <= PhotoAligner.huber ? 1 : PhotoAligner.huber / size
                    let raw = own / gain
                    s.squares += Double(min(r * r, limit))
                    s.count += 1
                    s.gainNumerator += Double(w * raw * mean)
                    s.gainDenominator += Double(w * raw * raw)
                }
                out[k] = s
            }
            return Array(out)
        }

        /// Least-squares gains from `statistics`, then `normalizeGains`.
        func updateGains(_ statistics: [ViewStatistics]) {
            for k in 0..<viewCount where statistics[k].gainDenominator > 0 {
                let gain = Float(statistics[k].gainNumerator / statistics[k].gainDenominator)
                gains[k] = min(max(gain, PhotoAligner.minGain), PhotoAligner.maxGain)
            }
            normalizeGains()
        }

        /// All gains and the mean values could grow or shrink together: keep the median gain at 1.
        func normalizeGains() {
            var used: [Float] = []
            for k in 0..<viewCount where pyramids[k] != nil && viewStart[k + 1] > viewStart[k] {
                used.append(gains[k])
            }
            guard !used.isEmpty else { return }
            used.sort()
            let middle = used[used.count / 2]
            guard middle > 0 else { return }
            for k in 0..<viewCount {
                gains[k] /= middle
            }
        }

        /// One Gauss-Newton step per photo against the other photos' mean values (after `measure`).
        func steps(level: Int) -> [Step?] {
            let poses = self.poses
            let gains = self.gains
            let out = UnsafeMutableBufferPointer<Step?>.allocate(capacity: viewCount)
            out.initialize(repeating: nil)
            defer { out.deallocate() }
            DispatchQueue.concurrentPerform(iterations: viewCount) { k in
                out[k] = step(view: k, level: level, pose: poses[k], gain: gains[k])
            }
            return Array(out)
        }

        private func step(view k: Int, level: Int, pose: simd_float4x4, gain: Float) -> Step? {
            let range = viewStart[k]..<viewStart[k + 1]
            guard range.count >= PhotoAligner.minObservations, let pyramid = pyramids[k] else { return nil }
            let image = pyramid.levels[level]
            let camera = levelCamera(k, pyramid: pyramid, level: level, pose: pose)
            let huber = PhotoAligner.huber
            let minViews = Int32(PhotoAligner.minViewsPerPoint)
            var h0 = SIMD8<Double>()
            var h1 = SIMD8<Double>()
            var h2 = SIMD8<Double>()
            var h3 = SIMD8<Double>()
            var h4 = SIMD8<Double>()
            var h5 = SIMD8<Double>()
            var g = SIMD8<Double>()
            var gainNumerator: Double = 0
            var gainDenominator: Double = 0
            var used = 0
            image.pixels.withUnsafeBufferPointer { pixels in
                for o in range where selected[o] {
                    let own = values[o]
                    if own < 0 { continue }
                    let p = Int(obsPoint[o])
                    let n = counts[p]
                    if n < minViews { continue }
                    let point = points[p]
                    guard let look = PhotoAligner.look(at: point, camera, pixels) else { continue }
                    let mean = (sums[p] - own) / Float(n - 1)
                    let raw = look.sample.x
                    let r = gain * raw - mean
                    let size = abs(r)
                    let w: Float = size <= huber ? 1 : huber / size
                    gainNumerator += Double(w * raw * mean)
                    gainDenominator += Double(w * raw * raw)
                    let row = PhotoAligner.jacobian(look, camera: camera, point: point, gain: gain)
                    let weighted = row * Double(w)
                    h0 += weighted * row[0]
                    h1 += weighted * row[1]
                    h2 += weighted * row[2]
                    h3 += weighted * row[3]
                    h4 += weighted * row[4]
                    h5 += weighted * row[5]
                    g += weighted * Double(r)
                    used += 1
                }
            }
            guard used >= PhotoAligner.minObservations else { return nil }

            // Normal equations with the pull toward the depth-aligned pose: (H/σ² + P) x = −(g/σ² + P·now).
            let noise = 1 / Double(PhotoAligner.intensityNoise * PhotoAligner.intensityNoise)
            let rows = [h0, h1, h2, h3, h4, h5]
            var a = [Double](repeating: 0, count: 36)
            for i in 0..<6 {
                for j in 0..<6 {
                    a[i * 6 + j] = rows[i][j] * noise
                }
            }
            let offset = pose * icp[k].inverse
            let turned = PoseRefiner.rotationVector(PoseRefiner.upperLeft(offset))
            let position = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
            let start = icp[k].columns.3
            let moved = position - SIMD3<Float>(start.x, start.y, start.z)
            let turnPrior = 1 / Double(PhotoAligner.poseAngleSigma * PhotoAligner.poseAngleSigma)
            let shiftPrior = 1 / Double(PhotoAligner.poseShiftSigma * PhotoAligner.poseShiftSigma)
            var b = [Double](repeating: 0, count: 6)
            for i in 0..<6 {
                let prior = i < 3 ? turnPrior : shiftPrior
                let now = Double(i < 3 ? turned[i] : moved[i - 3])
                a[i * 6 + i] = a[i * 6 + i] * (1 + PhotoAligner.damping) + prior
                b[i] = -(g[i] * noise + prior * now)
            }
            guard let x = PhotoAligner.solve(a, b) else { return nil }

            var turn = SIMD3<Float>(Float(x[0]), Float(x[1]), Float(x[2]))
            var shift = SIMD3<Float>(Float(x[3]), Float(x[4]), Float(x[5]))
            let angle = simd_length(turn)
            if angle > PhotoAligner.maxStepAngle {
                turn *= PhotoAligner.maxStepAngle / angle
            }
            let distance = simd_length(shift)
            if distance > PhotoAligner.maxStepShift {
                shift *= PhotoAligner.maxStepShift / distance
            }
            // Turn about the camera's center, then shift.
            let rotation = PoseRefiner.rotationMatrix(turn)
            let turnedPosition = rotation * position
            let translation = position - turnedPosition + shift
            let motion = PoseRefiner.rigid(rotation: rotation, translation: translation)
            var newGain = gain
            if gainDenominator > 0 {
                newGain = min(max(Float(gainNumerator / gainDenominator), PhotoAligner.minGain), PhotoAligner.maxGain)
            }
            return Step(pose: motion * pose, gain: newGain, shift: simd_length(shift), angle: simd_length(turn))
        }

        /// One Gauss-Newton step per photo for its warp grid, poses fixed (after `measure`).
        func warpSteps(level: Int) -> [WarpStep?] {
            let poses = self.poses
            let gains = self.gains
            let out = UnsafeMutableBufferPointer<WarpStep?>.allocate(capacity: viewCount)
            out.initialize(repeating: nil)
            defer {
                out.baseAddress!.deinitialize(count: viewCount)
                out.deallocate()
            }
            DispatchQueue.concurrentPerform(iterations: viewCount) { k in
                out[k] = warpStep(view: k, level: level, pose: poses[k], gain: gains[k])
            }
            return Array(out)
        }

        private func warpStep(view k: Int, level: Int, pose: simd_float4x4, gain: Float) -> WarpStep? {
            let range = viewStart[k]..<viewStart[k + 1]
            guard range.count >= PhotoAligner.minObservations, let pyramid = pyramids[k] else { return nil }
            let image = pyramid.levels[level]
            let camera = levelCamera(k, pyramid: pyramid, level: level, pose: pose)
            let count = PhotoAligner.warpCount
            let columns = PhotoAligner.warpColumns
            var system = BandedSystem(size: 2 * count, bandwidth: 2 * columns + 3)
            let huber = PhotoAligner.huber
            let minViews = Int32(PhotoAligner.minViewsPerPoint)
            let noise = 1 / Double(PhotoAligner.intensityNoise * PhotoAligner.intensityNoise)
            let toLevel = camera.toLevel
            var gainNumerator: Double = 0
            var gainDenominator: Double = 0
            var used = 0
            image.pixels.withUnsafeBufferPointer { pixels in
                for o in range where selected[o] {
                    let own = values[o]
                    if own < 0 { continue }
                    let p = Int(obsPoint[o])
                    let n = counts[p]
                    if n < minViews { continue }
                    guard let look = PhotoAligner.look(at: points[p], camera, pixels) else { continue }
                    let mean = (sums[p] - own) / Float(n - 1)
                    let raw = look.sample.x
                    let r = gain * raw - mean
                    let size = abs(r)
                    let w: Float = size <= huber ? 1 : huber / size
                    gainNumerator += Double(w * raw * mean)
                    gainDenominator += Double(w * raw * raw)
                    // Value change per working-image pixel of offset (the gradient is per level pixel).
                    let ex = gain * look.sample.y * toLevel
                    let ey = gain * look.sample.z * toLevel
                    let left = 1 - look.tx
                    let top = 1 - look.ty
                    let weights = SIMD4<Float>(left * top, look.tx * top, left * look.ty, look.tx * look.ty)
                    PhotoAligner.addWarpObservation(&system, cell: look.cell, weights: weights, ex: ex, ey: ey,
                                                    residual: r, weight: Double(w) * noise)
                    used += 1
                }
            }
            guard used >= PhotoAligner.minObservations else { return nil }

            // Damping on the photos' part, then the pulls toward no offset and toward the neighbors' offsets.
            system.scaleDiagonal(by: 1 + PhotoAligner.damping)
            let grid = UnsafePointer(warps.baseAddress! + k * count)
            let pull = 1 / Double(PhotoAligner.warpSigma * PhotoAligner.warpSigma)
            let smooth = 1 / Double(PhotoAligner.warpSmoothness * PhotoAligner.warpSmoothness)
            for node in 0..<count {
                let offset = grid[node]
                system.add(2 * node, 2 * node, pull)
                system.add(2 * node + 1, 2 * node + 1, pull)
                system.rhs[2 * node] -= pull * Double(offset.x)
                system.rhs[2 * node + 1] -= pull * Double(offset.y)
                if node % columns + 1 < columns {
                    PhotoAligner.addSmoothness(&system, grid: grid, node, node + 1, weight: smooth)
                }
                if node + columns < count {
                    PhotoAligner.addSmoothness(&system, grid: grid, node, node + columns, weight: smooth)
                }
            }
            guard let delta = system.solve() else { return nil }

            var offsets = [SIMD2<Float>](repeating: .zero, count: count)
            var largest: Float = 0
            for node in 0..<count {
                var step = SIMD2<Float>(Float(delta[2 * node]), Float(delta[2 * node + 1]))
                let length = simd_length(step)
                if length > PhotoAligner.maxWarpStep {
                    step *= PhotoAligner.maxWarpStep / length
                }
                largest = max(largest, min(length, PhotoAligner.maxWarpStep))
                offsets[node] = grid[node] + step
            }
            var newGain = gain
            if gainDenominator > 0 {
                newGain = min(max(Float(gainNumerator / gainDenominator), PhotoAligner.minGain), PhotoAligner.maxGain)
            }
            return WarpStep(offsets: offsets, gain: newGain, largest: largest)
        }
    }

    /// Solves the symmetric positive definite 6×6 system a·x = b (row-major) by Cholesky.
    private static func solve(_ a: [Double], _ b: [Double]) -> [Double]? {
        var l = [Double](repeating: 0, count: 36)
        for i in 0..<6 {
            for j in 0...i {
                var sum = a[i * 6 + j]
                for k in 0..<j {
                    sum -= l[i * 6 + k] * l[j * 6 + k]
                }
                if i == j {
                    guard sum > 1e-12 else { return nil }
                    l[i * 6 + i] = sum.squareRoot()
                } else {
                    l[i * 6 + j] = sum / l[j * 6 + j]
                }
            }
        }
        var y = [Double](repeating: 0, count: 6)
        for i in 0..<6 {
            var sum = b[i]
            for k in 0..<i {
                sum -= l[i * 6 + k] * y[k]
            }
            y[i] = sum / l[i * 6 + i]
        }
        var x = [Double](repeating: 0, count: 6)
        for i in stride(from: 5, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<6 {
                sum -= l[k * 6 + i] * x[k]
            }
            x[i] = sum / l[i * 6 + i]
        }
        guard x.allSatisfy({ $0.isFinite }) else { return nil }
        return x
    }
}
