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

    static func frame(for target: CGRect, in window: CGRect, size: CGSize) -> CGRect? {
        let area = window.insetBy(dx: 6, dy: 6)
        guard window.intersects(target), area.width >= size.width, area.height >= size.height else { return nil }
        let x = min(max(target.midX - size.width / 2, area.minX), area.maxX - size.width)
        let y = min(max(target.midY - size.height / 2, area.minY), area.maxY - size.height)
        let origins = [
            CGPoint(x: x, y: target.minY - size.height - 9),
            CGPoint(x: x, y: target.maxY + 9),
            CGPoint(x: target.maxX + 9, y: y),
            CGPoint(x: target.minX - size.width - 9, y: y)
        ]
        return origins.map { CGRect(origin: $0, size: size) }.first { area.contains($0) }
    }
}
