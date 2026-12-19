import AppKit

/// A user-chosen key combination held to talk. Unassigned until the user picks one.
///
/// Stored by virtual key code, so it does not depend on the keyboard layout.
public struct TalkShortcut: Codable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let control = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let shift = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
    }

    /// macOS virtual key code (`kVK_*`).
    public let keyCode: UInt16
    public let modifiers: Modifiers

    public init(keyCode: UInt16, modifiers: Modifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Builds a shortcut from a key-down in a shortcut recorder
    /// (`event.keyCode`, `event.modifierFlags`). Caps Lock and Fn are ignored.
    public init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        var modifiers: Modifiers = []
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        self.init(keyCode: keyCode, modifiers: modifiers)
    }

    /// Why this combination cannot be the talk shortcut, or nil if it can.
    ///
    /// Rules: not a bare modifier and not Escape (Escape cancels a draft).
    /// Function keys F1–F20 work with any modifiers. Any other key needs at
    /// least two of Control, Option and Command, so it cannot take over app
    /// shortcuts such as ⌘C or text editing keys such as ⌃A, and cannot be
    /// Option or Option-Shift alone (typed characters, which macOS 15 refuses
    /// to register). Well-known system shortcuts are refused.
    public var rejection: TalkShortcutRejection? {
        if Key.modifierKeys.contains(keyCode) { return .modifierOnly }
        if keyCode == Key.escape { return .escapeReserved }
        if Key.functionKeys[keyCode] == nil {
            let primary = modifiers.intersection([.control, .option, .command])
            if primary.rawValue.nonzeroBitCount < 2 { return .needsTwoModifiers }
        }
        if Self.systemReserved.contains(self) { return .reservedBySystem }
        return nil
    }

    public var isValid: Bool { rejection == nil }

    /// F1–F20, which many keyboards type only while Fn is held.
    public var isFunctionKey: Bool { Key.functionKeys[keyCode] != nil }

    /// Escape with this shortcut's modifiers: the combination that cancels a
    /// recording while this shortcut is held (see ``TalkShortcutService``).
    /// While the shortcut is held its modifiers are down, so this is what
    /// Escape produces then. Bare Escape is only taken while a modifier-free
    /// function-key shortcut is held.
    public var cancelCombination: TalkShortcut {
        TalkShortcut(keyCode: Key.escape, modifiers: modifiers)
    }

    /// True when ``cancelCombination`` belongs to macOS (⌥⌘Escape opens
    /// Force Quit, ⌥⇧⌘Escape force quits the front app). The service never
    /// registers it and reports the cancel key as unavailable instead.
    public var cancelCombinationIsReserved: Bool {
        Self.reservedCancelCombinations.contains(cancelCombination)
    }

    /// Escape combinations macOS uses (Force Quit).
    static let reservedCancelCombinations: Set<TalkShortcut> = [
        TalkShortcut(keyCode: Key.escape, modifiers: [.option, .command]),
        TalkShortcut(keyCode: Key.escape, modifiers: [.option, .shift, .command]),
    ]

    /// For example "⌃⌥Space" or "F13".
    public var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + keyName
    }

    /// Readable key name, for VoiceOver as well as display. Letters and
    /// punctuation use the US layout's labels.
    public var keyName: String {
        if let name = Key.functionKeys[keyCode] { return name }
        if let name = Key.names[keyCode] { return name }
        return "Key \(keyCode)"
    }

    /// Accessible description, for example "Control Option Space".
    public var accessibilityLabel: String {
        var words: [String] = []
        if modifiers.contains(.control) { words.append("Control") }
        if modifiers.contains(.option) { words.append("Option") }
        if modifiers.contains(.shift) { words.append("Shift") }
        if modifiers.contains(.command) { words.append("Command") }
        words.append(keyName)
        return words.joined(separator: " ")
    }

    /// Combinations macOS reserves by default that also pass the modifier rule.
    static let systemReserved: Set<TalkShortcut> = [
        TalkShortcut(keyCode: Key.space, modifiers: [.option, .command]),          // Finder search
        TalkShortcut(keyCode: Key.space, modifiers: [.control, .command]),         // Character viewer
        TalkShortcut(keyCode: Key.space, modifiers: [.control, .option]),          // Next input source (some layouts)
        TalkShortcut(keyCode: Key.q, modifiers: [.control, .command]),             // Lock screen
        TalkShortcut(keyCode: Key.f, modifiers: [.control, .command]),             // Full screen
        TalkShortcut(keyCode: Key.d, modifiers: [.option, .command]),              // Dock hiding
        TalkShortcut(keyCode: Key.d, modifiers: [.control, .command]),             // Look up
        TalkShortcut(keyCode: Key.h, modifiers: [.option, .command]),              // Hide others
        TalkShortcut(keyCode: Key.m, modifiers: [.option, .command]),              // Minimize all
        TalkShortcut(keyCode: Key.w, modifiers: [.option, .command]),              // Close all
        TalkShortcut(keyCode: Key.three, modifiers: [.control, .shift, .command]), // Screenshot to clipboard
        TalkShortcut(keyCode: Key.four, modifiers: [.control, .shift, .command]),  // Selection to clipboard
    ]

    /// Virtual key codes from `Carbon.HIToolbox` `Events.h` (checked by tests).
    enum Key {
        static let a: UInt16 = 0x00, s: UInt16 = 0x01, d: UInt16 = 0x02, f: UInt16 = 0x03
        static let h: UInt16 = 0x04, m: UInt16 = 0x2E, q: UInt16 = 0x0C, w: UInt16 = 0x0D
        static let three: UInt16 = 0x14, four: UInt16 = 0x15
        static let space: UInt16 = 0x31
        static let escape: UInt16 = 0x35
        static let f13: UInt16 = 0x69

        static let modifierKeys: Set<UInt16> = [0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F]

        static let functionKeys: [UInt16: String] = [
            0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
            0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12",
            0x69: "F13", 0x6B: "F14", 0x71: "F15", 0x6A: "F16", 0x40: "F17", 0x4F: "F18",
            0x50: "F19", 0x5A: "F20",
        ]

        static let names: [UInt16: String] = [
            0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F", 0x05: "G",
            0x04: "H", 0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L", 0x2E: "M", 0x2D: "N",
            0x1F: "O", 0x23: "P", 0x0C: "Q", 0x0F: "R", 0x01: "S", 0x11: "T", 0x20: "U",
            0x09: "V", 0x0D: "W", 0x07: "X", 0x10: "Y", 0x06: "Z",
            0x1D: "0", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5", 0x16: "6",
            0x1A: "7", 0x1C: "8", 0x19: "9",
            0x18: "=", 0x1B: "-", 0x1E: "]", 0x21: "[", 0x27: "'", 0x29: ";", 0x2A: "\\",
            0x2B: ",", 0x2C: "/", 0x2F: ".", 0x32: "`",
            0x31: "Space", 0x35: "Escape", 0x24: "Return", 0x30: "Tab", 0x33: "Delete", 0x75: "Forward Delete",
            0x73: "Home", 0x77: "End", 0x74: "Page Up", 0x79: "Page Down", 0x72: "Help",
            0x7B: "Left Arrow", 0x7C: "Right Arrow", 0x7D: "Down Arrow", 0x7E: "Up Arrow",
        ]
    }
}

/// Why a combination was refused as the talk shortcut. Shown to the user;
/// the previous shortcut stays in effect.
public enum TalkShortcutRejection: Error, Sendable, Equatable, Hashable {
    /// Only a modifier key was pressed.
    case modifierOnly
    /// Escape cancels a draft.
    case escapeReserved
    /// Needs two of Control, Option and Command, or a function key.
    case needsTwoModifiers
    /// macOS uses this combination.
    case reservedBySystem
    /// Another Swoop shortcut already uses this combination.
    case usedBySwoop

    public var message: String {
        switch self {
        case .modifierOnly: "Add a key to the modifiers."
        case .escapeReserved: "Escape cancels a request. Choose another key."
        case .needsTwoModifiers: "Use two of Control, Option and Command with a key, or a function key."
        case .reservedBySystem: "macOS uses this shortcut. Choose another."
        case .usedBySwoop: "Swoop already uses this shortcut. Choose another."
        }
    }
}
