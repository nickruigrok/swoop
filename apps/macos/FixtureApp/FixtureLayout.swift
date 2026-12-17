import CoreGraphics

/// Deterministic layout of the fixture window. Rectangles are in content-view
/// points with a top-left origin (the content view is flipped). Add the title
/// bar height to convert to window-local points.
enum FixtureLayout {
    static let layoutVersion = 1
    static let contentSize = CGSize(width: 900, height: 640)

    static let searchField = CGRect(x: 20, y: 20, width: 360, height: 28)
    static let firstSaveButton = CGRect(x: 400, y: 20, width: 100, height: 28)
    static let secondSaveButton = CGRect(x: 510, y: 20, width: 100, height: 28)
    static let filtersMenu = CGRect(x: 620, y: 20, width: 140, height: 28)

    static let list = CGRect(x: 20, y: 70, width: 360, height: 400)
    static let listRowCount = 200
    static let listRowHeight: CGFloat = 24

    static let passwordField = CGRect(x: 400, y: 70, width: 210, height: 24)
    static let spinner = CGRect(x: 620, y: 66, width: 32, height: 32)
    static let spinnerToggle = CGRect(x: 660, y: 70, width: 220, height: 24)

    static let delayedTaskButton = CGRect(x: 400, y: 110, width: 160, height: 28)
    static let delayedResultLabel = CGRect(x: 570, y: 114, width: 310, height: 22)

    static let customSurface = CGRect(x: 400, y: 160, width: 360, height: 220)
    /// Tiles inside the custom surface, in surface coordinates (top-left origin).
    static let surfaceTiles: [(label: String, frame: CGRect)] = [
        ("Settings", CGRect(x: 15, y: 20, width: 100, height: 100)),
        ("Share", CGRect(x: 130, y: 20, width: 100, height: 100)),
        ("Archive", CGRect(x: 245, y: 20, width: 100, height: 100)),
    ]
    static let hideLabelsToggle = CGRect(x: 400, y: 390, width: 300, height: 24)

    static let changeMarkerButton = CGRect(x: 20, y: 490, width: 160, height: 28)
    static let marker = CGRect(x: 200, y: 490, width: 60, height: 28)
    static let markerLabel = CGRect(x: 270, y: 494, width: 120, height: 22)
    static let autoChangeToggle = CGRect(x: 400, y: 494, width: 300, height: 24)

    static let statusLine = CGRect(x: 20, y: 600, width: 860, height: 20)

    static let filterItems = ["Unread", "Flagged", "With attachments"]
    static let defaultDelayedTaskSeconds = 1.5
    static let autoChangeInterval = 0.5
}
