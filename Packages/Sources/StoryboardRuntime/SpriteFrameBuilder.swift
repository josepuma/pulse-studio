import CoreGraphics
import Foundation
import StoryboardCore
import StoryboardShaderTypes
import simd

/// Turns resolved sprite states into GPU instances, with no Metal object involved.
///
/// Everything that decides what a frame looks like lives here, so it can be
/// tested without a GPU. The time is always an argument: the builder has no
/// clock, so asking for 1000 ms and then 500 ms gives exactly what a fresh
/// builder would give for each.
package struct SpriteFrameBuilder {
    /// A run of consecutive instances sharing one blend mode.
    package struct Batch: Equatable {
        package let start: Int
        package var count: Int
        package let isAdditive: Bool
    }

    /// Called for each sprite about to be drawn, after its atlas entry was
    /// found and before its instance is built. The editor measures selection
    /// boxes and applies drag previews here.
    package typealias SpriteHook = (PreparedSprite, inout SpriteRenderState, SIMD2<Float>) -> Void

    /// Sprites in draw order; layers are sorted bottom to top.
    package private(set) var drawOrder: [PreparedSprite] = []

    /// `drawOrder`, bucketed by when each sprite is on screen.
    private var liveIndex = StoryboardResolver.LiveIndex([])

    /// Resolved states of the last frame, and which `drawOrder` entry each came from.
    package private(set) var states: [SpriteRenderState] = []
    package private(set) var indices: [Int] = []

    package private(set) var instances: [SpriteInstance] = []
    package private(set) var batches: [Batch] = []

    package init() {}

    /// Sets the sprites to draw, grouped by layer.
    package mutating func setSprites(_ sprites: [PreparedSprite]) {
        // Sort by layer only, keeping file order within each one: a storyboard
        // declares its own back-to-front ordering, and additive sprites in
        // particular look wrong when that order changes.
        //
        // `sorted(by:)` is not guaranteed stable, so the original index is the
        // tie-breaker. Comparing ids would sort them as strings, putting
        // "sprite_10" before "sprite_9".
        drawOrder = sprites.enumerated()
            .sorted { lhs, rhs in
                lhs.element.layer.renderOrder == rhs.element.layer.renderOrder
                    ? lhs.offset < rhs.offset
                    : lhs.element.layer.renderOrder < rhs.element.layer.renderOrder
            }
            .map(\.element)

        // Bucketed by time so a frame looks at the sprites that could be on
        // screen, not at every sprite in the storyboard (3.02ms -> 0.11ms on a
        // grid-filtered emitter).
        liveIndex = StoryboardResolver.LiveIndex(drawOrder)
        states.reserveCapacity(drawOrder.count)
        instances.reserveCapacity(drawOrder.count)
    }

    /// Resolves the sprites alive at `timeMs` into instances and draw batches.
    ///
    /// - Parameters:
    ///   - entries: atlas entries by image path. With none, nothing is drawn:
    ///     nothing may sample an atlas that does not exist.
    ///   - brightness: multiplies colour (not opacity). 1 changes nothing.
    package mutating func build(
        atMilliseconds timeMs: Double,
        entries: [String: TextureAtlas.Entry]?,
        widescreen: Bool,
        brightness: Float,
        hook: SpriteHook? = nil,
    ) {
        StoryboardResolver.resolve(liveIndex, at: timeMs, into: &states, indices: &indices)
        instances.removeAll(keepingCapacity: true)
        batches.removeAll(keepingCapacity: true)
        guard let entries else { return }

        // `resolve` reports which prepared sprite each state came from, so its
        // metadata is one subscript away. Matching by id instead cost a string
        // comparison per sprite per frame (9ms with 14,845 sprites).
        for (position, state) in states.enumerated() {
            let sprite = drawOrder[indices[position]]
            guard state.visible, state.opacity > 0 else { continue }

            // Without an entry nothing may sample the atlas: the old fallback
            // (slice 0, full UV rectangle) drew a whole page of other sprites
            // squeezed into the quad. A plain sprite with a missing image draws
            // the grey placeholder so a broken path is visible; a missing
            // animation frame draws nothing.
            let entry: TextureAtlas.Entry
            let size: SIMD2<Float>
            switch FrameTextures.draw(for: sprite, frameIndex: state.frameIndex, in: entries) {
            case let .texture(found):
                entry = found
                size = found.pixelSize
            case .placeholder:
                guard let placeholder = entries[FrameTextures.placeholderPath] else { continue }
                entry = placeholder
                size = FrameTextures.placeholderSize
            case .nothing:
                continue
            }

            var state = state
            hook?(sprite, &state, size)

            // Extend the open batch when the blend mode matches, else start one.
            // Order matters: an additive flash must land under whatever the
            // storyboard draws after it, so modes are never regrouped.
            if let last = batches.last, last.isAdditive == state.additive {
                batches[batches.count - 1].count += 1
            } else {
                batches.append(Batch(start: instances.count, count: 1, isAdditive: state.additive))
            }
            instances.append(Self.instance(
                state: state, origin: sprite.origin, entry: entry, size: size,
                widescreen: widescreen, brightness: brightness,
            ))
        }
    }

    /// One sprite's GPU instance.
    package static func instance(
        state: SpriteRenderState,
        origin: Origin,
        entry: TextureAtlas.Entry,
        size: SIMD2<Float>,
        widescreen: Bool,
        brightness: Float,
    ) -> SpriteInstance {
        // Mirroring is a sign flip on the half-extent, which turns the image
        // over. The shader takes the anchor offset from the absolute value, so
        // the box stays put and only its pixels mirror (osu!'s in-place flip).
        let halfSize = SIMD2<Float>(
            size.x * Float(state.scaleX) * 0.5 * (state.flipH ? -1 : 1),
            size.y * Float(state.scaleY) * 0.5 * (state.flipV ? -1 : 1),
        )
        let anchor = origin.anchor
        return SpriteInstance(
            // The origin itself; the shader offsets the quad around it.
            position: SIMD2<Float>(
                Float(state.x) + OsuCanvas.offset(widescreen: widescreen),
                Float(state.y),
            ),
            halfSize: halfSize,
            anchor: SIMD2<Float>(anchor.x, anchor.y),
            rotation: Float(state.rotation),
            textureIndex: entry.slice,
            // Straight colour and alpha: the fragment shader premultiplies once
            // it has sampled. Brightness scales colour only, so a dimmed sprite
            // stays as opaque as it was.
            color: SIMD4<Float>(
                Float(state.r) / 255 * brightness,
                Float(state.g) / 255 * brightness,
                Float(state.b) / 255 * brightness,
                Float(state.opacity),
            ),
            uvRect: entry.uvRect,
        )
    }

    /// Orthographic projection from canvas space to clip space.
    ///
    /// Canvas space has Y increasing downwards; clip space has Y increasing
    /// upwards, so the Y row is negated.
    ///
    /// Maps `visible` (the part of the canvas shown, in canvas units) onto the
    /// whole target. Without one, the stage exactly fills it. Zoomed out, the
    /// visible area is larger than the stage and what sits off it is drawn around it.
    package static func projectionMatrix(widescreen: Bool, visible: CGRect?) -> matrix_float4x4 {
        let (stageWidth, stageHeight) = OsuCanvas.size(widescreen: widescreen)
        let area = visible ?? CGRect(x: 0, y: 0, width: CGFloat(stageWidth), height: CGFloat(stageHeight))
        let width = Float(area.width)
        let height = Float(area.height)
        let minX = Float(area.minX)
        let minY = Float(area.minY)

        return matrix_float4x4(columns: (
            SIMD4<Float>(2 / width, 0, 0, 0),
            SIMD4<Float>(0, -2 / height, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(-1 - 2 * minX / width, 1 + 2 * minY / height, 0, 1),
        ))
    }
}
