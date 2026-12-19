import simd

/// A smooth correction of where a photo shows the surface, on top of its camera pose: a grid of offsets that
/// spans the photo (full-resolution pixels), interpolated bilinearly between grid points.
///
/// Photo alignment (`PhotoAligner`) fits one per photo. A camera pose can only shift and turn a photo as a
/// whole. What is left differs across the photo: a door frame or a cable channel stands out of the model's
/// flat wall and every photo sees it from another side, and lenses bend lines a little toward the corners.
/// The grid takes that up, so edges meet where the texture switches photos.
struct PhotoWarp: Sendable {
    /// Grid points across and down; the first and last ones lie on the photo's edges.
    let columns: Int
    let rows: Int
    /// Distance between neighboring grid points (full-resolution pixels).
    let cellWidth: Float
    let cellHeight: Float
    /// The offset at every grid point, row by row (full-resolution pixels).
    let offsets: [SIMD2<Float>]

    /// The largest offset (full-resolution pixels).
    var largestOffset: Float {
        offsets.reduce(0) { max($0, simd_length($1)) }
    }

    /// The offset at a full-resolution pixel position (positions outside the photo use its edge).
    func offset(x: Float, y: Float) -> SIMD2<Float> {
        let cell = PhotoWarp.locate(gridX: x / cellWidth, gridY: y / cellHeight, columns: columns, rows: rows)
        return offsets.withUnsafeBufferPointer { values in
            PhotoWarp.interpolate(values.baseAddress!, columns: columns, cell: cell)
        }
    }

    /// The grid cell for grid coordinates (index of its top-left grid point) and the position inside it
    /// (0…1 in each direction), clamped to the grid.
    @inline(__always)
    static func locate(gridX: Float, gridY: Float, columns: Int, rows: Int) -> (index: Int, tx: Float, ty: Float) {
        guard gridX.isFinite, gridY.isFinite else { return (0, 0, 0) }
        let x = min(max(gridX, 0), Float(columns - 1))
        let y = min(max(gridY, 0), Float(rows - 1))
        let i = min(Int(x), columns - 2)
        let j = min(Int(y), rows - 2)
        return (j * columns + i, x - Float(i), y - Float(j))
    }

    /// Bilinear interpolation inside a grid cell; `grid` points at the photo's first grid point.
    @inline(__always)
    static func interpolate(_ grid: UnsafePointer<SIMD2<Float>>, columns: Int,
                            cell: (index: Int, tx: Float, ty: Float)) -> SIMD2<Float> {
        let a = grid[cell.index]
        let b = grid[cell.index + 1]
        let c = grid[cell.index + columns]
        let d = grid[cell.index + columns + 1]
        let top = a + (b - a) * cell.tx
        let bottom = c + (d - c) * cell.tx
        return top + (bottom - top) * cell.ty
    }
}
