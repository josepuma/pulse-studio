import Foundation

/// How a storyboard's image path is compared with a file.
///
/// One rule for every host: osu! storyboards are written against a
/// case-insensitive Windows filesystem, so `SB\Logo.PNG` and `sb/logo.png`
/// name the same file.
public enum StoryboardAssetPath {
    /// Lowercases the path and converts Windows separators.
    ///
    /// `.` segments are dropped and `..` pops the preceding segment, so
    /// `sb/../sb/logo.png` resolves to `sb/logo.png`. A `..` with nothing left
    /// to pop is discarded rather than climbing out, which keeps a storyboard
    /// confined to its own folder.
    public static func normalise(_ path: String) -> String {
        var segments: [Substring] = []

        for segment in path.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            switch segment {
            case ".":
                continue
            case "..":
                if !segments.isEmpty { segments.removeLast() }
            default:
                segments.append(segment)
            }
        }

        return segments.joined(separator: "/").lowercased()
    }
}
