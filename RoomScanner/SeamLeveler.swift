import Foundation
import simd

/// Evens out the color steps where texture patches from different photos meet (after Waechter et
/// al., "Let There Be Color!", 2014). Every patch gets an additive color correction that is smooth
/// inside the patch and makes both sides of each seam agree:
///
/// 1. Each patch vertex's color is the mean of a small atlas window around its UV.
/// 2. Vertices at the same position in different patches form seam pairs. Pairs whose colors still
///    differ a lot after leveling (misaligned photos, not exposure) count less.
/// 3. One offset per patch is solved on the patch graph; big patches move least.
/// 4. A smooth per-vertex correction removes what is left along each seam and fades out inside
///    the patch.
/// 5. The corrections are interpolated over each patch's triangles onto a coarse grid and added to
///    every pixel of the patch's atlas rect (gutter included).
enum SeamLeveler {
    /// A patch's rect in the atlas, gutter included.
    struct Rect {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    static let sampleRadius = 2
    /// Color difference (0…255) at which a seam pair counts half.
    static let robustScale: Float = 40
    static let patchRegularization: Float = 0.02
    static let vertexRegularization: Float = 0.02
    /// Weight of a seam pair against one mesh edge in the per-vertex step.
    static let seamWeight: Float = 4
    static let patchPasses = 200
    static let vertexPasses = 60
    static let maxCorrection: Float = 80
    static let gridSpacing = 4

    /// Corrects the atlas in place. `vertexPatch` is the patch of every vertex (−1 = leave alone),
    /// `vertexWelded` its position id; patch i owns rect `rects[i]` and triangles `triangles[i]`.
    static func level(atlas: UnsafeMutableBufferPointer<UInt8>, atlasSize: Int, uvs: [SIMD2<Float>],
                      indices: [UInt32], vertexPatch: [Int32], vertexWelded: [Int32], weldedCount: Int,
                      rects: [Rect], triangles: [Range<Int>], progress: (Double) -> Void) {
        let n = uvs.count
        let patchCount = rects.count
        guard n > 0, patchCount > 1, vertexPatch.count == n, vertexWelded.count == n,
              triangles.count == patchCount, weldedCount > 0
        else { return }

        let colors = sampleColors(atlas: atlas, atlasSize: atlasSize, uvs: uvs, vertexPatch: vertexPatch)
        progress(0.1)

        // Vertices grouped by position.
        var groupStart = [Int32](repeating: 0, count: weldedCount + 1)
        for o in 0..<n where vertexPatch[o] >= 0 {
            groupStart[Int(vertexWelded[o]) + 1] += 1
        }
        for w in 0..<weldedCount {
            groupStart[w + 1] += groupStart[w]
        }
        var groupMembers = [Int32](repeating: 0, count: Int(groupStart[weldedCount]))
        var groupCursor = groupStart
        for o in 0..<n where vertexPatch[o] >= 0 {
            let w = Int(vertexWelded[o])
            groupMembers[Int(groupCursor[w])] = Int32(o)
            groupCursor[w] += 1
        }

        // Seam pairs (different patches) and ties (same patch at the same position, e.g. across
        // ARKit chunks).
        var pairA: [Int32] = []
        var pairB: [Int32] = []
        var pairWeight: [Float] = []
        var tieA: [Int32] = []
        var tieB: [Int32] = []
        for w in 0..<weldedCount {
            let lo = Int(groupStart[w])
            let hi = Int(groupStart[w + 1])
            if hi - lo < 2 { continue }
            for i in lo..<(hi - 1) {
                for j in (i + 1)..<hi {
                    let a = groupMembers[i]
                    let b = groupMembers[j]
                    if vertexPatch[Int(a)] == vertexPatch[Int(b)] {
                        tieA.append(a)
                        tieB.append(b)
                    } else {
                        pairA.append(a)
                        pairB.append(b)
                        pairWeight.append(robustWeight(colors[Int(a)], colors[Int(b)]))
                    }
                }
            }
        }
        guard !pairA.isEmpty else { return }

        // Patch offsets, then once more with the pairs weighted by what is left after the first
        // solve (iteratively reweighted least squares).
        let zero = [SIMD3<Float>](repeating: .zero, count: patchCount)
        var offsets = patchOffsets(colors: colors, vertexPatch: vertexPatch, patchCount: patchCount,
                                   pairA: pairA, pairB: pairB, pairWeight: pairWeight, initial: zero)
        for p in 0..<pairA.count {
            let a = Int(pairA[p])
            let b = Int(pairB[p])
            let leveledA = colors[a] + offsets[Int(vertexPatch[a])]
            let leveledB = colors[b] + offsets[Int(vertexPatch[b])]
            pairWeight[p] = robustWeight(leveledA, leveledB)
        }
        offsets = patchOffsets(colors: colors, vertexPatch: vertexPatch, patchCount: patchCount,
                               pairA: pairA, pairB: pairB, pairWeight: pairWeight, initial: offsets)
        progress(0.25)

        let correction = vertexCorrections(colors: colors, offsets: offsets, vertexPatch: vertexPatch,
                                           patchCount: patchCount, indices: indices, triangles: triangles,
                                           pairA: pairA, pairB: pairB, pairWeight: pairWeight,
                                           tieA: tieA, tieB: tieB) { value in
            progress(0.25 + value * 0.5)
        }

        let fallback = offsets
        DispatchQueue.concurrentPerform(iterations: patchCount) { c in
            apply(rect: rects[c], triangles: triangles[c], indices: indices, uvs: uvs,
                  correction: correction, fallback: fallback[c], atlas: atlas, atlasSize: atlasSize)
        }
        progress(1)
    }

    /// 1 for equal colors, ½ at `robustScale` apart, falling off with the square beyond.
    @inline(__always)
    private static func robustWeight(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = simd_abs(a - b)
        let m = max(d.x, max(d.y, d.z)) / robustScale
        return 1 / (1 + m * m)
    }

    // MARK: - Steps

    /// Mean color (0…255) of a small atlas window around every patch vertex.
    private static func sampleColors(atlas: UnsafeMutableBufferPointer<UInt8>, atlasSize: Int,
                                     uvs: [SIMD2<Float>], vertexPatch: [Int32]) -> [SIMD3<Float>] {
        let n = uvs.count
        let buffer = UnsafeMutableBufferPointer<SIMD3<Float>>.allocate(capacity: n)
        buffer.initialize(repeating: .zero)
        defer { buffer.deallocate() }
        let size = Float(atlasSize)
        let r = sampleRadius
        let blocks = max(1, min(64, n / 2048))
        DispatchQueue.concurrentPerform(iterations: blocks) { b in
            let lo = n * b / blocks
            let hi = n * (b + 1) / blocks
            for o in lo..<hi where vertexPatch[o] >= 0 {
                let p = uvs[o] * size
                let cx = min(max(Int(p.x), 0), atlasSize - 1)
                let cy = min(max(Int(p.y), 0), atlasSize - 1)
                let x0 = max(cx - r, 0)
                let x1 = min(cx + r, atlasSize - 1)
                var sum = SIMD3<Float>.zero
                var count: Float = 0
                for y in max(cy - r, 0)...min(cy + r, atlasSize - 1) {
                    var i = (y * atlasSize + x0) * 4
                    for _ in x0...x1 {
                        sum += SIMD3<Float>(Float(atlas[i]), Float(atlas[i + 1]), Float(atlas[i + 2]))
                        count += 1
                        i += 4
                    }
                }
                buffer[o] = sum / max(count, 1)
            }
        }
        return Array(buffer)
    }

    /// One constant color offset per patch (Gauss–Seidel). Regularized toward zero in proportion to
    /// the patch's size, so small patches adapt to big ones.
    private static func patchOffsets(colors: [SIMD3<Float>], vertexPatch: [Int32], patchCount: Int,
                                     pairA: [Int32], pairB: [Int32], pairWeight: [Float],
                                     initial: [SIMD3<Float>]) -> [SIMD3<Float>] {
        var size = [Float](repeating: 0, count: patchCount)
        for patch in vertexPatch where patch >= 0 {
            size[Int(patch)] += 1
        }
        var start = [Int32](repeating: 0, count: patchCount + 1)
        for p in 0..<pairA.count {
            start[Int(vertexPatch[Int(pairA[p])]) + 1] += 1
            start[Int(vertexPatch[Int(pairB[p])]) + 1] += 1
        }
        for c in 0..<patchCount {
            start[c + 1] += start[c]
        }
        // For every patch: its own vertex and the partner vertex of each of its seam pairs.
        let total = Int(start[patchCount])
        var mine = [Int32](repeating: 0, count: total)
        var other = [Int32](repeating: 0, count: total)
        var weight = [Float](repeating: 0, count: total)
        var cursor = start
        for p in 0..<pairA.count {
            let a = pairA[p]
            let b = pairB[p]
            let ca = Int(vertexPatch[Int(a)])
            let slotA = Int(cursor[ca])
            mine[slotA] = a
            other[slotA] = b
            weight[slotA] = pairWeight[p]
            cursor[ca] += 1
            let cb = Int(vertexPatch[Int(b)])
            let slotB = Int(cursor[cb])
            mine[slotB] = b
            other[slotB] = a
            weight[slotB] = pairWeight[p]
            cursor[cb] += 1
        }

        var offsets = initial
        if offsets.count != patchCount {
            offsets = [SIMD3<Float>](repeating: .zero, count: patchCount)
        }
        for _ in 0..<patchPasses {
            for c in 0..<patchCount {
                var num = SIMD3<Float>.zero
                var den = patchRegularization * size[c]
                for t in Int(start[c])..<Int(start[c + 1]) {
                    let own = Int(mine[t])
                    let partner = Int(other[t])
                    let w = weight[t]
                    let target = colors[partner] + offsets[Int(vertexPatch[partner])]
                    let difference = target - colors[own]
                    num += w * difference
                    den += w
                }
                if den > 0 {
                    offsets[c] = num / den
                }
            }
        }
        return offsets
    }

    /// Patch offset plus a smooth per-vertex correction that closes the remaining seam differences
    /// (Gauss–Seidel inside each patch, patches in parallel; partners in other patches are read from
    /// the previous pass). Clamped to ±maxCorrection.
    private static func vertexCorrections(colors: [SIMD3<Float>], offsets: [SIMD3<Float>], vertexPatch: [Int32],
                                          patchCount: Int, indices: [UInt32], triangles: [Range<Int>],
                                          pairA: [Int32], pairB: [Int32], pairWeight: [Float],
                                          tieA: [Int32], tieB: [Int32],
                                          progress: (Double) -> Void) -> [SIMD3<Float>] {
        let n = colors.count

        // Neighbors inside the patch: triangle edges (twice for interior edges) plus ties.
        var neighborStart = [Int32](repeating: 0, count: n + 1)
        for range in triangles {
            for t in range {
                for corner in 0..<3 {
                    neighborStart[Int(indices[t * 3 + corner]) + 1] += 2
                }
            }
        }
        for i in 0..<tieA.count {
            neighborStart[Int(tieA[i]) + 1] += 1
            neighborStart[Int(tieB[i]) + 1] += 1
        }
        for o in 0..<n {
            neighborStart[o + 1] += neighborStart[o]
        }
        var neighborList = [Int32](repeating: 0, count: Int(neighborStart[n]))
        var neighborCursor = neighborStart
        for range in triangles {
            for t in range {
                for corner in 0..<3 {
                    let i = Int(indices[t * 3 + corner])
                    let j = indices[t * 3 + (corner + 1) % 3]
                    let k = indices[t * 3 + (corner + 2) % 3]
                    let slot = Int(neighborCursor[i])
                    neighborList[slot] = Int32(j)
                    neighborList[slot + 1] = Int32(k)
                    neighborCursor[i] += 2
                }
            }
        }
        for i in 0..<tieA.count {
            let a = Int(tieA[i])
            let b = Int(tieB[i])
            neighborList[Int(neighborCursor[a])] = Int32(b)
            neighborCursor[a] += 1
            neighborList[Int(neighborCursor[b])] = Int32(a)
            neighborCursor[b] += 1
        }

        // Seam partners in other patches.
        var partnerStart = [Int32](repeating: 0, count: n + 1)
        for p in 0..<pairA.count {
            partnerStart[Int(pairA[p]) + 1] += 1
            partnerStart[Int(pairB[p]) + 1] += 1
        }
        for o in 0..<n {
            partnerStart[o + 1] += partnerStart[o]
        }
        var partnerList = [Int32](repeating: 0, count: Int(partnerStart[n]))
        var partnerWeight = [Float](repeating: 0, count: Int(partnerStart[n]))
        var partnerCursor = partnerStart
        for p in 0..<pairA.count {
            let a = Int(pairA[p])
            let b = Int(pairB[p])
            let w = seamWeight * pairWeight[p]
            let slotA = Int(partnerCursor[a])
            partnerList[slotA] = Int32(b)
            partnerWeight[slotA] = w
            partnerCursor[a] += 1
            let slotB = Int(partnerCursor[b])
            partnerList[slotB] = Int32(a)
            partnerWeight[slotB] = w
            partnerCursor[b] += 1
        }

        // Vertices of each patch.
        var memberStart = [Int32](repeating: 0, count: patchCount + 1)
        for patch in vertexPatch where patch >= 0 {
            memberStart[Int(patch) + 1] += 1
        }
        for c in 0..<patchCount {
            memberStart[c + 1] += memberStart[c]
        }
        var memberList = [Int32](repeating: 0, count: Int(memberStart[patchCount]))
        var memberCursor = memberStart
        for o in 0..<n where vertexPatch[o] >= 0 {
            let c = Int(vertexPatch[o])
            memberList[Int(memberCursor[c])] = Int32(o)
            memberCursor[c] += 1
        }

        // Color after the patch offset; the per-vertex term h makes partners agree on it.
        var leveled = [SIMD3<Float>](repeating: .zero, count: n)
        for o in 0..<n where vertexPatch[o] >= 0 {
            leveled[o] = colors[o] + offsets[Int(vertexPatch[o])]
        }

        let nStart = neighborStart
        let nList = neighborList
        let pStart = partnerStart
        let pList = partnerList
        let pWeight = partnerWeight
        let mStart = memberStart
        let mList = memberList
        let base = leveled
        let current = UnsafeMutableBufferPointer<SIMD3<Float>>.allocate(capacity: n)
        let previous = UnsafeMutableBufferPointer<SIMD3<Float>>.allocate(capacity: n)
        current.initialize(repeating: .zero)
        previous.initialize(repeating: .zero)
        defer {
            current.deallocate()
            previous.deallocate()
        }

        for pass in 0..<vertexPasses {
            for o in 0..<n {
                previous[o] = current[o]
            }
            DispatchQueue.concurrentPerform(iterations: patchCount) { c in
                for t in Int(mStart[c])..<Int(mStart[c + 1]) {
                    let o = Int(mList[t])
                    var num = SIMD3<Float>.zero
                    var den = vertexRegularization
                    for s in Int(nStart[o])..<Int(nStart[o + 1]) {
                        num += current[Int(nList[s])]
                        den += 1
                    }
                    for s in Int(pStart[o])..<Int(pStart[o + 1]) {
                        let q = Int(pList[s])
                        let w = pWeight[s]
                        // Wanted: base[o] + h[o] == base[q] + h[q].
                        let difference = base[q] - base[o]
                        let target = previous[q] + difference
                        num += w * target
                        den += w
                    }
                    current[o] = num / den
                }
            }
            if pass % 10 == 9 {
                progress(Double(pass + 1) / Double(vertexPasses))
            }
        }

        let limit = SIMD3<Float>(repeating: maxCorrection)
        var result = [SIMD3<Float>](repeating: .zero, count: n)
        for o in 0..<n where vertexPatch[o] >= 0 {
            let total = offsets[Int(vertexPatch[o])] + current[o]
            result[o] = simd_clamp(total, -limit, limit)
        }
        return result
    }

    /// Adds the interpolated corrections to every pixel of one patch's atlas rect.
    private static func apply(rect: Rect, triangles: Range<Int>, indices: [UInt32], uvs: [SIMD2<Float>],
                              correction: [SIMD3<Float>], fallback: SIMD3<Float>,
                              atlas: UnsafeMutableBufferPointer<UInt8>, atlasSize: Int) {
        guard rect.width > 0, rect.height > 0 else { return }
        let s = gridSpacing
        let spacing = Float(s)
        let gw = rect.width / s + 2
        let gh = rect.height / s + 2
        let limit = SIMD3<Float>(repeating: maxCorrection)
        var grid = [SIMD3<Float>](repeating: simd_clamp(fallback, -limit, limit), count: gw * gh)
        var inside = [Float](repeating: -.greatestFiniteMagnitude, count: gw * gh)
        let size = Float(atlasSize)
        let origin = SIMD2<Float>(Float(rect.x), Float(rect.y))

        // Grid point (i, j) sits at the center of rect pixel (i·s, j·s). Each point takes the
        // correction of the triangle it is most inside (clamped barycentrics just outside), so the
        // corrections also reach a little beyond the triangles and into the gutter.
        for t in triangles {
            let a = Int(indices[t * 3])
            let b = Int(indices[t * 3 + 1])
            let c = Int(indices[t * 3 + 2])
            let pa = uvs[a] * size - origin
            let pb = uvs[b] * size - origin
            let pc = uvs[c] * size - origin
            let area = cross2(pb - pa, pc - pa)
            guard abs(area) > 1e-6 else { continue }
            let lo = simd_min(pa, simd_min(pb, pc)) - spacing
            let hi = simd_max(pa, simd_max(pb, pc)) + spacing
            let i0 = max(Int(((lo.x - 0.5) / spacing).rounded(.up)), 0)
            let i1 = min(Int(((hi.x - 0.5) / spacing).rounded(.down)), gw - 1)
            let j0 = max(Int(((lo.y - 0.5) / spacing).rounded(.up)), 0)
            let j1 = min(Int(((hi.y - 0.5) / spacing).rounded(.down)), gh - 1)
            if i0 > i1 || j0 > j1 { continue }
            let ca = correction[a]
            let cb = correction[b]
            let cc = correction[c]
            for j in j0...j1 {
                for i in i0...i1 {
                    let x = SIMD2<Float>(Float(i) * spacing + 0.5, Float(j) * spacing + 0.5)
                    let wa = cross2(pb - x, pc - x) / area
                    let wb = cross2(pc - x, pa - x) / area
                    let wc = 1 - wa - wb
                    let depth = min(wa, min(wb, wc))
                    let g = j * gw + i
                    if depth <= inside[g] { continue }
                    inside[g] = depth
                    let ka = max(wa, 0)
                    let kb = max(wb, 0)
                    let kc = max(wc, 0)
                    let sum = max(ka + kb + kc, 1e-6)
                    let partA: SIMD3<Float> = ka * ca
                    let partB: SIMD3<Float> = kb * cb
                    let partC: SIMD3<Float> = kc * cc
                    let mixed: SIMD3<Float> = partA + partB + partC
                    grid[g] = mixed / sum
                }
            }
        }

        for py in 0..<rect.height {
            let gy = Float(py) / spacing
            let y0 = Int(gy)
            let ty = gy - Float(y0)
            let row0 = y0 * gw
            let row1 = row0 + gw
            var o = ((rect.y + py) * atlasSize + rect.x) * 4
            for px in 0..<rect.width {
                let gx = Float(px) / spacing
                let x0 = Int(gx)
                let tx = gx - Float(x0)
                let g00 = grid[row0 + x0]
                let g01 = grid[row0 + x0 + 1]
                let g10 = grid[row1 + x0]
                let g11 = grid[row1 + x0 + 1]
                let top: SIMD3<Float> = g00 + (g01 - g00) * tx
                let bottom: SIMD3<Float> = g10 + (g11 - g10) * tx
                let v: SIMD3<Float> = top + (bottom - top) * ty
                atlas[o] = byte(Float(atlas[o]) + v.x)
                atlas[o + 1] = byte(Float(atlas[o + 1]) + v.y)
                atlas[o + 2] = byte(Float(atlas[o + 2]) + v.z)
                o += 4
            }
        }
    }

    @inline(__always)
    private static func cross2(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        a.x * b.y - a.y * b.x
    }

    @inline(__always)
    private static func byte(_ v: Float) -> UInt8 {
        UInt8(max(0, min(255, v + 0.5)))
    }
}
