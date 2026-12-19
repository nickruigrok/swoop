import CoreGraphics
import Testing
@testable import SwoopKit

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

    @Test func numberBadgesStayInsideTheWindowAndClearOfEveryControl() throws {
        let targets = [CGRect(x: 0, y: 0, width: 90, height: 24), CGRect(x: 0, y: 35, width: 90, height: 24),
                       CGRect(x: 710, y: 576, width: 90, height: 24), CGRect(x: 300, y: 200, width: 120, height: 30)]
        let badges = HighlightCaption.badges(for: targets, in: window)
        #expect(badges.count == targets.count)
        for (index, badge) in badges.enumerated() {
            let frame = try #require(badge)
            #expect(window.insetBy(dx: 6, dy: 6).contains(frame))
            #expect(!targets.contains { $0.intersects(frame) })
            #expect(!badges.prefix(index).contains { $0?.intersects(frame) == true })
        }
    }

    @Test func crowdedControlsStillGetANumberAndOnlyATinyWindowHasNone() throws {
        // Controls filling the window: no free spot, so each badge sits on its control's corner.
        let halves = [CGRect(x: 0, y: 0, width: 400, height: 600), CGRect(x: 400, y: 0, width: 400, height: 600)]
        let badges = HighlightCaption.badges(for: halves, in: window)
        for (badge, target) in zip(badges, halves) {
            let frame = try #require(badge)
            #expect(window.contains(frame) && frame.intersects(target.insetBy(dx: -12, dy: -12)))
        }
        let tiny = CGRect(x: 0, y: 0, width: 30, height: 30)
        #expect(HighlightCaption.badges(for: [tiny, tiny], in: tiny) == [nil, nil])
    }

    @Test func controlsSharingACornerGetSeparateBadges() throws {
        // Identical, overlapping controls: no free spot beside any of them.
        for target in [window, CGRect(x: 300, y: 200, width: 10, height: 10)] {
            let blocker = window
            let targets = [target, target, target, target]
            let badges = HighlightCaption.badges(for: target == window ? targets : targets + [blocker], in: window)
            let frames = try badges.prefix(4).map { try #require($0) }
            for (index, frame) in frames.enumerated() {
                #expect(window.insetBy(dx: 6, dy: 6).contains(frame))
                #expect(frame.intersects(target.insetBy(dx: -24, dy: -24)))
                #expect(!frames.prefix(index).contains { $0.intersects(frame) }, "\(target) \(index)")
            }
        }
    }

    @Test func thinControlInTheMarginStillGetsABadge() throws {
        // A 4 pt bar along the top edge, inside the 6 pt margin, with the rest
        // of the window taken by another control: no spot beside either.
        let bar = CGRect(x: 0, y: 0, width: 800, height: 4)
        let rest = CGRect(x: 0, y: 4, width: 800, height: 596)
        let badges = HighlightCaption.badges(for: [bar, rest], in: window)
        let first = try #require(badges[0]), second = try #require(badges[1])
        #expect(window.insetBy(dx: 6, dy: 6).contains(first) && window.insetBy(dx: 6, dy: 6).contains(second))
        #expect(first.intersects(bar.insetBy(dx: -24, dy: -24)))
        #expect(!first.intersects(second))
        // Outside the window there is still nothing to number.
        #expect(HighlightCaption.badges(for: [bar.offsetBy(dx: 0, dy: -10)], in: window) == [nil])
    }

    /// Every badge inside the margin, near its own control and clear of every earlier badge.
    func expectSeparateNearbyBadges(_ targets: [CGRect], in window: CGRect, _ comment: Comment) throws {
        let badges = HighlightCaption.badges(for: targets, in: window)
        let frames = try badges.map { try #require($0, comment) }
        for (index, (frame, target)) in zip(frames, targets).enumerated() {
            #expect(window.insetBy(dx: 6, dy: 6).contains(frame), comment)
            #expect(frame.intersects(target.insetBy(dx: -48, dy: -48)), "\(comment) \(index)")
            #expect(!frames.prefix(index).contains { $0.intersects(frame) }, "\(comment) \(index): \(frames)")
        }
    }

    @Test func denseControlsAlongEveryEdgeGetSeparateBadges() throws {
        // Was [(13,6), (6,6), (13,32), (6,6)] for side 4 on the left edge: badges 2 and 4 covered 1.
        for side in [CGFloat(4), 8, 12] {
            for start in [CGFloat(0), 300] {
                let edges: [(String, (CGFloat) -> CGRect)] = [
                    ("left", { CGRect(x: 0, y: start + $0, width: side, height: side) }),
                    ("right", { CGRect(x: 800 - side, y: start + $0, width: side, height: side) }),
                    ("top", { CGRect(x: start + $0, y: 0, width: side, height: side) }),
                    ("bottom", { CGRect(x: start + $0, y: 600 - side, width: side, height: side) }),
                ]
                for (edge, rect) in edges {
                    let targets = (0..<4).map { rect(CGFloat($0) * side) }
                    try expectSeparateNearbyBadges(targets, in: window, "\(edge) side \(side) from \(start)")
                }
            }
        }
    }

    @Test func adjacentControlsInsideAContainerKeepEarlierNumbersVisible() throws {
        // Was: the container forces every badge to the fallback and badge 3 landed on badge 1.
        let row = [CGRect(x: 0, y: 0, width: 10, height: 6), CGRect(x: 10, y: 0, width: 10, height: 6),
                   CGRect(x: 20, y: 0, width: 10, height: 6)]
        try expectSeparateNearbyBadges(row + [window], in: window, "row in container")
        try expectSeparateNearbyBadges(row.map { $0.offsetBy(dx: 770, dy: 594) } + [window], in: window, "row at bottom right")
    }

    @Test func freeSpaceBesideAnEarlierBadgeIsUsed() throws {
        // Was nil: badge 1 at (6,6) and the fixed grid around the small control skipped (32,6).
        let short = CGRect(x: 0, y: 0, width: 70, height: 40)
        let badges = HighlightCaption.badges(for: [short, CGRect(x: 29, y: 10, width: 8, height: 8)], in: short)
        #expect(badges[0] == CGRect(x: 6, y: 6, width: 24, height: 24))
        #expect(badges[1] == CGRect(x: 32, y: 6, width: 24, height: 24))
        // Every short window with room for two badges side by side numbers both, wherever the control is.
        for width in 62...96 {
            let window = CGRect(x: 0, y: 0, width: CGFloat(width), height: 40)
            for x in 0...(width - 8) {
                try expectSeparateNearbyBadges([window, CGRect(x: CGFloat(x), y: 10, width: 8, height: 8)],
                                               in: window, "width \(width) x \(x)")
            }
        }
    }

    @Test func diagonalBadgeMustStayWithinReach() {
        let window = CGRect(x: 0, y: 0, width: 70, height: 70)
        let corner = CGRect(x: 0, y: 0, width: 1, height: 1)
        let badges = HighlightCaption.badges(for: [window, corner, corner, corner], in: window)
        #expect(badges.prefix(3).allSatisfy { $0 != nil })
        // The nearest free spot is 29 points away on both axes, over 40 diagonally.
        #expect(badges[3] == nil)
    }

    @Test func noRoomLeavesLaterControlsUnnumberedRatherThanCoveringEarlierOnes() throws {
        // Room for exactly one badge inside the margin.
        let small = CGRect(x: 0, y: 0, width: 36, height: 36)
        let badges = HighlightCaption.badges(for: [small, small, small], in: small)
        #expect(try #require(badges[0]) == CGRect(x: 6, y: 6, width: 24, height: 24))
        #expect(badges[1] == nil && badges[2] == nil)
        // Many stacked controls: whatever is placed never covers an earlier number.
        let stacked = (0..<40).map { CGRect(x: 0, y: CGFloat($0) * 2, width: 2, height: 2) }
        let placed = HighlightCaption.badges(for: stacked + [window], in: window).compactMap { $0 }
        for (index, frame) in placed.enumerated() {
            #expect(!placed.prefix(index).contains { $0.intersects(frame) })
        }
    }

    @MainActor @Test func panelListsNumberedControlsInOrder() {
        var highlight = CommandHighlight(elementID: 1, bounds: CGRect(x: 10, y: 10, width: 50, height: 20), geometryRevision: 1,
                                         windowFrame: window, textOnly: false, isModelProposed: true, isVisualEstimate: false,
                                         isTentative: false, label: "Search", role: .searchField)
        #expect(CommandStatusView.describe(highlight) == "Highlighted: “Search” search field · suggested by the assistant")
        highlight.numbered = [
            .init(elementID: 2, bounds: CGRect(x: 80, y: 10, width: 50, height: 20), label: "Filters", role: .menuButton),
            .init(elementID: 3, bounds: CGRect(x: 150, y: 10, width: 50, height: 20), label: nil, role: .link),
        ]
        #expect(CommandStatusView.describe(highlight)
            == "Highlighted in order: 1. “Search” search field; 2. “Filters” menu button; 3. Unlabeled link · suggested by the assistant")
    }

    @Test func omitsCaptionWhenItCannotFit() {
        #expect(HighlightCaption.frame(for: window, in: window, size: size) == nil)
        #expect(HighlightCaption.frame(for: window.offsetBy(dx: 810, dy: 0), in: window, size: size) == nil)
    }
}
