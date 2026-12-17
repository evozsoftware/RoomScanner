import Foundation
import simd

enum MeshArchiveError: LocalizedError {
    case badFormat

    var errorDescription: String? { "The saved scan file is damaged or from an unsupported version." }
}

/// Compact binary format for saving a CapturedMesh inside the app library.
/// Layout (little endian): magic, version, vertexCount, indexCount, boundsMin(3f), boundsMax(3f),
/// positions(3f each), normals(3f each), indices(u32), faceClasses(u8), vertexClasses(u8).
extension CapturedMesh {
    private static let magic: UInt32 = 0x3143_5352 // "RSC1"
    private static let version: UInt32 = 1

    func archived() -> Data {
        var data = Data()
        data.reserveCapacity(40 + vertexCount * 25 + indices.count * 4 + faceClasses.count)

        func put<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        func put3(_ v: SIMD3<Float>) {
            put(v.x); put(v.y); put(v.z)
        }

        put(Self.magic)
        put(Self.version)
        put(UInt32(vertexCount))
        put(UInt32(indices.count))
        put3(boundsMin)
        put3(boundsMax)
        for v in vertices { put3(v) }
        for n in normals { put3(n) }
        for i in indices { put(i) }
        data.append(contentsOf: faceClasses.map { UInt8($0.rawValue) })
        data.append(contentsOf: vertexClasses.map { UInt8($0.rawValue) })
        return data
    }

    static func unarchive(_ data: Data) throws -> CapturedMesh {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> CapturedMesh in
            var offset = 0

            func need(_ bytes: Int) throws {
                if offset + bytes > raw.count { throw MeshArchiveError.badFormat }
            }
            func u32() throws -> UInt32 {
                try need(4)
                let v = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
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

            guard try u32() == Self.magic, try u32() == Self.version else { throw MeshArchiveError.badFormat }
            let vertexCount = try Int(u32())
            let indexCount = try Int(u32())
            guard indexCount % 3 == 0 else { throw MeshArchiveError.badFormat }
            let boundsMin = try f3()
            let boundsMax = try f3()

            var vertices = [SIMD3<Float>]()
            vertices.reserveCapacity(vertexCount)
            for _ in 0..<vertexCount { try vertices.append(f3()) }

            var normals = [SIMD3<Float>]()
            normals.reserveCapacity(vertexCount)
            for _ in 0..<vertexCount { try normals.append(f3()) }

            var indices = [UInt32]()
            indices.reserveCapacity(indexCount)
            for _ in 0..<indexCount {
                let i = try u32()
                if Int(i) >= vertexCount { throw MeshArchiveError.badFormat }
                indices.append(i)
            }

            let faceCount = indexCount / 3
            try need(faceCount + vertexCount)
            var faceClasses = [SurfaceType]()
            faceClasses.reserveCapacity(faceCount)
            for k in 0..<faceCount {
                faceClasses.append(SurfaceType(rawValue: Int(raw[offset + k])) ?? .none)
            }
            offset += faceCount

            var vertexClasses = [SurfaceType]()
            vertexClasses.reserveCapacity(vertexCount)
            for k in 0..<vertexCount {
                vertexClasses.append(SurfaceType(rawValue: Int(raw[offset + k])) ?? .none)
            }
            offset += vertexCount

            return CapturedMesh(
                vertices: vertices,
                normals: normals,
                indices: indices,
                faceClasses: faceClasses,
                vertexClasses: vertexClasses,
                boundsMin: boundsMin,
                boundsMax: boundsMax
            )
        }
    }
}
