import Foundation

/// osu! storyboard canvas, 16:9.
///
/// Storyboard space: x ∈ [-107, 747], y ∈ [0, 480], centre (320, 240).
/// Canvas space:     x ∈ [0, 854],    y ∈ [0, 480].
public enum OsuCanvas {
    public static let width: Float = 854
    public static let height: Float = 480
    /// Added to storyboard x to reach canvas x.
    public static let xOffset: Float = 107

    /// The largest dimension the storyboard format accepts for an image.
    ///
    /// Anything above this is rejected by the player outright, so an editor
    /// that displayed it at full size would be showing something the
    /// storyboard cannot deliver. It is well past useful anyway: the stage is
    /// 854×480, so even 2048 carries more than twice the detail that can reach
    /// a pixel.
    public static let maximumTextureSize = 2048

    /// The 4:3 stage, for beatmaps whose `.osu` has widescreen support off.
    ///
    /// Those storyboards were authored against the narrower frame, so osu!
    /// pillarboxes them rather than stretching. Drawing them across the wide
    /// stage would put every sprite in the wrong place.
    public static let narrowWidth: Float = 640

    /// The stage's own dimensions for a given beatmap.
    public static func size(widescreen: Bool) -> (width: Float, height: Float) {
        (widescreen ? width : narrowWidth, height)
    }

    /// How far storyboard x is shifted to reach canvas x.
    ///
    /// Only the wide stage has room either side of the 640-point playfield; on
    /// the narrow one the two spaces are the same.
    public static func offset(widescreen: Bool) -> Float {
        widescreen ? xOffset : 0
    }
}

