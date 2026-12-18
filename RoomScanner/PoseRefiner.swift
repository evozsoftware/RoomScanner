import Foundation
import simd

/// Corrects camera poses by matching each frame's LiDAR depth to ARKit's mesh (point-to-plane ICP).
///
/// ARKit's tracking drifts a little during a scan, and when ARKit later improves its map the mesh moves
/// but poses recorded earlier don't. Matching every keyframe and depth frame to the final mesh lines the
/// photos up with the surfaces they texture and keeps walls of the fused mesh from doubling.
/// Corrections are smoothed over time (drift changes slowly); frames that can't be matched reliably
/// (a bare wall, too little depth) take their neighbors' correction.
///
/// When tracking drifted far (more than the 15 cm a frame may move on its own), a frame can't be
/// matched from its raw pose. It is tried again starting from the correction of the frames nearest in
/// time, in rounds, so a long stretch of drifted frames is lined up from its ends inward. Frames that
/// still can't be placed are left out when the scan needed large corrections: at their raw pose they
/// would double the walls and smear the texture.
enum PoseRefiner {
    /// ARKit's mesh vertices with their normals, for nearest-point lookups.
    struct Target: Sendable {
        let grid: PointGrid

        init?(mesh: CapturedMesh) {
            guard mesh.vertexCount >= 100 else { return nil }
            grid = PointGrid(points: mesh.vertices, normals: mesh.normals, cellSize: 0.1)
        }
    }

    /// One frame's correction: world → world, applied on the left of its camera transform.
    struct Estimate: Sendable {
        let correction: simd_float4x4
        /// Matched depth samples after the correction.
        let inliers: Int
        /// Mean point-to-plane distance of the matched samples before and after, in meters.
        let errorBefore: Float
        let errorAfter: Float
    }

    struct Alignment: Sendable {
        /// The keyframes with corrected poses, without the ones left out.
        let keyframes: [Keyframe]
        /// One correction per depth frame (identity where nothing was known); nil = leave the frame out.
        let depthCorrections: [simd_float4x4?]
        let alignedKeyframes: Int
        let alignedDepthFrames: Int
        /// Frames matched only when started from their neighbors' correction.
        let matchedFromNeighbors: Int
        /// Frames without a match of their own that took a neighbor's correction (no match nearby).
        let placedFromNeighbors: Int
        /// Keyframes (ids) and depth frames left out because they couldn't be lined up.
        let droppedKeyframeIDs: [Int]
        let droppedDepthFrames: Int
        /// Median shift of the matched frames' depth points, in meters.
        let medianShift: Float
        /// Mean distance of the matched depth samples to ARKit's mesh, before and after, in meters.
        let errorBefore: Float
        let errorAfter: Float
    }

    /// Correspondence distance per iteration, coarse to fine.
    static let schedule: [Float] = [0.10, 0.08, 0.06, 0.05, 0.04, 0.03, 0.03, 0.025]
    /// Residuals beyond this get less weight (Huber).
    static let huber: Float = 0.015
    /// Matched normals must agree at least this well (|cos|).
    static let minNormalAgreement: Float = 0.6
    /// Larger corrections are not trusted (from a frame's raw pose, or from where its neighbors put it).
    static let maxShift: Float = 0.15
    static let maxAngle: Float = 4 * .pi / 180
    /// Started from a neighbor's correction, the whole correction may be this large.
    static let maxTotalShift: Float = 0.4
    static let maxTotalAngle: Float = 10 * .pi / 180
    /// Unmatched frames are retried from the matched frames this close in time (seconds) …
    static let maxPredictionGap: Double = 10
    /// … in up to this many rounds, each starting from the frames the rounds before matched.
    static let maxRetryRounds = 4
    /// A frame that still has no match takes its neighbors' correction if one is this close (seconds).
    static let maxFallbackGap: Double = 2
    /// When the typical correction is larger than this (meters), raw poses can't be trusted: frames that
    /// can't be placed are left out instead of being used uncorrected.
    static let unreliableShift: Float = 0.03
    /// Depth samples within this distance of the mesh count as inliers when judging a correction.
    static let inlierDistance: Float = 0.03
    /// Corrections of frames within this time window are blended (seconds, Gaussian sigma).
    static let smoothingSigma: Double = 0.25

    // MARK: - Whole capture

    /// Aligns all keyframes and depth frames to the target and smooths the corrections over time.
    static func align(keyframes: [Keyframe], depthFrames: DepthFrameFile?, target: Target,
                      progress: @escaping @Sendable (Double) -> Void) -> Alignment {
        let keyframeCount = keyframes.count
        let depthCount = depthFrames?.count ?? 0
        let total = keyframeCount + depthCount
        guard total > 0 else {
            return Alignment(keyframes: keyframes, depthCorrections: [], alignedKeyframes: 0, alignedDepthFrames: 0,
                             matchedFromNeighbors: 0, placedFromNeighbors: 0, droppedKeyframeIDs: [],
                             droppedDepthFrames: 0, medianShift: 0, errorBefore: 0, errorAfter: 0)
        }

        // Index < keyframeCount = keyframe, the rest depth frames in stream order.
        let estimates = UnsafeMutableBufferPointer<Estimate?>.allocate(capacity: total)
        estimates.initialize(repeating: nil)
        let times = UnsafeMutableBufferPointer<Double>.allocate(capacity: total)
        times.initialize(repeating: 0)
        let shifts = UnsafeMutableBufferPointer<Float>.allocate(capacity: total)
        shifts.initialize(repeating: -1)
        defer {
            estimates.deallocate()
            times.deallocate()
            shifts.deallocate()
        }

        /// Frame i's depth map (keyframes: placed at their depth camera) and its ICP sampling step.
        func depthMap(_ i: Int) -> (map: DepthMap, step: Int)? {
            if i < keyframeCount {
                let keyframe = keyframes[i]
                guard let data = try? Data(contentsOf: keyframe.depthURL), var decoded = DepthMap.decode(data)
                else { return nil }
                decoded.transform = keyframe.depthTransform
                return (decoded, 6)
            }
            guard let frame = depthFrames?.frame(i - keyframeCount) else { return nil }
            return (frame, 8)
        }

        // 1. Every frame on its own, from its raw pose, in parallel.
        let counter = ProgressCounter(total: total, from: 0, to: 0.8, report: progress)
        DispatchQueue.concurrentPerform(iterations: total) { i in
            defer { counter.advance() }
            if i < keyframeCount {
                times[i] = keyframes[i].timestamp
            } else if let header = depthFrames?.header(i - keyframeCount) {
                times[i] = header.timestamp
            }
            guard let loaded = depthMap(i),
                  let result = PoseRefiner.estimate(loaded.map, target: target, step: loaded.step) else { return }
            estimates[i] = result
            shifts[i] = PoseRefiner.shift(of: result.correction, at: loaded.map)
        }

        // 2. Frames without a match: start again from the correction of the matched frames nearest in
        // time, so a frame that drifted further than one ICP may move can still be lined up. Each round
        // starts from all frames matched so far, so a long stretch without matches is lined up from its
        // ends inward; a frame is tried again only once a matched frame came much closer in time.
        let retried = UnsafeMutableBufferPointer<Bool>.allocate(capacity: total)
        retried.initialize(repeating: false)
        defer { retried.deallocate() }
        var triedGap = [Double](repeating: .infinity, count: total)
        for pass in 0..<maxRetryRounds {
            var matchedEntries: [(time: Double, correction: simd_float4x4)] = []
            for i in 0..<total {
                if let estimate = estimates[i] {
                    matchedEntries.append((times[i], estimate.correction))
                }
            }
            let neighbors = Neighbors(matchedEntries)
            var batch: [(frame: Int, start: simd_float4x4)] = []
            for i in 0..<total where estimates[i] == nil {
                guard let prediction = neighbors.predict(at: times[i]), prediction.gap < triedGap[i] * 0.5
                else { continue }
                triedGap[i] = prediction.gap
                batch.append((i, prediction.correction))
            }
            if batch.isEmpty { break }
            let from = 0.8 + 0.2 * (1 - pow(0.5, Double(pass)))
            let to = 0.8 + 0.2 * (1 - pow(0.5, Double(pass + 1)))
            let retryCounter = ProgressCounter(total: batch.count, from: from, to: to, report: progress)
            let jobs = batch
            DispatchQueue.concurrentPerform(iterations: jobs.count) { k in
                defer { retryCounter.advance() }
                let i = jobs[k].frame
                guard let loaded = depthMap(i),
                      let result = PoseRefiner.estimate(loaded.map, target: target, step: loaded.step,
                                                        from: jobs[k].start)
                else { return }
                estimates[i] = result
                shifts[i] = PoseRefiner.shift(of: result.correction, at: loaded.map)
                retried[i] = true
            }
        }

        // 3. Smooth over time.
        let order = (0..<total).sorted { times[$0] < times[$1] }
        var smoothed = [simd_float4x4](repeating: matrix_identity_float4x4, count: total)
        var placed = [Bool](repeating: false, count: total)
        var rotations = [SIMD3<Float>](repeating: .zero, count: total)
        var translations = [SIMD3<Float>](repeating: .zero, count: total)
        var weights = [Float](repeating: 0, count: total)
        for i in 0..<total {
            guard let estimate = estimates[i] else { continue }
            rotations[i] = rotationVector(upperLeft(estimate.correction))
            let c = estimate.correction.columns.3
            translations[i] = SIMD3<Float>(c.x, c.y, c.z)
            weights[i] = Float(estimate.inliers)
        }
        let window = 3 * smoothingSigma
        var start = 0
        for position in 0..<order.count {
            let i = order[position]
            let t = times[i]
            while start < order.count && times[order[start]] < t - window {
                start += 1
            }
            var rotationSum = SIMD3<Float>.zero
            var translationSum = SIMD3<Float>.zero
            var weightSum: Float = 0
            var j = start
            while j < order.count {
                let other = order[j]
                let dt = times[other] - t
                if dt > window { break }
                let w = weights[other]
                if w > 0 {
                    let g = Float(exp(-0.5 * (dt / smoothingSigma) * (dt / smoothingSigma))) * w
                    rotationSum += rotations[other] * g
                    translationSum += translations[other] * g
                    weightSum += g
                }
                j += 1
            }
            guard weightSum > 0 else { continue }
            smoothed[i] = rigid(rotation: rotationMatrix(rotationSum / weightSum),
                                translation: translationSum / weightSum)
            placed[i] = true
        }

        // 4. No match nearby: the smoothed correction of the placed frames around it (the retry's
        // matches included) if one is close in time, or nothing.
        var placedEntries: [(time: Double, correction: simd_float4x4)] = []
        for i in 0..<total where placed[i] {
            placedEntries.append((times[i], smoothed[i]))
        }
        let placedNeighbors = Neighbors(placedEntries)
        var placedFromNeighbors = 0
        for i in 0..<total where !placed[i] {
            guard let prediction = placedNeighbors.predict(at: times[i]), prediction.gap <= maxFallbackGap
            else { continue }
            smoothed[i] = prediction.correction
            placed[i] = true
            placedFromNeighbors += 1
        }

        var aligned = [Float]()
        var before: Float = 0
        var after: Float = 0
        var keyframesAligned = 0
        var depthAligned = 0
        var matchedFromNeighbors = 0
        for i in 0..<total {
            guard let estimate = estimates[i] else { continue }
            if i < keyframeCount { keyframesAligned += 1 } else { depthAligned += 1 }
            if retried[i] { matchedFromNeighbors += 1 }
            if shifts[i] >= 0 { aligned.append(shifts[i]) }
            before += estimate.errorBefore
            after += estimate.errorAfter
        }
        aligned.sort()
        let medianShift = aligned.isEmpty ? 0 : aligned[aligned.count / 2]

        // Raw poses are only good enough to keep when the scan barely needed corrections.
        let dropUnplaced = medianShift > unreliableShift
        var corrected: [Keyframe] = []
        corrected.reserveCapacity(keyframeCount)
        var droppedKeyframeIDs: [Int] = []
        for i in 0..<keyframeCount {
            if dropUnplaced && !placed[i] {
                droppedKeyframeIDs.append(keyframes[i].id)
            } else {
                corrected.append(keyframes[i].corrected(by: smoothed[i]))
            }
        }
        var depthCorrections: [simd_float4x4?] = []
        depthCorrections.reserveCapacity(depthCount)
        var droppedDepthFrames = 0
        for i in keyframeCount..<total {
            if dropUnplaced && !placed[i] {
                depthCorrections.append(nil)
                droppedDepthFrames += 1
            } else {
                depthCorrections.append(smoothed[i])
            }
        }

        let matched = Float(max(keyframesAligned + depthAligned, 1))
        return Alignment(keyframes: corrected, depthCorrections: depthCorrections,
                         alignedKeyframes: keyframesAligned, alignedDepthFrames: depthAligned,
                         matchedFromNeighbors: matchedFromNeighbors, placedFromNeighbors: placedFromNeighbors,
                         droppedKeyframeIDs: droppedKeyframeIDs, droppedDepthFrames: droppedDepthFrames,
                         medianShift: medianShift, errorBefore: before / matched, errorAfter: after / matched)
    }

    /// A correction guessed from matched frames nearby in time; `gap` = seconds to the nearest of them.
    struct Prediction {
        let correction: simd_float4x4
        let gap: Double
    }

    /// Frames with a known correction in time order, for guessing the correction of a frame between them.
    private struct Neighbors {
        private var times: [Double] = []
        private var rotations: [SIMD3<Float>] = []
        private var translations: [SIMD3<Float>] = []

        /// `entries`: the time and correction of every frame whose correction is known, in any order.
        init(_ entries: [(time: Double, correction: simd_float4x4)]) {
            let sorted = entries.sorted { $0.time < $1.time }
            times.reserveCapacity(sorted.count)
            rotations.reserveCapacity(sorted.count)
            translations.reserveCapacity(sorted.count)
            for entry in sorted {
                times.append(entry.time)
                rotations.append(PoseRefiner.rotationVector(PoseRefiner.upperLeft(entry.correction)))
                let c = entry.correction.columns.3
                translations.append(SIMD3<Float>(c.x, c.y, c.z))
            }
        }

        /// Linear blend of the matched frames just before and after `time` (or the one on one side),
        /// nil when none is within `maxPredictionGap`.
        func predict(at time: Double) -> Prediction? {
            guard !times.isEmpty else { return nil }
            // First matched frame later than `time`.
            var low = 0
            var high = times.count
            while low < high {
                let mid = (low + high) / 2
                if times[mid] <= time { low = mid + 1 } else { high = mid }
            }
            let after: Int? = low < times.count && times[low] - time <= PoseRefiner.maxPredictionGap ? low : nil
            let before: Int? = low > 0 && time - times[low - 1] <= PoseRefiner.maxPredictionGap ? low - 1 : nil
            let rotation: SIMD3<Float>
            let translation: SIMD3<Float>
            let gap: Double
            if let b = before, let a = after {
                let span = times[a] - times[b]
                let f = Float(span > 0 ? (time - times[b]) / span : 0.5)
                rotation = rotations[b] * (1 - f) + rotations[a] * f
                translation = translations[b] * (1 - f) + translations[a] * f
                gap = min(time - times[b], times[a] - time)
            } else if let b = before {
                rotation = rotations[b]
                translation = translations[b]
                gap = time - times[b]
            } else if let a = after {
                rotation = rotations[a]
                translation = translations[a]
                gap = times[a] - time
            } else {
                return nil
            }
            return Prediction(correction: PoseRefiner.rigid(rotation: PoseRefiner.rotationMatrix(rotation),
                                                             translation: translation),
                              gap: gap)
        }
    }

    // MARK: - One frame

    /// Point-to-plane ICP of one depth map against the target, starting from `start` (a correction guessed
    /// from neighboring frames, or none). Nil when the frame can't be matched reliably or the correction
    /// would be implausibly large: more than `maxShift`/`maxAngle` away from `start`, or more than
    /// `maxTotalShift`/`maxTotalAngle` in all.
    static func estimate(_ map: DepthMap, target: Target, step: Int,
                         from start: simd_float4x4 = matrix_identity_float4x4) -> Estimate? {
        let local = samples(of: map, step: step)
        guard local.points.count >= 80 else { return nil }
        let pose = map.transform
        let poseRotation = upperLeft(pose)
        var points = [SIMD3<Float>]()
        var normals = [SIMD3<Float>]()
        points.reserveCapacity(local.points.count)
        normals.reserveCapacity(local.points.count)
        var pivot = SIMD3<Float>.zero
        for k in 0..<local.points.count {
            let p = local.points[k]
            let world = pose * SIMD4<Float>(p.x, p.y, p.z, 1)
            let point = SIMD3<Float>(world.x, world.y, world.z)
            points.append(point)
            normals.append(poseRotation * local.normals[k])
            pivot += point
        }
        pivot /= Float(points.count)
        let camera = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        let minInliers = max(60, points.count / 5)

        let initial = evaluate(points: points, normals: normals, correction: start, target: target)
        guard initial.inliers >= minInliers / 2 else { return nil }
        let start4 = start * SIMD4<Float>(camera.x, camera.y, camera.z, 1)
        let startCamera = SIMD3<Float>(start4.x, start4.y, start4.z)
        let startPivot4 = start * SIMD4<Float>(pivot.x, pivot.y, pivot.z, 1)
        let startPivot = SIMD3<Float>(startPivot4.x, startPivot4.y, startPivot4.z)
        let startInverse = start.inverse

        var correction = start
        for (iteration, maxDistance) in schedule.enumerated() {
            let rotation = upperLeft(correction)
            // Linearize around the points' current center (well conditioned when starting from a guess).
            let center4 = correction * SIMD4<Float>(pivot.x, pivot.y, pivot.z, 1)
            let center = SIMD3<Float>(center4.x, center4.y, center4.z)
            var equations = NormalEquations()
            for k in 0..<points.count {
                let p4 = correction * SIMD4<Float>(points[k].x, points[k].y, points[k].z, 1)
                let p = SIMD3<Float>(p4.x, p4.y, p4.z)
                guard let match = target.grid.nearest(to: p, within: maxDistance) else { continue }
                let n = match.normal
                guard abs(simd_dot(rotation * normals[k], n)) >= minNormalAgreement else { continue }
                let r = simd_dot(n, p - match.point)
                let size = abs(r)
                let w: Float = size <= huber ? 1 : huber / size
                let a = simd_cross(p - center, n)
                equations.add(SIMD8<Double>(Double(a.x), Double(a.y), Double(a.z),
                                            Double(n.x), Double(n.y), Double(n.z), 0, 0),
                              residual: Double(r), weight: Double(w))
            }
            guard equations.count >= minInliers else { return nil }
            guard let x = equations.solve() else { return nil }
            let omega = SIMD3<Float>(Float(x[0]), Float(x[1]), Float(x[2]))
            let t = SIMD3<Float>(Float(x[3]), Float(x[4]), Float(x[5]))
            let deltaRotation = rotationMatrix(omega)
            let deltaTranslation = center - deltaRotation * center + t
            correction = rigid(rotation: deltaRotation, translation: deltaTranslation) * correction

            // Plausible: the change from the start, and the whole correction.
            let change = correction * startInverse
            guard isPlausible(change, camera: startCamera, pivot: startPivot, shift: maxShift, angle: maxAngle),
                  isPlausible(correction, camera: camera, pivot: pivot, shift: maxTotalShift, angle: maxTotalAngle)
            else { return nil }

            if iteration >= 3 && simd_length(omega) < 1e-4 && simd_length(t) < 2e-4 {
                break
            }
        }

        let final = evaluate(points: points, normals: normals, correction: correction, target: target)
        guard final.inliers >= minInliers, final.inliers >= initial.inliers else { return nil }
        return Estimate(correction: correction, inliers: final.inliers,
                        errorBefore: initial.meanError, errorAfter: final.meanError)
    }

    /// Whether a correction moves the camera and the depth points' center by at most `shift` and turns
    /// by at most `angle`.
    private static func isPlausible(_ correction: simd_float4x4, camera: SIMD3<Float>, pivot: SIMD3<Float>,
                                    shift: Float, angle: Float) -> Bool {
        let turned = simd_length(rotationVector(upperLeft(correction)))
        let camera4 = correction * SIMD4<Float>(camera.x, camera.y, camera.z, 1)
        let movedCamera = simd_distance(SIMD3<Float>(camera4.x, camera4.y, camera4.z), camera)
        let pivot4 = correction * SIMD4<Float>(pivot.x, pivot.y, pivot.z, 1)
        let movedPivot = simd_distance(SIMD3<Float>(pivot4.x, pivot4.y, pivot4.z), pivot)
        return turned <= angle && movedCamera <= shift && movedPivot <= shift
    }

    /// Inlier count and mean point-to-plane distance of the inliers with a given correction.
    private static func evaluate(points: [SIMD3<Float>], normals: [SIMD3<Float>], correction: simd_float4x4,
                                 target: Target) -> (inliers: Int, meanError: Float) {
        let rotation = upperLeft(correction)
        var inliers = 0
        var errorSum: Float = 0
        for k in 0..<points.count {
            let p4 = correction * SIMD4<Float>(points[k].x, points[k].y, points[k].z, 1)
            let p = SIMD3<Float>(p4.x, p4.y, p4.z)
            guard let match = target.grid.nearest(to: p, within: inlierDistance) else { continue }
            guard abs(simd_dot(rotation * normals[k], match.normal)) >= minNormalAgreement else { continue }
            inliers += 1
            errorSum += abs(simd_dot(match.normal, p - match.point))
        }
        return (inliers, inliers > 0 ? errorSum / Float(inliers) : 0)
    }

    /// Camera-space points with normals (facing the camera) on a regular grid of the depth map: high
    /// confidence only, 0.2–4 m, not at depth edges or grazing angles.
    private static func samples(of map: DepthMap, step: Int) -> (points: [SIMD3<Float>], normals: [SIMD3<Float>]) {
        let width = map.width
        let height = map.height
        let offset = max(2, step / 2)
        var points: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        guard width > offset * 2, height > offset * 2, map.fx > 0, map.fy > 0 else { return (points, normals) }

        func point(_ x: Int, _ y: Int, _ z: Float) -> SIMD3<Float> {
            let u = Float(x) + 0.5
            let v = Float(y) + 0.5
            return SIMD3<Float>((u - map.cx) * z / map.fx, (map.cy - v) * z / map.fy, -z)
        }

        for y in stride(from: step / 2, to: height - offset, by: step) {
            for x in stride(from: step / 2, to: width - offset, by: step) {
                let i = y * width + x
                guard map.confidence(at: i) >= 2 else { continue }
                let z = map.meters(at: i)
                guard z >= 0.2, z <= 4 else { continue }
                let zRight = map.meters(at: i + offset)
                let zDown = map.meters(at: i + offset * width)
                let edge = 0.03 + 0.02 * z
                guard zRight > 0, zDown > 0, abs(zRight - z) < edge, abs(zDown - z) < edge else { continue }
                let p = point(x, y, z)
                let right = point(x + offset, y, zRight)
                let down = point(x, y + offset, zDown)
                var n = simd_cross(right - p, down - p)
                let length = simd_length(n)
                guard length > 1e-9 else { continue }
                n /= length
                if simd_dot(n, p) > 0 { n = -n }
                guard -simd_dot(n, p) / simd_length(p) > 0.25 else { continue }
                points.append(p)
                normals.append(n)
            }
        }
        return (points, normals)
    }

    /// How far the correction moves the depth map's points: the shift at 2 m in front of the camera.
    private static func shift(of correction: simd_float4x4, at map: DepthMap) -> Float {
        let ahead = map.transform * SIMD4<Float>(0, 0, -2, 1)
        let moved = correction * ahead
        return simd_distance(SIMD3<Float>(moved.x, moved.y, moved.z), SIMD3<Float>(ahead.x, ahead.y, ahead.z))
    }

    // MARK: - Small rigid-transform helpers

    static func upperLeft(_ m: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                      SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                      SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
    }

    static func rigid(rotation r: simd_float3x3, translation t: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(SIMD4<Float>(r.columns.0, 0), SIMD4<Float>(r.columns.1, 0),
                      SIMD4<Float>(r.columns.2, 0), SIMD4<Float>(t, 1))
    }

    /// Axis × angle (radians) of a rotation matrix.
    static func rotationVector(_ m: simd_float3x3) -> SIMD3<Float> {
        var q = simd_quatf(m)
        if q.real < 0 {
            q = simd_quatf(vector: -q.vector)
        }
        let s = simd_length(q.imag)
        guard s > 1e-8 else { return .zero }
        let angle = 2 * atan2(s, q.real)
        return q.imag / s * angle
    }

    static func rotationMatrix(_ v: SIMD3<Float>) -> simd_float3x3 {
        let angle = simd_length(v)
        guard angle > 1e-9 else { return matrix_identity_float3x3 }
        return simd_float3x3(simd_quatf(angle: angle, axis: v / angle))
    }
}

/// Gauss-Newton normal equations for 6 parameters (rotation, translation) with damping toward no motion.
private struct NormalEquations {
    private var h = [Double](repeating: 0, count: 36)
    private var g = [Double](repeating: 0, count: 6)
    private var weightSum: Double = 0
    private(set) var count = 0

    /// Adds one residual with its Jacobian row (lanes 0–5).
    mutating func add(_ j: SIMD8<Double>, residual r: Double, weight w: Double) {
        for row in 0..<6 {
            let jw = j[row] * w
            g[row] += jw * r
            for column in row..<6 {
                h[row * 6 + column] += jw * j[column]
            }
        }
        weightSum += w
        count += 1
    }

    /// The step minimizing the weighted squared residuals: solves (H + D) x = −g by Cholesky.
    func solve() -> [Double]? {
        var a = [Double](repeating: 0, count: 36)
        for row in 0..<6 {
            for column in row..<6 {
                a[row * 6 + column] = h[row * 6 + column]
                a[column * 6 + row] = h[row * 6 + column]
            }
        }
        // Damping keeps directions the depth can't pin down (sliding along a bare wall) near zero.
        let rotationDamping = 0.0025 * weightSum + 1e-9
        let translationDamping = 0.01 * weightSum + 1e-9
        for k in 0..<3 {
            a[k * 6 + k] += rotationDamping
            a[(k + 3) * 6 + (k + 3)] += translationDamping
        }

        var l = [Double](repeating: 0, count: 36)
        for i in 0..<6 {
            for j in 0...i {
                var sum = a[i * 6 + j]
                for k in 0..<j {
                    sum -= l[i * 6 + k] * l[j * 6 + k]
                }
                if i == j {
                    guard sum > 1e-15 else { return nil }
                    l[i * 6 + i] = sum.squareRoot()
                } else {
                    l[i * 6 + j] = sum / l[j * 6 + j]
                }
            }
        }
        var y = [Double](repeating: 0, count: 6)
        for i in 0..<6 {
            var sum = -g[i]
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
