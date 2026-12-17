import AppKit
import Foundation
import Testing
@testable import SwoopKit

@MainActor
@Suite("Session termination")
struct SessionTerminationTests {
    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Stop and closing the panel end the session once, without recursion")
    func closeIsStop() async {
        let center = NotificationCenter()
        let panel = NSObject()
        var ends: [ScopeEndReason] = []
        var termination: SessionTermination?
        termination = SessionTermination(workspaceCenter: center, distributedCenter: center) { reason in
            ends.append(reason)
            // Ending closes the panel, which posts willClose and may call Stop again.
            center.post(name: NSWindow.willCloseNotification, object: panel)
            termination?.end(.userStop)
        }
        termination?.endWhenClosed(panel, center: center)

        center.post(name: NSWindow.willCloseNotification, object: NSObject())
        #expect(ends.isEmpty, "another window closing does not end the session")

        center.post(name: NSWindow.willCloseNotification, object: panel)
        await waitUntil { !ends.isEmpty }
        #expect(ends == [.userStop])
        termination?.end(.quit)
        center.post(name: NSWindow.willCloseNotification, object: panel)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(ends == [.userStop])
        #expect(termination?.reason == .userStop)
    }

    @Test("Lock, session deactivation and sleep each end the session", arguments: [
        (SessionTermination.screenLockedNotification, ScopeEndReason.screenLocked),
        (NSWorkspace.sessionDidResignActiveNotification, ScopeEndReason.screenLocked),
        (NSWorkspace.willSleepNotification, ScopeEndReason.systemSleep),
        (NSWorkspace.screensDidSleepNotification, ScopeEndReason.systemSleep),
    ])
    func systemEvents(name: Notification.Name, expected: ScopeEndReason) async {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        var ends: [ScopeEndReason] = []
        let termination = SessionTermination(workspaceCenter: workspace, distributedCenter: distributed) { ends.append($0) }
        let center = name == SessionTermination.screenLockedNotification ? distributed : workspace
        center.post(name: name, object: nil)
        await waitUntil { !ends.isEmpty }
        #expect(ends == [expected])
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        distributed.post(name: SessionTermination.screenLockedNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(ends == [expected], "ended sessions stay ended")
        #expect(termination.isEnded)
    }

    @Test("Losing a granted permission ends the session; never having it does not")
    func permissionLoss() async {
        @MainActor final class Permission { var granted = true }
        let permission = Permission()
        var ends: [ScopeEndReason] = []
        let center = NotificationCenter()
        let termination = SessionTermination(workspaceCenter: center, distributedCenter: center) { ends.append($0) }
        termination.monitorPermission(every: .milliseconds(5)) { permission.granted }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(ends.isEmpty)
        permission.granted = false
        await waitUntil { !ends.isEmpty }
        #expect(ends == [.permissionRevoked])

        var neverGranted: [ScopeEndReason] = []
        let other = SessionTermination(workspaceCenter: center, distributedCenter: center) { neverGranted.append($0) }
        other.monitorPermission(every: .milliseconds(5)) { false }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(neverGranted.isEmpty)
        #expect(!other.isEnded)
    }
}
