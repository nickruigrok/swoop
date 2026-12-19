import Foundation
import Combine

/// A press or release of a registered global shortcut.
public enum HotKeyEvent: Sendable, Equatable {
    case pressed
    case released
    /// The registration ended while the key was held (deactivated, changed or
    /// being re-recorded). The press must be discarded, not finalized.
    case interrupted
}

/// What the talk shortcut reports to push-to-talk.
public enum TalkShortcutEvent: Sendable, Equatable {
    case pressed
    case released
    /// The registration ended while the key was held. Discard, never finalize.
    case interrupted
    /// Escape (with the shortcut's modifiers) was pressed while the shortcut
    /// was held, in any app. Discard the recording.
    case cancelRequested
}

/// Whether Escape can cancel a held talk shortcut while another app is in front.
public enum TalkCancelKeyStatus: Sendable, Equatable, Hashable {
    /// The shortcut is not held, or its press does not own a recording, so
    /// nothing extra is registered.
    case inactive
    /// Registered while the held shortcut owns a recording.
    case active(TalkShortcut)
    /// Could not be registered (another app owns it), or macOS reserves it
    /// (⌥⌘Escape, ⌥⇧⌘Escape: reported as `.alreadyTaken` and never
    /// attempted). Escape then reaches the frontmost app as usual; the
    /// panel's Cancel still works.
    case unavailable(TalkShortcut, HotKeyRegistrationError)
}

/// Why a valid shortcut could not be registered. The panel hold button stays available.
public enum HotKeyRegistrationError: Error, Sendable, Equatable, Hashable {
    /// Another app or the system already registered this combination.
    case alreadyTaken
    /// Registration failed with an OS status code.
    case failed(Int32)
}

/// One live global shortcut registration.
@MainActor
public protocol HotKeyRegistration: AnyObject {
    /// Idempotent. No events are delivered afterwards.
    func unregister()
}

/// Registers system-wide shortcuts that report both key-down and key-up.
@MainActor
public protocol HotKeyRegistrar: AnyObject {
    func register(
        _ shortcut: TalkShortcut,
        handler: @escaping @MainActor (HotKeyEvent) -> Void
    ) throws(HotKeyRegistrationError) -> any HotKeyRegistration
}

/// Persists a Swoop shortcut in Swoop's own preferences.
@MainActor
public protocol TalkShortcutStore: AnyObject {
    func load() -> TalkShortcut?
    func save(_ shortcut: TalkShortcut?)
}

/// Stores the shortcut as JSON in Swoop's `UserDefaults`. Never touches system settings.
@MainActor
public final class UserDefaultsTalkShortcutStore: TalkShortcutStore {
    public static let defaultKey = "voice.talkShortcut"
    /// The optional app-wide Show Swoop shortcut. Absent until the user chooses one.
    public static let showSwoopKey = "app.showSwoopShortcut"

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = UserDefaultsTalkShortcutStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> TalkShortcut? {
        Self.decode(defaults.data(forKey: key))
    }

    public func save(_ shortcut: TalkShortcut?) {
        if let data = Self.encode(shortcut) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    nonisolated static func encode(_ shortcut: TalkShortcut?) -> Data? {
        guard let shortcut else { return nil }
        return try? JSONEncoder().encode(shortcut)
    }

    /// Unreadable or no-longer-valid data loads as unassigned.
    nonisolated static func decode(_ data: Data?) -> TalkShortcut? {
        guard let data, let shortcut = try? JSONDecoder().decode(TalkShortcut.self, from: data) else { return nil }
        return shortcut.isValid ? shortcut : nil
    }
}

/// Availability of the talk shortcut, reported independently of voice.
public enum TalkShortcutStatus: Sendable, Equatable, Hashable {
    /// No shortcut chosen. Offer the panel hold button and a way to choose one.
    case unassigned
    /// Chosen but not listening (service inactive, or a new shortcut is being recorded).
    case inactive(TalkShortcut)
    /// Registered: holding it talks.
    case active(TalkShortcut)
    /// Chosen but could not be registered. Offer the hold button and another choice.
    case unavailable(TalkShortcut, HotKeyRegistrationError)

    public var shortcut: TalkShortcut? {
        switch self {
        case .unassigned: nil
        case .inactive(let shortcut), .active(let shortcut), .unavailable(let shortcut, _): shortcut
        }
    }
}

/// Owns a user-configurable shortcut: validation, persistence and
/// registration, plus press/release delivery. Swoop has two: the talk
/// shortcut, bound to push to talk, and the optional Show Swoop shortcut
/// (see ``activate(onPress:)``).
///
/// - Nothing is registered until ``activate()``; the talk shortcut is
///   registered only while voice is enabled (for example while a session
///   panel is open).
/// - Repeated key-downs are coalesced into one ``TalkShortcutEvent/pressed``.
/// - Whenever the registration goes away while the key is held (deactivate,
///   change, recording a new shortcut), ``TalkShortcutEvent/interrupted`` is
///   delivered so push-to-talk never stays open and nothing is submitted.
/// - While (and only while) the shortcut is held **and** its press owns a
///   recording (see ``PushToTalkController/bind(to:)``), Escape with the same
///   modifiers is registered as a second Carbon hot key and reported as
///   ``TalkShortcutEvent/cancelRequested``. A press that was refused (the
///   hold button is recording, voice is unavailable) registers nothing, and
///   the key is unregistered as soon as the recording ends (cancel, limit,
///   failure), even before key-up. That works with another app in front,
///   needs no Accessibility or Input Monitoring access, and observes no other
///   keys. Plain Escape and every other key keep reaching the frontmost app.
///   Without a bound controller it is never registered. If it cannot be
///   registered, ``cancelKeyStatus`` says so and push-to-talk works without it.
/// - Registration is attempted once per change or ``activate()``; it is never retried in a loop.
@MainActor
public final class TalkShortcutService: ObservableObject {
    @Published public private(set) var status: TalkShortcutStatus = .unassigned
    /// True between a delivered press and its release.
    @Published public private(set) var isHeld = false
    /// Whether Escape cancels the current hold from any app.
    @Published public private(set) var cancelKeyStatus: TalkCancelKeyStatus = .inactive
    /// True while a recorder captures a combination (for this or another
    /// Swoop shortcut). Nothing is registered meanwhile.
    @Published public private(set) var isRecording = false

    /// Press, release and cancel, on the main actor. See ``PushToTalkController/bind(to:)``.
    public var onEvent: (@MainActor (TalkShortcutEvent) -> Void)?

    private let registrar: any HotKeyRegistrar
    private let store: any TalkShortcutStore
    private var shortcut: TalkShortcut?
    private var wantsActive = false
    // Main actor only; `nonisolated(unsafe)` so `deinit` can unregister them.
    private nonisolated(unsafe) var registration: (any HotKeyRegistration)?
    private var registeredShortcut: TalkShortcut?
    private var registrationToken: UInt64 = 0
    private nonisolated(unsafe) var cancelRegistration: (any HotKeyRegistration)?
    private var cancelToken: UInt64 = 0
    /// Registration was attempted during the current hold; never retried within it.
    private var cancelKeyAttempted = false
    /// True while the shortcut's press owns an unreleased recording. Set by
    /// ``PushToTalkController/bind(to:)``; without it Escape is never taken.
    var cancelKeyOwner: (@MainActor () -> Bool)?

    public init(registrar: any HotKeyRegistrar, store: any TalkShortcutStore) {
        self.registrar = registrar
        self.store = store
        self.shortcut = store.load()
        reconcile(forceRetry: false)
    }

    deinit {
        // A discarded service must not leave a global key registered.
        let registrations = [registration, cancelRegistration].compactMap { $0 }
        guard !registrations.isEmpty else { return }
        nonisolated(unsafe) let pending = registrations
        if Thread.isMainThread {
            MainActor.assumeIsolated { for registration in pending { registration.unregister() } }
        } else {
            Task { @MainActor in for registration in pending { registration.unregister() } }
        }
    }

    /// The chosen shortcut, if any.
    public var currentShortcut: TalkShortcut? { shortcut }

    /// Validates, saves and (if active) registers `newShortcut`; nil unassigns it.
    /// On rejection nothing changes.
    public func setShortcut(_ newShortcut: TalkShortcut?) throws(TalkShortcutRejection) {
        if let rejection = newShortcut?.rejection { throw rejection }
        guard newShortcut != shortcut else {
            reconcile(forceRetry: true)
            return
        }
        store.save(newShortcut)
        shortcut = newShortcut
        reconcile(forceRetry: true)
    }

    /// Sets `newShortcut` unless `other` already uses it, so Swoop's
    /// shortcuts never share a combination. On rejection nothing changes.
    public func setShortcut(_ newShortcut: TalkShortcut?, distinctFrom other: TalkShortcutService) throws(TalkShortcutRejection) {
        if let newShortcut, newShortcut == other.currentShortcut { throw .usedBySwoop }
        try setShortcut(newShortcut)
    }

    /// Starts listening for a shortcut that runs `action` once per press.
    /// Independent of voice and push to talk: it never takes Escape and
    /// ignores key repeats, release and interruption.
    public func activate(onPress action: @escaping @MainActor () -> Void) {
        onEvent = { event in
            if event == .pressed { action() }
        }
        activate()
    }

    /// Starts listening for the shortcut. Also retries once after `.unavailable`.
    public func activate() {
        wantsActive = true
        reconcile(forceRetry: true)
    }

    /// Stops listening. Interrupts a held shortcut.
    public func deactivate() {
        wantsActive = false
        reconcile(forceRetry: false)
    }

    /// Unregisters while a recorder captures a new combination, so pressing
    /// the current shortcut records it instead of triggering it.
    public func beginRecording() {
        isRecording = true
        reconcile(forceRetry: false)
    }

    /// Ends recording; call after ``setShortcut(_:)`` or when the recorder is dismissed.
    public func endRecording() {
        isRecording = false
        reconcile(forceRetry: true)
    }

    private func reconcile(forceRetry: Bool) {
        let desired = (wantsActive && !isRecording) ? shortcut : nil
        if case .active(let registered) = status, registered == desired, registration != nil {
            return
        }
        if case .unavailable(let failed, _) = status, failed == desired, !forceRetry {
            return
        }
        unregister()
        guard let desired else {
            status = shortcut.map { .inactive($0) } ?? .unassigned
            return
        }
        registrationToken &+= 1
        let token = registrationToken
        do {
            registration = try registrar.register(desired) { [weak self] event in
                self?.received(event, token: token)
            }
            registeredShortcut = desired
            status = .active(desired)
        } catch {
            status = .unavailable(desired, error)
        }
    }

    private func unregister() {
        registrationToken &+= 1
        registration?.unregister()
        registration = nil
        registeredShortcut = nil
        if isHeld {
            isHeld = false
            unregisterCancelKey()
            onEvent?(.interrupted)
        }
    }

    private func received(_ event: HotKeyEvent, token: UInt64) {
        guard token == registrationToken else { return }
        switch event {
        case .pressed:
            guard !isHeld else { return }
            isHeld = true
            cancelKeyAttempted = false
            // The bound controller registers Escape during the press, only
            // if it accepted it. Anything the press triggered synchronously
            // (an unregister) has ended the hold by now.
            onEvent?(.pressed)
            updateCancelKey()
        case .released, .interrupted:
            guard isHeld else { return }
            isHeld = false
            unregisterCancelKey()
            onEvent?(event == .released ? .released : .interrupted)
        }
    }

    /// Registers Escape while the held shortcut owns a recording and removes
    /// it otherwise. Attempted at most once per hold.
    func updateCancelKey() {
        let wanted = isHeld && registeredShortcut != nil && (cancelKeyOwner?() ?? false)
        if wanted {
            guard !cancelKeyAttempted else { return }
            cancelKeyAttempted = true
            registerCancelKey()
        } else if cancelRegistration != nil || cancelKeyStatus != .inactive {
            unregisterCancelKey()
        }
    }

    private func registerCancelKey() {
        guard let registeredShortcut else { return }
        let combination = registeredShortcut.cancelCombination
        guard !registeredShortcut.cancelCombinationIsReserved else {
            // Never take Force Quit, even briefly.
            cancelKeyStatus = .unavailable(combination, .alreadyTaken)
            return
        }
        cancelToken &+= 1
        let token = cancelToken
        do {
            cancelRegistration = try registrar.register(combination) { [weak self] event in
                self?.receivedCancelKey(event, token: token)
            }
            cancelKeyStatus = .active(combination)
        } catch {
            cancelKeyStatus = .unavailable(combination, error)
        }
    }

    private func unregisterCancelKey() {
        cancelToken &+= 1
        cancelRegistration?.unregister()
        cancelRegistration = nil
        cancelKeyStatus = .inactive
    }

    private func receivedCancelKey(_ event: HotKeyEvent, token: UInt64) {
        guard token == cancelToken, isHeld, event == .pressed else { return }
        onEvent?(.cancelRequested)
    }
}

extension PushToTalkController {
    /// Routes the talk shortcut's press and release to this controller, and
    /// lets the service take Escape only while the shortcut owns a recording.
    public func bind(to service: TalkShortcutService) {
        service.cancelKeyOwner = { [weak self] in self?.ownsUnreleasedRecording(.shortcut) ?? false }
        recordingDidChange = { [weak service] in service?.updateCancelKey() }
        service.onEvent = { [weak self] event in
            switch event {
            case .pressed: self?.press(.shortcut)
            case .released: self?.release(.shortcut)
            case .interrupted: self?.abandon(.shortcut)
            // Only a recording the shortcut started; never a hold-button press.
            case .cancelRequested: self?.cancel(.user, ownedBy: .shortcut)
            }
        }
    }
}
