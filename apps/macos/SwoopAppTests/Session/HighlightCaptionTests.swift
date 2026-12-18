import CoreGraphics
import Testing

@Suite("Window guidance")
struct HighlightCaptionTests {
    let window = CGRect(x: 0, y: 0, width: 800, height: 600)
    let size = CGSize(width: 156, height: 24)

    @Test func captionStaysClearOfTargetsAtWindowEdges() throws {
        for x in [-10, 350, 770] {
            for y in [0, 300, 580] {
                let target = CGRect(x: x, y: y, width: 40, height: 30)
                let frame = try #require(HighlightCaption.frame(for: target, in: window, size: size))
                #expect(window.contains(frame))
                #expect(!target.intersects(frame))
            }
        }
        let tall = CGRect(x: 20, y: 0, width: 40, height: 600)
        #expect(try #require(HighlightCaption.frame(for: tall, in: window, size: size)).minX > tall.maxX)
    }

    @Test func omitsCaptionWhenItCannotFit() {
        #expect(HighlightCaption.frame(for: window, in: window, size: size) == nil)
        #expect(HighlightCaption.frame(for: window.offsetBy(dx: 810, dy: 0), in: window, size: size) == nil)
    }
}
