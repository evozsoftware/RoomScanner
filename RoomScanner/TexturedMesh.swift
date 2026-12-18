import Foundation
import simd

/// The scan with a photo texture: vertices are duplicated where charts meet, and every vertex has
/// a UV into one atlas image (JPEG). UVs follow the glTF convention: origin at the top-left corner
/// of the atlas, v pointing down.
struct TexturedMesh: Sendable {
    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let uvs: [SIMD2<Float>]
    /// Triangle list, 3 indices per face.
    let indices: [UInt32]
    /// One classification per face, so "Hide ceiling" works on the textured mesh too.
    let faceClasses: [SurfaceType]
    let atlasWidth: Int
    let atlasHeight: Int
    let atlasJPEG: Data
    /// The keyframe (its id in the capture manifest) every face's texture comes from, −1 for faces no
    /// photo sees. Empty when unknown (simplified copies, scans saved by older versions).
    var faceKeyframes: [Int32] = []

    var vertexCount: Int { positions.count }
    var triangleCount: Int { indices.count / 3 }

    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = positions.first else { return (.zero, .zero) }
        var hi = lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    /// Triangle indices with faces of the given classes removed.
    func indices(excluding excluded: Set<SurfaceType>) -> [UInt32] {
        if excluded.isEmpty { return indices }
        var result: [UInt32] = []
        result.reserveCapacity(indices.count)
        for face in 0..<faceClasses.count where !excluded.contains(faceClasses[face]) {
            let base = face * 3
            result.append(indices[base])
            result.append(indices[base + 1])
            result.append(indices[base + 2])
        }
        return result
    }
}
