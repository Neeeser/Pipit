import AppKit
import SwiftUI
import Testing

@testable import PipitUI

/// The meetings list stacks a meeting's faces so each overlaps the last. A
/// face filled with a see-through tint let the one behind show through it.
@MainActor
@Suite("SpeakerFace")
struct SpeakerFaceTests {
    @Test("a face covers the face behind it")
    func aFaceCoversTheFaceBehindIt() throws {
        let side: CGFloat = 40
        // The front face's centre, where the back face lies underneath.
        let probe = CGPoint(x: side * 0.8, y: side / 2)
        let stacked = try pixel(
            at: probe,
            of: ZStack(alignment: .leading) {
                SpeakerFace(name: "Bryn Hale", side: side)
                SpeakerFace(name: "Marlow Quint", side: side).offset(x: side * 0.6)
            }
        )
        let alone = try pixel(
            at: probe,
            of: ZStack(alignment: .leading) {
                Color.clear.frame(width: side, height: side)
                SpeakerFace(name: "Marlow Quint", side: side).offset(x: side * 0.6)
            }
        )
        #expect(stacked == alone, "the back face showed through: \(stacked) against \(alone)")
    }

    /// The colour at one point of a view drawn on white, in light mode, as
    /// 8-bit red, green and blue.
    private func pixel<Content: View>(at point: CGPoint, of content: Content) throws -> [UInt8] {
        let view =
            content
            .frame(width: 80, height: 40, alignment: .leading)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let color = try #require(bitmap.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent].map { UInt8(($0 * 255).rounded()) }
    }
}
