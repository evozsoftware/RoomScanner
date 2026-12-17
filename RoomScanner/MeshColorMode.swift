import Foundation
import simd

/// How the mesh is colored in the preview and in exports.
enum MeshColorMode: String, CaseIterable, Identifiable, Sendable {
    /// The photo texture atlas.
    case texture
    /// Per-vertex colors blended from the camera photos.
    case photo
    /// Colors by ARKit surface classification.
    case surface
    /// One neutral gray.
    case plain

    var id: String { rawValue }

    var title: String {
        switch self {
        case .texture: return "Texture"
        case .photo: return "Photo"
        case .surface: return "Surfaces"
        case .plain: return "Plain"
        }
    }

    /// One line for the result screen: what the mode shows.
    var explanation: String {
        switch self {
        case .texture: return "Photo texture: every surface shows the sharpest photo of it."
        case .photo: return "One color per point, blended from the photos. Softer than Texture."
        case .surface: return "Colored by what ARKit recognized (see the legend)."
        case .plain: return "Uniform gray, to judge the shape."
        }
    }

    /// Photo-based modes already contain the room's lighting, so the preview shows them unlit.
    var isPhotographic: Bool {
        self == .photo || self == .texture
    }
}

/// sRGB transfer-function helpers. Photo colors are stored as sRGB; glTF COLOR_0 and SceneKit
/// vertex colors are linear.
enum ColorMath {
    @inline(__always)
    static func srgbToLinear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    static func srgbToLinear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z))
    }

    static func srgbToLinear(_ colors: [SIMD3<Float>]) -> [SIMD3<Float>] {
        colors.map { srgbToLinear($0) }
    }

    /// 0...1 to 0...255, clamped.
    @inline(__always)
    static func byte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, (v * 255).rounded())))
    }
}
