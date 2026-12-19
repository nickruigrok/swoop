import CoreGraphics
import SwoopKit

/// Keep guidance inside the selected window and clear of the control itself.
enum HighlightCaption {
    static func title(for highlight: CommandHighlight) -> String {
        if highlight.isVisualEstimate { return "Swoop · Approximate area" }
        if highlight.isTentative { return "Swoop · Possible match" }
        if let direction = highlight.direction {
            return direction == .up ? "Swoop · Scroll up" : "Swoop · Scroll down"
        }
        return highlight.isModelProposed ? "Swoop · Suggested target" : "Swoop · Target"
    }

    static let badgeSize = CGSize(width: 24, height: 24)

    /// One number badge per target, in order: beside it, clear of every
    /// target and earlier badge where possible, otherwise on or near it
    /// (see `fallback`) clear of earlier badges. Never covers an earlier
    /// badge: nil when no nearby spot is free (as in a tiny window), the
    /// window is too small for any badge or the target is outside it.
    static func badges(for targets: [CGRect], in window: CGRect) -> [CGRect?] {
        var placed: [CGRect?] = []
        for target in targets {
            let earlier = placed.compactMap { $0 }
            let clear = candidates(for: target, in: window, size: badgeSize).first { badge in
                !targets.contains { $0.insetBy(dx: -3, dy: -3).intersects(badge) } && !earlier.contains { $0.intersects(badge) }
            }
            placed.append(clear ?? fallback(for: target, in: window, avoiding: earlier))
        }
        return placed
    }

    /// Dense controls: the free spot nearest `target`, inside the window's
    /// 6 pt margin and at most 40 pt from it (so a number stays next to its
    /// own control rather than across the window). Candidate edges on each
    /// axis are the badge centred on the control's corners (clamped into the
    /// margin, so a thin control in it still gets one), just past each
    /// nearby earlier badge (2 pt apart, then touching) and against the
    /// margins, so every free gap between earlier badges and the margins is
    /// tried. Ties keep that order (top left corner first).
    private static func fallback(for target: CGRect, in window: CGRect, avoiding earlier: [CGRect]) -> CGRect? {
        let area = window.insetBy(dx: 6, dy: 6), size = badgeSize
        guard area.width >= size.width, area.height >= size.height, window.intersects(target) else { return nil }
        let reach: CGFloat = 40
        let near = target.insetBy(dx: -reach, dy: -reach)
        let nearby = earlier.filter { $0.intersects(near.insetBy(dx: -size.width - 2, dy: -size.height - 2)) }
        func edges(_ corners: [CGFloat], _ low: CGFloat, _ high: CGFloat, _ length: CGFloat,
                   _ ranges: [(min: CGFloat, max: CGFloat)]) -> [CGFloat] {
            let clamped = corners.map { min(max($0 - length / 2, low), high - length) }
            let projected = [CGFloat(2), 0].flatMap { space in ranges.flatMap { [$0.max + space, $0.min - length - space] } }
            var seen = Set<CGFloat>()
            return (clamped + projected + [low, high - length]).filter { $0 >= low && $0 + length <= high && seen.insert($0).inserted }
        }
        let xs = edges([target.minX, target.maxX], area.minX, area.maxX, size.width, nearby.map { ($0.minX, $0.maxX) })
        let ys = edges([target.minY, target.maxY], area.minY, area.maxY, size.height, nearby.map { ($0.minY, $0.maxY) })
        let free = ys.lazy.flatMap { y in xs.lazy.map { CGRect(x: $0, y: y, width: size.width, height: size.height) } }
            .filter { spot in gap(spot, target) <= reach && !earlier.contains { $0.intersects(spot) } }
        return free.min { gap($0, target) < gap($1, target) }
    }

    /// Distance between the nearest edges of two rectangles; zero if they touch.
    private static func gap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        hypot(max(0, a.minX - b.maxX, b.minX - a.maxX), max(0, a.minY - b.maxY, b.minY - a.maxY))
    }

    static func frame(for target: CGRect, in window: CGRect, size: CGSize) -> CGRect? {
        candidates(for: target, in: window, size: size).first
    }

    /// Positions above, below, right and left of `target`, inside `window`.
    private static func candidates(for target: CGRect, in window: CGRect, size: CGSize) -> [CGRect] {
        let area = window.insetBy(dx: 6, dy: 6)
        guard window.intersects(target), area.width >= size.width, area.height >= size.height else { return [] }
        let x = min(max(target.midX - size.width / 2, area.minX), area.maxX - size.width)
        let y = min(max(target.midY - size.height / 2, area.minY), area.maxY - size.height)
        let origins = [
            CGPoint(x: x, y: target.minY - size.height - 9),
            CGPoint(x: x, y: target.maxY + 9),
            CGPoint(x: target.maxX + 9, y: y),
            CGPoint(x: target.minX - size.width - 9, y: y)
        ]
        return origins.map { CGRect(origin: $0, size: size) }.filter { area.contains($0) }
    }
}
