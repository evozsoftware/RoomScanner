import Foundation
import simd

/// What the last processing run of a capture did, for troubleshooting: written to the capture folder as
/// processing.json at the end of every run (Finish and Reprocess) and included in debug packages.
/// Lengths in millimeters, angles in degrees, transforms camera-to-world and column-major.
struct ProcessingReport: Codable, Sendable {
    struct KeyframeAlignment: Codable, Sendable {
        let id: Int
        /// The photo's camera after alignment: the pose its texture was projected with.
        var transform: [Float]
        /// How far it moved from its raw pose in all.
        var shiftMM: Float
        var angleDegrees: Float
        /// Of that, how far lining the photos up with each other moved it (photo alignment).
        var photoShiftMM: Float? = nil
        var photoAngleDegrees: Float? = nil
        /// The photo's warp grid (`PhotoWarp`): x and y offset of every grid point, row by row, in
        /// full-resolution pixels (grid size in `PhotoAlignment`). Nil when the photo isn't warped.
        var warp: [Float]? = nil
    }

    struct Alignment: Codable, Sendable {
        let alignedKeyframes: Int
        let alignedDepthFrames: Int
        let medianShiftMM: Float
        let errorBeforeMM: Float
        let errorAfterMM: Float
        var keyframes: [KeyframeAlignment]
        /// How far each depth frame's camera moved, in stream order (0 for frames left out).
        let depthShiftsMM: [Float]
        /// Frames matched only when started from their neighbors' correction.
        var matchedFromNeighbors: Int? = nil
        /// Frames without a match nearby that took a close neighbor's correction.
        var placedFromNeighbors: Int? = nil
        /// Photos (keyframe ids) and depth frames (stream indices) left out: they couldn't be lined up.
        var droppedKeyframes: [Int]? = nil
        var droppedDepthFrames: [Int]? = nil
    }

    struct Fusion: Codable, Sendable {
        let voxelSize: Float
        let truncation: Float
        let blocks: Int
        let depthFrames: Int
        /// +1 when ARKit's normals point into free space (expected), −1 when they were flipped for the prior.
        let priorNormalSign: Float
        let extractedTriangles: Int
        /// After floating pieces were removed.
        let afterCleanupTriangles: Int
        let finalTriangles: Int
        /// Blocks added where only depth frames saw surface (outside ARKit's mesh band).
        var depthBlocks: Int? = nil
        /// 4 cm cells that at least three depth frames saw with high confidence.
        var supportCells: Int? = nil
        /// Holes closed after extraction and their total area (m²).
        var filledHoles: Int? = nil
        var filledArea: Float? = nil
        /// Inside-out faces removed after extraction (no camera in front of them: ghost sheets behind the
        /// walls) and their area (m²).
        var backFacingTriangles: Int? = nil
        var backFacingArea: Float? = nil
    }

    /// The photos lined up with each other by what they show (`PhotoAligner`).
    struct PhotoAlignment: Codable, Sendable {
        let photos: Int
        let moved: Int
        /// Put back to their depth-aligned pose: they would have moved too far or fit worse.
        let reverted: Int
        /// Surface points on detail, and point-photo pairs.
        let points: Int
        let observations: Int
        /// Over the photos that moved.
        let medianShiftMM: Float
        let medianAngleDegrees: Float
        /// Root mean square difference (gray levels, 0–255) between each photo and the other photos' mean
        /// at its points, before and after.
        let errorBefore: Float
        let errorAfter: Float
        /// The same after the poses alone, before the photos were bent.
        var errorRigid: Float? = nil
        /// Photos bent by a warp grid, and photos left unbent (their grid would move too far or fit worse).
        var warped: Int? = nil
        var unbent: Int? = nil
        /// Over the bent photos: median and largest offset of a grid point (full-resolution pixels).
        var medianWarpPixels: Float? = nil
        var largestWarpPixels: Float? = nil
        /// Warp grid points across and down; the grid spans the photo.
        var warpColumns: Int? = nil
        var warpRows: Int? = nil
    }

    /// A photo's exposure and white-balance gain (multiplies its sRGB colors).
    struct Gain: Codable, Sendable {
        let id: Int
        let rgb: [Float]
    }

    var version = 1
    var date = Date()
    var meshDetail: String
    var alignFrames: Bool
    /// Seconds per step: align, mesh, photos (photo alignment), colors, texture, total.
    var seconds: [String: Double] = [:]
    var alignment: Alignment?
    var photoAlignment: PhotoAlignment?
    var fusion: Fusion?
    var gains: [Gain] = []
    var notes: [String] = []

    init(options: ProcessingOptions) {
        meshDetail = options.meshDetail.rawValue
        alignFrames = options.alignFrames
    }

    /// How far a camera moved and turned between two poses (meters, radians).
    static func change(from a: simd_float4x4, to b: simd_float4x4) -> (shift: Float, angle: Float) {
        let pa = SIMD3<Float>(a.columns.3.x, a.columns.3.y, a.columns.3.z)
        let pb = SIMD3<Float>(b.columns.3.x, b.columns.3.y, b.columns.3.z)
        // trace(Rb · Raᵀ) = Σ column_i(Ra) · column_i(Rb) = 1 + 2 cos(angle)
        let x = simd_dot(SIMD3<Float>(a.columns.0.x, a.columns.0.y, a.columns.0.z),
                         SIMD3<Float>(b.columns.0.x, b.columns.0.y, b.columns.0.z))
        let y = simd_dot(SIMD3<Float>(a.columns.1.x, a.columns.1.y, a.columns.1.z),
                         SIMD3<Float>(b.columns.1.x, b.columns.1.y, b.columns.1.z))
        let z = simd_dot(SIMD3<Float>(a.columns.2.x, a.columns.2.y, a.columns.2.z),
                         SIMD3<Float>(b.columns.2.x, b.columns.2.y, b.columns.2.z))
        let cosine = min(max((x + y + z - 1) / 2, -1), 1)
        return (simd_distance(pa, pb), acos(cosine))
    }

    /// The alignment part: corrected keyframe poses and how far every photo and depth frame moved.
    static func makeAlignment(_ a: PoseRefiner.Alignment, before: [Keyframe],
                              depthFrames: DepthFrameFile?) -> Alignment {
        var original: [Int: simd_float4x4] = [:]
        for keyframe in before {
            original[keyframe.id] = keyframe.cameraTransform
        }
        let keyframes = a.keyframes.map { k -> KeyframeAlignment in
            let motion = change(from: original[k.id] ?? k.cameraTransform, to: k.cameraTransform)
            return KeyframeAlignment(id: k.id, transform: k.cameraTransform.floats,
                                     shiftMM: motion.shift * 1000, angleDegrees: motion.angle * 180 / .pi)
        }
        var depthShifts: [Float] = []
        var droppedDepthFrames: [Int] = []
        if let depthFrames {
            depthShifts.reserveCapacity(a.depthCorrections.count)
            for (i, correction) in a.depthCorrections.enumerated() {
                guard let correction else {
                    droppedDepthFrames.append(i)
                    depthShifts.append(0)
                    continue
                }
                guard let p = depthFrames.position(i) else {
                    depthShifts.append(0)
                    continue
                }
                let moved = correction * SIMD4<Float>(p.x, p.y, p.z, 1)
                depthShifts.append(simd_distance(p, SIMD3<Float>(moved.x, moved.y, moved.z)) * 1000)
            }
        }
        var report = Alignment(alignedKeyframes: a.alignedKeyframes, alignedDepthFrames: a.alignedDepthFrames,
                               medianShiftMM: a.medianShift * 1000, errorBeforeMM: a.errorBefore * 1000,
                               errorAfterMM: a.errorAfter * 1000, keyframes: keyframes, depthShiftsMM: depthShifts)
        report.matchedFromNeighbors = a.matchedFromNeighbors
        report.placedFromNeighbors = a.placedFromNeighbors
        report.droppedKeyframes = a.droppedKeyframeIDs
        report.droppedDepthFrames = droppedDepthFrames
        return report
    }

    /// Records the photo alignment: its summary, and every photo's final pose (the one its texture is
    /// projected with) with how far photo alignment moved it. `raw` are the keyframes before any alignment.
    mutating func recordPhotoAlignment(_ r: PhotoAligner.Result, raw: [Keyframe]) {
        photoAlignment = PhotoAlignment(photos: r.views.count, moved: r.moved, reverted: r.reverted,
                                        points: r.points, observations: r.observations,
                                        medianShiftMM: r.medianShift * 1000,
                                        medianAngleDegrees: r.medianAngle * 180 / .pi,
                                        errorBefore: r.errorBefore, errorAfter: r.errorAfter,
                                        errorRigid: r.errorRigid, warped: r.warped, unbent: r.unbent,
                                        medianWarpPixels: r.medianWarp, largestWarpPixels: r.largestWarp,
                                        warpColumns: PhotoAligner.warpColumns, warpRows: PhotoAligner.warpRows)
        guard var a = alignment else { return }
        var position: [Int: Int] = [:]
        for (i, keyframe) in r.views.keyframes.enumerated() {
            position[keyframe.id] = i
        }
        var original: [Int: simd_float4x4] = [:]
        for keyframe in raw {
            original[keyframe.id] = keyframe.cameraTransform
        }
        for i in a.keyframes.indices {
            let id = a.keyframes[i].id
            guard let j = position[id] else { continue }
            let pose = r.views.keyframes[j].cameraTransform
            let motion = ProcessingReport.change(from: original[id] ?? pose, to: pose)
            a.keyframes[i].transform = pose.floats
            a.keyframes[i].shiftMM = motion.shift * 1000
            a.keyframes[i].angleDegrees = motion.angle * 180 / .pi
            a.keyframes[i].photoShiftMM = r.shifts[j] * 1000
            a.keyframes[i].photoAngleDegrees = r.angles[j] * 180 / .pi
            if let warp = r.warps[j] {
                var values: [Float] = []
                values.reserveCapacity(warp.offsets.count * 2)
                for offset in warp.offsets {
                    values.append((offset.x * 10).rounded() / 10)
                    values.append((offset.y * 10).rounded() / 10)
                }
                a.keyframes[i].warp = values
            }
        }
        alignment = a
    }

    /// JSON as written to processing.json and report.json: readable, and NaN or infinity as strings
    /// instead of failing.
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf",
                                                                      negativeInfinity: "-inf", nan: "nan")
        return encoder
    }
}

extension CaptureFolder {
    var processingReportURL: URL { url.appendingPathComponent("processing.json") }

    func writeProcessingReport(_ report: ProcessingReport) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try ProcessingReport.makeEncoder().encode(report).write(to: processingReportURL, options: .atomic)
    }
}
