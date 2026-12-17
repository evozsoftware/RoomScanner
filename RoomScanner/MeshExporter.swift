import Foundation
import ModelIO

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case obj
    case ply
    case glb
    case usdz

    var id: String { rawValue }
    var fileExtension: String { rawValue }

    var title: String {
        switch self {
        case .obj: return "OBJ (colors + normals)"
        case .ply: return "PLY (binary)"
        case .glb: return "GLB (glTF binary)"
        case .usdz: return "USDZ"
        }
    }

    /// Menu title for exporting in the given color mode.
    func title(for colorMode: MeshColorMode) -> String {
        guard colorMode == .texture else { return title }
        switch self {
        case .obj: return "OBJ + MTL + JPG (zip)"
        case .ply: return "PLY (photo vertex colors)"
        case .glb: return "GLB (textured)"
        case .usdz: return "USDZ (textured)"
        }
    }

    /// What the format is good for, shown in the export sheet.
    func purpose(for colorMode: MeshColorMode) -> String {
        let textured = colorMode == .texture
        switch self {
        case .glb:
            return textured
                ? "Best choice: one file with the texture inside. Opens in Windows 3D Viewer, Blender, and web viewers."
                : "One file with colors. Opens in Windows 3D Viewer, Blender, and web viewers."
        case .obj:
            return textured
                ? "Zip with .obj, .mtl, and .jpg for Blender, MeshLab, and most 3D apps. Unzip it and keep the files together."
                : "Classic format for Blender and MeshLab. Colors are stored per vertex; some apps ignore them."
        case .usdz:
            return "Apple's format: Quick Look and AR on iPhone, iPad, and Mac."
        case .ply:
            return textured
                ? "Points and triangles with photo vertex colors (no texture) for MeshLab and CloudCompare."
                : "Points and triangles with colors for MeshLab and CloudCompare."
        }
    }

    /// Formats this device can produce.
    static var available: [ExportFormat] {
        allCases.filter { $0 != .usdz || MDLAsset.canExportFileExtension("usdz") }
    }
}

enum MeshExportError: LocalizedError {
    case emptyMesh
    case cannotCreateFile(String)
    case usdzUnsupported

    var errorDescription: String? {
        switch self {
        case .emptyMesh: return "The scan has no triangles to export."
        case .cannotCreateFile(let path): return "Could not create file at \(path)."
        case .usdzUnsupported: return "USDZ export is not supported on this device."
        }
    }
}

/// What an export produced: the file to share and, when the result differs from what was asked
/// for, a note for the user.
struct ExportResult: Sendable {
    let url: URL
    let note: String?
}

/// Writes CapturedMesh to disk. All methods are synchronous; call them off the main thread.
enum MeshExporter {
    typealias Progress = @Sendable (Double) -> Void

    static func scansDirectory() throws -> URL {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let dir = docs.appendingPathComponent("Scans", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// "RoomScan-yyyyMMdd-HHmmss"
    static func baseName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "RoomScan-\(formatter.string(from: date))"
    }

    static func makeFileURL(for format: ExportFormat, date: Date = Date()) throws -> URL {
        try scansDirectory().appendingPathComponent("\(baseName(for: date)).\(format.fileExtension)")
    }

    /// Writes the mesh in `colorMode`: the photo texture for `.texture` (GLB, OBJ + MTL + JPG, USDZ;
    /// PLY gets the photo vertex colors), otherwise that mode's vertex colors. Below full detail
    /// the mesh that the file uses is simplified first.
    static func export(_ mesh: CapturedMesh, format: ExportFormat, colorMode: MeshColorMode,
                       detail: ExportDetail = .full, progress: @escaping Progress) throws -> ExportResult {
        guard !mesh.isEmpty else { throw MeshExportError.emptyMesh }
        guard detail != .full else {
            return try write(mesh, format: format, colorMode: colorMode, progress: progress)
        }
        let usesTexture = colorMode == .texture && mesh.textured != nil && format != .ply
        // USDZ may fall back to photo vertex colors, so it needs both meshes.
        let simplified = mesh.simplified(ratio: detail.ratio,
                                         simplifyBase: !usesTexture || format == .usdz,
                                         simplifyTexture: usesTexture) { value in
            progress(value * 0.5)
        }
        return try write(simplified, format: format, colorMode: colorMode) { value in
            progress(0.5 + value * 0.5)
        }
    }

    private static func write(_ mesh: CapturedMesh, format: ExportFormat, colorMode: MeshColorMode,
                              progress: @escaping Progress) throws -> ExportResult {
        guard !mesh.isEmpty else { throw MeshExportError.emptyMesh }
        let date = Date()
        progress(0)
        if colorMode == .texture, let textured = mesh.textured, format != .ply {
            let result = try exportTextured(mesh, textured, format: format, date: date, progress: progress)
            progress(1)
            return result
        }
        let url = try makeFileURL(for: format, date: date)
        switch format {
        case .obj: try writeOBJ(mesh, colorMode: colorMode, to: url, progress: progress)
        case .ply: try writePLY(mesh, colorMode: colorMode, to: url, progress: progress)
        case .glb: try writeGLB(mesh, colorMode: colorMode, to: url, progress: progress)
        case .usdz: try writeUSDZ(mesh, colorMode: colorMode, to: url, progress: progress)
        }
        progress(1)
        return ExportResult(url: url, note: nil)
    }

    private static func exportTextured(_ mesh: CapturedMesh, _ textured: TexturedMesh, format: ExportFormat,
                                       date: Date, progress: @escaping Progress) throws -> ExportResult {
        switch format {
        case .obj:
            let zip = try writeTexturedOBJ(textured, baseName: baseName(for: date), progress: progress)
            return ExportResult(url: zip, note: nil)
        case .glb:
            let url = try makeFileURL(for: .glb, date: date)
            try writeTexturedGLB(textured, to: url, progress: progress)
            return ExportResult(url: url, note: nil)
        case .usdz:
            let url = try makeFileURL(for: .usdz, date: date)
            if try writeTexturedUSDZ(textured, to: url, progress: progress) {
                return ExportResult(url: url, note: nil)
            }
            // ModelIO did not put the image into the package: write photo vertex colors instead.
            try writeUSDZ(mesh, colorMode: .photo, to: url, progress: progress)
            return ExportResult(url: url, note: "iOS did not embed the texture image in the USDZ file, so it was "
                                + "exported with photo vertex colors instead. Use GLB or OBJ for the full texture.")
        case .ply:
            let url = try makeFileURL(for: .ply, date: date)
            try writePLY(mesh, colorMode: .photo, to: url, progress: progress)
            return ExportResult(url: url, note: nil)
        }
    }

    // MARK: - File helpers

    static func openForWriting(_ url: URL) throws -> FileHandle {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw MeshExportError.cannotCreateFile(url.path)
        }
        return try FileHandle(forWritingTo: url)
    }

    // MARK: - OBJ (streamed text)

    private static func writeOBJ(_ mesh: CapturedMesh, colorMode: MeshColorMode, to url: URL,
                                 progress: @escaping Progress) throws {
        let handle = try openForWriting(url)
        defer { try? handle.close() }

        let colors = mesh.vertexColors(for: colorMode)
        let totalLines = Double(mesh.vertexCount * 2 + mesh.triangleCount)
        var linesDone = 0
        let chunkLines = 20_000

        var buffer = String()
        buffer.reserveCapacity(1 << 20)

        func flushIfNeeded(force: Bool = false) throws {
            if force || linesDone % chunkLines == 0 {
                if !buffer.isEmpty {
                    try handle.write(contentsOf: Data(buffer.utf8))
                    buffer.removeAll(keepingCapacity: true)
                }
                progress(min(Double(linesDone) / max(totalLines, 1), 0.99))
            }
        }

        buffer += "# RoomScanner export\n"
        buffer += "# vertices: \(mesh.vertexCount) triangles: \(mesh.triangleCount)\n"
        buffer += "# vertex format: v x y z r g b (meters, y-up), colors: \(colorMode.title)\n"

        for i in 0..<mesh.vertexCount {
            let p = mesh.vertices[i]
            let c = colors[i]
            buffer += String(format: "v %.5f %.5f %.5f %.4f %.4f %.4f\n",
                             Double(p.x), Double(p.y), Double(p.z),
                             Double(c.x), Double(c.y), Double(c.z))
            linesDone += 1
            try flushIfNeeded()
        }

        for i in 0..<mesh.vertexCount {
            let n = mesh.normals[i]
            buffer += String(format: "vn %.4f %.4f %.4f\n", Double(n.x), Double(n.y), Double(n.z))
            linesDone += 1
            try flushIfNeeded()
        }

        let idx = mesh.indices
        for f in 0..<mesh.triangleCount {
            let a = idx[f * 3] + 1
            let b = idx[f * 3 + 1] + 1
            let c = idx[f * 3 + 2] + 1
            buffer += "f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n"
            linesDone += 1
            try flushIfNeeded()
        }

        try flushIfNeeded(force: true)
    }

    // MARK: - PLY (binary little endian)

    private static func writePLY(_ mesh: CapturedMesh, colorMode: MeshColorMode, to url: URL,
                                 progress: @escaping Progress) throws {
        let handle = try openForWriting(url)
        defer { try? handle.close() }

        let header = """
        ply
        format binary_little_endian 1.0
        comment RoomScanner export (meters, y-up)
        element vertex \(mesh.vertexCount)
        property float x
        property float y
        property float z
        property float nx
        property float ny
        property float nz
        property uchar red
        property uchar green
        property uchar blue
        element face \(mesh.triangleCount)
        property list uchar uint vertex_indices
        end_header

        """
        try handle.write(contentsOf: Data(header.utf8))

        let colors = mesh.vertexColors(for: colorMode)
        let total = Double(mesh.vertexCount + mesh.triangleCount)
        let chunk = 50_000
        var data = Data()
        data.reserveCapacity(chunk * 27)

        func flush(done: Int) throws {
            try handle.write(contentsOf: data)
            data.removeAll(keepingCapacity: true)
            progress(min(Double(done) / max(total, 1), 0.99))
        }

        for i in 0..<mesh.vertexCount {
            let p = mesh.vertices[i]
            let n = mesh.normals[i]
            let c = colors[i]
            append(p.x, to: &data); append(p.y, to: &data); append(p.z, to: &data)
            append(n.x, to: &data); append(n.y, to: &data); append(n.z, to: &data)
            data.append(toByte(c.x)); data.append(toByte(c.y)); data.append(toByte(c.z))
            if (i + 1) % chunk == 0 { try flush(done: i + 1) }
        }
        try flush(done: mesh.vertexCount)

        let idx = mesh.indices
        for f in 0..<mesh.triangleCount {
            data.append(UInt8(3))
            append(idx[f * 3].littleEndian, to: &data)
            append(idx[f * 3 + 1].littleEndian, to: &data)
            append(idx[f * 3 + 2].littleEndian, to: &data)
            if (f + 1) % chunk == 0 { try flush(done: mesh.vertexCount + f + 1) }
        }
        try flush(done: mesh.vertexCount + mesh.triangleCount)
    }

    @inline(__always)
    static func append<T>(_ value: T, to data: inout Data) {
        var v = value
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func toByte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, (v * 255).rounded())))
    }

    // MARK: - USDZ (ModelIO)

    private static func writeUSDZ(_ mesh: CapturedMesh, colorMode: MeshColorMode, to url: URL,
                                  progress: @escaping Progress) throws {
        guard MDLAsset.canExportFileExtension("usdz") else { throw MeshExportError.usdzUnsupported }

        let colors = mesh.vertexColors(for: colorMode)
        var interleaved: [Float] = []
        interleaved.reserveCapacity(mesh.vertexCount * 9)
        for i in 0..<mesh.vertexCount {
            let p = mesh.vertices[i]
            let n = mesh.normals[i]
            let c = colors[i]
            interleaved.append(contentsOf: [p.x, p.y, p.z, n.x, n.y, n.z, c.x, c.y, c.z])
        }
        progress(0.3)

        let allocator = MDLMeshBufferDataAllocator()
        let vertexData = interleaved.withUnsafeBufferPointer { Data(buffer: $0) }
        let indexData = mesh.indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let vertexBuffer = allocator.newBuffer(with: vertexData, type: .vertex)
        let indexBuffer = allocator.newBuffer(with: indexData, type: .index)

        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition,
                                                      format: .float3, offset: 0, bufferIndex: 0)
        descriptor.attributes[1] = MDLVertexAttribute(name: MDLVertexAttributeNormal,
                                                      format: .float3, offset: 12, bufferIndex: 0)
        descriptor.attributes[2] = MDLVertexAttribute(name: MDLVertexAttributeColor,
                                                      format: .float3, offset: 24, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 36)

        let material = MDLMaterial(name: "RoomMaterial", scatteringFunction: MDLScatteringFunction())
        let submesh = MDLSubmesh(indexBuffer: indexBuffer,
                                 indexCount: mesh.indices.count,
                                 indexType: .uInt32,
                                 geometryType: .triangles,
                                 material: material)
        let mdlMesh = MDLMesh(vertexBuffer: vertexBuffer,
                              vertexCount: mesh.vertexCount,
                              descriptor: descriptor,
                              submeshes: [submesh])
        mdlMesh.name = "Room"

        let asset = MDLAsset()
        asset.add(mdlMesh)
        progress(0.6)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try asset.export(to: url)
    }
}
