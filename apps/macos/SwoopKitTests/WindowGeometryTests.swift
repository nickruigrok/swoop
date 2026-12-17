import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

@Suite("Window catalog and coordinates")
struct WindowGeometryTests {
    private func entry(_ number: UInt32, pid: Int32, name: String? = nil, owner: String = "App", bounds: CGRect, layer: Int = 0, onScreen: Bool = true, alpha: Double = 1) -> [String: Any] {
        var entry: [String: Any] = [
            kCGWindowNumber as String: NSNumber(value: number),
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowOwnerName as String: owner,
            kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary,
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowIsOnscreen as String: NSNumber(value: onScreen),
            kCGWindowAlpha as String: NSNumber(value: alpha),
        ]
        if let name { entry[kCGWindowName as String] = name }
        return entry
    }

    @Test("Picker confirmation rejects closed, hidden and reassigned windows and uses fresh bounds")
    func confirmSelection() {
        let pid = ProcessInfo.processInfo.processIdentifier + 1
        func window(_ owner: pid_t, number: CGWindowID = 12, title: String? = "Search", visible: Bool = true, x: CGFloat = 0) -> WindowDescriptor {
            WindowDescriptor(windowNumber: number, processID: owner, applicationName: "Fixture", title: title,
                             bounds: CGRect(x: x, y: 0, width: 800, height: 600), isOnScreen: visible)
        }
        let selected = window(pid)
        #expect(WindowCatalog.confirm(selected, current: nil) == nil)
        #expect(WindowCatalog.confirm(selected, current: window(pid, visible: false)) == nil)
        #expect(WindowCatalog.confirm(selected, current: window(pid + 1)) == nil)
        #expect(WindowCatalog.confirm(selected, current: window(pid, number: 13)) == nil)
        let renamed = window(pid, title: "Search — 12 results", x: 25)
        #expect(WindowCatalog.confirm(selected, current: renamed) == renamed)
        #expect(WindowCatalog.confirm(window(pid, title: nil), current: renamed) == renamed)
        #expect(WindowCatalog.confirm(selected, current: window(pid, title: nil)) == window(pid, title: nil))
        #expect(WindowCatalog.confirm(selected, current: window(pid, x: 25))?.bounds.origin.x == 25)
    }

    @Test("Parses window list entries and skips malformed ones")
    func parse() {
        let windows = WindowCatalog.parse([
            entry(10, pid: 100, name: "Inbox", owner: "Mail", bounds: CGRect(x: -1440, y: 0, width: 900, height: 600)),
            [kCGWindowNumber as String: NSNumber(value: 11)],
        ])
        #expect(windows.count == 1)
        #expect(windows[0].displayName == "Mail — Inbox")
        #expect(windows[0].bounds.origin.x == -1440)
    }

    @Test("Excludes Swoop, panels, hidden, transparent and tiny windows")
    func eligibility() {
        let own: pid_t = 42
        let windows = WindowCatalog.parse([
            entry(1, pid: own, bounds: CGRect(x: 0, y: 0, width: 400, height: 400)),
            entry(2, pid: 7, bounds: CGRect(x: 0, y: 0, width: 400, height: 400), layer: 25),
            entry(3, pid: 7, bounds: CGRect(x: 0, y: 0, width: 400, height: 400), onScreen: false),
            entry(4, pid: 7, bounds: CGRect(x: 0, y: 0, width: 40, height: 400)),
            entry(5, pid: 7, bounds: CGRect(x: 0, y: 0, width: 400, height: 400), alpha: 0),
            entry(6, pid: 7, owner: "Notes", bounds: CGRect(x: 0, y: 0, width: 400, height: 400)),
            entry(7, pid: 8, owner: "Safari", bounds: CGRect(x: 0, y: 0, width: 400, height: 400)),
            entry(8, pid: 8, owner: "Safari", bounds: CGRect(x: 0, y: 0, width: 400, height: 400)),
        ])
        let eligible = WindowCatalog.eligible(windows, excludingProcess: own)
        #expect(eligible.map(\.windowNumber) == [6, 7, 8])
        #expect(eligible[0].displayName == "Notes — untitled window")
        #expect(WindowCatalog.suggestion(in: eligible, rememberedProcess: 8)?.windowNumber == 7, "frontmost window of the remembered app")
        #expect(WindowCatalog.suggestion(in: eligible, rememberedProcess: own) == nil)
        #expect(WindowCatalog.suggestion(in: eligible, rememberedProcess: nil) == nil)
    }

    @Test("Converts between Core Graphics and AppKit coordinates with negative origins")
    func coordinates() {
        // Primary display 1440 × 900; a secondary display above and to the left.
        let primaryHeight: CGFloat = 900
        let window = CGRect(x: -1200, y: -700, width: 800, height: 500)
        let appKit = ScreenCoordinates.appKitRect(fromGlobal: window, primaryDisplayHeight: primaryHeight)
        #expect(appKit == CGRect(x: -1200, y: 1100, width: 800, height: 500))
        #expect(ScreenCoordinates.globalRect(fromAppKit: appKit, primaryDisplayHeight: primaryHeight) == window)

        let local = CGRect(x: 50, y: 40, width: 200, height: 30)
        #expect(ScreenCoordinates.globalRect(fromWindowLocal: local, windowOrigin: window.origin) == CGRect(x: -1150, y: -660, width: 200, height: 30))
        #expect(ScreenCoordinates.overlayViewRect(fromWindowLocal: local, windowHeight: 500) == CGRect(x: 50, y: 430, width: 200, height: 30))
    }

    @Test("Picks the screen showing most of a window after converting to AppKit coordinates")
    func bestScreen() {
        // Primary 1440 × 900; a 1920 × 1080 display above and to the left (AppKit y grows upward).
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: -1920, y: 900, width: 1920, height: 1080)]
        // Core Graphics: above the primary display means negative y.
        let upper = CGRect(x: -1800, y: -1000, width: 800, height: 600)
        #expect(ScreenCoordinates.bestScreenIndex(forGlobal: upper, screenFrames: screens) == 1)
        // Unconverted, this rectangle would intersect neither screen correctly.
        #expect(!screens[1].intersects(upper))
        // Straddling both, mostly on the primary display.
        let straddling = CGRect(x: -100, y: 100, width: 800, height: 500)
        #expect(ScreenCoordinates.bestScreenIndex(forGlobal: straddling, screenFrames: screens) == 0)
        // Near the top of the primary in CG space is not the upper display in AppKit space.
        let top = CGRect(x: 100, y: 0, width: 400, height: 300)
        #expect(ScreenCoordinates.bestScreenIndex(forGlobal: top, screenFrames: screens) == 0)
        #expect(ScreenCoordinates.bestScreenIndex(forGlobal: CGRect(x: 5000, y: 5000, width: 10, height: 10), screenFrames: screens) == nil)
        #expect(ScreenCoordinates.bestScreenIndex(forGlobal: upper, screenFrames: []) == nil)
    }

    @Test("Fractional scale maps pixels to points within two points")
    func fractionalScale() throws {
        let engine = try CoreEngine()
        var capabilities = CapabilitySnapshot()
        capabilities[.targetSelection] = .available
        capabilities[.visualCapture] = .available
        _ = try engine.setCapabilities(capabilities, now: 0)
        // 1.5x display, letterboxed by 12 px.
        let transform = WindowTransform(imageWidth: 1200, imageHeight: 774, content: PixelRect(x: 0, y: 12, width: 1200, height: 750),
                                        windowSize: CGSize(width: 800, height: 500), windowOrigin: CGPoint(x: -800.5, y: 33))
        _ = try engine.beginScope(sessionID: 1, targetID: 1, geometryRevision: 1, transform: transform, now: 0)
        let mapped = try engine.mapToWindow(PixelRect(x: 30, y: 42, width: 150, height: 45), geometryRevision: 1)
        #expect(abs(mapped.minX - 20) < 0.001 && abs(mapped.minY - 20) < 0.001)
        #expect(abs(mapped.width - 100) < 0.001 && abs(mapped.height - 30) < 0.001)
        let global = ScreenCoordinates.globalRect(fromWindowLocal: mapped, windowOrigin: transform.windowOrigin)
        #expect(abs(global.minX - -780.5) < 2 && abs(global.minY - 53) < 2)
    }
}
