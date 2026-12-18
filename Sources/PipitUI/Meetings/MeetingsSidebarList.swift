import PipitCore
import SwiftUI

/// The heights the sidebar list is built on. Every heading and every row has
/// exactly one, so the list can add up its whole height before drawing.
enum MeetingsListMetrics {
    static let headingHeight: Double = 28
    static let rowHeight: Double = 42
    static let bottomInset: Double = 8
}

/// A day, week or month heading in the sidebar list.
struct MeetingsSectionHeading: View {
    let title: String

    var body: some View {
        label.frame(
            maxWidth: .infinity,
            minHeight: MeetingsListMetrics.headingHeight,
            maxHeight: MeetingsListMetrics.headingHeight,
            alignment: .bottomLeading
        )
    }

    /// The text before it is given its height, so a test can see how tall it
    /// comes out. One line, cut short with an ellipsis: under meeting-name
    /// grouping the heading is the meeting's own title, and a second line would
    /// not fit the height every heading is given.
    var label: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
    }
}

/// The sidebar's meetings, drawn a window at a time inside a scroll view that is
/// already its full height.
///
/// A lazy stack guesses the height of rows it has not drawn, so the scroll bar
/// began short and changed size while the person scrolled. Here the height comes
/// from `MeetingsListLayout`, which knows it exactly, so the bar is right from
/// the first frame and a drag lands on the meeting under it. Only the rows near
/// the window exist, so memory does not grow with the archive.
///
/// The window lives in this view's own state, so scrolling redraws this list and
/// not the sidebar around it, which would group every meeting again.
struct MeetingsSidebarList: View {
    let model: MeetingsWindowModel
    let sections: [MeetingsSection]

    /// The part of the list to draw, in points from its top.
    struct Span: Equatable {
        var top: Double
        var bottom: Double
    }

    /// What the list is showing. A new one starts at the top: the same offset
    /// would otherwise point at different meetings.
    private struct Showing: Equatable {
        var filter: MeetingsFilter
        var source: MeetingSource?
        var query: String
        var grouping: MeetingsGrouping
    }

    /// Taller than the sidebar of any ordinary window, so the first frame is full
    /// before the scroll view reports its size.
    static let firstSpan = Span(top: 0, bottom: 2_400)
    /// The window moves in whole blocks of rows, so the list is redrawn when it
    /// crosses one and not on every point of scrolling.
    private static let block = MeetingsListMetrics.rowHeight * 8

    /// Where the window starts again when the list is replaced.
    ///
    /// A list already at the top reports no new scroll position when it starts
    /// over, so nothing would widen the window afterwards. It keeps the height
    /// it had, which is the screen's.
    static func restartedSpan(after current: Span) -> Span {
        Span(top: 0, bottom: max(firstSpan.bottom, current.bottom - current.top))
    }

    @State private var span = Self.firstSpan
    @State private var position = ScrollPosition(edge: .top)

    private var showing: Showing {
        Showing(filter: model.filter, source: model.sourceFilter, query: model.query, grouping: model.grouping)
    }

    var body: some View {
        let layout = MeetingsListLayout(
            rowCounts: sections.map(\.rows.count),
            headingHeight: MeetingsListMetrics.headingHeight,
            rowHeight: MeetingsListMetrics.rowHeight,
            bottomInset: MeetingsListMetrics.bottomInset
        )
        ScrollView {
            ZStack(alignment: .topLeading) {
                ForEach(items(in: layout)) { item in
                    view(for: item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .offset(y: item.y)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: layout.totalHeight, alignment: .topLeading)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: Span.self) { geometry in
            let visible = geometry.visibleRect
            let block = Self.block
            return Span(
                top: max(0, (visible.minY / block).rounded(.down) * block - block),
                bottom: (visible.maxY / block).rounded(.up) * block + block
            )
        } action: { _, newSpan in
            span = newSpan
        }
        .onChange(of: showing) {
            span = Self.restartedSpan(after: span)
            position.scrollTo(y: 0)
        }
    }

    private struct Item: Identifiable {
        var id: String
        var y: Double
        var slot: MeetingsListLayout.Slot
    }

    private func items(in layout: MeetingsListLayout) -> [Item] {
        layout.placements(from: span.top, to: span.bottom).map { placement in
            switch placement.slot {
            case .heading(let section):
                Item(id: "heading \(sections[section].id)", y: placement.y, slot: placement.slot)
            case .row(let section, let row):
                Item(id: sections[section].rows[row].id, y: placement.y, slot: placement.slot)
            }
        }
    }

    @ViewBuilder private func view(for item: Item) -> some View {
        switch item.slot {
        case .heading(let section):
            MeetingsSectionHeading(title: sections[section].title)
        case .row(let section, let row):
            MeetingRowView(model: model, row: sections[section].rows[row], rowDate: sections[section].rowDate)
        }
    }
}
