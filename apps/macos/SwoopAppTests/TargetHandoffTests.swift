import CoreGraphics
import Testing
@testable import SwoopKit

// Switching an open session to another window: only another window can be
// chosen, the unsent request goes along only when the user turns that on,
// and the new session keeps the takeover and uncertain-action notices.

private func window(_ number: CGWindowID, app: String = "Notes", title: String? = "Groceries") -> WindowDescriptor {
    WindowDescriptor(windowNumber: number, processID: pid_t(1000 + number), applicationName: app, title: title,
                     bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
}

@Suite("Target handoff")
struct TargetHandoffTests {
    @Test func onlyAnotherWindowCanBeChosen() {
        let current = window(7)
        let handoff = TargetHandoff(current: current, draft: "")
        #expect(handoff.isCurrent(current))
        #expect(!handoff.canSelect(current))
        // Same window number from the catalog's refreshed list.
        #expect(!handoff.canSelect(window(7, title: "Renamed")))
        #expect(handoff.canSelect(window(8)))
        #expect(handoff.currentName == current.displayName)
    }

    @Test func draftIsNotCarriedUnlessChosen() {
        var handoff = TargetHandoff(current: window(1), draft: "rename the file")
        #expect(handoff.hasDraft)
        #expect(!handoff.carriesDraft)
        #expect(handoff.carriedDraft == "")
        handoff.carriesDraft = true
        #expect(handoff.carriedDraft == "rename the file")
    }

    @Test func carriedDraftIsTheEditedText() {
        var handoff = TargetHandoff(current: window(1), draft: "rename the file")
        handoff.carriesDraft = true
        handoff.draft = ""
        #expect(handoff.hasDraft, "the editor stays open during replacement")
        #expect(handoff.carriedDraft.isEmpty)
        handoff.draft = "rename the folder"
        #expect(handoff.carriedDraft == "rename the folder")
        // Turning it off again carries nothing, even with text.
        handoff.carriesDraft = false
        #expect(handoff.carriedDraft == "")
    }

    @Test func blankDraftIsNeverCarried() {
        var handoff = TargetHandoff(current: window(1), draft: "  \n ")
        #expect(!handoff.hasDraft)
        handoff.carriesDraft = true
        #expect(handoff.carriedDraft == "")
    }

    @Test func noNoticeWhenNothingHappened() {
        var status = CommandStatus()
        status.state = .ready
        #expect(TargetHandoff.notice(previous: "Notes", status: status, endNotice: nil) == nil)
        #expect(TargetHandoff.notice(previous: "Notes", status: nil, endNotice: "") == nil)
    }

    @Test func takeoverNoticeIsPreserved() throws {
        var status = CommandStatus()
        status.state = .interrupted
        status.reason = .interrupted
        status.canResume = true
        let notice = try #require(TargetHandoff.notice(previous: "Notes — Groceries", status: status, endNotice: nil))
        #expect(notice.hasPrefix("Previous window (Notes — Groceries): "))
        #expect(notice.contains(status.message))
        #expect(!notice.contains(CommandStatus.uncertainActionNotice))
    }

    @Test func uncertainNoticeIsPreservedOnce() throws {
        var status = CommandStatus()
        status.state = .interrupted
        status.reason = .interrupted
        status.effectUncertain = true
        // The ending message already says it; it must not repeat.
        let notice = try #require(TargetHandoff.notice(previous: "Notes", status: status,
                                                       endNotice: CommandStatus.uncertainActionNotice))
        #expect(notice.contains(status.message))
        #expect(notice.components(separatedBy: CommandStatus.uncertainActionNotice).count == 2)
        // From the status alone.
        let fromStatus = try #require(TargetHandoff.notice(previous: "Notes", status: status, endNotice: nil))
        #expect(fromStatus.contains(CommandStatus.uncertainActionNotice))
        // From the ending message alone (the status no longer says it).
        let fromEnd = try #require(TargetHandoff.notice(previous: "Notes", status: nil,
                                                       endNotice: CommandStatus.uncertainActionNotice))
        #expect(fromEnd.contains(CommandStatus.uncertainActionNotice))
    }

    @Test func endNoticeIsKept() throws {
        let ended = "The previous session ended because its window closed or changed."
        let notice = try #require(TargetHandoff.notice(previous: "Notes", status: nil, endNotice: ended))
        #expect(notice.contains(ended))
    }
}
