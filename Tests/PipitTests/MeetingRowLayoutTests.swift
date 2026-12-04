import AppKit
import PipitCore
import SwiftUI
import Testing

@testable import PipitServices
@testable import PipitUI

/// The folder tag on a meeting row sat right after the date and stretched to
/// fill up to a fixed width, so it started in a different place on each row
/// and stopped following the sidebar's edge once that width was reached.
@MainActor
@Suite("Meeting row layout")
struct MeetingRowLayoutTests {
    @Test("the folder tag ends at the same place on every row, beside the faces")
    func theFolderTagEndsAtTheSamePlaceOnEveryRow() throws {
        let short = try tagRightEdge(subtitle: "9:00 AM · 25m", width: 320)
        let long = try tagRightEdge(subtitle: "Wed 10:30 AM · 1h 4m · Recording", width: 320)
        #expect(short == long, "the tag ended at \(short) on one row and \(long) on another")

        // And it follows the sidebar's edge as the sidebar widens.
        let wider = try tagRightEdge(subtitle: "9:00 AM · 25m", width: 420)
        #expect(wider - short == 100, "the tag moved \(wider - short) points for 100 points of width")
    }

    /// The rightmost column the folder tag paints, on a white background.
    private func tagRightEdge(subtitle: String, width: CGFloat) throws -> Int {
        let folder = FolderRow(
            folder: MeetingFolder(name: "Standup", tintIndex: 0), meetingCount: 3, newestAt: nil,
            totalDuration: 0, regulars: []
        )
        let view = MeetingRowDetailLine(subtitle: subtitle, folder: folder) {
            Color.white.frame(width: 40, height: 14)
        }
        .frame(width: width, alignment: .leading)
        .background(Color.white)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        var edge = -1
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                // The tag is the only blue on the line: its tint and its fill.
                if color.blueComponent - color.redComponent > 0.08 { edge = max(edge, x) }
            }
        }
        #expect(edge >= 0, "no folder tag drawn")
        return edge
    }
}
