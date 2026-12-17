import Foundation

/// Appends LiDAR depth frames (for the high-detail mesh and frame alignment) to the scan's depth.bin
/// on its own serial queue. At most one frame is being written at a time; `submit` refuses new ones
/// meanwhile. Frames are small (about 50 KB compressed), so ARKit's buffers are copied before submitting.
final class DepthFrameRecorder: @unchecked Sendable {
    /// About 5 minutes at the normal rate; the caller spaces frames out as the count grows.
    static let maxFrames = 2000

    private let queue = DispatchQueue(label: "com.DiMi3D.roomscanner.depthframes", qos: .utility)
    private let lock = NSLock()

    // Guarded by `lock`.
    private var busy = false
    private var generation = 0
    private var fileURL: URL?
    private var written = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return written
    }

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }

    /// Starts a new stream appended to `fileURL` (nil: record nothing).
    func reset(fileURL: URL?) {
        lock.lock()
        generation += 1
        self.fileURL = fileURL
        written = 0
        lock.unlock()
    }

    /// Queues a frame for writing. Returns false, dropping it, while the previous one is still being
    /// written, when the stream is full, or when no file is set.
    @discardableResult
    func submit(_ map: DepthMap) -> Bool {
        lock.lock()
        guard !busy, written < Self.maxFrames, let fileURL else {
            lock.unlock()
            return false
        }
        busy = true
        let jobGeneration = generation
        lock.unlock()

        queue.async { [self] in
            var ok = false
            if let record = map.encoded() {
                ok = Self.append(record, to: fileURL)
            }
            lock.lock()
            if ok && jobGeneration == generation {
                written += 1
            }
            busy = false
            lock.unlock()
        }
        return true
    }

    /// Returns once the write in flight (if any) has finished.
    func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                continuation.resume()
            }
        }
    }

    private static func append(_ record: Data, to url: URL) -> Bool {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: url.path) {
                guard manager.createFile(atPath: url.path, contents: nil) else { return false }
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: record)
            return true
        } catch {
            return false
        }
    }
}
