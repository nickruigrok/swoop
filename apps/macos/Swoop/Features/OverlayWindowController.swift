import AppKit
import SwoopKit

/// A click-through, non-activating overlay above the selected window that
/// outlines the changed regions of the latest observation.
///
/// It ignores the pointer, never becomes key, is excluded from screen capture
/// (`sharingType = .none`) and therefore never appears in the selected
/// window's capture.
@MainActor
final class OverlayWindowController {
    private let window: NSWindow
    private let regionView = RegionOverlayView()

    var isVisible = true {
        didSet { isVisible ? window.orderFrontRegardless() : window.orderOut(nil) }
    }

    init() {
        window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.sharingType = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView = regionView
        window.setAccessibilityElement(false)
    }

    /// - Parameters:
    ///   - windowFrame: The target window in Core Graphics global coordinates.
    ///   - regions: Changed regions in window-local points.
    func update(windowFrame: CGRect, regions: [CGRect]) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let frame = ScreenCoordinates.appKitRect(fromGlobal: windowFrame, primaryDisplayHeight: primaryHeight)
        window.setFrame(frame, display: false)
        regionView.regions = regions
        if isVisible { window.orderFrontRegardless() }
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }
}

/// Draws region outlines. Flipped so window-local points map directly.
final class RegionOverlayView: NSView {
    var regions: [CGRect] = [] {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemBlue.withAlphaComponent(0.6).setStroke()
        let border = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        border.lineWidth = 2
        border.stroke()
        for region in regions {
            NSColor.systemOrange.withAlphaComponent(0.18).setFill()
            region.fill()
            NSColor.systemOrange.setStroke()
            let outline = NSBezierPath(rect: region.insetBy(dx: 0.5, dy: 0.5))
            outline.lineWidth = 1
            outline.stroke()
        }
    }
}

/// A click-through, non-activating outline around the element a command
/// points at. Like the diagnostics overlay it ignores the pointer, never
/// becomes key and is excluded from screen capture, so it never appears in
/// an image of the selected window. The panel shows the same target as text.
@MainActor
final class TargetHighlightOverlay {
    private let window: NSWindow
    private let view = TargetHighlightView()

    init() {
        window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.sharingType = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView = view
        window.setAccessibilityElement(false)
    }

    /// Shows `highlight`, or hides the outline when it is nil or text-only.
    func show(_ highlight: CommandHighlight?) {
        guard let highlight, highlight.canDraw, let primaryHeight = NSScreen.screens.first?.frame.height else {
            window.orderOut(nil)
            return
        }
        let frame = ScreenCoordinates.appKitRect(fromGlobal: highlight.windowFrame, primaryDisplayHeight: primaryHeight)
        window.setFrame(frame, display: false)
        view.caption = HighlightCaption.title(for: highlight)
        view.numbered = highlight.numbered.map(\.bounds)
        view.target = highlight.bounds
        view.isEstimate = highlight.isVisualEstimate || highlight.isTentative
        window.orderFrontRegardless()
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }
}

/// Draws one outline in window-local points (flipped, top-left origin), or
/// for a numbered highlight one outline and number badge per control.
final class TargetHighlightView: NSView {
    var caption = ""
    /// Controls 2, 3, … of a numbered highlight; `target` is control 1.
    var numbered: [CGRect] = []
    var target: CGRect = .zero {
        didSet { needsDisplay = true }
    }
    /// A dashed outline marks estimates and partial matches.
    var isEstimate = false {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard !target.isEmpty else { return }
        let targets = [target] + numbered
        targets.forEach(drawOutline)
        guard numbered.isEmpty else {
            // The order is the guidance: the panel lists the same numbers.
            for (index, badge) in HighlightCaption.badges(for: targets, in: bounds).enumerated() {
                if let badge { drawBadge(index + 1, in: badge) }
            }
            return
        }
        drawCaption()
    }

    private func drawOutline(_ rect: CGRect) {
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: -3, dy: -3), xRadius: 5, yRadius: 5)
        outline.lineWidth = 3
        if isEstimate { outline.setLineDash([6, 4], count: 2, phase: 0) }
        NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        outline.fill()
        NSColor.controlAccentColor.setStroke()
        outline.stroke()
    }

    /// White on near-black with a white ring: legible over light and dark content.
    private func drawBadge(_ number: Int, in frame: CGRect) {
        NSColor.black.withAlphaComponent(0.9).setFill()
        NSBezierPath(ovalIn: frame).fill()
        NSColor.white.setStroke()
        let ring = NSBezierPath(ovalIn: frame.insetBy(dx: 1, dy: 1))
        ring.lineWidth = 1.5
        ring.stroke()
        let text = NSAttributedString(string: String(number), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor.white
        ])
        let size = text.size()
        text.draw(at: CGPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
    }

    private func drawCaption() {
        let text = NSAttributedString(string: caption, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        let size = CGSize(width: ceil(text.size().width) + 20, height: ceil(text.size().height) + 10)
        guard let frame = HighlightCaption.frame(for: target, in: bounds, size: size) else { return }
        NSColor.black.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 7, yRadius: 7).fill()
        text.draw(at: CGPoint(x: frame.minX + 10, y: frame.minY + 5))
    }
}
