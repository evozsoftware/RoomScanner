import Foundation
import simd

enum MeshArchiveError: LocalizedError {
    case badFormat

    var errorDescription: String? { "The saved scan file is damaged or from an unsupported version." }
}

/// Compact binary format for saving a CapturedMesh inside the app library.
/// Layout (little endian): magic, version, vertexCount, indexCount, boundsMin(3f), boundsMax(3f),
/// positions(3f each), normals(3f each), indices(u32), faceClasses(u8), vertexClasses(u8).
/// Version 2 appends flags (u32) and, when bit 0 is set, vertexCount × RGB (u8, sRGB photo colors).
/// Version 3 adds flag bit 1, the textured mesh: vertexCount, indexCount, atlasWidth, atlasHeight (u32),
/// positions(3f), normals(3f), uvs(2f), indices(u32), faceClasses(u8). The atlas JPEG is stored next
/// to the archive (see ScanStore). Version 4 adds flag bit 2: after the textured mesh, the keyframe id
/// (i32, −1 = no photo) of every textured face. Older versions still load.
extension CapturedMesh {
    private static let magic: UInt32 = 0x3143_5352 // "RSC1"
    private static let currentVersion: UInt32 = 4
    private static let photoColorsFlag: UInt32 = 1
    private static let texturedFlag: UInt32 = 2
    private static let faceKeyframesFlag: UInt32 = 4

    func archived() -> Data {
        var data = Data()
        let texturedBytes = textured.map { $0.vertexCount * 32 + $0.indices.count * 4 + $0.triangleCount + 16 } ?? 0
        data.reserveCapacity(44 + vertexCount * 28 + indices.count * 4 + faceClasses.count + texturedBytes)

        func put<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func put3(_ v: SIMD3<Float>) {
            put(v.x); put(v.y); put(v.z)
        }

        put(Self.magic)
        put(Self.currentVersion)
        put(UInt32(vertexCount))
        put(UInt32(indices.count))
        put3(boundsMin)
        put3(boundsMax)
        for v in vertices { put3(v) }
        for n in normals { put3(n) }
        for i in indices { put(i) }
        data.append(contentsOf: faceClasses.map { UInt8($0.rawValue) })
        data.append(contentsOf: vertexClasses.map { UInt8($0.rawValue) })

        // v2: flags + photo colors
        let photo = hasPhotoColors ? photoColors : nil
        var flags: UInt32 = 0
        if photo != nil { flags |= Self.photoColorsFlag }
        if textured != nil { flags |= Self.texturedFlag }
        let faceKeyframes: [Int32] = textured.map { $0.faceKeyframes.count == $0.triangleCount ? $0.faceKeyframes : [] } ?? []
        if !faceKeyframes.isEmpty { flags |= Self.faceKeyframesFlag }
        put(flags)
        if let photo {
            var rgb = [UInt8]()
            rgb.reserveCapacity(vertexCount * 3)
            for c in photo {
                rgb.append(ColorMath.byte(c.x))
                rgb.append(ColorMath.byte(c.y))
                rgb.append(ColorMath.byte(c.z))
            }
            data.append(contentsOf: rgb)
        }

        // v3: textured mesh
        if let textured {
            put(UInt32(textured.vertexCount))
            put(UInt32(textured.indices.count))
            put(UInt32(textured.atlasWidth))
            put(UInt32(textured.atlasHeight))
            for p in textured.positions { put3(p) }
            for n in textured.normals { put3(n) }
            for uv in textured.uvs {
                put(uv.x)
                put(uv.y)
            }
            for i in textured.indices { put(i) }
            data.append(contentsOf: textured.faceClasses.map { UInt8($0.rawValue) })
            // v4: the keyframe of every textured face
            for k in faceKeyframes { put(k) }
        }
        return data
    }

    /// Reads an archive. `atlasJPEG` is the texture stored next to it; without it the textured
    /// mesh is skipped and the scan opens with vertex colors.
    static func unarchive(_ data: Data, atlasJPEG: Data? = nil) throws -> CapturedMesh {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> CapturedMesh in
            var offset = 0

            func need(_ bytes: Int) throws {
                if bytes < 0 || offset + bytes > raw.count { throw MeshArchiveError.badFormat }
            }
            func u32() throws -> UInt32 {
                try need(4)
                let v = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                offset += 4
                return v
            }
            func f1() throws -> Float {
                try need(4)
                let v = raw.loadUnaligned(fromByteOffset: offset, as: Float.self)
                offset += 4
                return v
            }
            func f3() throws -> SIMD3<Float> {
                try need(12)
                let v = SIMD3<Float>(
                    raw.loadUnaligned(fromByteOffset: offset, as: Float.self),
                    raw.loadUnaligned(fromByteOffset: offset + 4, as: Float.self),
                    raw.loadUnaligned(fromByteOffset: offset + 8, as: Float.self)
                )
                offset += 12
                return v
            }
            func classes(_ count: Int) throws -> [SurfaceType] {
                try need(count)
                var result = [SurfaceType]()
                result.reserveCapacity(count)
                for k in 0..<count {
                    result.append(SurfaceType(rawValue: Int(raw[offset + k])) ?? .none)
                }
                offset += count
                return result
            }
            func triangleIndices(_ count: Int, below limit: Int) throws -> [UInt32] {
                try need(count * 4)
                var result = [UInt32]()
                result.reserveCapacity(count)
                for _ in 0..<count {
                    let i = try u32()
                    if Int(i) >= limit { throw MeshArchiveError.badFormat }
                    result.append(i)
                }
                return result
            }

            guard try u32() == Self.magic else { throw MeshArchiveError.badFormat }
            let version = try u32()
            guard version >= 1, version <= Self.currentVersion else { throw MeshArchiveError.badFormat }
            let vertexCount = try Int(u32())
            let indexCount = try Int(u32())
            guard indexCount % 3 == 0 else { throw MeshArchiveError.badFormat }
            try need(vertexCount * 24)
            let boundsMin = try f3()
            let boundsMax = try f3()

            var vertices = [SIMD3<Float>]()
            vertices.reserveCapacity(vertexCount)
            for _ in 0..<vertexCount { try vertices.append(f3()) }

            var normals = [SIMD3<Float>]()
            normals.reserveCapacity(vertexCount)
            for _ in 0..<vertexCount { try normals.append(f3()) }

            let indices = try triangleIndices(indexCount, below: vertexCount)
            let faceClasses = try classes(indexCount / 3)
            let vertexClasses = try classes(vertexCount)

            var flags: UInt32 = 0
            if version >= 2 {
                flags = try u32()
            }

            var photoColors: [SIMD3<Float>]?
            if flags & Self.photoColorsFlag != 0 {
                try need(vertexCount * 3)
                var colors = [SIMD3<Float>]()
                colors.reserveCapacity(vertexCount)
                for k in 0..<vertexCount {
                    let base = offset + k * 3
                    colors.append(SIMD3<Float>(Float(raw[base]), Float(raw[base + 1]), Float(raw[base + 2])) / 255)
                }
                offset += vertexCount * 3
                photoColors = colors
            }

            var textured: TexturedMesh?
            if version >= 3, flags & Self.texturedFlag != 0 {
                let texturedVertexCount = try Int(u32())
                let texturedIndexCount = try Int(u32())
                let atlasWidth = try Int(u32())
                let atlasHeight = try Int(u32())
                guard texturedIndexCount % 3 == 0 else { throw MeshArchiveError.badFormat }
                try need(texturedVertexCount * 32)
                var positions = [SIMD3<Float>]()
                positions.reserveCapacity(texturedVertexCount)
                for _ in 0..<texturedVertexCount { try positions.append(f3()) }
                var texturedNormals = [SIMD3<Float>]()
                texturedNormals.reserveCapacity(texturedVertexCount)
                for _ in 0..<texturedVertexCount { try texturedNormals.append(f3()) }
                var uvs = [SIMD2<Float>]()
                uvs.reserveCapacity(texturedVertexCount)
                for _ in 0..<texturedVertexCount {
                    let u = try f1()
                    let v = try f1()
                    uvs.append(SIMD2<Float>(u, v))
                }
                let texturedIndices = try triangleIndices(texturedIndexCount, below: texturedVertexCount)
                let texturedClasses = try classes(texturedIndexCount / 3)
                var faceKeyframes: [Int32] = []
                if version >= 4, flags & Self.faceKeyframesFlag != 0 {
                    let texturedFaceCount = texturedIndexCount / 3
                    try need(texturedFaceCount * 4)
                    faceKeyframes.reserveCapacity(texturedFaceCount)
                    for _ in 0..<texturedFaceCount {
                        try faceKeyframes.append(Int32(bitPattern: u32()))
                    }
                }
                if let atlasJPEG, !atlasJPEG.isEmpty {
                    textured = TexturedMesh(
                        positions: positions,
                        normals: texturedNormals,
                        uvs: uvs,
                        indices: texturedIndices,
                        faceClasses: texturedClasses,
                        atlasWidth: atlasWidth,
                        atlasHeight: atlasHeight,
                        atlasJPEG: atlasJPEG,
                        faceKeyframes: faceKeyframes
                    )
                }
            }

            return CapturedMesh(
                vertices: vertices,
                normals: normals,
                indices: indices,
                faceClasses: faceClasses,
                vertexClasses: vertexClasses,
                boundsMin: boundsMin,
                boundsMax: boundsMax,
                photoColors: photoColors,
                textured: textured
            )
        }
    }
}
