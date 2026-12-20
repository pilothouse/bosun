import Foundation

/// The connection rail's list as positions (#153). The rail lays every header, row and hint out as a
/// `Span` in its scrolling document, but keeps views only for the entries its viewport needs, so its
/// memory and rebuild cost don't grow with the connections scrolled out of sight. Coordinates grow
/// downward (a flipped list), in points.
public enum RailLayout {
    /// One entry's vertical extent in the list document.
    public struct Span: Equatable, Sendable {
        public let top: Double
        public let height: Double
        public var bottom: Double { top + height }

        public init(top: Double, height: Double) {
            self.top = top
            self.height = height
        }
    }

    /// The indices of the entries that overlap the viewport `top..<bottom` widened by `margin` on both
    /// sides. The margin keeps the rows just past either edge built, so a scroll step shows rows that
    /// already exist. An entry that only touches the widened edge doesn't count.
    ///
    /// `spans` must be in document order and must not overlap, as a stacked list is; the search is
    /// a binary search, so a long list costs the same as a short one.
    public static func visibleRange(of spans: [Span], top: Double, bottom: Double, margin: Double) -> Range<Int> {
        let bandTop = top - margin, bandBottom = bottom + margin
        let first = firstIndex(in: spans) { $0.bottom > bandTop }
        let end = firstIndex(in: spans) { $0.top >= bandBottom }
        return first..<max(first, end)
    }

    /// The first index whose span satisfies `isPast`, or `spans.count` when none does. `isPast` must be
    /// false for a prefix of `spans` and true for the rest.
    private static func firstIndex(in spans: [Span], where isPast: (Span) -> Bool) -> Int {
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if isPast(spans[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// The row slots of one rail section while a row in it is dragged (#79, #153): `count` rows of
/// `rowHeight` stacked from `sectionTop`. Over the section a drag reorders the rows; past it, it looks
/// for another folder to move the row to.
public struct RailDragSlots: Equatable, Sendable {
    public let sectionTop: Double
    public let rowHeight: Double
    public let count: Int

    public init(sectionTop: Double, rowHeight: Double, count: Int) {
        self.sectionTop = sectionTop
        self.rowHeight = rowHeight
        self.count = max(1, count)
    }

    /// The top of slot `index`.
    public func top(ofSlot index: Int) -> Double {
        sectionTop + Double(index) * rowHeight
    }

    /// Whether the point `offset` down the list is over the section's rows, both edges included.
    public func contains(_ offset: Double) -> Bool {
        offset >= sectionTop && offset <= sectionTop + Double(count) * rowHeight
    }

    /// Where the dragged row's top goes for a cursor-driven `proposedTop`: it stays between the first
    /// and the last slot.
    public func clampedTop(_ proposedTop: Double) -> Double {
        max(top(ofSlot: 0), min(top(ofSlot: count - 1), proposedTop))
    }

    /// The slot a row whose top is at `rowTop` settles into: the one its middle is over, within the
    /// section.
    public func slot(forRowTop rowTop: Double) -> Int {
        let slot = Int((rowTop + rowHeight / 2 - sectionTop) / rowHeight)
        return max(0, min(count - 1, slot))
    }
}
