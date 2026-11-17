import Foundation
import Metal
import StoryboardCore
import Testing

@testable import StoryboardRuntime

/// The facade a game host loads a storyboard through. It owns the merge, the
/// widescreen flag and the asset questions the host would otherwise answer
/// with its own, subtly different, copy of the editor's rules.
@Suite("OsuStoryboard facade")
struct OsuStoryboardTests {
    private static let osb = """
    [Events]
    Sprite,Background,Centre,"SB\\Back.PNG",320,240
     _F,0,0,1000,0,1
    Sprite,Foreground,Centre,"sb/logo.png",320,240
     _F,0,0,1000,0,1
    Animation,Foreground,Centre,"sb/walk.png",320,240,2,100,LoopForever
     _F,0,0,1000,0,1
    """

    private static func difficulty(widescreen: Int?, sprites: String = "") -> String {
        let flag = widescreen.map { "WidescreenStoryboard: \($0)\n" } ?? ""
        return "osu file format v14\n\n[General]\n\(flag)\n[Events]\n\(sprites)"
    }

    @Test("widescreen comes from the played difficulty's [General]")
    func widescreenFlag() {
        #expect(OsuStoryboard.load(osbText: nil, difficultyText: Self.difficulty(widescreen: 1)).isWidescreen)
        #expect(!OsuStoryboard.load(osbText: nil, difficultyText: Self.difficulty(widescreen: 0)).isWidescreen)
        // osu! reads a missing key as off: an old map is a 4:3 one.
        #expect(!OsuStoryboard.load(osbText: nil, difficultyText: Self.difficulty(widescreen: nil)).isWidescreen)
    }

    @Test("no osb and no difficulty sprites is empty")
    func emptyWhenNothingToDraw() {
        let storyboard = OsuStoryboard.load(osbText: nil, difficultyText: Self.difficulty(widescreen: 1))
        #expect(storyboard.isEmpty)
        #expect(storyboard.imagePaths.isEmpty)
    }

    @Test("osb and difficulty sprites are merged, osb beneath")
    func mergesBoth() {
        let diff = Self.difficulty(widescreen: 1, sprites: """
        Sprite,Foreground,Centre,"diff.png",320,240
         _F,0,0,1000,0,1
        """)
        let storyboard = OsuStoryboard.load(osbText: Self.osb, difficultyText: diff)
        #expect(!storyboard.isEmpty)
        #expect(storyboard.imagePaths.contains("diff.png"))
        #expect(storyboard.imagePaths.contains("sb/logo.png"))
        // Back, logo, the two walk frames and the difficulty's own, as written.
        #expect(storyboard.imagePaths.count == 5)
    }

    @Test("references(path:) ignores case, separators and dot segments")
    func referencesMatchesLikeTheEditor() {
        let storyboard = OsuStoryboard.load(osbText: Self.osb, difficultyText: Self.difficulty(widescreen: 1))
        // The osb spells it SB\Back.PNG; the map's background is just "sb/back.png".
        #expect(storyboard.references(path: "sb/back.png"))
        #expect(storyboard.references(path: "SB/BACK.png"))
        #expect(storyboard.references(path: #"sb\back.png"#))
        #expect(storyboard.references(path: "./sb/../sb/back.png"))
        #expect(!storyboard.references(path: "sb/other.png"))
        #expect(!storyboard.references(path: ""))
    }

    @Test("references(path:) sees animation frames, not only the base file")
    func referencesSeesFrames() {
        let storyboard = OsuStoryboard.load(osbText: Self.osb, difficultyText: Self.difficulty(widescreen: 1))
        #expect(storyboard.references(path: "sb/walk1.png"))
    }

    @Test("a folder index finds files whatever their case")
    func folderIndex() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "folder-index-\(UUID().uuidString)")
        let nested = root.appending(path: "SB")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: nested.appending(path: "Logo.PNG"))

        let index = StoryboardTextures.fileIndex(in: root)
        #expect(index["sb/logo.png"]?.lastPathComponent == "Logo.PNG")
    }

    @Test("building textures for no paths gives nothing")
    func noPathsNoTextures() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device available on this machine")
        let textures = try StoryboardTextures.build(device: device, paths: [], image: { _ in nil })
        #expect(textures == nil)
    }
}
