import Foundation

/// Orders the work of every ``CommandSession`` that shares one provider
/// coordinator and one target desktop. The app owns one and gives it to each
/// session it creates; a session made without one gets its own, so tests and
/// single sessions stay isolated.
///
/// It provides two things:
///
/// * **One remote queue.** Provider calls from all sessions run one at a
///   time, in the order they were queued. The session that most recently
///   began a provider scope owns the coordinator: a call queued by any other
///   session (a replaced one whose teardown is still draining) is skipped
///   when its turn comes, so it can never end, cancel or revoke the scope,
///   consent or work of its replacement. The ownership check and the call
///   happen in the same turn of the queue.
/// * **One dispatch barrier.** A native dispatch stays outstanding until
///   its session reported it to its engine. New work in any session waits
///   for every outstanding dispatch first, so two sessions never overlap a
///   native effect with new observation or dispatch.
///
/// Holds no session, only task handles and plain identifiers; a dispatch is
/// forgotten as soon as it was reported, and a finished queue keeps nothing.
@MainActor
public final class CommandSequencer {
    private var remoteTail: Task<Void, Never>?
    private var owner: UInt64?
    private var lastSessionID: UInt64 = 0
    private var dispatches: [UInt64: Task<Void, Never>] = [:]
    private var lastDispatchID: UInt64 = 0

    public init() {}

    /// A new identifier for one session.
    func register() -> UInt64 {
        lastSessionID &+= 1
        return lastSessionID
    }

    // MARK: Remote queue

    /// Runs `operation` after everything queued before it, by any session.
    func enqueueRemote<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> Task<T, Never> {
        let previous = remoteTail
        let task = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        remoteTail = Task { _ = await task.value }
        return task
    }

    /// The end of the queue as it is now (for tests that wait for it).
    var remoteQueueTail: Task<Void, Never>? { remoteTail }

    /// Makes `session` the owner of the coordinator. Call from inside a queued
    /// operation, immediately before the call that begins its scope.
    func claim(_ session: UInt64) {
        owner = session
    }

    /// Whether `session` may call the coordinator now: it owns it, or nobody
    /// claimed it yet. Check from inside a queued operation.
    func owns(_ session: UInt64) -> Bool {
        owner == nil || owner == session
    }

    // MARK: Dispatch barrier

    /// Records a dispatch that is outstanding until ``endDispatch(_:)``.
    func beginDispatch() -> UInt64 {
        lastDispatchID &+= 1
        return lastDispatchID
    }

    /// The task that performs and reports dispatch `id`.
    func track(_ id: UInt64, _ task: Task<Void, Never>) {
        dispatches[id] = task
    }

    /// Dispatch `id` was reported (or will never be performed).
    func endDispatch(_ id: UInt64) {
        dispatches[id] = nil
    }

    /// Some session has a dispatch that is not reported yet.
    var hasOutstandingDispatch: Bool { !dispatches.isEmpty }

    /// Returns once no session has an outstanding dispatch (dispatches that
    /// begin meanwhile are waited for as well), or early once cancelled.
    func waitForDispatches() async {
        while !Task.isCancelled, let next = dispatches.values.first {
            await next.value
        }
    }
}
