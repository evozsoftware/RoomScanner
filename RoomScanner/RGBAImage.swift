import CoreGraphics
import Foundation
import ImageIO

/// 8-bit RGBX pixels in sRGB, row 0 at the top of the image.
struct RGBAImage {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Draws a CGImage into an sRGB RGBX buffer.
    init?(_ image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Decodes an image file, optionally downsampled so its longer side is at most `maxPixelSize`.
    static func load(_ url: URL, maxPixelSize: Int? = nil) -> RGBAImage? {
        guard let image = loadCGImage(url, maxPixelSize: maxPixelSize) else { return nil }
        return RGBAImage(image)
    }

    static func loadCGImage(_ url: URL, maxPixelSize: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let i = (y * width + x) * 4
        return SIMD3<Float>(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
    }

    /// Bilinear sample at continuous pixel coordinates (pixel centers at +0.5), sRGB 0...1.
    func sample(x: Float, y: Float) -> SIMD3<Float> {
        sample255(x: x, y: y) / 255
    }

    /// Bilinear sample at continuous pixel coordinates (pixel centers at +0.5), sRGB 0...255.
    /// Coordinates outside the image are clamped to its edge.
    func sample255(x: Float, y: Float) -> SIMD3<Float> {
        guard x.isFinite, y.isFinite else { return SIMD3<Float>(repeating: 128) }
        let fx = min(max(x - 0.5, 0), Float(width - 1))
        let fy = min(max(y - 0.5, 0), Float(height - 1))
        let x0 = Int(fx)
        let y0 = Int(fy)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let tx = fx - Float(x0)
        let ty = fy - Float(y0)
        let top = pixel(x0, y0) + (pixel(x1, y0) - pixel(x0, y0)) * tx
        let bottom = pixel(x0, y1) + (pixel(x1, y1) - pixel(x0, y1)) * tx
        return top + (bottom - top) * ty
    }
}
