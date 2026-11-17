import CoreGraphics
import Foundation
import Testing

import simd
import StoryboardCore
import StoryboardShaderTypes
@testable import StoryboardRuntime

/// What the sprite pass puts on screen, checked without a GPU.
@Suite("Sprite frame builder")
struct SpriteFrameBuilderTests {
    private let entry = TextureAtlas.Entry(
        slice: 2, uvRect: SIMD4<Float>(0.1, 0.2, 0.3, 0.4), pixelSize: SIMD2<Float>(64, 32),
    )

    private func sprite(
        _ id: String,
        path: String = "sb/a.png",
        layer: Layer = .foreground,
        start: Double = 0,
        end: Double = 1000,
        extra: [Command] = [],
    ) -> StoryboardSprite {
        StoryboardSprite(
            id: id, layer: layer, origin: .topLeft, filePath: path,
            defaultX: 100, defaultY: 50,
            commands: [Command(easing: .linear, startTime: start, endTime: end, payload: .fade(start: 1, end: 1))] + extra,
        )
    }

    private func builder(_ sprites: [StoryboardSprite]) -> SpriteFrameBuilder {
        var builder = SpriteFrameBuilder()
        builder.setSprites(StoryboardResolver.prepare(sprites))
        return builder
    }

    private func build(
        _ builder: inout SpriteFrameBuilder, at time: Double,
        widescreen: Bool = true, brightness: Float = 1,
    ) {
        builder.build(
            atMilliseconds: time,
            entries: ["sb/a.png": entry, FrameTextures.placeholderPath: entry],
            widescreen: widescreen, brightness: brightness,
        )
    }

    // ─── Projection ──────────────────────────────────────────────────────────

    /// Maps a canvas point to clip space the way the vertex shader does.
    private func clip(_ matrix: matrix_float4x4, _ x: Float, _ y: Float) -> SIMD2<Float> {
        let result = matrix * SIMD4<Float>(x, y, 0, 1)
        // Rounded: 2/854*854 is not exactly 2 in Float.
        return SIMD2((result.x * 1e4).rounded() / 1e4, (result.y * 1e4).rounded() / 1e4)
    }

    @Test("the wide stage fills the target corner to corner")
    func wideStage() {
        let matrix = SpriteFrameBuilder.projectionMatrix(widescreen: true, visible: nil)
        #expect(clip(matrix, 0, 0) == SIMD2<Float>(-1, 1))
        #expect(clip(matrix, 854, 480) == SIMD2<Float>(1, -1))
    }

    @Test("the 4:3 stage is 640 wide, not stretched from 854")
    func narrowStage() {
        // A wrong width here shifts every sprite of a 4:3 storyboard sideways.
        let matrix = SpriteFrameBuilder.projectionMatrix(widescreen: false, visible: nil)
        #expect(clip(matrix, 640, 480) == SIMD2<Float>(1, -1))
        #expect(clip(matrix, 320, 240) == SIMD2<Float>(0, 0))
    }

    @Test("a visible rect maps its own corners to the target's")
    func visibleRect() {
        let area = CGRect(x: -100, y: -50, width: 1000, height: 600)
        let matrix = SpriteFrameBuilder.projectionMatrix(widescreen: true, visible: area)
        #expect(clip(matrix, -100, -50) == SIMD2<Float>(-1, 1))
        #expect(clip(matrix, 900, 550) == SIMD2<Float>(1, -1))
    }

    // ─── Instances ───────────────────────────────────────────────────────────

    @Test("brightness scales colour and leaves opacity alone")
    func brightness() {
        var builder = builder([sprite("a")])
        build(&builder, at: 500, brightness: 0.25)
        #expect(builder.instances.count == 1)
        #expect(builder.instances[0].color == SIMD4<Float>(0.25, 0.25, 0.25, 1))
    }

    @Test("brightness 1 is the identity")
    func brightnessIdentity() {
        var builder = builder([sprite("a")])
        build(&builder, at: 500)
        #expect(builder.instances[0].color == SIMD4<Float>(1, 1, 1, 1))
    }

    @Test("times are independent: a later time does not leak into an earlier one")
    func independentTimes() {
        // Alive in 0...1000 only; the builder keeps no clock.
        var builder = builder([sprite("a", start: 0, end: 1000), sprite("b", start: 2000, end: 3000)])
        build(&builder, at: 1000)
        #expect(builder.instances.count == 1)
        build(&builder, at: 2500)
        #expect(builder.instances.count == 1)
        build(&builder, at: 500)
        #expect(builder.instances.count == 1)
        #expect(builder.states.first?.spriteId == "a")
        build(&builder, at: 5000)
        #expect(builder.instances.isEmpty)
    }

    @Test("the narrow stage drops the 107 offset the wide one adds")
    func widescreenOffset() {
        var builder = builder([sprite("a")])
        build(&builder, at: 500, widescreen: true)
        #expect(builder.instances[0].position.x == 207)
        build(&builder, at: 500, widescreen: false)
        #expect(builder.instances[0].position.x == 100)
    }

    @Test("flipping mirrors the half-extent in place instead of moving the box")
    func flip() {
        var plain = builder([sprite("a")])
        build(&plain, at: 500)
        var flipped = builder([sprite("a", extra: [
            Command(easing: .linear, startTime: 0, endTime: 1000, payload: .parameter(.flipHorizontal)),
        ])])
        build(&flipped, at: 500)
        #expect(plain.instances[0].halfSize == SIMD2<Float>(32, 16))
        #expect(flipped.instances[0].halfSize == SIMD2<Float>(-32, 16))
        #expect(flipped.instances[0].position == plain.instances[0].position)
    }

    @Test("blend modes batch by run, keeping storyboard order")
    func additiveRuns() {
        let additive = Command(easing: .linear, startTime: 0, endTime: 1000, payload: .parameter(.additive))
        var builder = builder([
            sprite("a"), sprite("b", extra: [additive]), sprite("c", extra: [additive]), sprite("d"),
        ])
        build(&builder, at: 500)
        // An additive flash must stay under what is drawn after it, so the
        // order is not regrouped into one run per mode.
        #expect(builder.batches == [
            .init(start: 0, count: 1, isAdditive: false),
            .init(start: 1, count: 2, isAdditive: true),
            .init(start: 3, count: 1, isAdditive: false),
        ])
    }

    @Test("layers sort bottom to top and keep file order within one")
    func layerOrder() {
        var builder = builder([
            sprite("fg", layer: .foreground), sprite("bg", layer: .background), sprite("fg2", layer: .foreground),
        ])
        build(&builder, at: 500)
        #expect(builder.indices.map { builder.drawOrder[$0].id } == ["bg", "fg", "fg2"])
    }

    @Test("without an atlas nothing is drawn")
    func noAtlas() {
        var builder = builder([sprite("a")])
        builder.build(atMilliseconds: 500, entries: nil, widescreen: true, brightness: 1)
        #expect(builder.instances.isEmpty)
        #expect(builder.batches.isEmpty)
    }

    @Test("a plain sprite with a missing image draws the placeholder")
    func placeholder() {
        var builder = builder([sprite("a", path: "sb/missing.png")])
        build(&builder, at: 500)
        #expect(builder.instances.count == 1)
        #expect(builder.instances[0].halfSize == SIMD2<Float>(50, 50))
    }
}
