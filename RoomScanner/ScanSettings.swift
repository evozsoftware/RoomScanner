import Foundation

/// How the processed mesh is built.
enum MeshDetail: String, CaseIterable, Identifiable, Sendable {
    /// ARKit's live mesh: quickest, smooth, fills small holes.
    case standard
    /// Our own fusion of the raw LiDAR depth frames at 2 cm voxels.
    case high
    /// Fusion at 1 cm voxels, trusting depth mostly up to 1 m (small areas and objects up close).
    case fine

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .high: return "High"
        case .fine: return "Fine"
        }
    }

    var explanation: String {
        switch self {
        case .standard:
            return "ARKit's live mesh: quickest and smooth, about 5 cm detail. Small holes are filled in."
        case .high:
            return "Rebuilds the mesh from the raw LiDAR depth at 2 cm. Sharper edges, furniture, and objects; "
                + "Finish takes longer."
        case .fine:
            return "Rebuilds at 1 cm, trusting mostly depth from up to 1 m away. Best for small rooms and objects "
                + "scanned up close; a large room may be built at 2 cm instead to fit in memory."
        }
    }

    /// Voxel edge in meters for depth fusion, nil for ARKit's mesh.
    var voxelSize: Float? {
        switch self {
        case .standard: return nil
        case .high: return 0.02
        case .fine: return 0.01
        }
    }

    /// Depth up to this distance (meters) counts fully when fusing; farther depth counts less and less, so
    /// close-up views win wherever there are some.
    var fullWeightDepth: Float {
        switch self {
        case .standard, .high: return 1.5
        case .fine: return 1.0
        }
    }

    /// The most triangles the fused mesh keeps after simplification.
    var triangleBudget: Int {
        switch self {
        case .standard: return 0
        case .high: return 350_000
        case .fine: return 600_000
        }
    }
}

/// How a capture is turned into a model, at Finish and when reprocessing a saved scan.
struct ProcessingOptions: Sendable, Equatable {
    var meshDetail: MeshDetail
    /// Snap every photo and depth frame onto ARKit's mesh before texturing and fusion.
    var alignFrames: Bool
}

/// Scan settings in UserDefaults. ScanSettingsView edits the same keys with @AppStorage, so the
/// defaults here must match the ones there.
enum ScanSettings {
    static let highResPhotosKey = "highResPhotos"
    static let lockWhiteBalanceKey = "lockWhiteBalance"
    static let meshDetailKey = "meshDetail"
    static let alignFramesKey = "alignFrames"
    static let keepRawCaptureKey = "keepRawCapture"

    static var highResPhotos: Bool { bool(highResPhotosKey, default: true) }
    static var lockWhiteBalance: Bool { bool(lockWhiteBalanceKey, default: true) }
    static var alignFrames: Bool { bool(alignFramesKey, default: true) }
    static var keepRawCapture: Bool { bool(keepRawCaptureKey, default: true) }

    static var meshDetail: MeshDetail {
        guard let raw = UserDefaults.standard.string(forKey: meshDetailKey),
              let detail = MeshDetail(rawValue: raw)
        else { return .high }
        return detail
    }

    static var processingOptions: ProcessingOptions {
        ProcessingOptions(meshDetail: meshDetail, alignFrames: alignFrames)
    }

    private static func bool(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }
}
