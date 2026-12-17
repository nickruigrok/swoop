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
