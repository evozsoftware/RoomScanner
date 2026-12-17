import Foundation

/// How many triangles an export keeps (mesh simplification before writing the file).
enum ExportDetail: String, CaseIterable, Identifiable, Sendable {
    case full
    case high
    case medium
    case low

    var id: String { rawValue }

    /// Fraction of the triangles to keep.
    var ratio: Float {
        switch self {
        case .full: return 1
        case .high: return 0.5
        case .medium: return 0.25
        case .low: return 0.1
        }
    }

    var title: String {
        switch self {
        case .full: return "Full"
        case .high: return "50%"
        case .medium: return "25%"
        case .low: return "10%"
        }
    }

    var explanation: String {
        switch self {
        case .full:
            return "Every triangle the LiDAR captured. Largest file."
        case .high:
            return "Half the triangles. Looks the same; flat walls and floors lose the most."
        case .medium:
            return "A quarter of the triangles. Good for sharing and slower PCs."
        case .low:
            return "A tenth of the triangles. Smallest file; small objects get blocky."
        }
    }
}
