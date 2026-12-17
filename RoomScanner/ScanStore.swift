import Foundation

/// Metadata for a scan saved in the in-app library.
struct SavedScan: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    let date: Date
    let vertexCount: Int
    let triangleCount: Int
    let width: Float
    let height: Float
    let depth: Float
    /// Size of the raw capture kept with the scan for reprocessing; nil when there is none.
    var captureBytes: Int64? = nil

    var sizeDescription: String {
        String(format: "%.2f × %.2f × %.2f m", Double(width), Double(depth), Double(height))
    }
}

/// An exported mesh file (or textured-OBJ folder) in Documents/Scans.
struct ExportedFile: Identifiable, Hashable, Sendable {
    let url: URL
    let date: Date
    let byteCount: Int64
    var isDirectory = false

    var id: URL { url }
    var name: String { url.lastPathComponent }
}

/// Saved scans live in Application Support/ScanLibrary/<uuid>/{scan.json, mesh.bin, atlas.jpg, capture/}
/// (atlas.jpg only for textured scans, capture/ only when the raw capture was kept, see CaptureFolder).
/// Exports live in Documents/Scans (visible in the Files app).
@MainActor
final class ScanStore: ObservableObject {
    @Published private(set) var scans: [SavedScan] = []
    @Published private(set) var exports: [ExportedFile] = []
    @Published var errorMessage: String?

    nonisolated private static let metadataName = "scan.json"
    nonisolated private static let meshName = "mesh.bin"
    nonisolated private static let atlasName = "atlas.jpg"
    nonisolated private static let captureName = "capture"

    init() {
        refresh()
    }

    nonisolated static func libraryDirectory() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let dir = support.appendingPathComponent("ScanLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated private static func folder(for id: UUID) throws -> URL {
        try libraryDirectory().appendingPathComponent(id.uuidString, isDirectory: true)
    }

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Listing

    func refresh() {
        scans = Self.loadScanList()
        exports = Self.loadExportList()
    }

    nonisolated private static func loadScanList() -> [SavedScan] {
        guard let dir = try? libraryDirectory(),
              let folders = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return [] }
        let decoder = makeDecoder()
        return folders.compactMap { folder -> SavedScan? in
            let metaURL = folder.appendingPathComponent(metadataName)
            guard let data = try? Data(contentsOf: metaURL) else { return nil }
            return try? decoder.decode(SavedScan.self, from: data)
        }
        .sorted { $0.date > $1.date }
    }

    nonisolated private static func loadExportList() -> [ExportedFile] {
        guard let dir = try? MeshExporter.scansDirectory(),
              let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles])
        else { return [] }
        return urls.compactMap { url -> ExportedFile? in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
            let isDirectory = values?.isDirectory == true
            return ExportedFile(url: url,
                                date: values?.contentModificationDate ?? .distantPast,
                                byteCount: isDirectory ? folderSize(url) : Int64(values?.fileSize ?? 0),
                                isDirectory: isDirectory)
        }
        .sorted { $0.date > $1.date }
    }

    nonisolated private static func folderSize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Saved scans

    static func defaultName(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return "Room \(formatter.string(from: date))"
    }

    /// Saves the mesh (and its texture). With `capture`, the raw capture is copied along so the scan can
    /// be reprocessed later; APFS clones the files, so this is quick.
    @discardableResult
    func save(_ mesh: CapturedMesh, name: String, capture: CaptureFolder? = nil) async throws -> SavedScan {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let size = mesh.size
        let base = SavedScan(
            id: UUID(),
            name: trimmed.isEmpty ? Self.defaultName() : trimmed,
            date: Date(),
            vertexCount: mesh.vertexCount,
            triangleCount: mesh.triangleCount,
            width: size.x,
            height: size.y,
            depth: size.z
        )
        let scan = try await Task.detached(priority: .userInitiated) { () throws -> SavedScan in
            let folder = try Self.folder(for: base.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let textured = mesh.textured {
                try textured.atlasJPEG.write(to: folder.appendingPathComponent(Self.atlasName), options: .atomic)
            }
            try mesh.archived().write(to: folder.appendingPathComponent(Self.meshName), options: .atomic)
            var saved = base
            if let capture, capture.isComplete {
                let destination = folder.appendingPathComponent(Self.captureName, isDirectory: true)
                do {
                    try FileManager.default.copyItem(at: capture.url, to: destination)
                    saved.captureBytes = CaptureFolder.byteCount(of: destination)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                }
            }
            try Self.makeEncoder().encode(saved).write(to: folder.appendingPathComponent(Self.metadataName),
                                                       options: .atomic)
            return saved
        }.value
        refresh()
        return scan
    }

    /// Replaces a saved scan's mesh and texture (after reprocessing); name, date, and raw capture stay.
    @discardableResult
    func replaceMesh(of scan: SavedScan, with mesh: CapturedMesh) async throws -> SavedScan {
        let size = mesh.size
        let updated = SavedScan(
            id: scan.id,
            name: scan.name,
            date: scan.date,
            vertexCount: mesh.vertexCount,
            triangleCount: mesh.triangleCount,
            width: size.x,
            height: size.y,
            depth: size.z,
            captureBytes: scan.captureBytes
        )
        try await Task.detached(priority: .userInitiated) {
            let folder = try Self.folder(for: updated.id)
            let atlasURL = folder.appendingPathComponent(Self.atlasName)
            if let textured = mesh.textured {
                try textured.atlasJPEG.write(to: atlasURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: atlasURL)
            }
            try mesh.archived().write(to: folder.appendingPathComponent(Self.meshName), options: .atomic)
            try Self.makeEncoder().encode(updated).write(to: folder.appendingPathComponent(Self.metadataName),
                                                         options: .atomic)
        }.value
        refresh()
        return updated
    }

    /// The raw capture kept with a saved scan, if it is there and complete.
    nonisolated static func captureFolder(for id: UUID) -> CaptureFolder? {
        guard let directory = try? Self.folder(for: id) else { return nil }
        let capture = CaptureFolder(url: directory.appendingPathComponent(Self.captureName, isDirectory: true))
        return capture.isComplete ? capture : nil
    }

    /// Deletes a saved scan's raw capture to free space; the scan itself stays.
    func deleteCapture(of scan: SavedScan) {
        do {
            let folder = try Self.folder(for: scan.id)
            let capture = folder.appendingPathComponent(Self.captureName, isDirectory: true)
            if FileManager.default.fileExists(atPath: capture.path) {
                try FileManager.default.removeItem(at: capture)
            }
            var updated = scan
            updated.captureBytes = nil
            try Self.makeEncoder().encode(updated).write(to: folder.appendingPathComponent(Self.metadataName),
                                                         options: .atomic)
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    func loadMesh(for scan: SavedScan) async throws -> CapturedMesh {
        let id = scan.id
        return try await Task.detached(priority: .userInitiated) {
            let folder = try Self.folder(for: id)
            let data = try Data(contentsOf: folder.appendingPathComponent(Self.meshName), options: .mappedIfSafe)
            let atlas = try? Data(contentsOf: folder.appendingPathComponent(Self.atlasName))
            return try CapturedMesh.unarchive(data, atlasJPEG: atlas)
        }.value
    }

    func rename(_ scan: SavedScan, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = scan
        updated.name = trimmed
        do {
            let folder = try Self.folder(for: scan.id)
            try Self.makeEncoder().encode(updated).write(to: folder.appendingPathComponent(Self.metadataName),
                                                         options: .atomic)
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    func delete(_ scan: SavedScan) {
        do {
            try FileManager.default.removeItem(at: try Self.folder(for: scan.id))
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    // MARK: - Exported files

    func rename(_ file: ExportedFile, to newName: String) {
        var base = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard !base.isEmpty else { return }
        let ext = file.url.pathExtension
        if !ext.isEmpty, (base as NSString).pathExtension.lowercased() != ext.lowercased() {
            base += ".\(ext)"
        }
        let destination = file.url.deletingLastPathComponent().appendingPathComponent(base)
        guard destination != file.url else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                errorMessage = "A file named “\(base)” already exists."
                return
            }
            try FileManager.default.moveItem(at: file.url, to: destination)
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    func delete(_ file: ExportedFile) {
        do {
            try FileManager.default.removeItem(at: file.url)
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }
}
