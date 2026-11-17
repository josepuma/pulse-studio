import Foundation

/// Lays one difficulty's storyboard events over the shared `.osb`.
///
/// Pure over parsed values and text: reading files and resolving images stay
/// with the host. The host also picks the difficulty, because only the host
/// knows which one is played (the editor takes the first that draws; a game
/// takes the one on screen).
public enum StoryboardSourceMerge {
    /// What the merge produces.
    public struct Merged: Sendable {
        /// Sprites in draw order: `.osb` first, then the difficulty's.
        public var sprites: [StoryboardSprite]
        /// Sound samples, `.osb` first, then the difficulty's.
        public var samples: [StoryboardSample]

        public init(sprites: [StoryboardSprite] = [], samples: [StoryboardSample] = []) {
            self.sprites = sprites
            self.samples = samples
        }
    }

    /// Merges two parsed sources.
    ///
    /// The versions are separate on purpose: the editor reads the `.osb` with
    /// the timing difficulty's version, which is not always the one whose
    /// events it draws. Each source's animations use its own version.
    ///
    /// - Returns: sprites renumbered `sprite_<i>`, since each parser numbers
    ///   from zero and the ids would otherwise collide.
    public static func merge(
        osb: Storyboard?,
        osbFormatVersion: Int?,
        difficulty: Storyboard?,
        difficultyFormatVersion: Int?,
    ) -> Merged {
        var sprites = playing(osb?.sprites ?? [], formatVersion: osbFormatVersion)
        sprites += playing(difficulty?.sprites ?? [], formatVersion: difficultyFormatVersion)

        for index in sprites.indices {
            sprites[index].id = "sprite_\(index)"
        }
        return Merged(
            sprites: sprites,
            samples: (osb?.samples ?? []) + (difficulty?.samples ?? []),
        )
    }

    /// Merges from file text, with osu! semantics: the `.osb` is read with the
    /// format version of the difficulty being played.
    public static func merge(osbText: String?, playing difficultyText: String) -> Merged {
        let version = OsuFormatVersion.parse(difficultyText)
        return merge(
            osb: osbText.map(OsbParser.parse),
            osbFormatVersion: version,
            difficulty: OsbParser.parse(difficultyText),
            difficultyFormatVersion: version,
        )
    }

    /// Sprites with each animation set to the delay the game plays for a file
    /// of this version. The written delay is kept for the round-trip.
    private static func playing(_ sprites: [StoryboardSprite], formatVersion: Int?) -> [StoryboardSprite] {
        sprites.map { sprite in
            guard var animation = sprite.animation else { return sprite }
            let delay = AnimationFrames.playbackDelay(animation.frameDelay, formatVersion: formatVersion)
            animation.playbackFrameDelay = delay == animation.frameDelay ? nil : delay
            var playing = sprite
            playing.animation = animation
            return playing
        }
    }
}
