import Foundation

/// Shelf packer: fills a page row by row, opening a new page when full.
///
/// Simple and good enough for storyboards, where sprites tend to be small and
/// similar in height. It never revisits a closed shelf, trading some wasted
/// space for a single pass.
package struct ShelfPacker {
    package struct Slot {
        package let page: Int
        package let x: Int
        package let y: Int
    }

    private let pageSize: Int
    private var page = 0
    private var shelfY = 0
    private var shelfHeight = 0
    private var cursorX = 0

    package private(set) var pageCount = 1

    package init(pageSize: Int) {
        self.pageSize = pageSize
    }

    /// Reserves space for `width` × `height`, opening shelves and pages as needed.
    ///
    /// - Returns: the slot, or `nil` when the sprite is larger than a whole
    ///   page and cannot be placed. Callers must skip those rather than copying
    ///   part of the image: a partial copy paired with the sprite's full size
    ///   stretches it across its quad.
    package mutating func place(width: Int, height: Int) -> Slot? {
        guard width <= pageSize, height <= pageSize else { return nil }

        // Current shelf is full — start the next one.
        if cursorX + width > pageSize {
            shelfY += shelfHeight
            shelfHeight = 0
            cursorX = 0
        }

        // Page is full — start the next one.
        if shelfY + height > pageSize {
            page += 1
            pageCount = max(pageCount, page + 1)
            shelfY = 0
            shelfHeight = 0
            cursorX = 0
        }

        let slot = Slot(page: page, x: cursorX, y: shelfY)
        cursorX += width
        shelfHeight = max(shelfHeight, height)
        return slot
    }
}
