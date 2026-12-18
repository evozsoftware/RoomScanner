import simd

/// Spots photos that disagree with the others about a surface's color: they show something in front of
/// the surface that LiDAR missed (a black chair, a person walking by), a reflection, or are misaligned
/// there. Used for the vertex colors and for the texture's choice of photo. Colors are sRGB 0…1 after the
/// per-photo exposure gains.
enum PhotoConsistency {
    /// A color is an outlier only when it is farther than this from the consensus (sRGB distance, 0…√3) …
    static let minOutlierDistance: Float = 0.12
    /// … and farther than this many times the typical distance of all the colors from the consensus …
    static let outlierSpread: Float = 2.5
    /// … and, on an edge or a line, farther than this many times the consensus photo's contrast there
    /// (how much its color changes within a few pixels): a few millimeters of misalignment change the
    /// color a lot on an edge, which is no reason to drop a photo.
    static let edgeTolerance: Float = 1.0

    /// Calls `reject` with the index of every outlier among the first `count` colors (it takes three or
    /// more): those far from their medoid, the color with the smallest total distance to the others.
    /// `scratch` must have room for `count` values. `contrast` (optional, same order as `colors`) raises
    /// the cutoff on edges.
    static func forEachOutlier(in colors: [SIMD3<Float>], count: Int, scratch: inout [Float],
                               contrast: [Float]? = nil, _ reject: (Int) -> Void) {
        guard count >= 3 else { return }
        var medoid = 0
        var smallest = Float.greatestFiniteMagnitude
        for j in 0..<count {
            var total: Float = 0
            for i in 0..<count where i != j {
                total += simd_distance(colors[i], colors[j])
            }
            if total < smallest {
                smallest = total
                medoid = j
            }
        }
        let center = colors[medoid]
        for i in 0..<count {
            scratch[i] = simd_distance(colors[i], center)
        }
        // The median distance (the medoid's own 0 included) sets how much spread is normal here.
        sortPrefix(&scratch, count: count)
        var cutoff = max(minOutlierDistance, outlierSpread * scratch[count / 2])
        if let contrast, medoid < contrast.count {
            cutoff = max(cutoff, edgeTolerance * contrast[medoid])
        }
        for i in 0..<count where simd_distance(colors[i], center) > cutoff {
            reject(i)
        }
    }

    /// Whether two colors clearly disagree (more so on an edge with the given contrast). With only two
    /// photos there is no consensus, so the caller decides which one to trust.
    static func disagree(_ a: SIMD3<Float>, _ b: SIMD3<Float>, contrast: Float = 0) -> Bool {
        simd_distance(a, b) > max(2 * minOutlierDistance, edgeTolerance * contrast)
    }

    /// Sorts the first `count` values ascending (a handful at most).
    private static func sortPrefix(_ values: inout [Float], count: Int) {
        guard count > 1 else { return }
        for i in 1..<count {
            let value = values[i]
            var j = i - 1
            while j >= 0 && values[j] > value {
                values[j + 1] = values[j]
                j -= 1
            }
            values[j + 1] = value
        }
    }
}
