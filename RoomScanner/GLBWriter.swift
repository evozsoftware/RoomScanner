import Foundation

/// glTF 2.0 binary (.glb) writer: one mesh with POSITION, NORMAL, COLOR_0 and UInt32 indices.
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
        var jsonData = try JSONSerialization.data(withJSONObject: json, options: [])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) } // pad with spaces

        let totalLength = 12 + 8 + jsonData.count + 8 + binLength

        let handle = try openForWriting(url)
        defer { try? handle.close() }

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
}
