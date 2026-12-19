import CoreGraphics
import Foundation
import ImageIO

/// A photo as gray levels (0…255) at a small working size plus halvings, for lining photos up by what they
/// show (`PhotoAligner`). Coordinates as for the full photo: origin at the top-left corner, pixel centers
/// at +0.5, so a full-resolution position maps to level l by multiplying it with `scale(l)`.
struct GrayPyramid: Sendable {
    struct Level: Sendable {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    /// Level 0 is the working size, every further level half of the one before (2×2 averages).
    let levels: [Level]
    /// Level 0's size divided by the full photo's size.
    let baseScale: SIMD2<Float>

    /// Full-resolution pixel positions times this are positions in level `level`.
    func scale(_ level: Int) -> SIMD2<Float> {
        baseScale / Float(1 << level)
    }

    /// Decodes the photo with its longer side at most `maxPixelSize`, in gray, and halves it until there
    /// are `levelCount` levels. Nil when the photo can't be decoded or is too small for that many levels.
    static func load(_ url: URL, fullWidth: Int, fullHeight: Int, maxPixelSize: Int,
                     levelCount: Int) -> GrayPyramid? {
        guard fullWidth > 0, fullHeight > 0, levelCount >= 1,
              let image = RGBAImage.loadCGImage(url, maxPixelSize: maxPixelSize)
        else { return nil }
        let width = image.width
        let height = image.height
        guard width >= 16, height >= 16 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        var levels = [Level(width: width, height: height, pixels: pixels)]
        while levels.count < levelCount {
            guard let half = halve(levels[levels.count - 1]) else { return nil }
            levels.append(half)
        }
        let scale = SIMD2<Float>(Float(width) / Float(fullWidth), Float(height) / Float(fullHeight))
        return GrayPyramid(levels: levels, baseScale: scale)
    }

    /// Half the size, every pixel the mean of 2×2 (a last odd row or column is dropped, which keeps
    /// position × 0.5 exact).
    private static func halve(_ level: Level) -> Level? {
        let width = level.width / 2
        let height = level.height / 2
        guard width >= 8, height >= 8 else { return nil }
        var half = [UInt8](repeating: 0, count: width * height)
        let sourceWidth = level.width
        level.pixels.withUnsafeBufferPointer { source in
            half.withUnsafeMutableBufferPointer { target in
                for y in 0..<height {
                    let top = 2 * y * sourceWidth
                    let bottom = top + sourceWidth
                    for x in 0..<width {
                        let a = Int(source[top + 2 * x]) + Int(source[top + 2 * x + 1])
                        let b = Int(source[bottom + 2 * x]) + Int(source[bottom + 2 * x + 1])
                        target[y * width + x] = UInt8((a + b + 2) / 4)
                    }
                }
            }
        }
        return Level(width: width, height: height, pixels: half)
    }

    /// Bilinear sample of a level's pixels at continuous coordinates (pixel centers at +0.5); outside
    /// the image it is clamped to the edge.
    @inline(__always)
    static func sample(_ pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int, x: Float, y: Float) -> Float {
        let fx = min(max(x - 0.5, 0), Float(width - 1))
        let fy = min(max(y - 0.5, 0), Float(height - 1))
        let x0 = Int(fx)
        let y0 = Int(fy)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let tx = fx - Float(x0)
        let ty = fy - Float(y0)
        let row0 = y0 * width
        let row1 = y1 * width
        let a = Float(pixels[row0 + x0])
        let b = Float(pixels[row0 + x1])
        let c = Float(pixels[row1 + x0])
        let d = Float(pixels[row1 + x1])
        let top = a + (b - a) * tx
        let bottom = c + (d - c) * tx
        return top + (bottom - top) * ty
    }

    /// The gray value at (x, y) and how fast it changes there: central differences one pixel apart,
    /// in gray levels per pixel (x to the right, y down).
    @inline(__always)
    static func sampleWithGradient(_ pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int,
                                   x: Float, y: Float) -> SIMD3<Float> {
        let value = sample(pixels, width: width, height: height, x: x, y: y)
        let right = sample(pixels, width: width, height: height, x: x + 1, y: y)
        let left = sample(pixels, width: width, height: height, x: x - 1, y: y)
        let below = sample(pixels, width: width, height: height, x: x, y: y + 1)
        let above = sample(pixels, width: width, height: height, x: x, y: y - 1)
        return SIMD3<Float>(value, (right - left) * 0.5, (below - above) * 0.5)
    }
}
