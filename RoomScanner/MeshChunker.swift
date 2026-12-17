import Foundation
import simd

extension CapturedMesh {
    /// Builds a mesh split into spatial chunks (cubes of `cellSize` meters, by face center) so the photo
    /// pipeline can cull work per chunk, as it does with ARKit's anchors. Vertices on chunk borders are
    /// duplicated: every chunk's faces only use the chunk's own vertices.
    static func chunked(vertices: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32],
                        faceClasses: [SurfaceType], cellSize: Float) -> CapturedMesh {
        let faceCount = indices.count / 3
        let inverse = 1 / cellSize

        // Group faces by cell.
        var cellFaces: [Int64: [Int32]] = [:]
        for f in 0..<faceCount {
            let a = vertices[Int(indices[f * 3])]
            let b = vertices[Int(indices[f * 3 + 1])]
            let c = vertices[Int(indices[f * 3 + 2])]
            let center: SIMD3<Float> = (a + b + c) / 3
            let key = PointGrid.key(PointGrid.cell(center, inverse))
            cellFaces[key, default: []].append(Int32(f))
        }

        var outVertices: [SIMD3<Float>] = []
        var outNormals: [SIMD3<Float>] = []
        var outIndices: [UInt32] = []
        var outFaceClasses: [SurfaceType] = []
        var outVertexClasses: [SurfaceType] = []
        outVertices.reserveCapacity(vertices.count + vertices.count / 8)
        outNormals.reserveCapacity(vertices.count + vertices.count / 8)
        outIndices.reserveCapacity(indices.count)
        outFaceClasses.reserveCapacity(faceCount)
        var chunks: [MeshChunk] = []
        chunks.reserveCapacity(cellFaces.count)

        var local = [Int32](repeating: -1, count: vertices.count)
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

        for key in cellFaces.keys.sorted() {
            guard let faces = cellFaces[key] else { continue }
            let vertexStart = outVertices.count
            let faceStart = outFaceClasses.count
            var chunkMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var chunkMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            var touched: [Int] = []
            for f in faces {
                let face = Int(f)
                let surface = face < faceClasses.count ? faceClasses[face] : .none
                for k in 0..<3 {
                    let v = Int(indices[face * 3 + k])
                    if local[v] < 0 {
                        local[v] = Int32(outVertices.count - vertexStart)
                        touched.append(v)
                        let p = vertices[v]
                        outVertices.append(p)
                        outNormals.append(v < normals.count ? normals[v] : SIMD3<Float>(0, 1, 0))
                        outVertexClasses.append(.none)
                        chunkMin = simd_min(chunkMin, p)
                        chunkMax = simd_max(chunkMax, p)
                    }
                    let index = vertexStart + Int(local[v])
                    outIndices.append(UInt32(index))
                    if surface != .none, outVertexClasses[index] == .none {
                        outVertexClasses[index] = surface
                    }
                }
                outFaceClasses.append(surface)
            }
            for v in touched {
                local[v] = -1
            }
            guard outVertices.count > vertexStart else { continue }
            minP = simd_min(minP, chunkMin)
            maxP = simd_max(maxP, chunkMax)
            chunks.append(MeshChunk(vertexRange: vertexStart..<outVertices.count,
                                    faceRange: faceStart..<outFaceClasses.count,
                                    boundsMin: chunkMin, boundsMax: chunkMax))
        }
        if outVertices.isEmpty {
            minP = .zero
            maxP = .zero
        }
        return CapturedMesh(vertices: outVertices, normals: outNormals, indices: outIndices,
                            faceClasses: outFaceClasses, vertexClasses: outVertexClasses,
                            boundsMin: minP, boundsMax: maxP, chunks: chunks)
    }
}
