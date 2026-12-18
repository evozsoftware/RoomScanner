import Foundation
import simd

/// The raw capture of one 3D scan: keyframe photos with their depth maps, the depth-frame stream,
/// ARKit's mesh, and a manifest. It lives in tmp while scanning and is copied into the library when the
/// scan is saved with "Keep raw capture", so the scan can be processed again later.
///
/// Layout: capture.json (manifest), scaffold.bin (ARKit's mesh, MeshArchive format), depth.bin
/// (DepthMap records back to back), keyframes/kf_NNNN.{jpg|heic} + kf_NNNN.dmap.
struct CaptureFolder: Sendable, Hashable {
    let url: URL

    var keyframesFolder: URL { url.appendingPathComponent("keyframes", isDirectory: true) }
    var depthFramesURL: URL { url.appendingPathComponent("depth.bin") }
    var scaffoldURL: URL { url.appendingPathComponent("scaffold.bin") }
    var manifestURL: URL { url.appendingPathComponent("capture.json") }

    /// Captures of the current app run; cleared at the next launch.
    static var temporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Capture", isDirectory: true)
    }

    static func makeTemporary() -> CaptureFolder {
        CaptureFolder(url: temporaryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true))
    }

    /// True when the capture is complete enough to process again (manifest and ARKit mesh written at Finish).
    var isComplete: Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: manifestURL.path) && manager.fileExists(atPath: scaffoldURL.path)
    }

    // MARK: - Manifest

    private struct Manifest: Codable {
        var version: Int
        var keyframes: [KeyframeRecord]
    }

    private struct KeyframeRecord: Codable {
        let id: Int
        let image: String
        let depth: String
        let transform: [Float]
        let intrinsics: [Float]
        let width: Int
        let height: Int
        let depthTransform: [Float]
        let depthIntrinsics: [Float]
        let depthWidth: Int
        let depthHeight: Int
        let timestamp: Double
        let motionBlur: Float
    }

    func writeManifest(keyframes: [Keyframe]) throws {
        let records = keyframes.map { (k: Keyframe) -> KeyframeRecord in
            KeyframeRecord(
                id: k.id,
                image: k.imageURL.lastPathComponent,
                depth: k.depthURL.lastPathComponent,
                transform: k.cameraTransform.floats,
                intrinsics: k.intrinsics.floats,
                width: k.imageWidth,
                height: k.imageHeight,
                depthTransform: k.depthTransform.floats,
                depthIntrinsics: [k.depthIntrinsics.x, k.depthIntrinsics.y, k.depthIntrinsics.z, k.depthIntrinsics.w],
                depthWidth: k.depthWidth,
                depthHeight: k.depthHeight,
                timestamp: k.timestamp,
                motionBlur: k.motionBlur
            )
        }
        let data = try JSONEncoder().encode(Manifest(version: 1, keyframes: records))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: manifestURL, options: .atomic)
    }

    /// The keyframes listed in the manifest whose photo and depth files exist.
    func loadKeyframes() throws -> [Keyframe] {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        let manager = FileManager.default
        let folder = keyframesFolder
        return manifest.keyframes.compactMap { r -> Keyframe? in
            guard let transform = simd_float4x4(floats: r.transform),
                  let intrinsics = simd_float3x3(floats: r.intrinsics),
                  let depthTransform = simd_float4x4(floats: r.depthTransform),
                  r.depthIntrinsics.count == 4
            else { return nil }
            let imageURL = folder.appendingPathComponent(r.image)
            let depthURL = folder.appendingPathComponent(r.depth)
            guard manager.fileExists(atPath: imageURL.path), manager.fileExists(atPath: depthURL.path) else {
                return nil
            }
            let d = r.depthIntrinsics
            return Keyframe(
                id: r.id,
                imageURL: imageURL,
                depthURL: depthURL,
                cameraTransform: transform,
                intrinsics: intrinsics,
                imageWidth: r.width,
                imageHeight: r.height,
                depthTransform: depthTransform,
                depthIntrinsics: SIMD4<Float>(d[0], d[1], d[2], d[3]),
                depthWidth: r.depthWidth,
                depthHeight: r.depthHeight,
                timestamp: r.timestamp,
                motionBlur: r.motionBlur
            )
        }
    }

    // MARK: - ARKit's mesh

    func writeScaffold(_ mesh: CapturedMesh) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try mesh.archived().write(to: scaffoldURL, options: .atomic)
    }

    /// ARKit's mesh as captured (no colors). Its anchor chunks are not stored.
    func loadScaffold() throws -> CapturedMesh {
        try CapturedMesh.unarchive(Data(contentsOf: scaffoldURL, options: .mappedIfSafe))
    }

    // MARK: - Depth frames

    /// The depth-frame stream, memory-mapped. Nil when there is none.
    func depthFrames() -> DepthFrameFile? {
        guard let data = try? Data(contentsOf: depthFramesURL, options: .alwaysMapped) else { return nil }
        let offsets = DepthMap.recordOffsets(in: data)
        guard !offsets.isEmpty else { return nil }
        return DepthFrameFile(data: data, offsets: offsets)
    }

    // MARK: - Size

    func byteCount() -> Int64 {
        Self.byteCount(of: url)
    }

    static func byteCount(of folder: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }
}

/// A capture's depth-frame stream (depth.bin), decoded one frame at a time.
struct DepthFrameFile: Sendable {
    let data: Data
    let offsets: [Int]

    var count: Int { offsets.count }

    func frame(_ i: Int) -> DepthMap? {
        guard i >= 0, i < offsets.count else { return nil }
        return DepthMap.decode(data, at: offsets[i])
    }

    /// The camera position of frame i, read from its record header without decoding the depth
    /// (magic, width, height and timestamp take 16 bytes; the translation is floats 12–14 of the
    /// column-major transform).
    func position(_ i: Int) -> SIMD3<Float>? {
        guard i >= 0, i < offsets.count else { return nil }
        var reader = BinaryReader(data: data, offset: offsets[i] + 16 + 12 * 4)
        guard let x = reader.f32(), let y = reader.f32(), let z = reader.f32() else { return nil }
        return SIMD3<Float>(x, y, z)
    }

    /// Timestamp and camera-to-world of frame i, read from its record header without decoding the depth.
    func header(_ i: Int) -> (timestamp: Double, transform: simd_float4x4)? {
        guard i >= 0, i < offsets.count else { return nil }
        var reader = BinaryReader(data: data, offset: offsets[i] + 8)
        guard let timestamp = reader.f64() else { return nil }
        var floats: [Float] = []
        floats.reserveCapacity(16)
        for _ in 0..<16 {
            guard let value = reader.f32() else { return nil }
            floats.append(value)
        }
        guard let transform = simd_float4x4(floats: floats) else { return nil }
        return (timestamp, transform)
    }
}
