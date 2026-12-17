import AppKit
import Foundation

/// Ends one session exactly once: from Stop, from closing its panel, or from
/// a system event (screen lock, the login session becoming inactive, sleep, or
/// loss of a permission the session was using).
///
/// `onEnd` runs once, after every observer was removed, so it may close the
/// session's window or call ``end(_:)`` again without recursion. A session is
/// never resumed; continuing requires a new session started by the user.
@MainActor
public final class SessionTermination {
    /// Posted by the system to the distributed notification center when the screen locks.
    public nonisolated static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")

    public private(set) var reason: ScopeEndReason?
    public var isEnded: Bool { reason != nil }

    private let onEnd: @MainActor (ScopeEndReason) -> Void
    private let observers = ObserverTokens()
    private var permissionTask: Task<Void, Never>?

    /// - Parameters:
    ///   - workspaceCenter: Receives sleep and session-activity notifications.
    ///   - distributedCenter: Receives the screen-lock notification.
    ///   - onEnd: Releases the session's resources. Called once.
    public init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        onEnd: @escaping @MainActor (ScopeEndReason) -> Void
    ) {
        self.onEnd = onEnd
        observe(workspaceCenter, NSWorkspace.willSleepNotification, .systemSleep)
        observe(workspaceCenter, NSWorkspace.screensDidSleepNotification, .systemSleep)
        observe(workspaceCenter, NSWorkspace.sessionDidResignActiveNotification, .screenLocked)
        observe(distributedCenter, Self.screenLockedNotification, .screenLocked)
    }

    /// Closing `window` ends the session exactly like Stop.
    public func endWhenClosed(_ window: AnyObject, center: NotificationCenter = .default) {
        guard !isEnded else { return }
        observe(center, NSWindow.willCloseNotification, .userStop, object: window)
    }

    /// Ends the session with ``ScopeEndReason/permissionRevoked`` once
    /// `isGranted` turns false. Does nothing unless access is granted now.
    public func monitorPermission(every interval: Duration = .seconds(1), isGranted: @escaping @MainActor () -> Bool) {
        permissionTask?.cancel()
        permissionTask = nil
        guard !isEnded, isGranted() else { return }
        permissionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if !isGranted() {
                    self.end(.permissionRevoked)
                    return
                }
            }
        }
    }

    /// Ends the session. Only the first call has any effect.
    public func end(_ reason: ScopeEndReason) {
        guard self.reason == nil else { return }
        self.reason = reason
        observers.removeAll()
        permissionTask?.cancel()
        permissionTask = nil
        onEnd(reason)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ reason: ScopeEndReason, object: AnyObject? = nil) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end(reason) }
        }
        observers.add(token, to: center)
    }
}

/// Removes its observers when emptied or deallocated.
private final class ObserverTokens: @unchecked Sendable {
    private var tokens: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    func add(_ token: any NSObjectProtocol, to center: NotificationCenter) {
        tokens.append((center, token))
    }

    func removeAll() {
        for (center, token) in tokens { center.removeObserver(token) }
        tokens.removeAll()
    }

    deinit { removeAll() }
}
