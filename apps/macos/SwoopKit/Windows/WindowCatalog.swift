import CoreGraphics
import Foundation

/// A window the user may select. Geometry is in Core Graphics global
/// coordinates: logical points, top-left origin of the primary display.
public struct WindowDescriptor: Identifiable, Hashable, Sendable {
    public let windowNumber: CGWindowID
    public let processID: pid_t
    public let applicationName: String
    /// The window title, or nil when macOS withholds it (titles of other apps'
    /// windows require the Screen Recording permission).
    public let title: String?
    public let bounds: CGRect
    public let layer: Int
    public let alpha: Double
    public let isOnScreen: Bool

    public var id: CGWindowID { windowNumber }

    public init(windowNumber: CGWindowID, processID: pid_t, applicationName: String, title: String?, bounds: CGRect, layer: Int = 0, alpha: Double = 1, isOnScreen: Bool = true) {
        self.windowNumber = windowNumber
        self.processID = processID
        self.applicationName = applicationName
        self.title = title
        self.bounds = bounds
        self.layer = layer
        self.alpha = alpha
        self.isOnScreen = isOnScreen
    }

    /// Text shown locally to identify the window. Never sent anywhere.
    public var displayName: String {
        if let title, !title.isEmpty {
            return "\(applicationName) — \(title)"
        }
        return "\(applicationName) — untitled window"
    }
}

/// Enumerates and filters windows. Reading window metadata never prompts for
/// a permission.
public enum WindowCatalog {
    /// Smallest window that can be selected, in points.
    public static let minimumSize = CGSize(width: 80, height: 60)

    /// Parses `CGWindowListCopyWindowInfo` dictionaries. Entries with missing
    /// or malformed required fields are skipped.
    public static func parse(_ entries: [[String: Any]]) -> [WindowDescriptor] {
        entries.compactMap { entry in
            guard
                let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let boundsDictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
            else { return nil }
            return WindowDescriptor(
                windowNumber: number,
                processID: pid,
                applicationName: entry[kCGWindowOwnerName as String] as? String ?? "Unknown app",
                title: entry[kCGWindowName as String] as? String,
                bounds: bounds,
                layer: (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                alpha: (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                isOnScreen: (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            )
        }
    }

    /// Ordinary, visible application windows, front to back, excluding `ownProcess`.
    public static func eligible(_ windows: [WindowDescriptor], excludingProcess ownProcess: pid_t) -> [WindowDescriptor] {
        windows.filter { window in
            window.processID != ownProcess
                && window.layer == 0
                && window.isOnScreen
                && window.alpha > 0
                && window.bounds.width >= minimumSize.width
                && window.bounds.height >= minimumSize.height
        }
    }

    /// The frontmost eligible window of the application that was active before
    /// Swoop opened, if there is exactly one such application and it has a window.
    /// The user still confirms the selection explicitly.
    public static func suggestion(in eligible: [WindowDescriptor], rememberedProcess: pid_t?) -> WindowDescriptor? {
        guard let rememberedProcess else { return nil }
        return eligible.first { $0.processID == rememberedProcess }
    }

    /// Match the window and its owner. Titles can change while the picker
    /// is open, so use the latest title and bounds for the new session.
    public static func confirm(_ selected: WindowDescriptor, current: WindowDescriptor?) -> WindowDescriptor? {
        guard let current, current.windowNumber == selected.windowNumber,
              current.processID == selected.processID, current.applicationName == selected.applicationName else { return nil }
        return eligible([current], excludingProcess: ProcessInfo.processInfo.processIdentifier).first
    }

    /// Current on-screen windows, front to back.
    public static func onScreenWindows() -> [WindowDescriptor] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return parse(info)
    }

    /// Fresh metadata for one window, or nil if it no longer exists.
    public static func lookup(windowNumber: CGWindowID) -> WindowDescriptor? {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowNumber) as? [[String: Any]] else { return nil }
        return parse(info).first { $0.windowNumber == windowNumber }
    }
}
