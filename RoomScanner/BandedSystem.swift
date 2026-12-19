/// A symmetric positive definite linear system A·x = b whose nonzeros lie at most `bandwidth` away from the
/// diagonal, solved by banded Cholesky factorization (cost about size × bandwidth²). Used for the warp grids
/// of photo alignment, where every unknown only couples with its grid neighbors.
struct BandedSystem {
    let size: Int
    let bandwidth: Int
    /// The upper band of A row by row: element (i, i + d) at `i * (bandwidth + 1) + d`, d = 0…bandwidth.
    private(set) var band: [Double]
    /// b.
    var rhs: [Double]

    init(size: Int, bandwidth: Int) {
        self.size = size
        self.bandwidth = bandwidth
        band = [Double](repeating: 0, count: size * (bandwidth + 1))
        rhs = [Double](repeating: 0, count: size)
    }

    /// Adds `value` to A at (i, j) and, by symmetry, (j, i). Needs i ≤ j ≤ i + bandwidth.
    @inline(__always)
    mutating func add(_ i: Int, _ j: Int, _ value: Double) {
        band[i * (bandwidth + 1) + (j - i)] += value
    }

    /// Multiplies every diagonal element by `factor` (Levenberg-Marquardt damping).
    mutating func scaleDiagonal(by factor: Double) {
        let stride = bandwidth + 1
        for i in 0..<size {
            band[i * stride] *= factor
        }
    }

    /// x with A·x = b; nil when A is not positive definite.
    func solve() -> [Double]? {
        let n = size
        let b = bandwidth
        let w = b + 1
        var u = band
        var x = rhs
        let factored = u.withUnsafeMutableBufferPointer { u -> Bool in
            // A = Uᵀ·U, U upper triangular with the same band, stored in place.
            for i in 0..<n {
                var s = u[i * w]
                for k in max(0, i - b)..<i {
                    let v = u[k * w + (i - k)]
                    s -= v * v
                }
                guard s > 1e-12 else { return false }
                let d = s.squareRoot()
                u[i * w] = d
                let last = min(n - 1, i + b)
                guard i < last else { continue }
                for j in (i + 1)...last {
                    var t = u[i * w + (j - i)]
                    for k in max(0, j - b)..<i {
                        t -= u[k * w + (i - k)] * u[k * w + (j - k)]
                    }
                    u[i * w + (j - i)] = t / d
                }
            }
            return true
        }
        guard factored else { return nil }
        u.withUnsafeBufferPointer { u in
            x.withUnsafeMutableBufferPointer { x in
                // Uᵀ·y = b, then U·x = y (y overwrites b, then x overwrites y).
                for i in 0..<n {
                    var s = x[i]
                    for k in max(0, i - b)..<i {
                        s -= u[k * w + (i - k)] * x[k]
                    }
                    x[i] = s / u[i * w]
                }
                for i in stride(from: n - 1, through: 0, by: -1) {
                    var s = x[i]
                    let last = min(n - 1, i + b)
                    if i < last {
                        for j in (i + 1)...last {
                            s -= u[i * w + (j - i)] * x[j]
                        }
                    }
                    x[i] = s / u[i * w]
                }
            }
        }
        guard x.allSatisfy({ $0.isFinite }) else { return nil }
        return x
    }
}
