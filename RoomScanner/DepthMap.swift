import CoreVideo
import Foundation
import simd

/// One LiDAR depth map with the camera it was taken from. Every keyframe keeps one (visibility tests,
/// photo alignment), and the depth-frame stream that the high-detail mesh is fused from is a file of them.
struct DepthMap: Sendable {
    let width: Int
    let height: Int
    let timestamp: TimeInterval
    /// Camera-to-world. ARKit camera space: +X right, +Y up, looking down −Z.
    var transform: simd_float4x4
    /// Pinhole intrinsics at this map's own resolution: u = fx·x/z + cx, v = cy − fy·y/z with z = −z_camera,
    /// pixel (i, j) covering u in [i, i+1) and v in [j, j+1).
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    /// Row-major samples: millimeters in the low 14 bits (0 = no depth) and ARKit's confidence in the top
    /// 2 bits (0 low, 1 medium, 2 high).
    let values: [UInt16]

    static let millimeterMask: UInt16 = 0x3FFF

    @inline(__always)
    func meters(at i: Int) -> Float {
        Float(values[i] & Self.millimeterMask) * 0.001
    }

    @inline(__always)
    func confidence(at i: Int) -> Int {
        Int(values[i] >> 14)
    }

    var position: SIMD3<Float> {
        SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
    }
}

// MARK: - From ARKit

extension DepthMap {
    /// Copies ARKit's depth (Float32 meters) and confidence maps. `intrinsics` are the camera's for an
    /// image of `imageWidth` × `imageHeight`; they are scaled to the depth map's size.
    static func capture(depth: CVPixelBuffer, confidence: CVPixelBuffer?, transform: simd_float4x4,
                        intrinsics: simd_float3x3, imageWidth: Int, imageHeight: Int,
                        timestamp: TimeInterval) -> DepthMap? {
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return nil }
        let width = CVPixelBufferGetWidth(depth)
        let height = CVPixelBufferGetHeight(depth)
        guard width > 0, height > 0, imageWidth > 0, imageHeight > 0 else { return nil }

        var confidenceBuffer: CVPixelBuffer?
        if let confidence,
           CVPixelBufferGetWidth(confidence) == width,
           CVPixelBufferGetHeight(confidence) == height,
           CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8 {
            confidenceBuffer = confidence
        }

        CVPixelBufferLockBaseAddress(depth, .readOnly)
        if let confidenceBuffer {
            CVPixelBufferLockBaseAddress(confidenceBuffer, .readOnly)
        }
        defer {
            CVPixelBufferUnlockBaseAddress(depth, .readOnly)
            if let confidenceBuffer {
                CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly)
            }
        }
        guard let depthBase = CVPixelBufferGetBaseAddress(depth) else { return nil }
        let depthRowBytes = CVPixelBufferGetBytesPerRow(depth)
        guard depthRowBytes >= width * 4 else { return nil }
        let confidenceBase = confidenceBuffer.flatMap { CVPixelBufferGetBaseAddress($0) }
        let confidenceRowBytes = confidenceBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        var values = [UInt16](repeating: 0, count: width * height)
        values.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let row = depthBase.advanced(by: y * depthRowBytes).assumingMemoryBound(to: Float32.self)
                let confidenceRow = confidenceBase?.advanced(by: y * confidenceRowBytes)
                    .assumingMemoryBound(to: UInt8.self)
                let rowStart = y * width
                for x in 0..<width {
                    let d = row[x]
                    // Also rejects NaN.
                    guard d > 0, d < 16 else { continue }
                    let millimeters = UInt16(d * 1000 + 0.5)
                    var level: UInt16 = 2
                    if let confidenceRow {
                        level = UInt16(min(confidenceRow[x], 2))
                    }
                    out[rowStart + x] = (level << 14) | millimeters
                }
            }
        }

        let sx = Float(width) / Float(imageWidth)
        let sy = Float(height) / Float(imageHeight)
        return DepthMap(width: width, height: height, timestamp: timestamp, transform: transform,
                        fx: intrinsics[0][0] * sx, fy: intrinsics[1][1] * sy,
                        cx: intrinsics[2][0] * sx, cy: intrinsics[2][1] * sy,
                        values: values)
    }
}

// MARK: - File records

/// Record layout (little endian): magic "DMP1", width, height (u16), timestamp (f64), transform
/// (16 × f32, column-major), fx, fy, cx, cy (f32), payload length (u32), then the samples
/// compressed with LZFSE. A depth-frame file is records back to back.
extension DepthMap {
    static let magic: UInt32 = 0x3150_4D44
    static let headerSize = 100

    func encoded() -> Data? {
        let raw = values.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let compressed = try? (raw as NSData).compressed(using: .lzfse) as Data else { return nil }
        var data = Data()
        data.reserveCapacity(Self.headerSize + compressed.count)
        BinaryWriter.append(Self.magic, to: &data)
        BinaryWriter.append(UInt16(width), to: &data)
        BinaryWriter.append(UInt16(height), to: &data)
        BinaryWriter.append(timestamp, to: &data)
        for value in transform.floats {
            BinaryWriter.append(value, to: &data)
        }
        BinaryWriter.append(fx, to: &data)
        BinaryWriter.append(fy, to: &data)
        BinaryWriter.append(cx, to: &data)
        BinaryWriter.append(cy, to: &data)
        BinaryWriter.append(UInt32(compressed.count), to: &data)
        data.append(compressed)
        return data
    }

    /// Decodes the record at `offset`.
    static func decode(_ data: Data, at offset: Int = 0) -> DepthMap? {
        var reader = BinaryReader(data: data, offset: offset)
        guard reader.u32() == magic,
              let w = reader.u16(), let h = reader.u16(),
              let timestamp = reader.f64()
        else { return nil }
        var floats: [Float] = []
        floats.reserveCapacity(20)
        for _ in 0..<20 {
            guard let value = reader.f32() else { return nil }
            floats.append(value)
        }
        guard let length = reader.u32(),
              let payload = reader.bytes(Int(length)),
              let transform = simd_float4x4(floats: Array(floats[0..<16]))
        else { return nil }
        let width = Int(w)
        let height = Int(h)
        let count = width * height
        guard count > 0,
              let raw = try? (payload as NSData).decompressed(using: .lzfse) as Data,
              raw.count == count * 2
        else { return nil }
        var values = [UInt16](repeating: 0, count: count)
        let copied = values.withUnsafeMutableBufferPointer { raw.copyBytes(to: $0) }
        guard copied == count * 2 else { return nil }
        return DepthMap(width: width, height: height, timestamp: timestamp, transform: transform,
                        fx: floats[16], fy: floats[17], cx: floats[18], cy: floats[19], values: values)
    }

    /// Start offsets of the complete records in a depth-frame file. A record cut short (the app was
    /// stopped while writing) ends the list.
    static func recordOffsets(in data: Data) -> [Int] {
        var offsets: [Int] = []
        var offset = 0
        while offset + headerSize <= data.count {
            var reader = BinaryReader(data: data, offset: offset)
            guard reader.u32() == magic else { break }
            var lengthReader = BinaryReader(data: data, offset: offset + headerSize - 4)
            guard let length = lengthReader.u32() else { break }
            let next = offset + headerSize + Int(length)
            guard next <= data.count else { break }
            offsets.append(offset)
            offset = next
        }
        return offsets
    }
}

// MARK: - Binary helpers

/// Appends little-endian values to Data.
enum BinaryWriter {
    static func append(_ value: UInt16, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    static func append(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    static func append(_ value: UInt64, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    static func append(_ value: Float, to data: inout Data) {
        append(value.bitPattern, to: &data)
    }

    static func append(_ value: Double, to data: inout Data) {
        append(value.bitPattern, to: &data)
    }
}

/// Reads little-endian values from Data with bounds checks (nil past the end).
struct BinaryReader {
    let data: Data
    private(set) var offset: Int

    init(data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    private func fits(_ size: Int) -> Bool {
        offset >= 0 && size >= 0 && offset + size <= data.count
    }

    mutating func u16() -> UInt16? {
        guard fits(2) else { return nil }
        let at = offset
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt16.self) }
        offset += 2
        return UInt16(littleEndian: value)
    }

    mutating func u32() -> UInt32? {
        guard fits(4) else { return nil }
        let at = offset
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) }
        offset += 4
        return UInt32(littleEndian: value)
    }

    mutating func u64() -> UInt64? {
        guard fits(8) else { return nil }
        let at = offset
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
        offset += 8
        return UInt64(littleEndian: value)
    }

    mutating func f32() -> Float? {
        guard let bits = u32() else { return nil }
        return Float(bitPattern: bits)
    }

    mutating func f64() -> Double? {
        guard let bits = u64() else { return nil }
        return Double(bitPattern: bits)
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard fits(count) else { return nil }
        let start = data.startIndex + offset
        let slice = data.subdata(in: start..<(start + count))
        offset += count
        return slice
    }
}

// MARK: - Matrices as plain numbers (files, JSON)

extension simd_float4x4 {
    /// Column-major.
    var floats: [Float] {
        var result: [Float] = []
        result.reserveCapacity(16)
        for c in 0..<4 {
            let column = self[c]
            for r in 0..<4 {
                result.append(column[r])
            }
        }
        return result
    }

    init?(floats v: [Float]) {
        guard v.count == 16 else { return nil }
        let c0 = SIMD4<Float>(v[0], v[1], v[2], v[3])
        let c1 = SIMD4<Float>(v[4], v[5], v[6], v[7])
        let c2 = SIMD4<Float>(v[8], v[9], v[10], v[11])
        let c3 = SIMD4<Float>(v[12], v[13], v[14], v[15])
        self.init(columns: (c0, c1, c2, c3))
    }
}

extension simd_float3x3 {
    /// Column-major.
    var floats: [Float] {
        var result: [Float] = []
        result.reserveCapacity(9)
        for c in 0..<3 {
            let column = self[c]
            for r in 0..<3 {
                result.append(column[r])
            }
        }
        return result
    }

    init?(floats v: [Float]) {
        guard v.count == 9 else { return nil }
        let c0 = SIMD3<Float>(v[0], v[1], v[2])
        let c1 = SIMD3<Float>(v[3], v[4], v[5])
        let c2 = SIMD3<Float>(v[6], v[7], v[8])
        self.init(columns: (c0, c1, c2))
    }
}
