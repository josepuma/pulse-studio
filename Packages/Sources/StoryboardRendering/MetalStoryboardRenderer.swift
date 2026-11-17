import Metal
import MetalKit
import PixelKernels
import StoryboardCore
import StoryboardRuntime
import simd

/// Draws resolved storyboard sprites with Metal, for the editor.
///
/// The sprite drawing itself lives in `StoryboardSpritePass`, which a game can
/// use without the editor. This type is the editor's host around it: it owns
/// the command queue, the frame-in-flight semaphore, the selection and hover
/// measuring, the drag preview and the gameplay overlay.
/// Driven from `MTKViewDelegate.draw(in:)`, which AppKit calls on the main
/// thread, so the whole renderer is main-actor isolated.
@MainActor
public final class MetalStoryboardRenderer {
    public let device: MTLDevice

    private let commandQueue: MTLCommandQueue
    private let pass: StoryboardSpritePass
    private let probe = FrameProbe()
    private let pixelFormat: MTLPixelFormat

    /// Triple buffering: the CPU writes frame N+2 while the GPU reads frame N.
    private static let maxFramesInFlight = 3
    private let frameSemaphore = DispatchSemaphore(value: maxFramesInFlight)
    private var frameIndex = 0

    /// Sprite images packed into array-texture pages.
    private var atlas: TextureAtlas?

    /// Whether the storyboard was authored for the wide stage.
    ///
    /// Decides both the projection and where storyboard x sits on it: a 4:3
    /// storyboard is drawn on the narrower stage rather than stretched across
    /// this one, which is what osu! does with it.
    public var isWidescreen = true

    /// The part of the canvas the view shows, in canvas units, or `nil` for
    /// exactly the stage. Set by the canvas from its zoom and pan, and used
    /// only when drawing to the screen: a frame rendered into a texture — an
    /// export, a preview — is always the stage.
    public var visibleArea: CGRect?

    /// The hit objects to draw over the storyboard, or `nil` for none. EDITOR
    /// ONLY: read by `draw(at:in:)` alone — `render(into:)` (export, previews)
    /// and the frame they share never look at it, which a test pins. Set only
    /// by the canvas's `draw(in:)`.
    public var gameplay: GameplayMap?

    /// Built lazily the first time `gameplay` is set; nothing exists while off.
    private var overlay = LazyResource<GameplayOverlayRenderer>()

    /// Overlay resource builds so far (0 while it was never enabled).
    public var overlayBuildCount: Int { overlay.buildCount }
    /// Frames the overlay has actually drawn.
    public var overlayPassCount: Int { overlay.value?.passCount ?? 0 }

    /// Sprites drawn in the most recent frame, for on-screen diagnostics.
    public var lastDrawnCount: Int { pass.lastDrawnCount }

    /// The clip whose sprites should be measured, if any.
    ///
    /// Set by whoever owns the selection. Measuring happens inside the frame
    /// the renderer already resolves rather than in a pass of its own: the
    /// states are right there, and resolving a second time is how the inspector
    /// once cost 12ms a frame.
    ///
    /// A set, so a group selection is framed as one box around all of it.
    public var measuredClipIDs: Set<String> {
        get { probe.measuredClipIDs }
        set { probe.measuredClipIDs = newValue }
    }

    /// A clip being dragged, drawn where the drag has taken it.
    ///
    /// Applied after the box is measured, so the box keeps describing where
    /// the clip is in the document: the selection frame adds the drag itself,
    /// and a box that already contained it would show it twice.
    public var preview: ClipPreview? {
        get { probe.preview }
        set { probe.preview = newValue }
    }

    /// The box around `measuredClipIDs`' sprites, as of the last frame drawn.
    public var measuredBounds: ClipBounds? { probe.measuredBounds }

    /// The clip under the pointer, outlined so it can be picked.
    ///
    /// Measured in the same pass as the selection, for the same reason: the
    /// states are already resolved, and the outline has to follow a clip that
    /// moves while the pointer rests over it.
    public var hoveredClipID: String? {
        get { probe.hoveredClipID }
        set { probe.hoveredClipID = newValue }
    }

    /// The box around `hoveredClipID`'s sprites, as of the last frame drawn.
    public var hoveredBounds: ClipBounds? { probe.hoveredBounds }

    /// Which clip is drawn at a point on the stage, as of the last frame.
    ///
    /// Asked of the frame already on screen rather than resolving the moment
    /// again: what the pointer is over is what was drawn, and the states are
    /// still here from drawing it. Called on a pointer event, not per frame.
    ///
    /// - Parameter owner: the clip a sprite belongs to, or `nil` when it may
    ///   not be picked — those are clicked through.
    public func clip(at point: (x: Double, y: Double), owner: (String) -> String?) -> String? {
        var candidates: [CanvasHitTest.Candidate] = []
        let (states, indices) = pass.lastFrame
        let drawOrder = pass.drawOrder
        let atlas = pass.atlas
        candidates.reserveCapacity(states.count)
        for (position, state) in states.enumerated() {
            let sprite = drawOrder[indices[position]]
            // The same decision drawing made, so what can be picked is what
            // is on screen: a missing animation frame is not there to click.
            let entry: TextureAtlas.Entry?
            let size: SIMD2<Float>
            switch atlas.map({ FrameTextures.draw(for: sprite, frameIndex: state.frameIndex, in: $0.entries) }) {
            case let .texture(found)?:
                entry = found
                size = found.pixelSize
            case .placeholder?:
                entry = nil
                size = FrameTextures.placeholderSize
            case .nothing?, nil:
                continue
            }
            var state = state
            state.spriteId = sprite.id
            candidates.append(CanvasHitTest.Candidate(
                state: state,
                width: Double(size.x),
                height: Double(size.y),
                origin: sprite.origin,
                // A placeholder is a flat quad: its box is exactly what it
                // draws, so it has no mask.
                mask: entry?.mask,
            ))
        }
        return CanvasHitTest.clip(at: point, in: candidates, owner: owner)
    }

    public init(device: MTLDevice, pixelFormat: MTLPixelFormat) throws {
        self.device = device
        self.pixelFormat = pixelFormat

        guard let queue = device.makeCommandQueue() else {
            throw RendererError.commandQueueCreationFailed
        }
        commandQueue = queue

        pass = try StoryboardSpritePass(
            device: device, pixelFormat: pixelFormat,
            library: try Self.makeLibrary(device: device),
            framesInFlight: Self.maxFramesInFlight,
        )
        pass.spriteHook = Self.makeHook(probe)
    }

    /// Built outside the actor on purpose: a closure created in a main-actor
    /// method inherits main-actor isolation and traps if it runs elsewhere.
    /// The probe is a plain class, so the hook has nothing to be isolated to.
    private nonisolated static func makeHook(_ probe: FrameProbe) -> SpriteFrameBuilder.SpriteHook {
        { sprite, state, size in probe.visit(sprite, &state, size) }
    }

    /// The projection the sprite pass uses; see
    /// ``StoryboardSpritePass/projectionMatrix(widescreen:visible:)``.
    nonisolated static func projectionMatrix(widescreen: Bool, visible: CGRect?) -> matrix_float4x4 {
        StoryboardSpritePass.projectionMatrix(widescreen: widescreen, visible: visible)
    }

    /// Loads the shader library.
    ///
    /// SwiftPM copies `.metal` files into the resource bundle verbatim rather
    /// than compiling them, so a prebuilt `.metallib` only exists in an Xcode
    /// build. Prefer that when present, and otherwise compile the shader source
    /// at startup — which also makes shader edits visible on the next launch
    /// without a full rebuild.
    private static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let library = try? device.makeDefaultLibrary(bundle: Bundle.module) {
            return library
        }

        guard let url = Bundle.module.url(forResource: "Shaders", withExtension: "metal") else {
            throw RendererError.shaderLibraryUnavailable
        }

        let source = try String(contentsOf: url, encoding: .utf8)
        do {
            return try device.makeLibrary(source: source, options: nil)
        } catch {
            throw RendererError.shaderCompilationFailed(String(describing: error))
        }
    }

    // ─── Content ─────────────────────────────────────────────────────────────

    /// Sets the sprites to draw and uploads their textures.
    ///
    /// - Parameters:
    ///   - sprites: prepared sprites in storyboard order. They are grouped by
    ///     layer for drawing, and within a layer they keep the order given.
    ///   - textureProvider: supplies image data for a sprite's file path.
    ///     Returning `nil` draws that sprite as a flat tinted quad.
    public func setSprites(
        _ sprites: [PreparedSprite],
        textureProvider: (String) -> MTKTextureLoader.Source?,
    ) throws {
        // Rebuild the atlas only when the set of images actually changed.
        //
        // Editing an effect's parameters changes where its particles go, never
        // which files they use — and rebuilding means decoding every PNG in the
        // beatmap again, packing them, and uploading 4096² pages. That is a
        // visible stall on every drag of a slider, spent to arrive at the atlas
        // already on the GPU.
        //
        // Compared before sorting: building the set is proportional to the
        // sprite count and runs on every drag event, while sorting it only
        // matters when it has actually changed.
        let paths = FrameTextures.atlasPaths(for: sprites)
        var atlas = pass.atlas
        // Rebuild when the set of images changed, and also when the last build
        // could not find one of them: a path that resolved to nothing is drawn
        // as a flat quad, and the file it names is exactly the one someone is
        // about to drop into the folder. Without this the sprite stays a blank
        // square until the project is reopened, since the paths themselves
        // never changed.
        if paths != atlasPaths || atlas?.hasMissingTextures == true {
            atlas = loadTextures(paths: paths, textureProvider: textureProvider)
            atlasPaths = paths
        }
        try pass.setSprites(sprites, atlas: atlas)
    }

    /// The image paths the current atlas was built from, so an unchanged set
    /// can skip the rebuild.
    private var atlasPaths: [String] = []

    private func loadTextures(
        paths: [String],
        textureProvider: (String) -> MTKTextureLoader.Source?,
    ) -> TextureAtlas? {
        // The placeholder rides along in every atlas, made in code, so a
        // missing image always has a real flat quad to draw. It is added here
        // and not to the compared path set: it never changes.
        let placeholder = FrameTextures.placeholderPath
        return TextureAtlas(
            device: device,
            commandQueue: commandQueue,
            paths: paths + [placeholder],
            textureProvider: { path in
                path == placeholder ? .data(FrameTextures.placeholderImage) : textureProvider(path)
            },
            maskBuilder: StoryboardImageSource.maskBuilder,
        )
    }

    // ─── Drawing ─────────────────────────────────────────────────────────────

    /// Resolves and draws every sprite alive at `time`.
    public func draw(at time: Double, in view: MTKView) {
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable
        else { return }

        render(at: time, into: descriptor, visible: visibleArea) { commandBuffer in
            encodeGameplay(at: time, into: commandBuffer, target: drawable.texture)
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    /// The editor's gameplay overlay, over the storyboard just encoded. Off, it
    /// costs a nil check: no resources, no pass.
    private func encodeGameplay(at time: Double, into commandBuffer: MTLCommandBuffer, target: MTLTexture) {
        guard let gameplay else {
            overlay.value?.releaseTargets()
            return
        }
        let device = device
        let pixelFormat = pixelFormat
        guard let renderer = overlay.acquire({ try GameplayOverlayRenderer(device: device, drawablePixelFormat: pixelFormat) })
        else { return }
        renderer.encode(
            into: commandBuffer,
            frame: GameplayFrame.build(gameplay, at: time),
            map: gameplay,
            time: time,
            target: target,
            projection: StoryboardSpritePass.projectionMatrix(widescreen: isWidescreen, visible: visibleArea),
            widescreen: isWidescreen,
            frameSlot: frameIndex,
        )
    }

    /// Draws one frame into a texture, for anything that is not a screen.
    ///
    /// An export needs the same picture without a window to put it in — and
    /// faster than real time, since nothing is watching. Everything the frame
    /// needs is already independent of the view: only the pass descriptor and
    /// the drawable came from it, and a texture supplies the first while the
    /// second is what presenting is *for*.
    ///
    /// - Parameter background: what the frame is cleared to. Black unless a
    ///   caller has a reason: a storyboard is composited over black, and
    ///   anything else tints every partly transparent sprite.
    /// - Returns: false when the frame could not be drawn.
    @discardableResult
    public func render(
        at time: Double,
        into texture: MTLTexture,
        background: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1),
    ) -> Bool {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = background

        var drew = false
        // Always the stage: an export or a preview is the storyboard, not the
        // editor's zoomed view of it.
        render(at: time, into: descriptor, visible: nil) { commandBuffer in
            // Waited on rather than presented: an exporter reads the texture
            // back the moment this returns, and reading a frame the GPU has not
            // finished writing gives whatever was there before.
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            drew = true
        }
        return drew
    }

    /// The frame itself, whatever it is being drawn into.
    private func render(
        at time: Double,
        into descriptor: MTLRenderPassDescriptor,
        visible: CGRect?,
        finish: (MTLCommandBuffer) -> Void,
    ) {
        frameSemaphore.wait()
        frameIndex = (frameIndex + 1) % Self.maxFramesInFlight

        // Boxes are measured while the pass resolves this frame, so start clean:
        // a clip that stopped being drawn must not keep its last box.
        probe.beginFrame()

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else {
            frameSemaphore.signal()
            return
        }

        encoder.label = "StoryboardPass"
        pass.encode(
            into: encoder, atMilliseconds: time, widescreen: isWidescreen,
            visible: visible, brightness: 1, frameSlot: frameIndex,
        )
        encoder.endEncoding()

        commandBuffer.addCompletedHandler { [frameSemaphore] _ in
            frameSemaphore.signal()
        }
        finish(commandBuffer)
    }
}

// ─── Runtime types ───────────────────────────────────────────────────────────
//
// The canvas, atlas and texture sources moved to `StoryboardRuntime`, where a
// game can use them without the editor. These aliases keep this module's API
// as it was.

public typealias OsuCanvas = StoryboardRuntime.OsuCanvas
public typealias RendererError = StoryboardRuntimeError

extension MTKTextureLoader {
    /// Where a sprite's pixels come from.
    public typealias Source = StoryboardImageSource
}

extension StoryboardImageSource {
    /// Decodes the image, building the alpha mask the editor picks sprites with.
    ///
    /// The runtime has no mask builder of its own; `PixelKernels` stays out of it.
    func load(with loader: MTKTextureLoader) throws -> LoadedTexture {
        try load(device: loader.device, maskBuilder: Self.maskBuilder)
    }

    /// Builds masks with the optimised kernel.
    static let maskBuilder: AlphaMaskBuilder = { bytes, width, height, bytesPerRow, maskWidth, maskHeight in
        PixelKernels.maxAlpha(
            bytes, width: width, height: height, bytesPerRow: bytesPerRow,
            toWidth: maskWidth, height: maskHeight,
        )
    }
}


/// Measures the selected and hovered clips and applies the drag preview, from
/// inside the sprite pass's per-sprite hook.
///
/// A plain class, not main-actor isolated: the hook is a non-`@Sendable`
/// closure the pass calls on the thread that encodes, which is main here.
private final class FrameProbe {
    var measuredClipIDs: Set<String> = []
    var hoveredClipID: String?
    var preview: ClipPreview?
    private(set) var measuredBounds: ClipBounds?
    private(set) var hoveredBounds: ClipBounds?

    /// Clears last frame's boxes; the pass then fills them while it encodes.
    func beginFrame() {
        measuredBounds = nil
        hoveredBounds = nil
    }

    func visit(_ sprite: PreparedSprite, _ state: inout SpriteRenderState, _ size: SIMD2<Float>) {
        let isSelected = !measuredClipIDs.isEmpty
            && ClipBounds.sprite(sprite.id, belongsToAnyOf: measuredClipIDs)
        let isHovered = hoveredClipID.map { ClipBounds.sprite(sprite.id, belongsTo: $0) } ?? false
        if isSelected || isHovered {
            let box = ClipBounds.around(
                [state],
                sizeOf: { _ in (width: Double(size.x), height: Double(size.y)) },
                originOf: { _ in sprite.origin },
            )
            if let box, isSelected { measuredBounds = measuredBounds.map { $0.union(box) } ?? box }
            if let box, isHovered { hoveredBounds = hoveredBounds.map { $0.union(box) } ?? box }
        }
        // After measuring: the box describes the document, not the drag.
        if let preview, preview.covers(sprite.id) { preview.apply(to: &state) }
    }
}
