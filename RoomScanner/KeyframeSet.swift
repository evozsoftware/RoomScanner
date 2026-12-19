import Foundation
import simd

/// Projection data for one keyframe: the photo's camera at its full image resolution and the camera of
/// its depth map (the same pose for video frames, the triggering video frame's for 12 MP stills).
/// Pixel coordinates: u to the right, v down, origin at the top-left corner of the image.
struct KeyframeCamera: Sendable {
    let worldToCamera: simd_float4x4
    let position: SIMD3<Float>
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let width: Float
    let height: Float
    let depthWorldToCamera: simd_float4x4
    let depthFx: Float
    let depthFy: Float
    let depthCx: Float
    let depthCy: Float
    let depthWidth: Int
    let depthHeight: Int
    /// Start of this keyframe's depth map in the shared depth buffer.
    let depthOffset: Int
    /// Start of this keyframe's warp grid in the set's warp buffer (`PhotoWarp`, from photo alignment), or
    /// −1 when its photo isn't warped.
    let warpStart: Int
    let warpColumns: Int
    let warpRows: Int
    /// Grid units per full-resolution pixel (1 / cell size).
    let warpScale: SIMD2<Float>
}

/// Keyframes prepared for projection: cameras, world-space frustum planes and all depth maps in one
/// buffer. Read-only after init, so it can be shared across threads.
final class KeyframeSet: @unchecked Sendable {
    static let near: Float = 0.1
    /// LiDAR depth is only trusted up to about this distance.
    static let far: Float = 6.0

    let keyframes: [Keyframe]
    let cameras: [KeyframeCamera]
    /// Six planes per keyframe (xyz = normal, w = offset), inside when dot(xyz, p) + w >= 0.
    private let planes: [SIMD4<Float>]
    /// Keeps the depth maps alive; shared with the same keyframes at other poses (`moved(to:)`).
    private let depthStore: DepthStore
    /// Meters, 0 where there is no depth (`depthStore`'s buffer).
    private let depthValues: UnsafeMutableBufferPointer<Float>
    /// The warp grids of all warped photos (full-resolution pixels), see `KeyframeCamera.warpStart`.
    private let warpStore: WarpStore
    private let warpValues: UnsafeMutableBufferPointer<SIMD2<Float>>

    var count: Int { cameras.count }

    /// Loads the depth maps. Keyframes whose depth file is missing or doesn't match are skipped.
    /// Returns nil when none could be loaded.
    init?(keyframes input: [Keyframe]) {
        let total = input.reduce(0) { $0 + max(0, $1.depthWidth * $1.depthHeight) }
        guard total > 0 else { return nil }
        let buffer = UnsafeMutableBufferPointer<Float>.allocate(capacity: total)
        buffer.initialize(repeating: 0)

        var kept: [Keyframe] = []
        var cameras: [KeyframeCamera] = []
        var planes: [SIMD4<Float>] = []
        var offset = 0
        for keyframe in input {
            let n = keyframe.depthWidth * keyframe.depthHeight
            guard n > 0, keyframe.imageWidth > 0, keyframe.imageHeight > 0,
                  let data = try? Data(contentsOf: keyframe.depthURL),
                  let map = DepthMap.decode(data),
                  map.width == keyframe.depthWidth, map.height == keyframe.depthHeight
            else { continue }
            for i in 0..<n {
                buffer[offset + i] = map.meters(at: i)
            }
            let camera = KeyframeSet.makeCamera(keyframe, depthOffset: offset)
            kept.append(keyframe)
            cameras.append(camera)
            planes.append(contentsOf: KeyframeSet.frustumPlanes(transform: keyframe.cameraTransform, camera: camera))
            offset += n
        }
        guard !kept.isEmpty else {
            buffer.deallocate()
            return nil
        }
        self.keyframes = kept
        self.cameras = cameras
        self.planes = planes
        self.depthStore = DepthStore(buffer)
        self.depthValues = buffer
        let warps = WarpStore(count: 0)
        self.warpStore = warps
        self.warpValues = warps.values
    }

    /// The same keyframes at new poses, their photos optionally warped (photo alignment): `moved` must be
    /// this set's keyframes in the same order, only with other camera and depth transforms, and `warps`
    /// empty or one per keyframe. The depth maps are shared, not reloaded.
    func moved(to moved: [Keyframe], warps: [PhotoWarp?] = []) -> KeyframeSet {
        KeyframeSet(moving: self, to: moved, warps: warps)
    }

    private init(moving other: KeyframeSet, to moved: [Keyframe], warps: [PhotoWarp?]) {
        precondition(moved.count == other.keyframes.count, "moved(to:) needs one keyframe per keyframe")
        precondition(warps.isEmpty || warps.count == moved.count, "moved(to:warps:) needs one warp per keyframe")
        var total = 0
        for warp in warps {
            total += warp?.offsets.count ?? 0
        }
        let store = WarpStore(count: total)
        var cameras: [KeyframeCamera] = []
        var planes: [SIMD4<Float>] = []
        cameras.reserveCapacity(moved.count)
        planes.reserveCapacity(moved.count * 6)
        var start = 0
        for (i, keyframe) in moved.enumerated() {
            var placed: (start: Int, warp: PhotoWarp)?
            if !warps.isEmpty, let warp = warps[i], warp.columns >= 2, warp.rows >= 2,
               warp.offsets.count == warp.columns * warp.rows, warp.cellWidth > 0, warp.cellHeight > 0 {
                for (j, offset) in warp.offsets.enumerated() {
                    store.values[start + j] = offset
                }
                placed = (start, warp)
                start += warp.offsets.count
            }
            let camera = KeyframeSet.makeCamera(keyframe, depthOffset: other.cameras[i].depthOffset, warp: placed)
            cameras.append(camera)
            planes.append(contentsOf: KeyframeSet.frustumPlanes(transform: keyframe.cameraTransform, camera: camera))
        }
        self.keyframes = moved
        self.cameras = cameras
        self.planes = planes
        self.depthStore = other.depthStore
        self.depthValues = other.depthValues
        self.warpStore = store
        self.warpValues = store.values
    }

    // MARK: - Queries

    /// Conservative test: false only when the box lies completely outside keyframe k's view frustum.
    func intersects(view k: Int, boundsMin lo: SIMD3<Float>, boundsMax hi: SIMD3<Float>) -> Bool {
        let base = k * 6
        for i in 0..<6 {
            let p = planes[base + i]
            let x = p.x >= 0 ? hi.x : lo.x
            let y = p.y >= 0 ? hi.y : lo.y
            let z = p.z >= 0 ? hi.z : lo.z
            if p.x * x + p.y * y + p.z * z + p.w < 0 { return false }
        }
        return true
    }

    /// Projects a world point into keyframe k's photo. Returns (u, v) in full-resolution pixels (moved by
    /// the photo's warp, if photo alignment gave it one) and z = distance along the view axis, or nil if it
    /// is outside the near/far range.
    @inline(__always)
    func project(_ p: SIMD3<Float>, view k: Int) -> SIMD3<Float>? {
        let cam = cameras[k]
        let c = cam.worldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
        let z = -c.z
        guard z > Self.near, z < Self.far else { return nil }
        let u = cam.fx * c.x / z + cam.cx
        let v = cam.cy - cam.fy * c.y / z
        guard cam.warpStart >= 0, let grid = warpValues.baseAddress else { return SIMD3<Float>(u, v, z) }
        let cell = PhotoWarp.locate(gridX: u * cam.warpScale.x, gridY: v * cam.warpScale.y,
                                    columns: cam.warpColumns, rows: cam.warpRows)
        let offset = PhotoWarp.interpolate(UnsafePointer(grid + cam.warpStart), columns: cam.warpColumns, cell: cell)
        return SIMD3<Float>(u + offset.x, v + offset.y, z)
    }

    /// The LiDAR depth where p lands in keyframe k's depth map (nearest sample, clamped to the map's
    /// edge) and p's distance along that depth camera's view axis. Nil behind the camera or where the
    /// map has no depth.
    @inline(__always)
    func depthSample(_ p: SIMD3<Float>, view k: Int) -> (z: Float, depth: Float)? {
        let cam = cameras[k]
        let c = cam.depthWorldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
        let z = -c.z
        guard z > Self.near else { return nil }
        let u = cam.depthFx * c.x / z + cam.depthCx
        let v = cam.depthCy - cam.depthFy * c.y / z
        guard u.isFinite, v.isFinite else { return nil }
        let x = Int(min(max(u, 0), Float(cam.depthWidth - 1)))
        let y = Int(min(max(v, 0), Float(cam.depthHeight - 1)))
        let d = depthValues[cam.depthOffset + y * cam.depthWidth + x]
        guard d > 0 else { return nil }
        return (z, d)
    }

    /// The projection of p into keyframe k when it lands inside the image (minus `margin` pixels)
    /// and agrees with the keyframe's depth map, i.e. the point is not occluded in that photo.
    @inline(__always)
    func visiblePixel(_ p: SIMD3<Float>, view k: Int, margin: Float) -> SIMD3<Float>? {
        guard let q = project(p, view: k) else { return nil }
        let cam = cameras[k]
        guard q.x >= margin, q.y >= margin, q.x <= cam.width - margin, q.y <= cam.height - margin else {
            return nil
        }
        guard let sample = depthSample(p, view: k),
              abs(sample.z - sample.depth) <= Self.depthTolerance(sample.z)
        else { return nil }
        return q
    }

    /// Allowed mismatch between the mesh and the depth map, growing with distance.
    @inline(__always)
    static func depthTolerance(_ z: Float) -> Float {
        0.05 + 0.015 * z
    }

    /// True when keyframe k's depth map jumps by more than an object step within `radius` depth pixels
    /// of where p lands: p is next to an object's outline in that view. There the photo and the coarse
    /// depth map can disagree by a few pixels, so the photo may show the object in front instead of p.
    @inline(__always)
    func nearDepthEdge(_ p: SIMD3<Float>, view k: Int, radius: Int) -> Bool {
        let cam = cameras[k]
        let c = cam.depthWorldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
        let z = -c.z
        guard z > Self.near else { return false }
        let u = cam.depthFx * c.x / z + cam.depthCx
        let v = cam.depthCy - cam.depthFy * c.y / z
        guard u.isFinite, v.isFinite else { return false }
        let width = cam.depthWidth
        let height = cam.depthHeight
        let x = Int(min(max(u, 0), Float(width - 1)))
        let y = Int(min(max(v, 0), Float(height - 1)))
        let offset = cam.depthOffset
        let center = depthValues[offset + y * width + x]
        guard center > 0 else { return false }
        let step = Self.edgeStep(center)
        let left = offset + y * width + max(0, x - radius)
        let right = offset + y * width + min(width - 1, x + radius)
        let up = offset + max(0, y - radius) * width + x
        let down = offset + min(height - 1, y + radius) * width + x
        return isJump(left, from: center, step: step) || isJump(right, from: center, step: step)
            || isJump(up, from: center, step: step) || isJump(down, from: center, step: step)
    }

    /// The smallest depth difference between neighboring samples that counts as an object outline.
    @inline(__always)
    static func edgeStep(_ depth: Float) -> Float {
        0.08 + 0.04 * depth
    }

    @inline(__always)
    private func isJump(_ index: Int, from center: Float, step: Float) -> Bool {
        let d = depthValues[index]
        return d > 0 && abs(d - center) > step
    }

    // MARK: - Setup

    private static func makeCamera(_ keyframe: Keyframe, depthOffset: Int,
                                   warp: (start: Int, warp: PhotoWarp)? = nil) -> KeyframeCamera {
        let k = keyframe.intrinsics
        let t = keyframe.cameraTransform
        let d = keyframe.depthIntrinsics
        var warpScale = SIMD2<Float>(0, 0)
        if let warp {
            warpScale = SIMD2<Float>(1 / warp.warp.cellWidth, 1 / warp.warp.cellHeight)
        }
        return KeyframeCamera(
            worldToCamera: t.inverse,
            position: SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z),
            fx: k[0][0],
            fy: k[1][1],
            cx: k[2][0],
            cy: k[2][1],
            width: Float(keyframe.imageWidth),
            height: Float(keyframe.imageHeight),
            depthWorldToCamera: keyframe.depthTransform.inverse,
            depthFx: d.x,
            depthFy: d.y,
            depthCx: d.z,
            depthCy: d.w,
            depthWidth: keyframe.depthWidth,
            depthHeight: keyframe.depthHeight,
            depthOffset: depthOffset,
            warpStart: warp?.start ?? -1,
            warpColumns: warp?.warp.columns ?? 0,
            warpRows: warp?.warp.rows ?? 0,
            warpScale: warpScale
        )
    }

    /// World-space frustum planes. In camera space (x right, y up, looking down -z, depth = -z):
    /// u = fx·x/depth + cx and v = cy − fy·y/depth, so 0 ≤ u ≤ width becomes fx·x − cx·z ≥ 0 and
    /// −fx·x − (width − cx)·z ≥ 0, and likewise for v.
    private static func frustumPlanes(transform t: simd_float4x4, camera cam: KeyframeCamera) -> [SIMD4<Float>] {
        let r0 = SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z)
        let r1 = SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z)
        let r2 = SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        let origin = cam.position
        let local: [SIMD4<Float>] = [
            SIMD4<Float>(cam.fx, 0, -cam.cx, 0),
            SIMD4<Float>(-cam.fx, 0, -(cam.width - cam.cx), 0),
            SIMD4<Float>(0, -cam.fy, -cam.cy, 0),
            SIMD4<Float>(0, cam.fy, -(cam.height - cam.cy), 0),
            SIMD4<Float>(0, 0, -1, -near),
            SIMD4<Float>(0, 0, 1, far),
        ]
        return local.map { p in
            let n = p.x * r0 + p.y * r1 + p.z * r2
            return SIMD4<Float>(n.x, n.y, n.z, p.w - simd_dot(n, origin))
        }
    }
}

/// Owns the buffer of all depth maps of a keyframe set, so sets of the same keyframes at other poses can
/// share it.
private final class DepthStore: @unchecked Sendable {
    let values: UnsafeMutableBufferPointer<Float>

    init(_ values: UnsafeMutableBufferPointer<Float>) {
        self.values = values
    }

    deinit {
        values.deallocate()
    }
}

/// Owns the warp grids of a keyframe set (`PhotoWarp` offsets, full-resolution pixels).
private final class WarpStore: @unchecked Sendable {
    let values: UnsafeMutableBufferPointer<SIMD2<Float>>

    init(count: Int) {
        values = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(capacity: max(1, count))
        values.initialize(repeating: .zero)
    }

    deinit {
        values.deallocate()
    }
}
