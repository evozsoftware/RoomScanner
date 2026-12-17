import Foundation
import simd

/// Projection data for one keyframe at its full image resolution.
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
    let depthWidth: Int
    let depthHeight: Int
    /// Depth-map pixels per image pixel.
    let depthScaleX: Float
    let depthScaleY: Float
    /// Start of this keyframe's depth map in the shared depth buffer.
    let depthOffset: Int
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
    private let depthValues: UnsafeMutableBufferPointer<Float>

    var count: Int { cameras.count }

    /// Loads the depth maps. Keyframes whose depth file is missing or short are skipped.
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
                  let data = try? Data(contentsOf: keyframe.depthURL), data.count >= n * 4
            else { continue }
            let slice = UnsafeMutableBufferPointer(rebasing: buffer[offset..<(offset + n)])
            guard data.copyBytes(to: slice) == n * 4 else { continue }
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
        self.depthValues = buffer
    }

    deinit {
        depthValues.deallocate()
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

    /// Projects a world point into keyframe k. Returns (u, v) in full-resolution pixels and
    /// z = distance along the view axis, or nil if it is outside the near/far range.
    @inline(__always)
    func project(_ p: SIMD3<Float>, view k: Int) -> SIMD3<Float>? {
        let cam = cameras[k]
        let c = cam.worldToCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
        let z = -c.z
        guard z > Self.near, z < Self.far else { return nil }
        return SIMD3<Float>(cam.fx * c.x / z + cam.cx, cam.cy - cam.fy * c.y / z, z)
    }

    /// LiDAR depth at full-resolution pixel (u, v) of keyframe k (nearest sample). u and v must be finite.
    @inline(__always)
    func depth(view k: Int, u: Float, v: Float) -> Float {
        let cam = cameras[k]
        let x = min(max(Int(u * cam.depthScaleX), 0), cam.depthWidth - 1)
        let y = min(max(Int(v * cam.depthScaleY), 0), cam.depthHeight - 1)
        return depthValues[cam.depthOffset + y * cam.depthWidth + x]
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
        let d = depth(view: k, u: q.x, v: q.y)
        guard d > 0, abs(q.z - d) <= Self.depthTolerance(q.z) else { return nil }
        return q
    }

    /// Allowed mismatch between the mesh and the depth map, growing with distance.
    @inline(__always)
    static func depthTolerance(_ z: Float) -> Float {
        0.05 + 0.015 * z
    }

    // MARK: - Setup

    private static func makeCamera(_ keyframe: Keyframe, depthOffset: Int) -> KeyframeCamera {
        let k = keyframe.intrinsics
        let t = keyframe.cameraTransform
        let width = Float(keyframe.imageWidth)
        let height = Float(keyframe.imageHeight)
        return KeyframeCamera(
            worldToCamera: t.inverse,
            position: SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z),
            fx: k[0][0],
            fy: k[1][1],
            cx: k[2][0],
            cy: k[2][1],
            width: width,
            height: height,
            depthWidth: keyframe.depthWidth,
            depthHeight: keyframe.depthHeight,
            depthScaleX: Float(keyframe.depthWidth) / width,
            depthScaleY: Float(keyframe.depthHeight) / height,
            depthOffset: depthOffset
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
