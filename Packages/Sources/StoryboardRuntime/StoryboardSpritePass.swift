import CoreGraphics
import Foundation
import Metal
import StoryboardCore
import StoryboardShaderTypes
import simd

/// Draws resolved storyboard sprites into a render encoder the host owns.
///
/// Sprites are batched into one instance buffer and drawn in runs of one blend
/// mode; textures live in a single array texture, so a batch samples without
/// rebinding.
///
/// The pass has no queue, semaphore, clock or target of its own. The host
/// decides when a frame is encoded, at what time, and where it goes.
///
/// Not isolated to any actor and not `Sendable`: one thread drives it at a
/// time, and the host picks which (the editor uses main, a game may build it on
/// a background task and then hand it over).
public final class StoryboardSpritePass {
    private let device: MTLDevice
    private let normalPipeline: MTLRenderPipelineState
    private let additivePipeline: MTLRenderPipelineState
    private let samplerState: MTLSamplerState

    /// One instance and one uniform buffer per frame in flight, so the CPU
    /// writing frame N+2 never touches what the GPU reads for frame N.
    private let framesInFlight: Int
    private var instanceBuffers: [MTLBuffer] = []
    private let uniformBuffers: [MTLBuffer]
    private var instanceCapacity = 0

    private var builder = SpriteFrameBuilder()

    /// Sprite images packed into array-texture pages.
    package private(set) var atlas: TextureAtlas?

    /// Sprites drawn in the most recent frame, for on-screen diagnostics.
    public private(set) var lastDrawnCount = 0

    /// Called for every sprite about to be drawn; see ``SpriteFrameBuilder/SpriteHook``.
    package var spriteHook: SpriteFrameBuilder.SpriteHook?

    /// The most recent frame's resolved states, and which ``drawOrder`` entry
    /// each came from. For hit-testing what is on screen.
    package var lastFrame: (states: [SpriteRenderState], indices: [Int]) {
        (builder.states, builder.indices)
    }

    /// Sprites in draw order.
    package var drawOrder: [PreparedSprite] { builder.drawOrder }

    /// Creates the pass from the shaders embedded in ``SpriteShaderSource``.
    ///
    /// What a host that is not the editor calls: no resources to find, no
    /// library to prepare.
    public convenience init(
        device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        framesInFlight: Int = 3,
    ) throws {
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: SpriteShaderSource.source, options: nil)
        } catch {
            throw StoryboardRuntimeError.shaderCompilationFailed(String(describing: error))
        }
        try self.init(device: device, pixelFormat: pixelFormat, library: library, framesInFlight: framesInFlight)
    }

    /// Creates the pass.
    ///
    /// - Parameters:
    ///   - library: holds `spriteVertex` and `spriteFragment`. Passed in, not
    ///     found here: the runtime has no resources, and the creator knows
    ///     where its shader source lives.
    ///   - pixelFormat: the colour attachment format of every encoder this
    ///     pass will draw into.
    ///   - framesInFlight: how many frames the host keeps in flight; the
    ///     `frameSlot` given to ``encode(into:atMilliseconds:widescreen:visible:brightness:frameSlot:)``
    ///     must be below it.
    public init(
        device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        library: MTLLibrary,
        framesInFlight: Int = 3,
    ) throws {
        precondition(framesInFlight > 0, "framesInFlight must be positive")
        self.device = device
        self.framesInFlight = framesInFlight

        guard let vertex = library.makeFunction(name: "spriteVertex") else {
            throw StoryboardRuntimeError.missingShaderFunction("spriteVertex")
        }
        guard let fragment = library.makeFunction(name: "spriteFragment") else {
            throw StoryboardRuntimeError.missingShaderFunction("spriteFragment")
        }
        normalPipeline = try Self.makePipeline(
            device: device, pixelFormat: pixelFormat, vertex: vertex, fragment: fragment,
            additive: false, label: "Sprite/Normal",
        )
        additivePipeline = try Self.makePipeline(
            device: device, pixelFormat: pixelFormat, vertex: vertex, fragment: fragment,
            additive: true, label: "Sprite/Additive",
        )

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        // Follows the atlas: filtering between levels a texture does not have
        // is undefined and shows up as detail the sprite never had.
        samplerDescriptor.mipFilter = TextureAtlas.isMipmapped ? .linear : .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else {
            throw StoryboardRuntimeError.samplerCreationFailed
        }
        samplerState = sampler

        var uniforms: [MTLBuffer] = []
        for index in 0..<framesInFlight {
            guard let buffer = device.makeBuffer(
                length: MemoryLayout<Uniforms>.stride, options: .storageModeShared,
            ) else { throw StoryboardRuntimeError.bufferAllocationFailed }
            buffer.label = "Uniforms[\(index)]"
            uniforms.append(buffer)
        }
        uniformBuffers = uniforms

        try growInstanceBuffers(to: 4096)
    }

    // ─── Content ─────────────────────────────────────────────────────────────

    /// Sets what to draw: a storyboard and the textures built for it.
    ///
    /// Call it off the draw path (it may allocate instance buffers). A `nil`
    /// `textures` draws nothing.
    public func setContent(_ storyboard: OsuStoryboard, textures: StoryboardTextures?) throws {
        try setSprites(storyboard.sprites, atlas: textures?.atlas)
    }

    /// Sets the sprites to draw and the atlas they sample.
    ///
    /// Passing a `nil` atlas draws nothing.
    package func setSprites(_ sprites: [PreparedSprite], atlas: TextureAtlas?) throws {
        builder.setSprites(sprites)
        self.atlas = atlas
        if builder.drawOrder.count > instanceCapacity {
            try growInstanceBuffers(to: builder.drawOrder.count)
        }
    }

    // ─── Drawing ─────────────────────────────────────────────────────────────

    /// Resolves the sprites alive at `timeMs` and draws them.
    ///
    /// The time is an argument and nothing is remembered between calls, so any
    /// order of times is fine (seeking backwards included).
    ///
    /// Encoder state this call changes, and which the host must set again if it
    /// relies on it afterwards: render pipeline state, vertex buffers 0
    /// (instances) and 1 (uniforms), fragment texture 0 (the atlas), fragment
    /// sampler 0, and cull mode (`.none`, because mirrored sprites reverse
    /// winding). When the frame has nothing to draw it changes nothing.
    ///
    /// It never sets the viewport or scissor, never ends encoding, commits, or
    /// waits: the host owns the target. Sprites are mapped to the whole
    /// viewport, so a host that wants the stage letterboxed sets the viewport
    /// first.
    ///
    /// - Parameters:
    ///   - widescreen: whether the storyboard was authored for the 854-wide
    ///     stage (`true`) or the 640-wide one.
    ///   - visible: the part of the canvas to show, in canvas units; `nil` is
    ///     exactly the stage.
    ///   - brightness: multiplies colour (not opacity); 1 is unchanged.
    ///   - frameSlot: which frame in flight this is, in `0..<framesInFlight`;
    ///     selects the buffers written, so two frames in flight never share one.
    public func encode(
        into encoder: MTLRenderCommandEncoder,
        atMilliseconds timeMs: Double,
        widescreen: Bool,
        visible: CGRect? = nil,
        brightness: Float = 1,
        frameSlot: Int,
    ) {
        precondition((0..<framesInFlight).contains(frameSlot), "frameSlot out of range")

        builder.build(
            atMilliseconds: timeMs, entries: atlas?.entries,
            widescreen: widescreen, brightness: brightness, hook: spriteHook,
        )
        lastDrawnCount = builder.instances.count
        guard let atlas, !builder.instances.isEmpty else { return }

        let instanceBuffer = instanceBuffers[frameSlot]
        let uniformBuffer = uniformBuffers[frameSlot]

        builder.instances.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            instanceBuffer.contents()
                .bindMemory(to: SpriteInstance.self, capacity: instanceCapacity)
                .update(from: base, count: source.count)
        }
        var uniforms = Uniforms(
            projection: SpriteFrameBuilder.projectionMatrix(widescreen: widescreen, visible: visible),
        )
        uniformBuffer.contents().copyMemory(from: &uniforms, byteCount: MemoryLayout<Uniforms>.stride)

        // Mirrored sprites have reversed winding, so both faces must draw.
        encoder.setCullMode(.none)
        encoder.setVertexBuffer(instanceBuffer, offset: 0, index: Int(BufferIndexInstances.rawValue))
        encoder.setVertexBuffer(uniformBuffer, offset: 0, index: Int(BufferIndexUniforms.rawValue))
        encoder.setFragmentTexture(atlas.texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)

        // Pipeline switches only where the blend mode changes: drawing all
        // normal sprites and then all additive ones would be fewer state
        // changes but wrong, since a storyboard interleaves them deliberately.
        for batch in builder.batches {
            encoder.setRenderPipelineState(batch.isAdditive ? additivePipeline : normalPipeline)
            encoder.drawPrimitives(
                type: .triangle, vertexStart: 0, vertexCount: 6,
                instanceCount: batch.count, baseInstance: batch.start,
            )
        }
    }

    /// Orthographic projection from canvas space to clip space.
    ///
    /// See ``SpriteFrameBuilder/projectionMatrix(widescreen:visible:)``.
    public nonisolated static func projectionMatrix(widescreen: Bool, visible: CGRect?) -> matrix_float4x4 {
        SpriteFrameBuilder.projectionMatrix(widescreen: widescreen, visible: visible)
    }

    // ─── Setup ───────────────────────────────────────────────────────────────

    private func growInstanceBuffers(to count: Int) throws {
        let capacity = max(count, instanceCapacity * 2, 1024)
        var buffers: [MTLBuffer] = []
        for index in 0..<framesInFlight {
            guard let buffer = device.makeBuffer(
                length: MemoryLayout<SpriteInstance>.stride * capacity, options: .storageModeShared,
            ) else { throw StoryboardRuntimeError.bufferAllocationFailed }
            buffer.label = "Instances[\(index)]"
            buffers.append(buffer)
        }
        instanceBuffers = buffers
        instanceCapacity = capacity
    }

    /// Additive is the blend SpriteKit made awkward: here it is a second
    /// pipeline with `.one`/`.one` factors.
    private static func makePipeline(
        device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        vertex: MTLFunction,
        fragment: MTLFunction,
        additive: Bool,
        label: String,
    ) throws -> MTLRenderPipelineState {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = label
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment

        guard let attachment = descriptor.colorAttachments[0] else {
            throw StoryboardRuntimeError.pipelineCreationFailed(label)
        }
        attachment.pixelFormat = pixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        // Textures are premultiplied, so source colour is used as-is.
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        let destination: MTLBlendFactor = additive ? .one : .oneMinusSourceAlpha
        attachment.destinationRGBBlendFactor = destination
        attachment.destinationAlphaBlendFactor = destination

        return try device.makeRenderPipelineState(descriptor: descriptor)
    }
}
