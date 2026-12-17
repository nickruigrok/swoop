import AppKit
import CoreGraphics

/// Conversions between the coordinate spaces the macOS adapter touches.
///
/// * Core Graphics global space: points, origin at the top-left of the primary
///   display, y grows downward. Window lists and the core use this space.
/// * AppKit global space: points, origin at the bottom-left of the primary
///   display, y grows upward. `NSWindow` frames use this space.
/// * Window-local space: points, origin at the window's top-left corner.
///
/// Secondary displays can have negative coordinates in both global spaces.
public enum ScreenCoordinates {
    /// Converts a Core Graphics global rectangle to AppKit global coordinates.
    /// `primaryDisplayHeight` is the height of the display whose AppKit origin is (0, 0).
    public static func appKitRect(fromGlobal rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Converts an AppKit global rectangle to Core Graphics global coordinates.
    /// The transformation is its own inverse.
    public static func globalRect(fromAppKit rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        appKitRect(fromGlobal: rect, primaryDisplayHeight: primaryDisplayHeight)
    }

    /// Places a window-local rectangle in Core Graphics global coordinates.
    public static func globalRect(fromWindowLocal rect: CGRect, windowOrigin: CGPoint) -> CGRect {
        rect.offsetBy(dx: windowOrigin.x, dy: windowOrigin.y)
    }

    /// Index of the screen that shows the largest part of `rect`.
    ///
    /// - Parameters:
    ///   - rect: A window frame in Core Graphics global coordinates.
    ///   - screenFrames: Screen frames in AppKit global coordinates, primary
    ///     display (origin zero) first, as `NSScreen.screens` reports them.
    /// - Returns: nil when no screen intersects `rect`.
    public static func bestScreenIndex(forGlobal rect: CGRect, screenFrames: [CGRect]) -> Int? {
        guard let primary = screenFrames.first(where: { $0.origin == .zero }) ?? screenFrames.first else { return nil }
        let appKit = appKitRect(fromGlobal: rect, primaryDisplayHeight: primary.height)
        var best: (index: Int, area: CGFloat)?
        for (index, frame) in screenFrames.enumerated() {
            let overlap = frame.intersection(appKit)
            guard !overlap.isNull, !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (index, area) }
        }
        return best?.index
    }

    /// Backing scale of the screen showing the largest part of a window frame
    /// in Core Graphics global coordinates, or nil when it is on no screen.
    @MainActor
    public static func backingScale(forGlobal rect: CGRect) -> CGFloat? {
        let screens = NSScreen.screens
        return bestScreenIndex(forGlobal: rect, screenFrames: screens.map(\.frame)).map { screens[$0].backingScaleFactor }
    }

    /// Converts a window-local rectangle into a view that covers the window
    /// exactly and uses AppKit's bottom-left origin (an unflipped overlay view).
    public static func overlayViewRect(fromWindowLocal rect: CGRect, windowHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: windowHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
