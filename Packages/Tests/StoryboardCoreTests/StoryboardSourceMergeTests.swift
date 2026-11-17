import Foundation
import Testing

@testable import StoryboardCore

/// Laying one difficulty's events over the shared `.osb`.
///
/// The loader and the game both need the same answer, so the rules live in
/// Core and are checked here without any folder on disk.
@Suite("Storyboard source merge")
struct StoryboardSourceMergeTests {
    private static func parse(_ lines: String) -> Storyboard {
        OsbParser.parse("[Events]\n" + lines)
    }

    private static let osb = parse("""
    Sprite,Foreground,Centre,"osb0.png",320,240
     _F,0,0,1000,0,1
    Sprite,Foreground,Centre,"osb1.png",320,240
     L,500,2
      _F,0,0,100,0,1
    """)

    private static let diff = parse("""
    Sprite,Foreground,Centre,"diff0.png",320,240
     _F,0,0,1000,0,1
    """)

    @Test("the osb draws beneath the difficulty")
    func osbFirst() {
        let merged = StoryboardSourceMerge.merge(
            osb: Self.osb, osbFormatVersion: nil, difficulty: Self.diff, difficultyFormatVersion: nil,
        )
        #expect(merged.sprites.map(\.filePath) == ["osb0.png", "osb1.png", "diff0.png"])
    }

    @Test("ids are renumbered without collisions and keep their commands")
    func renumbers() {
        let merged = StoryboardSourceMerge.merge(
            osb: Self.osb, osbFormatVersion: nil, difficulty: Self.diff, difficultyFormatVersion: nil,
        )
        #expect(merged.sprites.map(\.id) == ["sprite_0", "sprite_1", "sprite_2"])
        // Both parsers numbered their first sprite 0: the loop must stay on the right one.
        #expect(merged.sprites[1].loops.count == 1)
        #expect(merged.sprites[2].commands.count == 1)
    }

    private static let animation = #"Animation,Foreground,Centre,"f.png",320,240,2,400,LoopForever"#

    @Test("each source's animation delay follows its own format version")
    func versionsApartPerSource() throws {
        let merged = StoryboardSourceMerge.merge(
            osb: Self.parse(Self.animation), osbFormatVersion: 5,
            difficulty: Self.parse(Self.animation), difficultyFormatVersion: 14,
        )
        let old = try #require(merged.sprites[0].animation)
        let new = try #require(merged.sprites[1].animation)
        #expect(abs(try #require(old.playbackFrameDelay) - 118.6) < 0.01)
        // Written as played: nothing to adjust, so the round-trip value stays untouched.
        #expect(new.playbackFrameDelay == nil)
        #expect(new.frameDelay == 400)
    }

    @Test("samples keep the osb first, then the difficulty's")
    func samplesOrder() {
        let osb = Self.parse(#"Sample,100,0,"a.wav",100"#)
        let diff = Self.parse(#"Sample,200,0,"b.wav",100"#)
        let merged = StoryboardSourceMerge.merge(
            osb: osb, osbFormatVersion: nil, difficulty: diff, difficultyFormatVersion: nil,
        )
        #expect(merged.samples.map(\.path) == ["a.wav", "b.wav"])
    }

    @Test("a missing osb leaves only the difficulty")
    func noOsb() {
        let merged = StoryboardSourceMerge.merge(
            osb: nil, osbFormatVersion: nil, difficulty: Self.diff, difficultyFormatVersion: nil,
        )
        #expect(merged.sprites.map(\.filePath) == ["diff0.png"])
    }

    @Test("a missing or empty difficulty leaves only the osb")
    func noDifficulty() {
        let none = StoryboardSourceMerge.merge(
            osb: Self.osb, osbFormatVersion: nil, difficulty: nil, difficultyFormatVersion: nil,
        )
        let empty = StoryboardSourceMerge.merge(
            osb: Self.osb, osbFormatVersion: nil, difficulty: Storyboard(), difficultyFormatVersion: nil,
        )
        #expect(none.sprites.map(\.filePath) == ["osb0.png", "osb1.png"])
        #expect(empty.sprites.map(\.filePath) == ["osb0.png", "osb1.png"])
    }

    @Test("nothing to merge is an empty result, not an error")
    func bothEmpty() {
        let merged = StoryboardSourceMerge.merge(
            osb: nil, osbFormatVersion: nil, difficulty: nil, difficultyFormatVersion: nil,
        )
        #expect(merged.sprites.isEmpty)
        #expect(merged.samples.isEmpty)
    }

    @Test("the text form reads the osb with the played difficulty's version")
    func textUsesPlayedVersion() throws {
        let osbText = "[Events]\n" + Self.animation
        let played = "osu file format v5\n\n[Events]\n" + Self.animation
        let merged = StoryboardSourceMerge.merge(osbText: osbText, playing: played)
        #expect(merged.sprites.count == 2)
        // The osb itself declares no version: the old one comes from the played file.
        for sprite in merged.sprites {
            let animation = try #require(sprite.animation)
            #expect(abs(try #require(animation.playbackFrameDelay) - 118.6) < 0.01)
        }
    }

    @Test("the text form works without an osb")
    func textWithoutOsb() {
        let merged = StoryboardSourceMerge.merge(osbText: nil, playing: "[Events]\n" + Self.animation)
        #expect(merged.sprites.count == 1)
    }
}
