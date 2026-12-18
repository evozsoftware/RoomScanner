import Foundation
import simd

/// Per-keyframe RGB gains that even out auto-exposure and white-balance changes between photos.
///
/// Feed it pairs of samples of the same surface point seen in two keyframes. It solves, per channel,
/// least squares for log gains x so that x_a + log(c_a) ≈ x_b + log(c_b), with a weak prior pulling
/// every x toward 0, then centers the gains on their median and clamps them.
struct ExposureGainSolver {
    private struct Edge {
        var weight = SIMD3<Float>(repeating: 0)
        var weightedDifference = SIMD3<Float>(repeating: 0)
    }

    let keyframeCount: Int
    private var edges: [Int: Edge] = [:]

    /// Samples darker or brighter than this (sRGB) are noisy or clipped and are ignored.
    static let minValue: Float = 0.04
    static let maxValue: Float = 0.96
    static let minGain: Float = 0.6
    static let maxGain: Float = 1.66
    /// Pairs that differ by more than this (log ratio, about 2.7×) in a channel show different things,
    /// e.g. an object in front of the surface in one photo, not the same surface at another exposure.
    static let maxLogDifference: Float = 1.0

    init(keyframeCount: Int) {
        self.keyframeCount = keyframeCount
    }

    var isEmpty: Bool { edges.isEmpty }

    /// Adds one observation: the same point has color `ca` in keyframe a and `cb` in keyframe b (sRGB 0...1).
    mutating func add(_ a: Int, _ ca: SIMD3<Float>, _ b: Int, _ cb: SIMD3<Float>) {
        guard a != b, a >= 0, b >= 0, a < keyframeCount, b < keyframeCount else { return }
        let (i, j, ci, cj) = a < b ? (a, b, ca, cb) : (b, a, cb, ca)
        var weight = SIMD3<Float>(repeating: 0)
        var difference = SIMD3<Float>(repeating: 0)
        for channel in 0..<3 {
            let u = ci[channel]
            let v = cj[channel]
            guard u >= Self.minValue, u <= Self.maxValue, v >= Self.minValue, v <= Self.maxValue else { continue }
            let logDifference = log(v) - log(u) // x_i − x_j
            // One channel far off means the whole pair is not the same surface: skip it.
            if abs(logDifference) > Self.maxLogDifference { return }
            weight[channel] = 1
            difference[channel] = logDifference
        }
        guard weight != SIMD3<Float>(repeating: 0) else { return }
        let key = i * keyframeCount + j
        var edge = edges[key] ?? Edge()
        edge.weight += weight
        edge.weightedDifference += weight * difference
        edges[key] = edge
    }

    /// Gains per keyframe (multiply sRGB samples by them). All 1 when there is nothing to solve.
    func solve(iterations: Int = 300, prior: Float = 2) -> [SIMD3<Float>] {
        let one = SIMD3<Float>(repeating: 1)
        guard keyframeCount > 0, !edges.isEmpty else {
            return [SIMD3<Float>](repeating: one, count: keyframeCount)
        }

        // Neighbors of every keyframe: (other, weight, d) with x_self ≈ x_other + d.
        var neighbors = [[(Int, SIMD3<Float>, SIMD3<Float>)]](repeating: [], count: keyframeCount)
        for (key, edge) in edges {
            let i = key / keyframeCount
            let j = key % keyframeCount
            var mean = SIMD3<Float>(repeating: 0)
            for channel in 0..<3 where edge.weight[channel] > 0 {
                mean[channel] = edge.weightedDifference[channel] / edge.weight[channel]
            }
            neighbors[i].append((j, edge.weight, mean))
            neighbors[j].append((i, edge.weight, -mean))
        }

        // Gauss-Seidel on the normal equations.
        var x = [SIMD3<Float>](repeating: .zero, count: keyframeCount)
        let priorWeight = SIMD3<Float>(repeating: prior)
        for _ in 0..<iterations {
            for k in 0..<keyframeCount where !neighbors[k].isEmpty {
                var numerator = SIMD3<Float>(repeating: 0)
                var denominator = priorWeight
                for (other, weight, d) in neighbors[k] {
                    numerator += weight * (x[other] + d)
                    denominator += weight
                }
                x[k] = numerator / denominator
            }
        }

        // Center on the median of the keyframes that have observations, then clamp.
        var center = SIMD3<Float>(repeating: 0)
        for channel in 0..<3 {
            let values = (0..<keyframeCount).filter { !neighbors[$0].isEmpty }.map { x[$0][channel] }.sorted()
            if !values.isEmpty { center[channel] = values[values.count / 2] }
        }
        return x.map { value in
            var gain = one
            for channel in 0..<3 {
                gain[channel] = min(max(exp(value[channel] - center[channel]), Self.minGain), Self.maxGain)
            }
            return gain
        }
    }
}
