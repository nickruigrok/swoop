import CoreGraphics
import Foundation
import os

/// Global input observation through a listen-only Core Graphics event tap
/// on a dedicated thread, so takeover never waits for the main thread, the
/// Accessibility worker or the network.
///
/// * Listen-only: events are never modified, delayed or swallowed, and the
///   tap cannot post anything.
/// * Requires Input Monitoring. ``status()`` reads it with
///   `CGPreflightListenEventAccess()` and never prompts; requesting access is
///   the Settings UI's job (`CGRequestListenEventAccess()`, on user action).
/// * Attached at the annotated session tap (`.cgAnnotatedSessionEventTap`),
///   after the window server has routed each event, so
///   `kCGEventTargetUnixProcessID` names the receiving process (clicks on
///   Swoop's panel classify as the panel). At the plain session tap that field
///   is 0 for many events and every one of them would count as unknown.
///   Events whose target is still 0 remain unknown and fail closed.
/// * Reports no key codes, characters or pointer positions. A key event's
///   code and modifier flags are read on the observer's thread only to tell a
///   modifier release from a press, detect a double Escape, and ask the
///   optional ``KeyFilter`` about a key-down. Only decisions travel on. Each event
///   carries its own timestamp (converted to uptime nanoseconds) so takeover
///   latency is measured from the event, not from when the tap saw it.
/// * If macOS disables the tap (timeout or user input), reliability is lost
///   and the tap is not silently re-enabled: the owner must start a new monitor.
/// * Refuses to start inside unit tests unless `SWOOP_ALLOW_LIVE_INPUT=1` is
///   set for a separate permission-based integration run.
public final class EventTapInputSource: InputEventSource {
    /// Asked on the observer's thread about each key-down (code and
    /// Command, Option, Control, Shift), and about Fn going down or being let
    /// go (code ``fnKeyCode``). For a key-down its answer becomes
    /// ``RawInputEvent/matchesKeyFilter``; for Fn it says whether Fn belongs
    /// to the talk shortcut (see ``keyFacts(_:keyCode:flags:filter:)``).
    /// It must not keep or log what it is given.
    public typealias KeyFilter = @Sendable (_ keyCode: UInt16, _ modifiers: TalkShortcut.Modifiers) -> Bool

    private let liveInputAllowed: Bool
    private let keyFilter: KeyFilter?
    private let onDoubleEscape: (@Sendable () -> Void)?
    private let runner = OSAllocatedUnfairLock<EventTapRunner?>(uncheckedState: nil)

    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                onDoubleEscape: (@Sendable () -> Void)? = nil, keyFilter: KeyFilter? = nil) {
        liveInputAllowed = !Self.isUnitTestProcess(environment: environment) || environment["SWOOP_ALLOW_LIVE_INPUT"] == "1"
        self.keyFilter = keyFilter
        self.onDoubleEscape = onDoubleEscape
    }

    deinit { stop() }

    public func status() -> InputObservationStatus {
        guard liveInputAllowed else { return .temporarilyUnavailable }
        return CGPreflightListenEventAccess() ? .available : .permissionRequired
    }

    public func start(_ handlers: InputEventHandlers) -> Bool {
        guard status() == .available else { return false }
        stop()
        let tap = EventTapRunner(handlers: handlers, keyFilter: keyFilter, onDoubleEscape: onDoubleEscape)
        guard tap.start() else { return false }
        runner.withLockUnchecked { $0 = tap }
        return true
    }

    public func stop() {
        let tap = runner.withLockUnchecked { current -> EventTapRunner? in
            defer { current = nil }
            return current
        }
        tap?.stop()
    }

    /// Where the tap is attached: after target annotation. See the type documentation.
    static let tapLocation: CGEventTapLocation = .cgAnnotatedSessionEventTap

    /// The Fn (Globe) key's virtual key code.
    public static let fnKeyCode: UInt16 = 0x3F

    /// Whether a keyboard event ends a press, and whether ``KeyFilter``
    /// accepts it (key-downs only). A `flagsChanged` event is a release when
    /// its own modifier key is no longer down; Caps Lock, an unknown key and
    /// an event without device flags count as presses (they fail closed).
    ///
    /// `isModifierPress` is a yes or no only: Command, Shift, Option or
    /// Control going down. It never changes takeover, which treats it like any
    /// other press; hands-free uses it to wait for the key that follows (see
    /// ``DispatchGate/State/typingRevision``). Caps Lock and unknown keys are
    /// not modifier presses.
    ///
    /// Fn is a modifier only when the filter says it belongs to the talk
    /// shortcut (a function key, typed with Fn held on many keyboards): its
    /// press is then a modifier press and its release a release. Otherwise
    /// Fn, pressed or let go, is an ordinary key.
    static func keyFacts(_ type: CGEventType, keyCode: Int64, flags: CGEventFlags, filter: KeyFilter?)
        -> (isRelease: Bool, matchesKeyFilter: Bool, isModifierPress: Bool) {
        switch type {
        case .keyUp:
            return (true, false, false)
        case .keyDown:
            guard let filter else { return (false, false, false) }
            return (false, filter(UInt16(truncatingIfNeeded: keyCode), modifiers(flags)), false)
        case .flagsChanged where keyCode == Int64(fnKeyCode):
            guard let filter, filter(fnKeyCode, modifiers(flags)) else { return (false, false, false) }
            let pressed = flags.contains(.maskSecondaryFn)
            return (!pressed, false, pressed)
        case .flagsChanged:
            guard let (side, other, any) = modifierMasks[keyCode] else { return (false, false, false) }
            let raw = flags.rawValue
            // Released: this key's device bit is clear, and either no key of
            // its kind is down or the other side's key still is.
            let released = raw & side == 0 && (!flags.contains(any) || raw & other != 0)
            return (released, false, !released)
        default:
            return (false, false, false)
        }
    }

    static func modifiers(_ flags: CGEventFlags) -> TalkShortcut.Modifiers {
        var modifiers: TalkShortcut.Modifiers = []
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        return modifiers
    }

    /// Modifier key code -> (its device-dependent bit, the other side's bit, the device-independent flag).
    private static let modifierMasks: [Int64: (UInt64, UInt64, CGEventFlags)] = [
        0x37: (0x08, 0x10, .maskCommand), 0x36: (0x10, 0x08, .maskCommand),
        0x38: (0x02, 0x04, .maskShift), 0x3C: (0x04, 0x02, .maskShift),
        0x3A: (0x20, 0x40, .maskAlternate), 0x3D: (0x40, 0x20, .maskAlternate),
        0x3B: (0x01, 0x2000, .maskControl), 0x3E: (0x2000, 0x01, .maskControl),
    ]

    static func isUnitTestProcess(environment: [String: String]) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil {
            return true
        }
        if NSClassFromString("XCTestCase") != nil { return true }
        let name = ProcessInfo.processInfo.processName.lowercased()
        return name.contains("xctest") || name.contains("swiftpm-testing-helper")
    }
}

/// One tap and its thread. Lives until its thread exits.
private final class EventTapRunner: @unchecked Sendable {
    private struct Shared {
        var stopped = false
        var lostReported = false
        var port: CFMachPort?
        var runLoop: CFRunLoop?
    }

    private let handlers: InputEventHandlers
    private let keyFilter: EventTapInputSource.KeyFilter?
    private let onDoubleEscape: (@Sendable () -> Void)?
    // Accessed only by the event tap thread, scoped to this monitor start.
    private var stopGesture = DoubleEscapeGesture()
    // CF objects are only stored and read under this lock.
    private let shared = OSAllocatedUnfairLock<Shared>(uncheckedState: Shared())

    init(handlers: InputEventHandlers, keyFilter: EventTapInputSource.KeyFilter?, onDoubleEscape: (@Sendable () -> Void)?) {
        self.handlers = handlers
        self.keyFilter = keyFilter
        self.onDoubleEscape = onDoubleEscape
    }

    private static let eventMask: CGEventMask = {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
    }()

    func start() -> Bool {
        let ready = DispatchSemaphore(value: 0)
        let started = OSAllocatedUnfairLock(initialState: false)
        let thread = Thread { [self] in
            run(onReady: { ok in
                started.withLock { $0 = ok }
                ready.signal()
            })
        }
        thread.name = "Swoop input observation"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + .seconds(1)) == .success, started.withLock({ $0 }) else {
            stop()
            return false
        }
        return true
    }

    func stop() {
        let (port, runLoop) = shared.withLockUnchecked { state -> (CFMachPort?, CFRunLoop?) in
            state.stopped = true
            return (state.port, state.runLoop)
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let runLoop { CFRunLoopStop(runLoop) }
    }

    private func run(onReady: (Bool) -> Void) {
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: EventTapInputSource.tapLocation, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: Self.eventMask, callback: eventTapCallback, userInfo: info),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            onReady(false)
            return
        }
        let runLoop = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        let proceed = shared.withLockUnchecked { state -> Bool in
            state.port = port
            state.runLoop = runLoop
            return !state.stopped
        }
        let enabled = proceed && CGEvent.tapIsEnabled(tap: port)
        onReady(enabled)
        if enabled {
            // Stop() stops the run loop; the timeout only bounds a stop that
            // raced with entering it. Events wake the loop, nothing polls.
            while !shared.withLockUnchecked({ $0.stopped }) {
                CFRunLoopRunInMode(.defaultMode, 30, false)
            }
        }
        CGEvent.tapEnable(tap: port, enable: false)
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        CFMachPortInvalidate(port)
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let report = shared.withLockUnchecked { state -> Bool in
                defer { state.lostReported = true }
                return !state.stopped && !state.lostReported
            }
            if report { handlers.reliabilityLost() }
            return
        }
        guard !shared.withLockUnchecked({ $0.stopped }), let (kind, pointerRelease) = Self.kind(of: type) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let key = kind == .key
            ? EventTapInputSource.keyFacts(type, keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags, filter: keyFilter)
            : (isRelease: pointerRelease, matchesKeyFilter: false, isModifierPress: false)
        if let onDoubleEscape, type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let escape = event.getIntegerValueField(.keyboardEventKeycode) == 53
                && event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]).isEmpty
            if stopGesture.press(isEscape: escape, at: now) { onDoubleEscape() }
        }
        handlers.event(RawInputEvent(
            kind: kind,
            isRelease: key.isRelease,
            targetProcessID: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID)),
            sourceProcessID: pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
            isFromHIDSystem: event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue),
            uptimeNanoseconds: now,
            eventUptimeNanoseconds: EventTimestamp.uptimeNanoseconds(event.timestamp, now: now),
            matchesKeyFilter: key.matchesKeyFilter,
            isModifierPress: key.isModifierPress
        ))
    }

    private static func kind(of type: CGEventType) -> (ObservedInputKind, Bool)? {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: (.pointerMove, false)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: (.pointerButton, false)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: (.pointerButton, true)
        case .scrollWheel: (.scroll, false)
        case .keyDown, .flagsChanged: (.key, false)
        case .keyUp: (.key, true)
        default: nil
        }
    }
}

/// Converts a `CGEventTimestamp` to `DispatchTime` uptime nanoseconds.
///
/// The timestamp is documented as nanoseconds since startup but is observed
/// to be in `mach_absolute_time` ticks on some systems. Both readings are
/// tried and the one closest to `now` without lying in the future wins. On
/// Intel (1:1 timebase) they coincide. Unverified on real hardware.
enum EventTimestamp {
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom != 0 else { return (1, 1) }
        return (UInt64(info.numer), UInt64(info.denom))
    }()

    static func uptimeNanoseconds(_ timestamp: UInt64, now: UInt64, timebase: (numer: UInt64, denom: UInt64) = timebase) -> UInt64? {
        guard timestamp > 0, timebase.denom > 0 else { return nil }
        var candidates = [timestamp]
        let product = timestamp.multipliedReportingOverflow(by: timebase.numer)
        if !product.overflow { candidates.append(product.partialValue / timebase.denom) }
        return candidates.filter { $0 <= now }.max()
    }
}

private func eventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo {
        Unmanaged<EventTapRunner>.fromOpaque(userInfo).takeUnretainedValue().handle(type, event)
    }
    return Unmanaged.passUnretained(event)
}

/// Two consecutive, unmodified presses. Retain only the first press time.
struct DoubleEscapeGesture {
    private var firstPress: UInt64?

    mutating func press(isEscape: Bool, at now: UInt64) -> Bool {
        guard isEscape else {
            firstPress = nil
            return false
        }
        if let firstPress, now >= firstPress, now - firstPress <= 500_000_000 {
            self.firstPress = nil
            return true
        }
        firstPress = now
        return false
    }
}
