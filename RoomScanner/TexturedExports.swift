import Foundation
import ModelIO

/// Writers for the textured mesh: OBJ + MTL + JPG (folder and zip) and USDZ through ModelIO.
/// The textured GLB writer is in GLBWriter.swift.
extension MeshExporter {
    // MARK: - OBJ + MTL + JPG

    /// Writes `<name>/<name>.obj`, `.mtl` and `.jpg` into Documents/Scans, then zips the folder to
    /// `<name>-obj.zip` for sharing. Returns the zip.
    static func writeTexturedOBJ(_ mesh: TexturedMesh, baseName: String, progress: @escaping Progress) throws -> URL {
        let scans = try scansDirectory()
        let folder = scans.appendingPathComponent(baseName, isDirectory: true)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let objURL = folder.appendingPathComponent(baseName + ".obj")
        let mtlURL = folder.appendingPathComponent(baseName + ".mtl")
        let jpgURL = folder.appendingPathComponent(baseName + ".jpg")
        try mesh.atlasJPEG.write(to: jpgURL)

        let mtl = """
        # RoomScanner export
        newmtl Room
        Ka 1.000 1.000 1.000
        Kd 1.000 1.000 1.000
        Ks 0.000 0.000 0.000
        d 1.0
        illum 1
        map_Kd \(baseName).jpg

        """
        try Data(mtl.utf8).write(to: mtlURL)

        // Closed explicitly before zipping (on an error the handle closes when it is released).
        let handle = try openForWriting(objURL)
        let totalLines = Double(mesh.vertexCount * 3 + mesh.triangleCount)
        var linesDone = 0
        var buffer = String()
        buffer.reserveCapacity(1 << 20)

        func flushIfNeeded(force: Bool = false) throws {
            if force || linesDone % 20_000 == 0 {
                if !buffer.isEmpty {
                    try handle.write(contentsOf: Data(buffer.utf8))
                    buffer.removeAll(keepingCapacity: true)
                }
                progress(min(0.9 * Double(linesDone) / max(totalLines, 1), 0.9))
            }
        }

        buffer += "# RoomScanner export (meters, y-up)\n"
        buffer += "# vertices: \(mesh.vertexCount) triangles: \(mesh.triangleCount)\n"
        buffer += "mtllib \(baseName).mtl\n"
        buffer += "o Room\n"
        for p in mesh.positions {
            buffer += String(format: "v %.5f %.5f %.5f\n", Double(p.x), Double(p.y), Double(p.z))
            linesDone += 1
            try flushIfNeeded()
        }
        // OBJ texture coordinates start at the bottom-left of the image.
        for uv in mesh.uvs {
            buffer += String(format: "vt %.6f %.6f\n", Double(uv.x), Double(1 - uv.y))
            linesDone += 1
            try flushIfNeeded()
        }
        for n in mesh.normals {
            buffer += String(format: "vn %.4f %.4f %.4f\n", Double(n.x), Double(n.y), Double(n.z))
            linesDone += 1
            try flushIfNeeded()
        }
        buffer += "usemtl Room\n"
        let idx = mesh.indices
        for f in 0..<mesh.triangleCount {
            let a = idx[f * 3] + 1
            let b = idx[f * 3 + 1] + 1
            let c = idx[f * 3 + 2] + 1
            buffer += "f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)\n"
            linesDone += 1
            try flushIfNeeded()
        }
        try flushIfNeeded(force: true)
        try handle.close()

        let zipURL = scans.appendingPathComponent(baseName + "-obj.zip")
        try zipFolder(folder, to: zipURL)
        return zipURL
    }

    /// Zips a folder with NSFileCoordinator (`.forUploading` produces a zip of a directory).
    static func zipFolder(_ folder: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading],
                                       error: &coordinationError) { zipURL in
            do {
                try FileManager.default.copyItem(at: zipURL, to: destination)
            } catch {
                copyError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
    }

    // MARK: - USDZ

    /// Writes a textured USDZ with ModelIO. Returns false when the written file does not contain the
    /// texture image (ModelIO did not embed it); the caller then falls back to vertex colors.
    static func writeTexturedUSDZ(_ mesh: TexturedMesh, to url: URL, progress: @escaping Progress) throws -> Bool {
        guard MDLAsset.canExportFileExtension("usdz") else { throw MeshExportError.usdzUnsupported }

        let textureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomTexture-\(UUID().uuidString).jpg")
        try mesh.atlasJPEG.write(to: textureURL)
        defer { try? FileManager.default.removeItem(at: textureURL) }

        // ModelIO and USD put the texture origin at the bottom-left: flip v.
        var interleaved: [Float] = []
        interleaved.reserveCapacity(mesh.vertexCount * 8)
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            let n = mesh.normals[i]
            let uv = mesh.uvs[i]
            interleaved.append(contentsOf: [p.x, p.y, p.z, n.x, n.y, n.z, uv.x, 1 - uv.y])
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
        descriptor.attributes[2] = MDLVertexAttribute(name: MDLVertexAttributeTextureCoordinate,
                                                      format: .float2, offset: 24, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 32)

        let material = MDLMaterial(name: "RoomMaterial", scatteringFunction: MDLPhysicallyPlausibleScatteringFunction())
        material.setProperty(MDLMaterialProperty(name: "baseColor", semantic: .baseColor, url: textureURL))
        material.setProperty(MDLMaterialProperty(name: "roughness", semantic: .roughness, float: 1))
        material.setProperty(MDLMaterialProperty(name: "metallic", semantic: .metallic, float: 0))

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

        return zipEntryNames(url).contains { name in
            let lower = name.lowercased()
            return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png")
        }
    }

    /// File names inside a zip archive (a USDZ is one), read from its central directory.
    static func zipEntryNames(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 22 else { return [] }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [String] in
            let count = raw.count
            // End-of-central-directory record: signature 0x06054b50 within the last 64 KiB.
            var end = -1
            var i = count - 22
            let lowest = max(0, count - 22 - 65_535)
            while i >= lowest {
                if raw.loadUnaligned(fromByteOffset: i, as: UInt32.self) == 0x0605_4B50 {
                    end = i
                    break
                }
                i -= 1
            }
            guard end >= 0 else { return [] }
            let entries = Int(raw.loadUnaligned(fromByteOffset: end + 10, as: UInt16.self))
            var offset = Int(raw.loadUnaligned(fromByteOffset: end + 16, as: UInt32.self))
            var names: [String] = []
            for _ in 0..<entries {
                guard offset >= 0, offset + 46 <= count,
                      raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self) == 0x0201_4B50
                else { break }
                let nameLength = Int(raw.loadUnaligned(fromByteOffset: offset + 28, as: UInt16.self))
                let extraLength = Int(raw.loadUnaligned(fromByteOffset: offset + 30, as: UInt16.self))
                let commentLength = Int(raw.loadUnaligned(fromByteOffset: offset + 32, as: UInt16.self))
                guard offset + 46 + nameLength <= count else { break }
                let nameBytes = UnsafeRawBufferPointer(rebasing: raw[(offset + 46)..<(offset + 46 + nameLength)])
                names.append(String(decoding: nameBytes, as: UTF8.self))
                offset += 46 + nameLength + extraLength + commentLength
            }
            return names
        }
    }
}
