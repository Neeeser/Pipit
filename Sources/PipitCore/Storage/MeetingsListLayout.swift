import Foundation

/// Where every heading and row of the meetings list sits, from the number of
/// rows in each section alone.
///
/// A lazy stack estimates its height from the rows it has drawn, so the scroll
/// bar started short and changed size as the person scrolled. Every heading has
/// one height and every row has one height, so the whole list's height is known
/// before anything is drawn, and the window can draw only what is in view.
///
/// One start per section is kept, not one per row: a row's place is its
/// section's start plus its index times the row height.
public struct MeetingsListLayout: Sendable, Equatable {
    public enum Slot: Sendable, Equatable {
        case heading(section: Int)
        case row(section: Int, row: Int)
    }

    public struct Placement: Sendable, Equatable {
        public var slot: Slot
        /// The top of the heading or row, measured from the top of the list.
        public var y: Double

        public init(slot: Slot, y: Double) {
            self.slot = slot
            self.y = y
        }
    }

    private let headingHeight: Double
    private let rowHeight: Double
    public let totalHeight: Double
    private let rowCounts: [Int]
    private let sectionStarts: [Double]

    public init(rowCounts: [Int], headingHeight: Double, rowHeight: Double, bottomInset: Double) {
        precondition(headingHeight > 0 && rowHeight > 0, "a list cannot be laid out with no height")
        self.rowCounts = rowCounts
        self.headingHeight = headingHeight
        self.rowHeight = rowHeight
        var starts: [Double] = []
        starts.reserveCapacity(rowCounts.count)
        var y = 0.0
        for count in rowCounts {
            starts.append(y)
            y += headingHeight + Double(count) * rowHeight
        }
        sectionStarts = starts
        totalHeight = y + bottomInset
    }

    /// The headings and rows that overlap the window from `top` to `bottom`, in
    /// order from the top. One that only touches an edge is left out.
    public func placements(from top: Double, to bottom: Double) -> [Placement] {
        guard bottom > top, !rowCounts.isEmpty else { return [] }
        var placed: [Placement] = []
        var section = firstSection(endingAfter: top)
        while section < rowCounts.count, sectionStarts[section] < bottom {
            let start = sectionStarts[section]
            if start + headingHeight > top {
                placed.append(Placement(slot: .heading(section: section), y: start))
            }
            let rowsTop = start + headingHeight
            let count = rowCounts[section]
            // Clamped as Doubles first: an infinite or NaN edge cannot become an Int.
            let first = Int(min(max(0, ((top - rowsTop) / rowHeight).rounded(.down)), Double(count)))
            let last = Int(min(max(0, ((bottom - rowsTop) / rowHeight).rounded(.up)), Double(count)))
            if first < last {
                for row in first..<last {
                    placed.append(
                        Placement(slot: .row(section: section, row: row), y: rowsTop + Double(row) * rowHeight))
                }
            }
            section += 1
        }
        return placed
    }

    /// The first section whose last row ends below `y`, by binary search, so a
    /// long archive costs no more to look up than a short one.
    private func firstSection(endingAfter y: Double) -> Int {
        var low = 0
        var high = rowCounts.count
        while low < high {
            let mid = (low + high) / 2
            let end = sectionStarts[mid] + headingHeight + Double(rowCounts[mid]) * rowHeight
            if end > y { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
