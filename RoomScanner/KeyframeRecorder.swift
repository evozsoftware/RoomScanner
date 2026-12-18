import CoreImage
import CoreVideo
import Foundation
import ImageIO
import simd

/// Camera data copied out of an ARFrame for one keyframe: the photo's pixel buffer (never the ARFrame
/// itself) and the depth map copied when the keyframe was triggered.
struct KeyframeCapture: @unchecked Sendable {
    let image: CVPixelBuffer
    /// Camera-to-world of the photo.
    let cameraTransform: simd_float4x4
    /// Intrinsics for imageWidth × imageHeight.
    let intrinsics: simd_float3x3
    let imageWidth: Int
    let imageHeight: Int
    let timestamp: TimeInterval
    /// Estimated motion blur in full-resolution pixels.
    let motionBlur: Float
    /// LiDAR depth with its own camera. For a 12 MP still it comes from the video frame that triggered it.
    let depth: DepthMap
    /// A 12 MP still (stored as HEIC) rather than a video frame (JPEG).
    let isHighResolution: Bool
}

/// A keyframe on disk: a photo in sensor (landscape) orientation plus its LiDAR depth map (DepthMap record).
struct Keyframe: Identifiable, Sendable {
    let id: Int
    let imageURL: URL
    let depthURL: URL
    /// Camera-to-world of the photo. ARKit camera space: +X right, +Y up, looking down -Z.
    var cameraTransform: simd_float4x4
    /// Pinhole intrinsics for imageWidth × imageHeight (fx = [0][0], fy = [1][1], cx = [2][0], cy = [2][1]).
    let intrinsics: simd_float3x3
    let imageWidth: Int
    let imageHeight: Int
    /// Camera-to-world of the depth map: the photo's for video frames, the triggering video frame's for
    /// 12 MP stills.
    var depthTransform: simd_float4x4
    /// Depth-map intrinsics at its own resolution: fx, fy, cx, cy.
    let depthIntrinsics: SIMD4<Float>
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

    /// Moves the photo and depth cameras by a world-space correction (photo alignment).
    func corrected(by correction: simd_float4x4) -> Keyframe {
        var copy = self
        copy.cameraTransform = correction * cameraTransform
        copy.depthTransform = correction * depthTransform
        return copy
    }
}

/// Writes keyframes into the scan's capture folder on its own serial queue and keeps their metadata in
/// memory. At most one keyframe is being written at a time; `submit` refuses new ones meanwhile.
final class KeyframeRecorder: @unchecked Sendable {
    static let jpegQuality = 0.8
    static let heicQuality = 0.75

    private let queue = DispatchQueue(label: "com.DiMi3D.roomscanner.keyframes", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let lock = NSLock()

    // Guarded by `lock`.
    private var stored: [Keyframe] = []
    private var busy = false
    private var generation = 0
    private var folder: URL?
    private var nextID = 0
    /// Keyframes written in this scan, including the ones evicted since.
    private var written = 0
    /// Past this count, each new keyframe evicts the most redundant one.
    private var maxKeyframes = 300

    private struct Job {
        let generation: Int
        let folder: URL
        let id: Int
        let maxKeyframes: Int
    }

    init() {
        let roots = [CaptureFolder.temporaryRoot,
                     FileManager.default.temporaryDirectory.appendingPathComponent("Keyframes", isDirectory: true)]
        queue.async {
            // Captures left over from earlier launches are stale (saved scans keep their own copy).
            for root in roots {
                try? FileManager.default.removeItem(at: root)
            }
        }
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored.count
    }

    /// How many keyframes this scan has written; more than `count` once the cap is reached.
    var writtenCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return written
    }

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }

    /// Starts a new keyframe list written into `folder` (nil: record nothing). The previous scan's
    /// files are not touched; they go away with their capture folder.
    func reset(folder: URL?, maxKeyframes: Int) {
        lock.lock()
        generation += 1
        self.folder = folder
        self.maxKeyframes = max(maxKeyframes, 3)
        stored.removeAll()
        nextID = 0
        written = 0
        lock.unlock()
    }

    /// Queues a keyframe for writing. Returns false, dropping it, while the previous one is still being
    /// written or no capture folder is set.
    @discardableResult
    func submit(_ capture: KeyframeCapture) -> Bool {
        lock.lock()
        guard !busy, let folder else {
            lock.unlock()
            return false
        }
        busy = true
        let job = Job(generation: generation, folder: folder, id: nextID, maxKeyframes: maxKeyframes)
        nextID += 1
        lock.unlock()

        queue.async { [self] in
            let keyframe = write(capture, id: job.id, to: job.folder)
            var evicted: [Keyframe] = []
            lock.lock()
            if let keyframe {
                if job.generation == generation {
                    stored.append(keyframe)
                    written += 1
                    while stored.count > job.maxKeyframes, let index = Self.mostRedundantIndex(in: stored) {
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

    /// Returns once the write in flight (if any) has finished.
    func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                continuation.resume()
            }
        }
    }

    // MARK: - Writing (on `queue`)

    private func write(_ capture: KeyframeCapture, id: Int, to folder: URL) -> Keyframe? {
        let name = String(format: "kf_%04d", id)
        let depthURL = folder.appendingPathComponent(name + ".dmap")
        let jpegURL = folder.appendingPathComponent(name + ".jpg")
        let heicURL = folder.appendingPathComponent(name + ".heic")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let depthData = capture.depth.encoded() else { return nil }
            try depthData.write(to: depthURL)

            let width = CVPixelBufferGetWidth(capture.image)
            let height = CVPixelBufferGetHeight(capture.image)
            let image = CIImage(cvPixelBuffer: capture.image)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            var imageURL = jpegURL
            if capture.isHighResolution {
                // HEIC keeps 12 MP stills at about half the size of a JPEG; fall back to JPEG if it fails.
                do {
                    try context.writeHEIFRepresentation(of: image, to: heicURL, format: .RGBA8,
                                                        colorSpace: colorSpace,
                                                        options: [quality: Self.heicQuality])
                    imageURL = heicURL
                } catch {
                    try context.writeJPEGRepresentation(of: image, to: jpegURL, colorSpace: colorSpace,
                                                        options: [quality: Self.jpegQuality])
                }
            } else {
                try context.writeJPEGRepresentation(of: image, to: jpegURL, colorSpace: colorSpace,
                                                    options: [quality: Self.jpegQuality])
            }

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

            let depth = capture.depth
            return Keyframe(
                id: id,
                imageURL: imageURL,
                depthURL: depthURL,
                cameraTransform: capture.cameraTransform,
                intrinsics: intrinsics,
                imageWidth: width,
                imageHeight: height,
                depthTransform: depth.transform,
                depthIntrinsics: SIMD4<Float>(depth.fx, depth.fy, depth.cx, depth.cy),
                depthWidth: depth.width,
                depthHeight: depth.height,
                timestamp: capture.timestamp,
                motionBlur: capture.motionBlur
            )
        } catch {
            try? FileManager.default.removeItem(at: jpegURL)
            try? FileManager.default.removeItem(at: heicURL)
            try? FileManager.default.removeItem(at: depthURL)
            return nil
        }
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
