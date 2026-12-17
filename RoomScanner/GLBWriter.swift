import Foundation
import simd

/// glTF 2.0 binary (.glb) writers: one mesh with POSITION, NORMAL and either COLOR_0 (vertex colors)
/// or TEXCOORD_0 plus the embedded atlas JPEG (textured), and UInt32 indices.
extension MeshExporter {
    static func writeGLB(_ mesh: CapturedMesh, colorMode: MeshColorMode, to url: URL,
                         progress: @escaping Progress) throws {
        let n = mesh.vertexCount
        let indexCount = mesh.indices.count
        let vec3Bytes = n * 12
        let indexBytes = indexCount * 4
        let binLength = vec3Bytes * 3 + indexBytes // already 4-byte aligned

        // MARK: JSON chunk
        let bmin = mesh.boundsMin
        let bmax = mesh.boundsMax
        let json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "RoomScanner"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": "Room"]],
            "meshes": [[
                "name": "Room",
                "primitives": [[
                    "attributes": ["POSITION": 0, "NORMAL": 1, "COLOR_0": 2],
                    "indices": 3,
                    "material": 0,
                    "mode": 4,
                ]],
            ]],
            "materials": [[
                "name": "Room",
                "doubleSided": true,
                "pbrMetallicRoughness": [
                    "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
                    "metallicFactor": 0.0,
                    "roughnessFactor": 1.0,
                ],
            ]],
            "buffers": [["byteLength": binLength]],
            "bufferViews": [
                ["buffer": 0, "byteOffset": 0, "byteLength": vec3Bytes, "target": 34962],
                ["buffer": 0, "byteOffset": vec3Bytes, "byteLength": vec3Bytes, "target": 34962],
                ["buffer": 0, "byteOffset": vec3Bytes * 2, "byteLength": vec3Bytes, "target": 34962],
                ["buffer": 0, "byteOffset": vec3Bytes * 3, "byteLength": indexBytes, "target": 34963],
            ],
            "accessors": [
                [
                    "bufferView": 0, "componentType": 5126, "count": n, "type": "VEC3",
                    "min": [Double(bmin.x), Double(bmin.y), Double(bmin.z)],
                    "max": [Double(bmax.x), Double(bmax.y), Double(bmax.z)],
                ],
                ["bufferView": 1, "componentType": 5126, "count": n, "type": "VEC3"],
                ["bufferView": 2, "componentType": 5126, "count": n, "type": "VEC3"],
                ["bufferView": 3, "componentType": 5125, "count": indexCount, "type": "SCALAR"],
            ],
        ]

        let handle = try openForWriting(url)
        defer { try? handle.close() }
        try writeGLBHeader(json: json, binLength: binLength, to: handle)

        // MARK: BIN chunk (streamed)
        // glTF COLOR_0 is linear; photo colors are converted from sRGB.
        let colors = mesh.linearVertexColors(for: colorMode)
        let total = Double(n * 3 + indexCount / 3)
        var done = 0
        let chunk = 50_000
        var data = Data()
        data.reserveCapacity(chunk * 12)

        func flush() throws {
            try handle.write(contentsOf: data)
            data.removeAll(keepingCapacity: true)
            progress(min(Double(done) / max(total, 1), 0.99))
        }

        for array in [mesh.vertices, mesh.normals, colors] {
            for v in array {
                append(v.x, to: &data)
                append(v.y, to: &data)
                append(v.z, to: &data)
                done += 1
                if done % chunk == 0 { try flush() }
            }
        }
        try flush()

        for (i, index) in mesh.indices.enumerated() {
            append(index.littleEndian, to: &data)
            if i % 3 == 2 {
                done += 1
                if done % chunk == 0 { try flush() }
            }
        }
        try flush()
    }

    /// Textured GLB: POSITION, NORMAL, TEXCOORD_0, indices and the atlas JPEG in the BIN chunk.
    /// The material is unlit (KHR_materials_unlit) because the photos already contain the lighting;
    /// viewers without the extension fall back to the plain base-color texture.
    static func writeTexturedGLB(_ mesh: TexturedMesh, to url: URL, progress: @escaping Progress) throws {
        let n = mesh.vertexCount
        let indexCount = mesh.indices.count
        let vec3Bytes = n * 12
        let vec2Bytes = n * 8
        let indexBytes = indexCount * 4
        let imageOffset = vec3Bytes * 2 + vec2Bytes + indexBytes
        let imageBytes = mesh.atlasJPEG.count
        let imagePadding = (4 - imageBytes % 4) % 4
        let binLength = imageOffset + imageBytes + imagePadding
        let bounds = mesh.bounds

        let primitive: [String: Any] = [
            "attributes": ["POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2],
            "indices": 3,
            "material": 0,
            "mode": 4,
        ]
        let material: [String: Any] = [
            "name": "Room",
            "doubleSided": true,
            "pbrMetallicRoughness": [
                "baseColorTexture": ["index": 0],
                "metallicFactor": 0.0,
                "roughnessFactor": 1.0,
            ] as [String: Any],
            "extensions": ["KHR_materials_unlit": [String: Any]()],
        ]
        let bufferViews: [[String: Any]] = [
            ["buffer": 0, "byteOffset": 0, "byteLength": vec3Bytes, "target": 34962],
            ["buffer": 0, "byteOffset": vec3Bytes, "byteLength": vec3Bytes, "target": 34962],
            ["buffer": 0, "byteOffset": vec3Bytes * 2, "byteLength": vec2Bytes, "target": 34962],
            ["buffer": 0, "byteOffset": vec3Bytes * 2 + vec2Bytes, "byteLength": indexBytes, "target": 34963],
            ["buffer": 0, "byteOffset": imageOffset, "byteLength": imageBytes],
        ]
        let accessors: [[String: Any]] = [
            [
                "bufferView": 0, "componentType": 5126, "count": n, "type": "VEC3",
                "min": [Double(bounds.min.x), Double(bounds.min.y), Double(bounds.min.z)],
                "max": [Double(bounds.max.x), Double(bounds.max.y), Double(bounds.max.z)],
            ],
            ["bufferView": 1, "componentType": 5126, "count": n, "type": "VEC3"],
            ["bufferView": 2, "componentType": 5126, "count": n, "type": "VEC2"],
            ["bufferView": 3, "componentType": 5125, "count": indexCount, "type": "SCALAR"],
        ]
        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "RoomScanner"],
            "extensionsUsed": ["KHR_materials_unlit"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": "Room"]],
            "meshes": [["name": "Room", "primitives": [primitive]]],
            "materials": [material],
        ]
        // LINEAR / LINEAR_MIPMAP_LINEAR, CLAMP_TO_EDGE
        let samplers: [[String: Int]] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        let textures: [[String: Int]] = [["sampler": 0, "source": 0]]
        let images: [[String: Any]] = [["bufferView": 4, "mimeType": "image/jpeg"]]
        let buffers: [[String: Int]] = [["byteLength": binLength]]
        json["samplers"] = samplers
        json["textures"] = textures
        json["images"] = images
        json["buffers"] = buffers
        json["bufferViews"] = bufferViews
        json["accessors"] = accessors

        let handle = try openForWriting(url)
        defer { try? handle.close() }
        try writeGLBHeader(json: json, binLength: binLength, to: handle)

        let total = Double(n * 3 + indexCount / 3 + 1)
        var done = 0
        let chunk = 50_000
        var data = Data()
        data.reserveCapacity(chunk * 12)

        func flush() throws {
            try handle.write(contentsOf: data)
            data.removeAll(keepingCapacity: true)
            progress(min(Double(done) / max(total, 1), 0.99))
        }

        for array in [mesh.positions, mesh.normals] {
            for v in array {
                append(v.x, to: &data)
                append(v.y, to: &data)
                append(v.z, to: &data)
                done += 1
                if done % chunk == 0 { try flush() }
            }
        }
        for uv in mesh.uvs {
            append(uv.x, to: &data)
            append(uv.y, to: &data)
            done += 1
            if done % chunk == 0 { try flush() }
        }
        try flush()

        for (i, index) in mesh.indices.enumerated() {
            append(index.littleEndian, to: &data)
            if i % 3 == 2 {
                done += 1
                if done % chunk == 0 { try flush() }
            }
        }
        try flush()

        try handle.write(contentsOf: mesh.atlasJPEG)
        if imagePadding > 0 {
            try handle.write(contentsOf: Data(repeating: 0, count: imagePadding))
        }
        progress(0.99)
    }

    /// GLB header, JSON chunk (space-padded) and the BIN chunk header.
    private static func writeGLBHeader(json: [String: Any], binLength: Int, to handle: FileHandle) throws {
        var jsonData = try JSONSerialization.data(withJSONObject: json, options: [])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        let totalLength = 12 + 8 + jsonData.count + 8 + binLength
        var header = Data()
        append(UInt32(0x4654_6C67).littleEndian, to: &header) // "glTF"
        append(UInt32(2).littleEndian, to: &header)
        append(UInt32(totalLength).littleEndian, to: &header)
        append(UInt32(jsonData.count).littleEndian, to: &header)
        append(UInt32(0x4E4F_534A).littleEndian, to: &header) // "JSON"
        header.append(jsonData)
        append(UInt32(binLength).littleEndian, to: &header)
        append(UInt32(0x004E_4942).littleEndian, to: &header) // "BIN\0"
        try handle.write(contentsOf: header)
    }
}
