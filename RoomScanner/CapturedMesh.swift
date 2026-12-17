import ARKit
import Foundation
import simd

/// Surface classification, mirroring ARMeshClassification raw values.
enum SurfaceType: Int, CaseIterable, Identifiable, Sendable {
    case none = 0
    case wall = 1
    case floor = 2
    case ceiling = 3
    case table = 4
    case seat = 5
    case window = 6
    case door = 7

    var id: Int { rawValue }

    var name: String {
        switch self {
        case .none: return "Other"
        case .wall: return "Wall"
        case .floor: return "Floor"
        case .ceiling: return "Ceiling"
        case .table: return "Table"
        case .seat: return "Seat"
        case .window: return "Window"
        case .door: return "Door"
        }
    }

    /// Linear RGB, 0...1.
    var color: SIMD3<Float> {
        switch self {
        case .none: return SIMD3(0.72, 0.72, 0.72)
        case .wall: return SIMD3(0.36, 0.56, 0.95)
        case .floor: return SIMD3(0.45, 0.80, 0.40)
        case .ceiling: return SIMD3(0.95, 0.85, 0.40)
        case .table: return SIMD3(0.88, 0.52, 0.25)
        case .seat: return SIMD3(0.75, 0.38, 0.88)
        case .window: return SIMD3(0.40, 0.86, 0.92)
        case .door: return SIMD3(0.88, 0.30, 0.35)
        }
    }
}

/// The vertices and faces of the merged mesh that came from one ARMeshAnchor.
struct MeshChunk: Sendable {
    let vertexRange: Range<Int>
    let faceRange: Range<Int>
    let boundsMin: SIMD3<Float>
    let boundsMax: SIMD3<Float>
}

/// A single merged world-space triangle mesh built from all ARMeshAnchors.
struct CapturedMesh: Identifiable, Sendable {
    let id = UUID()
    let vertices: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    /// Triangle list, 3 indices per face.
    let indices: [UInt32]
    /// One classification per face.
    let faceClasses: [SurfaceType]
    /// One classification per vertex (derived from adjacent faces).
    let vertexClasses: [SurfaceType]
    let boundsMin: SIMD3<Float>
    let boundsMax: SIMD3<Float>
    /// Per-vertex colors blended from the camera photos (sRGB, 0...1). Nil when no photos were captured.
    var photoColors: [SIMD3<Float>]? = nil
    /// Per-anchor vertex/face ranges and bounds from the merge, used to cull work per chunk.
    /// Empty for scans loaded from the library.
    var chunks: [MeshChunk] = []
    /// The photo-textured version of the mesh. Nil when no texture could be built.
    var textured: TexturedMesh? = nil
    /// What processing did (alignment, mesh source, texture), shown on the result screen. Not saved.
    var processingNotes: [String] = []

    var vertexCount: Int { vertices.count }
    var triangleCount: Int { indices.count / 3 }
    var isEmpty: Bool { indices.isEmpty }

    /// x = width, y = height, z = depth (meters, ARKit is y-up).
    var size: SIMD3<Float> { isEmpty ? .zero : boundsMax - boundsMin }
    var center: SIMD3<Float> { isEmpty ? .zero : (boundsMin + boundsMax) * 0.5 }

    static let neutralColor = SIMD3<Float>(0.80, 0.80, 0.80)

    var hasPhotoColors: Bool { photoColors?.count == vertices.count }

    var hasTexture: Bool { textured != nil }

    var availableColorModes: [MeshColorMode] {
        var modes: [MeshColorMode] = []
        if hasTexture { modes.append(.texture) }
        if hasPhotoColors { modes.append(.photo) }
        modes.append(contentsOf: [.surface, .plain])
        return modes
    }

    var defaultColorMode: MeshColorMode {
        if hasTexture { return .texture }
        return hasPhotoColors ? .photo : .surface
    }

    /// Display colors, one per vertex. Photo colors are sRGB; the surface palette is used as-is.
    /// Texture mode falls back to the photo colors where only vertex colors fit (PLY).
    func vertexColors(for mode: MeshColorMode) -> [SIMD3<Float>] {
        switch mode {
        case .texture, .photo:
            if let photoColors, photoColors.count == vertices.count { return photoColors }
            return vertexClasses.map { $0.color }
        case .surface:
            return vertexClasses.map { $0.color }
        case .plain:
            return [SIMD3<Float>](repeating: Self.neutralColor, count: vertices.count)
        }
    }

    /// Colors for consumers that expect linear values (glTF COLOR_0, SceneKit vertex colors):
    /// photo colors are converted from sRGB, the surface palette is used as-is.
    func linearVertexColors(for mode: MeshColorMode) -> [SIMD3<Float>] {
        let colors = vertexColors(for: mode)
        return mode.isPhotographic && hasPhotoColors ? ColorMath.srgbToLinear(colors) : colors
    }

    /// The anchor chunks, or the whole mesh as one chunk when they are not known.
    var processingChunks: [MeshChunk] {
        if !chunks.isEmpty { return chunks }
        return [MeshChunk(vertexRange: 0..<vertexCount, faceRange: 0..<triangleCount,
                          boundsMin: boundsMin, boundsMax: boundsMax)]
    }

    /// Triangle indices with faces of the given classes removed.
    func indices(excluding excluded: Set<SurfaceType>) -> [UInt32] {
        if excluded.isEmpty { return indices }
        var result: [UInt32] = []
        result.reserveCapacity(indices.count)
        for face in 0..<faceClasses.count where !excluded.contains(faceClasses[face]) {
            let base = face * 3
            result.append(indices[base])
            result.append(indices[base + 1])
            result.append(indices[base + 2])
        }
        return result
    }
}

// MARK: - Extraction from ARKit

extension CapturedMesh {
    /// Merge all anchors into one world-space mesh. Safe to call off the main thread.
    static func build(from anchors: [ARMeshAnchor]) -> CapturedMesh {
        var totalVertices = 0
        var totalFaces = 0
        for anchor in anchors {
            totalVertices += anchor.geometry.vertices.count
            totalFaces += anchor.geometry.faces.count
        }

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        var faceClasses: [SurfaceType] = []
        var vertexClasses: [SurfaceType] = []
        vertices.reserveCapacity(totalVertices)
        normals.reserveCapacity(totalVertices)
        vertexClasses.reserveCapacity(totalVertices)
        indices.reserveCapacity(totalFaces * 3)
        faceClasses.reserveCapacity(totalFaces)

        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var chunks: [MeshChunk] = []
        chunks.reserveCapacity(anchors.count)

        for anchor in anchors {
            let vertexStart = vertices.count
            let faceStart = faceClasses.count
            var chunkMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var chunkMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            let geometry = anchor.geometry
            let transform = anchor.transform
            let rotation = simd_float3x3(
                SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
                SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
                SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
            )
            let base = UInt32(vertices.count)

            // Vertices
            let vSource = geometry.vertices
            let vPtr = UnsafeRawPointer(vSource.buffer.contents())
            for i in 0..<vSource.count {
                let local = readFloat3(vPtr, offset: vSource.offset + vSource.stride * i)
                let world4 = transform * SIMD4<Float>(local, 1)
                let world = SIMD3<Float>(world4.x, world4.y, world4.z)
                vertices.append(world)
                chunkMin = simd_min(chunkMin, world)
                chunkMax = simd_max(chunkMax, world)
            }
            if vertices.count > vertexStart {
                minP = simd_min(minP, chunkMin)
                maxP = simd_max(maxP, chunkMax)
            }

            // Normals
            let nSource = geometry.normals
            let nPtr = UnsafeRawPointer(nSource.buffer.contents())
            for i in 0..<vSource.count {
                if i < nSource.count {
                    let local = readFloat3(nPtr, offset: nSource.offset + nSource.stride * i)
                    let world = rotation * local
                    let length = simd_length(world)
                    normals.append(length > 0 ? world / length : SIMD3<Float>(0, 1, 0))
                } else {
                    normals.append(SIMD3<Float>(0, 1, 0))
                }
            }

            vertexClasses.append(contentsOf: repeatElement(SurfaceType.none, count: vSource.count))

            // Faces + classification
            let faces = geometry.faces
            let fPtr = UnsafeRawPointer(faces.buffer.contents())
            let bytesPerIndex = faces.bytesPerIndex
            let perPrimitive = faces.indexCountPerPrimitive
            let classSource = geometry.classification
            let classPtr = classSource.map { UnsafeRawPointer($0.buffer.contents()) }

            for f in 0..<faces.count {
                var surface = SurfaceType.none
                if let classSource, let classPtr, f < classSource.count {
                    let raw = classPtr.load(fromByteOffset: classSource.offset + classSource.stride * f, as: UInt8.self)
                    surface = SurfaceType(rawValue: Int(raw)) ?? .none
                }
                faceClasses.append(surface)

                for k in 0..<3 {
                    let byteOffset = (f * perPrimitive + k) * bytesPerIndex
                    let local: UInt32
                    if bytesPerIndex == 2 {
                        local = UInt32(fPtr.load(fromByteOffset: byteOffset, as: UInt16.self))
                    } else {
                        local = fPtr.load(fromByteOffset: byteOffset, as: UInt32.self)
                    }
                    let global = base + local
                    indices.append(global)
                    let vi = Int(global)
                    if surface != .none, vi < vertexClasses.count, vertexClasses[vi] == .none {
                        vertexClasses[vi] = surface
                    }
                }
            }

            if vertices.count > vertexStart {
                chunks.append(MeshChunk(vertexRange: vertexStart..<vertices.count,
                                        faceRange: faceStart..<faceClasses.count,
                                        boundsMin: chunkMin, boundsMax: chunkMax))
            }
        }

        if vertices.isEmpty {
            minP = .zero
            maxP = .zero
        }

        return CapturedMesh(
            vertices: vertices,
            normals: normals,
            indices: indices,
            faceClasses: faceClasses,
            vertexClasses: vertexClasses,
            boundsMin: minP,
            boundsMax: maxP,
            chunks: chunks
        )
    }

    @inline(__always)
    private static func readFloat3(_ base: UnsafeRawPointer, offset: Int) -> SIMD3<Float> {
        SIMD3<Float>(
            base.load(fromByteOffset: offset, as: Float.self),
            base.load(fromByteOffset: offset + 4, as: Float.self),
            base.load(fromByteOffset: offset + 8, as: Float.self)
        )
    }
}
