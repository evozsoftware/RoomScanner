import CoreImage
import CoreVideo
import Foundation
import ImageIO
import simd

/// Camera data copied out of an ARFrame for one keyframe. It holds the frame's pixel buffers,
/// never the ARFrame itself.
struct KeyframeCapture: @unchecked Sendable {
    let image: CVPixelBuffer
    let depth: CVPixelBuffer
    let cameraTransform: simd_float4x4
    let intrinsics: simd_float3x3
    /// The camera's image resolution, which the intrinsics refer to.
    let imageWidth: Int
    let imageHeight: Int
    let timestamp: TimeInterval
    /// Estimated motion blur in full-resolution pixels.
    let motionBlur: Float
}

/// A keyframe on disk: a full-resolution JPEG in sensor (landscape) orientation plus the raw
/// Float32 LiDAR depth map (row-major, meters along the view axis).
struct Keyframe: Identifiable, Sendable {
    let id: Int
    let imageURL: URL
    let depthURL: URL
    /// Camera-to-world. ARKit camera space: +X right, +Y up, looking down -Z.
    let cameraTransform: simd_float4x4
    /// Pinhole intrinsics for imageWidth × imageHeight (fx = [0][0], fy = [1][1], cx = [2][0], cy = [2][1]).
    let intrinsics: simd_float3x3
    let imageWidth: Int
    let imageHeight: Int
    let depthWidth: Int
    let depthHeight: Int
    let timestamp: TimeInterval
    /// Estimated motion blur in full-resolution pixels (camera speed × exposure time).
    let motionBlur: Float

    var position: SIMD3<Float> {
        SIMD3(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
    }

    /// Viewing direction in world space.
    var forward: SIMD3<Float> {
        -SIMD3(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)
    }
}

/// Writes keyframes to a temporary folder per scan on its own serial queue and keeps their metadata
/// in memory. At most one keyframe is being written at a time; `submit` refuses new ones meanwhile.
final class KeyframeRecorder: @unchecked Sendable {
    /// Past this count, each new keyframe evicts the most redundant one.
    static let maxKeyframes = 300
    static let jpegQuality = 0.8

    private let queue = DispatchQueue(label: "com.DiMi3D.roomscanner.keyframes", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let lock = NSLock()

    // Guarded by `lock`.
    private var stored: [Keyframe] = []
    private var busy = false
    private var generation = 0
    private var folder: URL
    private var nextID = 0

    private struct Job {
        let generation: Int
        let folder: URL
        let id: Int
    }

    init() {
        let root = KeyframeRecorder.rootDirectory
        folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        queue.async {
            // Keyframes left over from earlier launches are stale.
            try? FileManager.default.removeItem(at: root)
        }
    }

    static var rootDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Keyframes", isDirectory: true)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored.count
    }

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }

    /// Queues a keyframe for writing. Returns false, dropping it, while the previous one is still being written.
    @discardableResult
    func submit(_ capture: KeyframeCapture) -> Bool {
        lock.lock()
        if busy {
            lock.unlock()
            return false
        }
        busy = true
        let job = Job(generation: generation, folder: folder, id: nextID)
        nextID += 1
        lock.unlock()

        queue.async { [self] in
            let keyframe = write(capture, id: job.id, to: job.folder)
            var evicted: [Keyframe] = []
            lock.lock()
            if let keyframe {
                if job.generation == generation {
                    stored.append(keyframe)
                    while stored.count > Self.maxKeyframes, let index = Self.mostRedundantIndex(in: stored) {
                        evicted.append(stored.remove(at: index))
                    }
                } else {
                    evicted.append(keyframe)
                }
            }
            busy = false
            lock.unlock()
            for old in evicted {
                try? FileManager.default.removeItem(at: old.imageURL)
                try? FileManager.default.removeItem(at: old.depthURL)
            }
        }
        return true
    }

    /// Drops all keyframes and their files (Reset / New scan).
    func reset() {
        lock.lock()
        generation += 1
        let oldFolder = folder
        folder = Self.rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        stored.removeAll()
        lock.unlock()
        queue.async {
            try? FileManager.default.removeItem(at: oldFolder)
        }
    }

    /// All stored keyframes, once the write in flight (if any) has finished.
    func keyframes() async -> [Keyframe] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                lock.lock()
                let list = stored
                lock.unlock()
                continuation.resume(returning: list)
            }
        }
    }

    // MARK: - Writing (on `queue`)

    private func write(_ capture: KeyframeCapture, id: Int, to folder: URL) -> Keyframe? {
        let name = String(format: "kf_%04d", id)
        let imageURL = folder.appendingPathComponent(name + ".jpg")
        let depthURL = folder.appendingPathComponent(name + ".depth")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let depthSize = try Self.writeDepth(capture.depth, to: depthURL) else { return nil }

            let width = CVPixelBufferGetWidth(capture.image)
            let height = CVPixelBufferGetHeight(capture.image)
            let image = CIImage(cvPixelBuffer: capture.image)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            try context.writeJPEGRepresentation(of: image, to: imageURL, colorSpace: colorSpace,
                                                options: [quality: Self.jpegQuality])

            // The intrinsics refer to the camera's image resolution; rescale them if the buffer differs.
            var intrinsics = capture.intrinsics
            if capture.imageWidth > 0, capture.imageHeight > 0,
               width != capture.imageWidth || height != capture.imageHeight {
                let sx = Float(width) / Float(capture.imageWidth)
                let sy = Float(height) / Float(capture.imageHeight)
                intrinsics[0][0] *= sx
                intrinsics[2][0] *= sx
                intrinsics[1][1] *= sy
                intrinsics[2][1] *= sy
            }

            return Keyframe(
                id: id,
                imageURL: imageURL,
                depthURL: depthURL,
                cameraTransform: capture.cameraTransform,
                intrinsics: intrinsics,
                imageWidth: width,
                imageHeight: height,
                depthWidth: depthSize.width,
                depthHeight: depthSize.height,
                timestamp: capture.timestamp,
                motionBlur: capture.motionBlur
            )
        } catch {
            try? FileManager.default.removeItem(at: imageURL)
            try? FileManager.default.removeItem(at: depthURL)
            return nil
        }
    }

    /// Writes a Float32 depth buffer as tightly packed rows. Returns its size, or nil for another pixel format.
    private static func writeDepth(_ buffer: CVPixelBuffer, to url: URL) throws -> (width: Int, height: Int)? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, rowBytes >= width * 4 else { return nil }
        var data = Data(capacity: width * height * 4)
        for y in 0..<height {
            data.append(base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self), count: width * 4)
        }
        try data.write(to: url)
        return (width, height)
    }

    // MARK: - Eviction

    /// The interior keyframe closest in pose to one of its neighbors.
    private static func mostRedundantIndex(in list: [Keyframe]) -> Int? {
        guard list.count > 2 else { return nil }
        var best: Int?
        var bestCost = Float.greatestFiniteMagnitude
        for i in 1..<(list.count - 1) {
            let cost = min(poseDistance(list[i], list[i - 1]), poseDistance(list[i], list[i + 1]))
            if cost < bestCost {
                bestCost = cost
                best = i
            }
        }
        return best
    }

    /// 1 ≈ 15 cm of movement or 12° of rotation.
    private static func poseDistance(_ a: Keyframe, _ b: Keyframe) -> Float {
        let move = simd_distance(a.position, b.position) / 0.15
        let turn = atan2(simd_length(simd_cross(a.forward, b.forward)), simd_dot(a.forward, b.forward))
        return move + turn / (12 * .pi / 180)
    }
}
