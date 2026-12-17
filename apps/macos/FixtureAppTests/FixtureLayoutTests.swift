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
