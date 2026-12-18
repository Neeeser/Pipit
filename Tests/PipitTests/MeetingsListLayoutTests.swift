import Foundation
import PipitCore
import Testing

/// The sidebar list sizes its scroll bar from the total height it computes here.
/// A lazy stack estimates that height from the rows it has drawn so far, so the
/// bar started short and kept changing size while the person scrolled.
@Suite("Meetings list layout")
struct MeetingsListLayoutTests {
    private func layout(_ rowCounts: [Int]) -> MeetingsListLayout {
        MeetingsListLayout(rowCounts: rowCounts, headingHeight: 28, rowHeight: 40, bottomInset: 8)
    }

    @Test("the total height is known before any row is drawn")
    func theTotalHeightIsKnownUpFront() {
        let list = layout([3, 2])
        // Two headings, five rows and the bottom inset.
        let expected: Double = 28 + 28 + 5 * 40 + 8
        #expect(list.totalHeight == expected)
    }

    @Test("an empty list is only the bottom inset")
    func anEmptyListIsOnlyTheBottomInset() {
        #expect(layout([]).totalHeight == 8)
        #expect(layout([]).placements(from: 0, to: 500).isEmpty)
    }

    @Test("a window over the top shows the first heading and the rows under it")
    func aWindowOverTheTop() {
        let placed = layout([3, 2]).placements(from: 0, to: 100)
        #expect(
            placed == [
                .init(slot: .heading(section: 0), y: 0),
                .init(slot: .row(section: 0, row: 0), y: 28),
                .init(slot: .row(section: 0, row: 1), y: 68),
            ])
    }

    @Test("a window across two sections gets the end of one and the start of the next")
    func aWindowAcrossTwoSections() {
        // The first section ends at 148; the second heading sits there.
        let placed = layout([3, 2]).placements(from: 100, to: 200)
        // Row 1 runs from 68 to 108, so it still reaches into the window.
        #expect(
            placed == [
                .init(slot: .row(section: 0, row: 1), y: 68),
                .init(slot: .row(section: 0, row: 2), y: 108),
                .init(slot: .heading(section: 1), y: 148),
                .init(slot: .row(section: 1, row: 0), y: 176),
            ])
    }

    @Test("a window past the end shows the last rows and nothing more")
    func aWindowPastTheEnd() {
        let list = layout([3, 2])
        let placed = list.placements(from: list.totalHeight - 50, to: list.totalHeight + 500)
        #expect(placed.last == .init(slot: .row(section: 1, row: 1), y: 216))
        #expect(layout([3, 2]).placements(from: 10_000, to: 11_000).isEmpty)
    }

    @Test("a row that only just touches the window's edge is not drawn")
    func edgesAreExclusive() {
        // The heading ends at 28 and the first row starts there.
        let placed = layout([3]).placements(from: 0, to: 28)
        #expect(placed == [.init(slot: .heading(section: 0), y: 0)])
    }

    @Test("a section with no rows still has its heading")
    func aSectionWithNoRows() {
        let list = layout([0, 1])
        let expected: Double = 28 + 28 + 40 + 8
        #expect(list.totalHeight == expected)
        #expect(list.placements(from: 0, to: 40).first == .init(slot: .heading(section: 0), y: 0))
    }

    @Test("a window in a very long list draws only the rows in view")
    func aVeryLongList() throws {
        let counts = Array(repeating: 240, count: 830)
        let list = layout(counts)
        let perSection: Double = 28 + 240 * 40
        let expected: Double = 830 * perSection + 8
        #expect(list.totalHeight == expected)
        let top: Double = 4_000_000
        let placed = list.placements(from: top, to: top + 800)
        #expect(placed.count < 40)
        #expect(!placed.isEmpty)
        let ys = placed.map(\.y)
        #expect(ys == ys.sorted())
        let first = try #require(ys.first)
        #expect(first <= top && first > top - 40)
    }

    @Test("a window with no end returns every row and does not crash")
    func aWindowWithNoEnd() {
        let placed = layout([3, 2]).placements(from: 0, to: .infinity)
        #expect(placed.count == 2 + 5)
        #expect(layout([3, 2]).placements(from: -.infinity, to: 100).first?.y == 0)
    }
}
