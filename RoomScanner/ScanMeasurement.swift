import Foundation
import simd

/// A distance measured on the scan between two tapped points (world space, meters, +Y up).
/// Tapping a third point starts a new measurement.
struct ScanMeasurement: Equatable {
    private(set) var points: [SIMD3<Float>] = []

    var isEmpty: Bool { points.isEmpty }
    var isComplete: Bool { points.count == 2 }

    mutating func add(_ point: SIMD3<Float>) {
        if points.count >= 2 { points.removeAll() }
        points.append(point)
    }

    mutating func clear() {
        points.removeAll()
    }

    /// Straight-line distance between the two points.
    var distance: Float? {
        guard isComplete else { return nil }
        return simd_distance(points[0], points[1])
    }

    /// Distance along the floor, ignoring the height difference.
    var horizontal: Float? {
        guard isComplete else { return nil }
        let d = points[1] - points[0]
        return (d.x * d.x + d.z * d.z).squareRoot()
    }

    /// Height difference between the two points.
    var vertical: Float? {
        guard isComplete else { return nil }
        return abs(points[1].y - points[0].y)
    }

    /// "2.34 m", or "56 cm" below one meter.
    static func format(_ meters: Float) -> String {
        if meters < 1 {
            return String(format: "%.0f cm", Double(meters) * 100)
        }
        return String(format: "%.2f m", Double(meters))
    }
}
