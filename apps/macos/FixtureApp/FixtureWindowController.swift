import AppKit

/// Builds the fixture window. Every control has a stable accessibility
/// identifier (`fixture.*`) and a frame from ``FixtureLayout``.
@MainActor
final class FixtureWindowController: NSWindowController {
    let content: FixtureContentView

    init(options: FixtureOptions) {
        content = FixtureContentView(options: options)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: FixtureLayout.contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Swoop Fixture"
        window.contentView = content
        window.contentMinSize = FixtureLayout.contentSize
        window.setFrameAutosaveName("")
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }
}

/// The fixture's content. Flipped so layout rectangles use a top-left origin.
@MainActor
final class FixtureContentView: NSView {
    let searchField = NSSearchField()
    let firstSaveButton = NSButton(title: "Save", target: nil, action: nil)
    let secondSaveButton = NSButton(title: "Save", target: nil, action: nil)
    let filtersMenu = NSPopUpButton(frame: .zero, pullsDown: true)
    let list: FixtureListView
    let passwordField = NSSecureTextField()
    let passwordToggle = NSButton(checkboxWithTitle: "Include password field (blocks remote help)", target: nil, action: nil)
    let spinner = NSProgressIndicator()
    let spinnerToggle = NSButton(checkboxWithTitle: "Animate spinner", target: nil, action: nil)
    let delayedTaskButton = NSButton(title: "Run delayed task", target: nil, action: nil)
    let delayedResultLabel = NSTextField(labelWithString: "Idle")
    let customSurface = CustomSurfaceView(frame: FixtureLayout.customSurface)
    let hideLabelsToggle = NSButton(checkboxWithTitle: "Hide accessibility labels on custom surface", target: nil, action: nil)
    let changeMarkerButton = NSButton(title: "Change marker", target: nil, action: nil)
    let marker = NSView()
    let markerLabel = NSTextField(labelWithString: "Marker 0")
    let autoChangeToggle = NSButton(checkboxWithTitle: "Change marker every 500 ms", target: nil, action: nil)
    let statusLine = NSTextField(labelWithString: "Swoop fixture · deterministic layout v\(FixtureLayout.layoutVersion)")

    private(set) var markerCount = 0
    private(set) var delayedTaskRuns = 0
    private var autoChangeTimer: Timer?
    private var delayedTask: Task<Void, Never>?
    private let options: FixtureOptions

    override var isFlipped: Bool { true }

    init(options: FixtureOptions) {
        self.options = options
        list = FixtureListView(rowCount: options.listRowCount)
        super.init(frame: NSRect(origin: .zero, size: FixtureLayout.contentSize))
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    private func place(_ view: NSView, _ frame: CGRect, id: String) {
        view.frame = frame
        view.setAccessibilityIdentifier(id)
        addSubview(view)
    }

    private func build() {
        searchField.placeholderString = "Search"
        searchField.setAccessibilityLabel("Search")
        place(searchField, FixtureLayout.searchField, id: "fixture.search")

        place(firstSaveButton, FixtureLayout.firstSaveButton, id: "fixture.save.first")
        place(secondSaveButton, FixtureLayout.secondSaveButton, id: "fixture.save.second")

        filtersMenu.addItem(withTitle: "Filters")
        filtersMenu.addItems(withTitles: FixtureLayout.filterItems)
        filtersMenu.setAccessibilityLabel("Filters")
        place(filtersMenu, FixtureLayout.filtersMenu, id: "fixture.filters")

        place(list, FixtureLayout.list, id: "fixture.list")

        passwordField.placeholderString = "Password"
        passwordField.setAccessibilityLabel("Password")
        passwordToggle.state = .on
        passwordToggle.target = self
        passwordToggle.action = #selector(togglePasswordField)
        place(passwordToggle, FixtureLayout.passwordToggle, id: "fixture.password.toggle")
        togglePasswordField()

        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = true
        spinner.setAccessibilityLabel("Loading")
        place(spinner, FixtureLayout.spinner, id: "fixture.spinner")
        spinnerToggle.target = self
        spinnerToggle.action = #selector(toggleSpinner)
        place(spinnerToggle, FixtureLayout.spinnerToggle, id: "fixture.spinner.toggle")
        if options.animateSpinner {
            spinnerToggle.state = .on
            spinner.startAnimation(nil)
        }

        delayedTaskButton.target = self
        delayedTaskButton.action = #selector(runDelayedTask)
        place(delayedTaskButton, FixtureLayout.delayedTaskButton, id: "fixture.delayed.button")
        place(delayedResultLabel, FixtureLayout.delayedResultLabel, id: "fixture.delayed.result")

        place(customSurface, FixtureLayout.customSurface, id: "fixture.surface")
        hideLabelsToggle.target = self
        hideLabelsToggle.action = #selector(toggleHiddenLabels)
        place(hideLabelsToggle, FixtureLayout.hideLabelsToggle, id: "fixture.surface.hideLabels")

        changeMarkerButton.target = self
        changeMarkerButton.action = #selector(changeMarker)
        place(changeMarkerButton, FixtureLayout.changeMarkerButton, id: "fixture.marker.change")
        marker.wantsLayer = true
        marker.layer?.backgroundColor = Self.markerColor(0)
        place(marker, FixtureLayout.marker, id: "fixture.marker")
        place(markerLabel, FixtureLayout.markerLabel, id: "fixture.marker.label")
        autoChangeToggle.target = self
        autoChangeToggle.action = #selector(toggleAutoChange)
        place(autoChangeToggle, FixtureLayout.autoChangeToggle, id: "fixture.marker.auto")

        statusLine.textColor = .secondaryLabelColor
        place(statusLine, FixtureLayout.statusLine, id: "fixture.status")
    }

    /// Deterministic marker colors cycle through four values.
    static func markerColor(_ count: Int) -> CGColor {
        let colors: [NSColor] = [.systemRed, .systemGreen, .systemBlue, .systemYellow]
        return colors[count % colors.count].cgColor
    }

    @objc func togglePasswordField() {
        if passwordToggle.state == .on {
            place(passwordField, FixtureLayout.passwordField, id: "fixture.password")
        } else {
            passwordField.abortEditing()
            passwordField.stringValue = ""
            passwordField.removeFromSuperview()
        }
    }

    @objc func changeMarker() {
        markerCount += 1
        marker.layer?.backgroundColor = Self.markerColor(markerCount)
        markerLabel.stringValue = "Marker \(markerCount)"
    }

    @objc func toggleAutoChange() {
        autoChangeTimer?.invalidate()
        autoChangeTimer = nil
        guard autoChangeToggle.state == .on else { return }
        autoChangeTimer = Timer.scheduledTimer(withTimeInterval: FixtureLayout.autoChangeInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.changeMarker() }
        }
    }

    @objc func toggleSpinner() {
        if spinnerToggle.state == .on { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    @objc func toggleHiddenLabels() {
        customSurface.labelsHidden = hideLabelsToggle.state == .on
    }

    @objc func runDelayedTask() {
        delayedTask?.cancel()
        delayedTaskRuns += 1
        let run = delayedTaskRuns
        delayedResultLabel.stringValue = "Working…"
        let seconds = options.delayedTaskSeconds
        delayedTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.delayedResultLabel.stringValue = "Result ready (run \(run))"
        }
    }
}

/// A plain list with a fixed number of rows for scrolling tests.
@MainActor
final class FixtureListView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    let rowCount: Int

    init(rowCount: Int) {
        self.rowCount = rowCount
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.title = "Items"
        column.width = FixtureLayout.list.width - 20
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = FixtureLayout.listRowHeight
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Items")
        documentView = table
        hasVerticalScroller = true
        borderType = .bezelBorder
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    static func title(forRow row: Int) -> String {
        String(format: "Item %03d", row + 1)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField
            ?? {
                let field = NSTextField(labelWithString: "")
                field.identifier = identifier
                return field
            }()
        cell.stringValue = Self.title(forRow: row)
        return cell
    }
}

/// A custom-drawn surface with icon tiles. Its accessibility children carry
/// labels unless `labelsHidden` is set, which simulates an app that draws
/// controls without exposing semantics.
@MainActor
final class CustomSurfaceView: NSView {
    var labelsHidden = false {
        didSet { rebuildAccessibilityElements() }
    }

    private var elements: [SurfaceTileElement] = []

    /// Presses received through Accessibility, by tile index. Pressing a tile
    /// has no other effect.
    private(set) var tilePresses: [Int] = []

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Custom surface")
        rebuildAccessibilityElements()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    /// Accessibility labels currently exposed for the tiles (nil when hidden).
    var exposedTileLabels: [String?] {
        elements.map { $0.accessibilityLabel() }
    }

    /// The tiles as exposed to Accessibility.
    var tileElements: [SurfaceTileElement] { elements }

    private func rebuildAccessibilityElements() {
        elements = FixtureLayout.surfaceTiles.enumerated().map { index, tile in
            let element = SurfaceTileElement(index: index) { [weak self] pressed in self?.tilePresses.append(pressed) }
            element.setAccessibilityRole(.button)
            element.setAccessibilityParent(self)
            // AX parent space is bottom-up even though this view draws top-down.
            var frame = tile.frame
            frame.origin.y = bounds.height - tile.frame.maxY
            element.setAccessibilityFrameInParentSpace(frame)
            element.setAccessibilityLabel(labelsHidden ? nil : tile.label)
            // Stated explicitly: controls without AXEnabled are ineligible.
            element.setAccessibilityEnabled(true)
            return element
        }
        setAccessibilityChildren(elements)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
        let symbols = ["gearshape", "square.and.arrow.up", "archivebox"]
        for (index, tile) in FixtureLayout.surfaceTiles.enumerated() {
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: tile.frame, xRadius: 12, yRadius: 12).fill()
            if let image = NSImage(systemSymbolName: symbols[index], accessibilityDescription: nil) {
                image.draw(in: tile.frame.insetBy(dx: 30, dy: 30), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }
}

/// One icon tile of the custom surface: an Accessibility-only button.
///
/// `NSAccessibilityButton` requires a press. A plain `NSAccessibilityElement`
/// only inherits the base press, which forwards to legacy action methods the
/// class does not implement, and with the button role and no override its
/// `AXUIElementCopyActionNames` fails with `kAXErrorFailure`. Swoop fails
/// closed on that error: the tile is not described, the window never reads
/// as complete and the Settings tile is never seen. Overriding the press
/// makes the tile list `AXPress` like any other button.
@MainActor
final class SurfaceTileElement: NSAccessibilityElement {
    nonisolated let index: Int
    private nonisolated let onPress: @MainActor @Sendable (Int) -> Void

    init(index: Int, onPress: @escaping @MainActor @Sendable (Int) -> Void) {
        self.index = index
        self.onPress = onPress
        super.init()
    }

    /// AppKit delivers Accessibility actions on the main thread.
    override nonisolated func accessibilityPerformPress() -> Bool {
        let onPress = onPress, index = index
        MainActor.assumeIsolated { onPress(index) }
        return true
    }
}
