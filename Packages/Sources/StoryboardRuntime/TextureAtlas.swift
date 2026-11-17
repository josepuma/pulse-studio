import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import StoryboardCore

/// Packs sprite images into array-texture slices and records where each one landed.
///
/// A slice is only as useful as the region a sprite actually occupies, so every
/// entry carries the UV rectangle covering its pixels. Sampling the full slice
/// instead would stretch each image across the whole page.
package struct TextureAtlas {
    /// Where one sprite's pixels live inside the array texture.
    package struct Entry {
        /// Slice index within the array texture.
        package let slice: UInt32
        /// UV rectangle covering the sprite: `(u0, v0, u1, v1)`.
        package let uvRect: SIMD4<Float>
        /// Original pixel size, used to size the quad.
        package let pixelSize: SIMD2<Float>
        /// The image's transparency, for picking on the canvas.
        package var mask: AlphaMask? = nil
    }

    package let texture: MTLTexture
    package private(set) var entries: [String: Entry] = [:]

    /// Paths asked for that produced no texture.
    ///
    /// Kept so the renderer can tell "this atlas is complete" from "this atlas
    /// is missing files that may since have appeared". A sprite whose image is
    /// absent draws as a flat quad, which looks the same whether the file is
    /// genuinely gone or was added a second ago.
    package private(set) var missingPaths: Set<String> = []

    package var hasMissingTextures: Bool { !missingPaths.isEmpty }

    /// Page dimension.
    ///
    /// 4096 comfortably fits a 1920×1080 background alongside other sprites;
    /// every Metal GPU family supports at least this size for 2D arrays.
    package static let pageSize = 4096

    /// What atlas pages, and the sprite textures blitted into them, are stored
    /// as.
    ///
    /// Plain `rgba8Unorm`, not the `_srgb` variant: osu! blends storyboards in
    /// gamma space, so the bytes are used as they stand. Converting to linear
    /// light and back is more correct in the abstract and does not match what
    /// the artwork was drawn against — overlaps darken and edges pick up a
    /// fringe.
    ///
    /// A blit copies bytes without interpreting them, so every texture that
    /// reaches a page has to be this format too.
    package static let pixelFormat: MTLPixelFormat = .rgba8Unorm

    /// Whether atlas pages carry mipmaps.
    ///
    /// They do not: a storyboard scales its sprites up far more often than
    /// down, and building the chain for several 4096² pages costs memory and
    /// upload time for detail rarely asked for.
    ///
    /// The sampler has to agree. Filtering between levels that do not exist is
    /// undefined — the hardware samples whatever it finds, which appears as
    /// detail the sprite never had.
    package static let isMipmapped = false

    /// Transparent gutter around each sprite.
    ///
    /// Linear filtering samples a texel's neighbours, so sprites packed edge to
    /// edge bleed into each other — every sprite picks up a border of whatever
    /// sits beside it on the page. The gutter gives the filter transparent
    /// pixels to blend with instead.
    package static let padding = 2

    // ─── Building ────────────────────────────────────────────────────────────

    /// Loads and packs every path the provider can supply.
    ///
    /// `maskBuilder` is only given by hosts that pick sprites (the editor).
    ///
    /// Paths that fail to load are simply absent from ``entries``; the renderer
    /// draws those sprites as flat quads instead of failing the whole load.
    package init?(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        paths: [String],
        textureProvider: (String) -> StoryboardImageSource?,
        maskBuilder: AlphaMaskBuilder? = nil,
    ) {

        // Load first, then pack: packing needs every size up front, and tall
        // images should be placed before short ones to reduce wasted rows.
        var loaded: [(path: String, loaded: LoadedTexture)] = []
        var missing: Set<String> = []
        for path in paths {
            guard let source = textureProvider(path),
                  let texture = try? source.load(device: device, maskBuilder: maskBuilder)
            else {
                missing.insert(path)
                continue
            }
            loaded.append((path, texture))
        }
        guard !loaded.isEmpty else { return nil }

        loaded.sort { lhs, rhs in
            lhs.loaded.texture.height == rhs.loaded.texture.height
                ? lhs.loaded.texture.width > rhs.loaded.texture.width
                : lhs.loaded.texture.height > rhs.loaded.texture.height
        }

        var packer = ShelfPacker(pageSize: Self.pageSize)
        var placements: [(entry: (path: String, loaded: LoadedTexture), slot: ShelfPacker.Slot)] = []

        // Reserve the gutter as part of each sprite's footprint, so neighbours
        // are always at least `padding` texels apart.
        //
        // A sprite too large for a page is dropped rather than cropped — it
        // then renders as a flat quad, which is obvious, instead of as a
        // stretched image, which looks like an animation bug.
        for entry in loaded {
            guard let slot = packer.place(
                width: entry.loaded.texture.width + Self.padding * 2,
                height: entry.loaded.texture.height + Self.padding * 2,
            ) else {
                // Too large for a page. Recorded as missing so the sprite is
                // known to be drawing without its image, though rebuilding will
                // not help this one — only a smaller file will.
                missing.insert(entry.path)
                continue
            }
            placements.append((entry, slot))
        }
        guard !placements.isEmpty else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat,
            width: Self.pageSize,
            height: Self.pageSize,
            mipmapped: Self.isMipmapped,
        )
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = packer.pageCount
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .private

        guard let atlas = device.makeTexture(descriptor: descriptor),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder()
        else { return nil }

        atlas.label = "SpriteAtlas"

        // Pages start as uninitialised GPU memory, which samples as garbage in
        // the gaps between packed sprites. Zero every page before copying.
        let pageBytes = Self.pageSize * Self.pageSize * 4
        guard let clearBuffer = device.makeBuffer(
            length: pageBytes,
            options: .storageModeShared,
        ) else { return nil }
        memset(clearBuffer.contents(), 0, pageBytes)

        for page in 0..<packer.pageCount {
            blit.copy(
                from: clearBuffer,
                sourceOffset: 0,
                sourceBytesPerRow: Self.pageSize * 4,
                sourceBytesPerImage: pageBytes,
                sourceSize: MTLSize(width: Self.pageSize, height: Self.pageSize, depth: 1),
                to: atlas,
                destinationSlice: page,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            )
        }

        let inversePageSize = 1 / Float(Self.pageSize)
        for (entry, slot) in placements {
            // The slot includes the gutter; the pixels go inside it.
            let originX = slot.x + Self.padding
            let originY = slot.y + Self.padding
            let width = entry.loaded.texture.width
            let height = entry.loaded.texture.height

            // The packer guarantees the whole sprite fits, so a copy that would
            // run past the page edge means the two disagree. Skipping is the
            // safe response: copying part of a sprite while reporting its full
            // size stretches the image across the quad.
            guard originX + width <= Self.pageSize,
                  originY + height <= Self.pageSize
            else {
                assertionFailure("packer placed \(entry.path) outside its page")
                continue
            }

            blit.copy(
                from: entry.loaded.texture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: atlas,
                destinationSlice: slot.page,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: originX, y: originY, z: 0),
            )

            // Inset the UV rectangle by half a texel so the sampler stays
            // within this sprite's pixels even at the very edge.
            let halfTexel = 0.5 * inversePageSize
            entries[entry.path] = Entry(
                slice: UInt32(slot.page),
                uvRect: SIMD4<Float>(
                    Float(originX) * inversePageSize + halfTexel,
                    Float(originY) * inversePageSize + halfTexel,
                    Float(originX + width) * inversePageSize - halfTexel,
                    Float(originY + height) * inversePageSize - halfTexel,
                ),
                // The size drawn on the stage, not the texture's own — an
                // oversized image is shrunk before upload, and reading the
                // texture here would shrink the sprite on screen with it.
                pixelSize: entry.loaded.drawnSize,
                mask: entry.loaded.mask,
            )
        }

        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        texture = atlas
        missingPaths = missing
    }

    /// Number of slices in the array texture.
    package var pageCount: Int { texture.arrayLength }
}
