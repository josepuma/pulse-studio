import CoreGraphics
import Foundation
import ImageIO
import Metal
import StoryboardCore

/// Builds the CPU-side transparency mask of a decoded image.
///
/// Injected by the host: masks only serve hit-testing in the editor, and the
/// kernel that builds them lives in a target the runtime must not depend on.
/// Arguments mirror `PixelKernels.maxAlpha`: RGBA bytes, their size and row
/// stride, then the mask size.
package typealias AlphaMaskBuilder = @Sendable (
    _ bytes: UnsafeRawBufferPointer,
    _ width: Int,
    _ height: Int,
    _ bytesPerRow: Int,
    _ maskWidth: Int,
    _ maskHeight: Int,
) -> [UInt8]

/// A decoded texture together with the size the storyboard draws it at.
///
/// The two differ once an oversized image is shrunk to fit: the texture holds
/// fewer texels while the sprite still covers the same area of stage. Keeping
/// them apart is what makes the downscale invisible — taking the size from the
/// texture would shrink the sprite on screen with it.
public struct LoadedTexture {
    public let texture: MTLTexture
    public let drawnSize: SIMD2<Float>
    /// The image's transparency, kept on the CPU so the canvas can tell what
    /// the pointer is over. Built from the bytes already decoded for upload.
    public var mask: AlphaMask? = nil
}

/// Where a sprite's pixels come from.
///
/// Images are decoded through Core Graphics into straight (non-premultiplied)
/// RGBA rather than handed to `MTKTextureLoader` directly. The loader picks
/// a pixel format from the file — often BGRA for images written on macOS —
/// and the atlas assembles pages with a blit, which copies bytes without
/// reordering channels. A BGRA source would land in an RGBA page with red
/// and blue swapped, tinting every warm colour blue.
public enum StoryboardImageSource: Sendable {
    case url(URL)
    case data(Data)

    /// Decodes the image into a `.rgba8Unorm` texture.
    ///
    /// - Parameter maskBuilder: builds the transparency mask; `nil` skips it.
    package func load(device: MTLDevice, maskBuilder: AlphaMaskBuilder?) throws -> LoadedTexture {
        guard let image = decodeImage() else {
            throw StoryboardRuntimeError.imageDecodingFailed
        }

        // The size the storyboard draws at, which is the file's own size —
        // kept before any downscaling so a shrunken texture still covers
        // the same area of canvas.
        let drawnSize = SIMD2<Float>(Float(image.width), Float(image.height))
        let fitted = Self.fitted(image) ?? image

        let made = try Self.makeTexture(from: fitted, device: device, maskBuilder: maskBuilder)
        return LoadedTexture(texture: made.texture, drawnSize: drawnSize, mask: made.mask)
    }

    /// Shrinks an image that exceeds what the format accepts.
    ///
    /// Sprites wider than the limit are refused at playback, so an image
    /// above it is already invalid — showing it at full size would be the
    /// editor promising something the storyboard cannot deliver. It is also
    /// wasted work: the canvas is 854×480, so 2048 is already more than
    /// twice the resolution anything can display, and the extra texels cost
    /// atlas pages and bandwidth on every frame that samples them.
    ///
    /// The file on disk is untouched — only the copy handed to the GPU.
    private static func fitted(_ image: CGImage) -> CGImage? {
        let limit = OsuCanvas.maximumTextureSize
        let longest = max(image.width, image.height)
        guard longest > limit else { return nil }

        let ratio = Double(limit) / Double(longest)
        let width = max(1, Int((Double(image.width) * ratio).rounded()))
        let height = max(1, Int((Double(image.height) * ratio).rounded()))

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else { return nil }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private func decodeImage() -> CGImage? {
        let source: CGImageSource? = switch self {
        case let .url(url): CGImageSourceCreateWithURL(url as CFURL, nil)
        case let .data(data): CGImageSourceCreateWithData(data as CFData, nil)
        }
        guard let source else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Redraws the image into a known RGBA byte layout.
    ///
    /// Core Graphics handles whatever the source format was — indexed,
    /// greyscale, 16-bit, BGRA — and writes straight RGBA, which is what
    /// the shader premultiplies and the atlas expects.
    private static func makeTexture(
        from image: CGImage,
        device: MTLDevice,
        maskBuilder: AlphaMaskBuilder?,
    ) throws -> (texture: MTLTexture, mask: AlphaMask?) {
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4

        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let context = pixels.withUnsafeMutableBytes({ buffer in
            CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                // sRGB explicitly, not `CGColorSpaceCreateDeviceRGB`.
                //
                // The device space is whatever the display happens to be,
                // which on a modern Mac is a wide gamut: Core Graphics then
                // converts a plain sRGB PNG into it and the colours come out
                // pushed — more saturated than the file, and showing detail
                // that was never meant to be visible. osu! composites in
                // sRGB, so the pixels stay in the space they were authored
                // in.
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue,
            )
        }) else {
            throw StoryboardRuntimeError.imageDecodingFailed
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Follows the atlas: these textures are blitted into its pages, and
        // a blit copies bytes without interpreting them, so both sides have
        // to agree on what those bytes mean.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: TextureAtlas.pixelFormat,
            width: width,
            height: height,
            mipmapped: false,
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw StoryboardRuntimeError.textureAllocationFailed
        }

        pixels.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
            )
        }
        // From the same bytes, while they are here: once uploaded, reading
        // them back would mean waiting on the GPU.
        // Skipped when the host did not ask for one: only the editor picks sprites.
        let mask = maskBuilder.map { build -> AlphaMask in
            let maskSize = AlphaMask.size(width: width, height: height)
            return AlphaMask(
                width: maskSize.width,
                height: maskSize.height,
                alpha: pixels.withUnsafeBytes {
                    build($0, width, height, bytesPerRow, maskSize.width, maskSize.height)
                },
            )
        }
        return (texture, mask)
    }
}
