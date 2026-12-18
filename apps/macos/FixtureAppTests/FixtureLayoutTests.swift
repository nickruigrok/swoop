import AppKit
import Testing
@testable import SwoopFixture

@MainActor
@Suite("Fixture window")
struct FixtureLayoutTests {
    let content = FixtureContentView(options: FixtureOptions(animateSpinner: false, delayedTaskSeconds: 0.05))

    @Test("Controls sit at their documented positions")
    func layout() {
        #expect(content.isFlipped)
        #expect(content.frame.size == FixtureLayout.contentSize)
        #expect(content.searchField.frame == FixtureLayout.searchField)
        #expect(content.firstSaveButton.frame == FixtureLayout.firstSaveButton)
        #expect(content.secondSaveButton.frame == FixtureLayout.secondSaveButton)
        #expect(content.filtersMenu.frame == FixtureLayout.filtersMenu)
        #expect(content.list.frame == FixtureLayout.list)
        #expect(content.passwordField.frame == FixtureLayout.passwordField)
        #expect(content.customSurface.frame == FixtureLayout.customSurface)
        #expect(content.marker.frame == FixtureLayout.marker)
    }

    @Test("The optional secure field is removed entirely and restored empty")
    func removeSecureField() {
        #expect(content.passwordField.superview === content)
        content.passwordField.stringValue = "synthetic"
        content.passwordToggle.state = .off
        content.togglePasswordField()
        #expect(content.passwordField.superview == nil)
        #expect(content.passwordField.stringValue.isEmpty)
        content.passwordToggle.state = .on
        content.togglePasswordField()
        #expect(content.passwordField.superview === content)
        #expect(content.passwordField.frame == FixtureLayout.passwordField)
        #expect(content.passwordField.stringValue.isEmpty)
    }

    @Test("Exposes the semantics the acceptance scenarios need")
    func semantics() {
        #expect(content.searchField.accessibilityLabel() == "Search")
        #expect(content.searchField.placeholderString == "Search")
        #expect(content.firstSaveButton.title == "Save" && content.secondSaveButton.title == "Save", "two identically labeled buttons")
        #expect(content.filtersMenu.pullsDown)
        #expect(content.filtersMenu.itemTitles == ["Filters"] + FixtureLayout.filterItems)
        #expect(content.passwordField.cell is NSSecureTextFieldCell, "secure input")
        #expect(content.list.table.numberOfRows == FixtureLayout.listRowCount)
        #expect(FixtureListView.title(forRow: 0) == "Item 001")
        let identifiers = content.subviews.map { $0.accessibilityIdentifier() }
        #expect(Set(identifiers).count == identifiers.count, "identifiers are unique")
    }

    @Test("The default list scrolls but stays small enough for one bounded Accessibility query")
    func defaultList() {
        #expect(content.list.rowCount == FixtureLayout.listRowCount)
        #expect(FixtureLayout.listRowCount == 40)
        let rowsHeight = CGFloat(FixtureLayout.listRowCount) * FixtureLayout.listRowHeight
        #expect(rowsHeight > FixtureLayout.list.height, "more rows than the list shows, so it can scroll")
        #expect(FixtureLayout.listRowCount < 100, "rows and their cells must leave room in a 200-node query")
        #expect(FixtureListView.title(forRow: FixtureLayout.listRowCount - 1) == "Item 040")
    }

    @Test("Launch arguments select the stress list and reject invalid values")
    func launchArguments() {
        #expect(FixtureOptions(arguments: ["SwoopFixture"]).listRowCount == FixtureLayout.listRowCount)
        #expect(FixtureOptions(arguments: ["SwoopFixture", "--list-rows", "200"]).listRowCount == FixtureLayout.stressListRowCount)
        for invalid in ["0", "-5", "1001", "many", ""] {
            #expect(FixtureOptions(arguments: ["SwoopFixture", "--list-rows", invalid]).listRowCount == FixtureLayout.listRowCount)
        }
        #expect(FixtureOptions(arguments: ["SwoopFixture", "--list-rows"]).listRowCount == FixtureLayout.listRowCount)
        let options = FixtureOptions(arguments: ["SwoopFixture", "--animate-spinner", "--delayed-task-seconds", "0.25", "--list-rows", "7"])
        #expect(options.animateSpinner && options.delayedTaskSeconds == 0.25 && options.listRowCount == 7)
        #expect(FixtureOptions(arguments: ["SwoopFixture", "--delayed-task-seconds", "-1"]).delayedTaskSeconds == FixtureLayout.defaultDelayedTaskSeconds)

        let stress = FixtureContentView(options: FixtureOptions(listRowCount: FixtureLayout.stressListRowCount))
        #expect(stress.list.table.numberOfRows == FixtureLayout.stressListRowCount)
        #expect(stress.list.frame == FixtureLayout.list, "the stress case changes rows only, never the layout")
    }

    @Test("Custom surface tiles are enabled buttons, so Settings is an eligible target")
    func tileEligibility() {
        let tiles = content.customSurface.tileElements
        #expect(tiles.count == FixtureLayout.surfaceTiles.count)
        for (element, tile) in zip(tiles, FixtureLayout.surfaceTiles) {
            let frame = element.accessibilityFrameInParentSpace()
            #expect(frame.minX == tile.frame.minX)
            #expect(content.customSurface.bounds.height - frame.maxY == tile.frame.minY)
            #expect(frame.size == tile.frame.size)
        }
        #expect(tiles.allSatisfy { $0.accessibilityRole() == .button && $0.isAccessibilityEnabled() })
        #expect(tiles.filter { $0.accessibilityLabel() == "Settings" }.count == 1, "exactly one Settings control")
        let saveTitles = content.subviews.compactMap { ($0 as? NSButton)?.title }.filter { $0 == "Save" }
        #expect(saveTitles.count == 2, "exactly two Save buttons, for the ambiguity check")
    }

    @Test("Custom surface tiles implement the button press, so Accessibility can list their actions")
    func tilePress() {
        // A plain NSAccessibilityElement only inherits the base press. With
        // the button role and no override its remote action list fails
        // (kAXErrorFailure), and a client that fails closed can never
        // describe the tile, so the window never reads as complete.
        let selector = #selector(NSAccessibilityElement.accessibilityPerformPress)
        let base = class_getMethodImplementation(NSAccessibilityElement.self, selector)
        let surface = content.customSurface
        #expect(surface.tileElements.allSatisfy { class_getMethodImplementation(type(of: $0), selector) != base })
        #expect(surface.tilePresses.isEmpty, "nothing is pressed while building the window")
        #expect(surface.tileElements[0].accessibilityPerformPress())
        #expect(surface.tileElements[2].accessibilityPerformPress())
        #expect(surface.tilePresses == [0, 2])

        // Hiding the labels removes semantics only: the tiles stay pressable buttons.
        content.hideLabelsToggle.state = .on
        content.toggleHiddenLabels()
        #expect(surface.tileElements.allSatisfy { $0.accessibilityRole() == .button && $0.isAccessibilityEnabled() })
        #expect(surface.tileElements.allSatisfy { class_getMethodImplementation(type(of: $0), selector) != base })
        #expect(surface.tileElements[1].accessibilityPerformPress())
        #expect(surface.tilePresses == [0, 2, 1])
        content.hideLabelsToggle.state = .off
        content.toggleHiddenLabels()
    }

    @Test("Custom surface labels can be hidden")
    func hiddenLabels() {
        #expect(content.customSurface.exposedTileLabels == ["Settings", "Share", "Archive"])
        content.hideLabelsToggle.state = .on
        content.toggleHiddenLabels()
        #expect(content.customSurface.exposedTileLabels == [nil, nil, nil])
        content.hideLabelsToggle.state = .off
        content.toggleHiddenLabels()
        #expect(content.customSurface.exposedTileLabels.first == "Settings")
    }

    @Test("Marker changes are deterministic")
    func marker() {
        #expect(content.markerCount == 0)
        content.changeMarker()
        content.changeMarker()
        #expect(content.markerCount == 2)
        #expect(content.markerLabel.stringValue == "Marker 2")
        #expect(content.marker.layer?.backgroundColor == FixtureContentView.markerColor(2))
    }

    @Test("Delayed task reports its result after the delay")
    func delayedResult() async throws {
        content.runDelayedTask()
        #expect(content.delayedResultLabel.stringValue == "Working…")
        for _ in 0..<100 where content.delayedResultLabel.stringValue == "Working…" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(content.delayedResultLabel.stringValue == "Result ready (run 1)")
    }

    @Test("The spinner is static unless enabled")
    func spinner() {
        #expect(content.spinnerToggle.state == .off)
    }
}
