import Carbon.HIToolbox

/// Global shortcuts through Carbon `RegisterEventHotKey`.
///
/// Reports key-down and key-up without Accessibility or Input Monitoring
/// access, and without observing any other keystrokes. Events arrive on the
/// main thread through the application event target. Only Swoop's own
/// registrations are handled; everything else passes through untouched.
@MainActor
public final class CarbonHotKeyRegistrar: HotKeyRegistrar {
    /// One process-wide handler, so the Carbon callback's context never dangles.
    public static let shared = CarbonHotKeyRegistrar()

    nonisolated static let signature: OSType = 0x5357_5054 // "SWPT"

    private var handlerRef: EventHandlerRef?
    private var handlers: [UInt32: @MainActor (HotKeyEvent) -> Void] = [:]
    private var nextID: UInt32 = 0

    private init() {}

    public func register(
        _ shortcut: TalkShortcut,
        handler: @escaping @MainActor (HotKeyEvent) -> Void
    ) throws(HotKeyRegistrationError) -> any HotKeyRegistration {
        try installHandlerIfNeeded()
        nextID &+= 1
        let id = nextID
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            Self.carbonModifiers(shortcut.modifiers),
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(),
            0,
            &reference
        )
        if status == OSStatus(eventHotKeyExistsErr) { throw .alreadyTaken }
        guard status == noErr, let reference else { throw .failed(status) }
        handlers[id] = handler
        return Registration(owner: self, id: id, reference: reference)
    }

    nonisolated static func carbonModifiers(_ modifiers: TalkShortcut.Modifiers) -> UInt32 {
        var flags: UInt32 = 0
        if modifiers.contains(.command) { flags |= UInt32(cmdKey) }
        if modifiers.contains(.option) { flags |= UInt32(optionKey) }
        if modifiers.contains(.control) { flags |= UInt32(controlKey) }
        if modifiers.contains(.shift) { flags |= UInt32(shiftKey) }
        return flags
    }

    private func installHandlerIfNeeded() throws(HotKeyRegistrationError) {
        guard handlerRef == nil else { return }
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        var reference: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            swoopHotKeyHandler,
            types.count,
            &types,
            Unmanaged.passUnretained(self).toOpaque(),
            &reference
        )
        guard status == noErr, let reference else { throw .failed(status) }
        handlerRef = reference
    }

    fileprivate func dispatch(id: UInt32, kind: UInt32) -> OSStatus {
        guard let handler = handlers[id] else { return OSStatus(eventNotHandledErr) }
        switch Int(kind) {
        case kEventHotKeyPressed: handler(.pressed)
        case kEventHotKeyReleased: handler(.released)
        default: return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    fileprivate func remove(id: UInt32, reference: EventHotKeyRef) {
        guard handlers.removeValue(forKey: id) != nil else { return }
        UnregisterEventHotKey(reference)
    }

    private final class Registration: HotKeyRegistration {
        private weak var owner: CarbonHotKeyRegistrar?
        private let id: UInt32
        private var reference: EventHotKeyRef?

        init(owner: CarbonHotKeyRegistrar, id: UInt32, reference: EventHotKeyRef) {
            self.owner = owner
            self.id = id
            self.reference = reference
        }

        func unregister() {
            guard let reference else { return }
            self.reference = nil
            owner?.remove(id: id, reference: reference)
        }
    }
}

/// Carbon callback. The application event target runs on the main thread.
private func swoopHotKeyHandler(
    _ next: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == CarbonHotKeyRegistrar.signature else {
        return OSStatus(eventNotHandledErr)
    }
    let kind = GetEventKind(event)
    let id = hotKeyID.id
    let registrar = Unmanaged<CarbonHotKeyRegistrar>.fromOpaque(userData).takeUnretainedValue()
    return MainActor.assumeIsolated { registrar.dispatch(id: id, kind: kind) }
}
