import Foundation
import Metal
import StoryboardCore

/// A storyboard ready to draw: the `.osb` laid under one difficulty's own
/// events, resolved once.
///
/// What a game host loads. It holds no GPU state, so it is `Sendable` and can
/// be built on any thread; ``StoryboardTextures`` is the GPU half.
public struct OsuStoryboard: Sendable {
    /// Whether the storyboard was authored for the 854-wide stage; read from
    /// the difficulty's `[General]`, not the `.osb`.
    public let isWidescreen: Bool

    package let sprites: [PreparedSprite]

    /// Normalised image paths of every sprite frame, for ``references(path:)``.
    private let referencedPaths: Set<String>

    /// `true` when there is nothing to draw.
    public var isEmpty: Bool { sprites.isEmpty }

    /// Every image file the storyboard draws, as written in the source,
    /// sorted and without repeats. Feed it to
    /// ``StoryboardTextures/build(device:paths:image:uploadQueue:)``.
    public var imagePaths: [String] { FrameTextures.atlasPaths(for: sprites) }

    /// Reads a storyboard from file text. Synchronous and thread-agnostic.
    ///
    /// The `.osb` is read with the played difficulty's format version, as osu!
    /// does, and draws beneath the difficulty's own sprites.
    ///
    /// - Parameters:
    ///   - osbText: the folder's `.osb`, or `nil` when there is none.
    ///   - difficultyText: the `.osu` being played.
    public static func load(osbText: String?, difficultyText: String) -> OsuStoryboard {
        let merged = StoryboardSourceMerge.merge(osbText: osbText, playing: difficultyText)
        let sprites = StoryboardResolver.prepare(merged.sprites)
        return OsuStoryboard(
            isWidescreen: OsuParser.parse(difficultyText).isWidescreen,
            sprites: sprites,
        )
    }

    private init(isWidescreen: Bool, sprites: [PreparedSprite]) {
        self.isWidescreen = isWidescreen
        self.sprites = sprites
        referencedPaths = Set(sprites.flatMap(\.texturePaths).map(StoryboardAssetPath.normalise))
    }

    /// Whether any sprite draws the image at `path`.
    ///
    /// For the background rule: when a storyboard draws the map's background
    /// itself, the host should not draw it a second time underneath. Compared
    /// like the editor compares files: case-insensitive, either separator,
    /// `.` and `..` resolved. Animation frames count.
    public func references(path: String) -> Bool {
        let normalised = StoryboardAssetPath.normalise(path)
        return !normalised.isEmpty && referencedPaths.contains(normalised)
    }

    /// Builds the textures for every image, reading files from `folder`.
    ///
    /// Paths resolve the way the editor's do: case-insensitive, either
    /// separator. An image that is missing or fails to decode is not an error;
    /// its sprites draw as flat quads. Blocking: call it off the main thread.
    ///
    /// - Returns: `nil` when there is nothing to draw.
    public func makeTextures(
        device: MTLDevice,
        folder: URL,
        uploadQueue: MTLCommandQueue? = nil,
    ) throws -> StoryboardTextures? {
        let index = StoryboardTextures.fileIndex(in: folder)
        return try StoryboardTextures.build(
            device: device, paths: imagePaths,
            image: { path in index[StoryboardAssetPath.normalise(path)].map(StoryboardImageSource.url) },
            uploadQueue: uploadQueue,
        )
    }
}

/// The images of a storyboard, packed into GPU atlas pages.
///
/// Immutable once built, so one instance can be built on a background thread
/// and used from another.
public final class StoryboardTextures: @unchecked Sendable {
    package let atlas: TextureAtlas

    private init(atlas: TextureAtlas) {
        self.atlas = atlas
    }

    /// Decodes and packs `paths`. Blocking.
    ///
    /// - Parameters:
    ///   - paths: image paths as the storyboard writes them.
    ///   - image: where a path's pixels come from; `nil` for a file that does
    ///     not exist (its sprites draw as flat quads).
    ///   - uploadQueue: queue for the upload blits; a private one by default.
    /// - Returns: `nil` when `paths` is empty.
    public static func build(
        device: MTLDevice,
        paths: [String],
        image: (String) -> StoryboardImageSource?,
        uploadQueue: MTLCommandQueue? = nil,
    ) throws -> StoryboardTextures? {
        try build(device: device, paths: paths, image: image, uploadQueue: uploadQueue, maskBuilder: nil)
    }

    /// The editor's variant: also builds the alpha masks hit-testing needs.
    package static func build(
        device: MTLDevice,
        paths: [String],
        image: (String) -> StoryboardImageSource?,
        uploadQueue: MTLCommandQueue? = nil,
        maskBuilder: AlphaMaskBuilder?,
    ) throws -> StoryboardTextures? {
        guard !paths.isEmpty else { return nil }
        guard let queue = uploadQueue ?? device.makeCommandQueue() else {
            throw StoryboardRuntimeError.commandQueueCreationFailed
        }

        // The placeholder rides along so a missing image always has a real flat
        // quad to draw. Not part of `paths`: it never changes.
        let placeholder = FrameTextures.placeholderPath
        guard let atlas = TextureAtlas(
            device: device,
            commandQueue: queue,
            paths: paths + [placeholder],
            textureProvider: { path in
                path == placeholder ? .data(FrameTextures.placeholderImage) : image(path)
            },
            maskBuilder: maskBuilder,
        ) else { return nil }
        return StoryboardTextures(atlas: atlas)
    }

    /// Every file under `folder`, by its normalised relative path.
    ///
    /// A snapshot: files added later are not seen.
    package static func fileIndex(in folder: URL) -> [String: URL] {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles],
        ) else { return [:] }

        let rootComponents = root.pathComponents
        var index: [String: URL] = [:]
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard components.count > rootComponents.count else { continue }
            let relative = components.dropFirst(rootComponents.count).joined(separator: "/")
            index[StoryboardAssetPath.normalise(relative)] = url
        }
        return index
    }
}
