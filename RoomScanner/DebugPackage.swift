import CoreGraphics
import Foundation
import ImageIO
import simd

/// One zip with everything needed to look into a scan on a PC (tools/scandebug.py), written to
/// Documents/Scans as `RoomScan-<date>-debug.zip`. Inside one folder:
/// - report.json: app build, device, settings, mesh numbers, processing notes, the file list.
/// - mesh.bin (MeshArchive) and atlas.jpg: the model as shown, with photo colors, the texture, and the
///   keyframe of every textured face.
/// From the raw capture, when the scan has one: capture.json (keyframe cameras), processing.json (the
/// last processing run: alignment, fusion, gains, timings), scaffold.bin (ARKit's mesh), depth_frames.json
/// (time and camera of every depth frame), photos/<keyframe>.jpg (long side 1024 px, sensor orientation
/// like the originals), and depth/<keyframe>.depth (the keyframe's depth map: raw DEFLATE of UInt16
/// little-endian samples, millimeters in the low 14 bits and ARKit's confidence in the top 2).
enum DebugPackage {
    static let photoSize = 1024
    static let photoQuality = 0.8

    /// Which app build made the package and on what device.
    struct AppInfo: Codable, Sendable {
        let version: String
        let build: String
        /// Short git commit the app was built from (set by the GitHub Actions build), empty otherwise.
        let commit: String
        let device: String
        let system: String

        static func current() -> AppInfo {
            let bundle = Bundle.main
            var system = utsname()
            uname(&system)
            let machine = withUnsafeBytes(of: &system.machine) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let os = ProcessInfo.processInfo.operatingSystemVersion
            return AppInfo(
                version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
                build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
                commit: bundle.object(forInfoDictionaryKey: "RSBuildCommit") as? String ?? "",
                device: machine,
                system: "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            )
        }

        /// One line for the Help screen, e.g. "Version 1.0 (1) · build 2f8beb7".
        var summary: String {
            var text = "Version \(version) (\(build))"
            if !commit.isEmpty { text += " · build \(commit)" }
            return text
        }
    }

    private struct Report: Encodable {
        struct Textured: Encodable {
            let vertices: Int
            let triangles: Int
            let atlasWidth: Int
            let atlasHeight: Int
            let atlasBytes: Int
            let facesWithPhoto: Int
            let facesWithoutPhoto: Int
            let photosUsed: Int
        }

        struct Capture: Encodable {
            let keyframes: Int
            let depthFrames: Int
            let bytes: Int64
            let photos: Int
            let depthMaps: Int
            let hasProcessingReport: Bool
        }

        let format = 1
        let created: Date
        let name: String?
        let app: AppInfo
        /// The scan settings now (processing.json has the ones this model was built with).
        let currentSettings: [String: String]
        let vertices: Int
        let triangles: Int
        let boundsMin: [Float]
        let boundsMax: [Float]
        let hasPhotoColors: Bool
        let surfaceTypes: [String: Int]
        let textured: Textured?
        let notes: [String]
        let capture: Capture?
        let files: [String]
    }

    private struct DepthFrameRecord: Encodable {
        let t: Double
        let transform: [Float]
    }

    /// Writes the package and returns the zip. Call off the main thread.
    static func write(mesh: CapturedMesh, capture: CaptureFolder?, name: String?, info: AppInfo,
                      progress: @escaping @Sendable (Double) -> Void) throws -> URL {
        guard !mesh.isEmpty else { throw MeshExportError.emptyMesh }
        let manager = FileManager.default
        let base = MeshExporter.baseName(for: Date()) + "-debug"
        let work = manager.temporaryDirectory.appendingPathComponent("Debug-\(UUID().uuidString)", isDirectory: true)
        let folder = work.appendingPathComponent(base, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: work) }

        progress(0)
        var files: [String] = []
        try mesh.archived().write(to: folder.appendingPathComponent("mesh.bin"))
        files.append("mesh.bin")
        if let textured = mesh.textured {
            try textured.atlasJPEG.write(to: folder.appendingPathComponent("atlas.jpg"))
            files.append("atlas.jpg")
        }
        progress(0.1)

        var captureSummary: Report.Capture?
        if let capture, capture.isComplete {
            captureSummary = try writeCapture(capture, into: folder, files: &files) { value in
                progress(0.1 + 0.75 * value)
            }
        }

        files.append("report.json")
        let report = makeReport(mesh, name: name, info: info, capture: captureSummary, files: files)
        try ProcessingReport.makeEncoder().encode(report).write(to: folder.appendingPathComponent("report.json"))
        progress(0.88)

        let zipURL = try MeshExporter.scansDirectory().appendingPathComponent(base + ".zip")
        try MeshExporter.zipFolder(folder, to: zipURL)
        progress(1)
        return zipURL
    }

    // MARK: - Raw capture

    private static func writeCapture(_ capture: CaptureFolder, into folder: URL, files: inout [String],
                                     progress: @escaping @Sendable (Double) -> Void) throws -> Report.Capture {
        let manager = FileManager.default
        for source in [capture.manifestURL, capture.scaffoldURL, capture.processingReportURL]
        where manager.fileExists(atPath: source.path) {
            try manager.copyItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent))
            files.append(source.lastPathComponent)
        }

        // The camera path: time and camera of every depth frame.
        var depthFrameCount = 0
        if let frames = capture.depthFrames() {
            depthFrameCount = frames.count
            var records: [DepthFrameRecord] = []
            records.reserveCapacity(frames.count)
            for i in 0..<frames.count {
                guard let header = frames.header(i) else { continue }
                records.append(DepthFrameRecord(t: header.timestamp, transform: header.transform.floats))
            }
            let encoder = JSONEncoder()
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf",
                                                                          negativeInfinity: "-inf", nan: "nan")
            try encoder.encode(records).write(to: folder.appendingPathComponent("depth_frames.json"))
            files.append("depth_frames.json")
        }
        progress(0.05)

        // Small copies of the photos and the depth maps of the keyframes.
        let keyframes = (try? capture.loadKeyframes()) ?? []
        let photos = folder.appendingPathComponent("photos", isDirectory: true)
        let depth = folder.appendingPathComponent("depth", isDirectory: true)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        try manager.createDirectory(at: depth, withIntermediateDirectories: true)
        let written = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(1, keyframes.count * 2))
        written.initialize(repeating: 0)
        defer { written.deallocate() }
        let counter = ProgressCounter(total: keyframes.count, from: 0.05, to: 1, report: progress)
        DispatchQueue.concurrentPerform(iterations: keyframes.count) { i in
            defer { counter.advance() }
            let keyframe = keyframes[i]
            autoreleasepool {
                let photoName = keyframe.imageURL.deletingPathExtension().lastPathComponent + ".jpg"
                if writePhoto(keyframe.imageURL, to: photos.appendingPathComponent(photoName)) {
                    written[i * 2] = 1
                }
                let depthName = keyframe.depthURL.deletingPathExtension().lastPathComponent + ".depth"
                if writeDepth(keyframe.depthURL, to: depth.appendingPathComponent(depthName)) {
                    written[i * 2 + 1] = 1
                }
            }
        }
        var photoCount = 0
        var depthCount = 0
        for i in 0..<keyframes.count {
            photoCount += Int(written[i * 2])
            depthCount += Int(written[i * 2 + 1])
        }
        if photoCount > 0 { files.append("photos/") }
        if depthCount > 0 { files.append("depth/") }

        return Report.Capture(keyframes: keyframes.count, depthFrames: depthFrameCount, bytes: capture.byteCount(),
                              photos: photoCount, depthMaps: depthCount,
                              hasProcessingReport: manager.fileExists(atPath: capture.processingReportURL.path))
    }

    /// The photo downsampled to `photoSize`, in sensor orientation (no EXIF rotation), as JPEG.
    private static func writePhoto(_ source: URL, to destination: URL) -> Bool {
        guard let image = RGBAImage.loadCGImage(source, maxPixelSize: photoSize),
              let output = CGImageDestinationCreateWithURL(destination as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return false }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: photoQuality]
        CGImageDestinationAddImage(output, image, options as CFDictionary)
        return CGImageDestinationFinalize(output)
    }

    /// The depth samples as raw DEFLATE (Apple's zlib encoder writes no header), which Python's zlib reads.
    private static func writeDepth(_ source: URL, to destination: URL) -> Bool {
        guard let data = try? Data(contentsOf: source), let map = DepthMap.decode(data) else { return false }
        let raw = map.values.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let compressed = try? (raw as NSData).compressed(using: .zlib) as Data else { return false }
        return (try? compressed.write(to: destination)) != nil
    }

    // MARK: - Report

    private static func makeReport(_ mesh: CapturedMesh, name: String?, info: AppInfo, capture: Report.Capture?,
                                   files: [String]) -> Report {
        var surfaceTypes: [String: Int] = [:]
        for type in mesh.faceClasses {
            surfaceTypes[type.name, default: 0] += 1
        }
        var textured: Report.Textured?
        if let t = mesh.textured {
            let withPhoto = t.faceKeyframes.filter { $0 >= 0 }.count
            textured = Report.Textured(
                vertices: t.vertexCount,
                triangles: t.triangleCount,
                atlasWidth: t.atlasWidth,
                atlasHeight: t.atlasHeight,
                atlasBytes: t.atlasJPEG.count,
                facesWithPhoto: withPhoto,
                facesWithoutPhoto: t.faceKeyframes.isEmpty ? 0 : t.faceKeyframes.count - withPhoto,
                photosUsed: Set(t.faceKeyframes.filter { $0 >= 0 }).count
            )
        }
        let settings: [String: String] = [
            "meshDetail": ScanSettings.meshDetail.rawValue,
            "alignFrames": String(ScanSettings.alignFrames),
            "highResPhotos": String(ScanSettings.highResPhotos),
            "lockWhiteBalance": String(ScanSettings.lockWhiteBalance),
            "keepRawCapture": String(ScanSettings.keepRawCapture),
        ]
        return Report(
            created: Date(),
            name: name,
            app: info,
            currentSettings: settings,
            vertices: mesh.vertexCount,
            triangles: mesh.triangleCount,
            boundsMin: [mesh.boundsMin.x, mesh.boundsMin.y, mesh.boundsMin.z],
            boundsMax: [mesh.boundsMax.x, mesh.boundsMax.y, mesh.boundsMax.z],
            hasPhotoColors: mesh.hasPhotoColors,
            surfaceTypes: surfaceTypes,
            textured: textured,
            notes: mesh.processingNotes,
            capture: capture,
            files: files
        )
    }
}
