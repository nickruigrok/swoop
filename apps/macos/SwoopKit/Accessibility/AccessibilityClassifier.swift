import CoreGraphics

/// Pure rules that turn raw Accessibility facts into the adapter's model.
/// No Accessibility calls, so every rule is unit-tested directly.
enum AccessibilityClassifier {
    /// Maps an AX role and subrole. `secure` is true for any secure text field,
    /// whatever role it reports. A tab button and a switch are told apart from
    /// a radio button and a check box by their subrole only.
    static func role(axRole: String?, subrole: String?) -> (role: AccessibilityRole, secure: Bool) {
        let secure = subrole == AXName.secureTextFieldSubrole || axRole == AXName.secureTextFieldSubrole
        switch axRole {
        case "AXButton": return (.button, secure)
        // Confirmed as a menu button only if it also exposes AXShowMenu.
        case "AXPopUpButton", "AXMenuButton": return (.menuButton, secure)
        case "AXTextField", AXName.secureTextFieldSubrole:
            if secure { return (.textField, true) }
            return (subrole == AXName.searchFieldSubrole ? .searchField : .textField, false)
        case "AXTextArea": return (.textArea, secure)
        case "AXScrollArea": return (.scrollArea, secure)
        case AXName.checkBoxRole: return (subrole == AXName.switchSubrole ? .toggleSwitch : .checkBox, secure)
        case AXName.switchRole: return (.toggleSwitch, secure)
        case AXName.radioButtonRole: return (subrole == AXName.tabButtonSubrole ? .tab : .radioButton, secure)
        case AXName.tabRole: return (.tab, secure)
        case AXName.linkRole: return (.link, secure)
        default: return (.other, secure)
        }
    }

    /// Characters never accepted in a label or inserted literal: controls,
    /// line breaks and bidi overrides (same set as the core's grammar).
    static func isDisallowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029: return true
        case 0x202A...0x202E, 0x2066...0x2069: return true
        default: return scalar.properties.generalCategory == .control
        }
    }

    /// The first non-empty candidate, or nil when it is too long or contains
    /// disallowed characters. Never falls through to a later candidate after
    /// rejecting one, so an invalid title cannot be masked by a description.
    static func label(from candidates: [String?], maximumBytes: Int) -> String? {
        guard let first = candidates.lazy.compactMap({ $0 }).first(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        guard first.utf8.count <= maximumBytes, !first.unicodeScalars.contains(where: isDisallowed) else { return nil }
        return first
    }

    /// Why a literal cannot be inserted, checked again at the effect boundary.
    enum LiteralProblem: Equatable { case empty, tooLong, disallowedCharacter }

    static let maximumLiteralBytes = 4096

    static func literalProblem(_ text: String) -> LiteralProblem? {
        if text.allSatisfy(\.isWhitespace) { return .empty }
        if text.utf8.count > maximumLiteralBytes { return .tooLong }
        if text.unicodeScalars.contains(where: isDisallowed) { return .disallowedCharacter }
        return nil
    }

    /// Converts an AX text range (UTF-16 units) to UTF-8 bytes of `value`.
    /// Nil for a range outside the value or splitting a Unicode scalar.
    static func utf8Selection(in value: String, location: Int, length: Int) -> AccessibilityTextSelection? {
        let utf16 = value.utf16
        guard location >= 0, length >= 0, location <= utf16.count, length <= utf16.count - location else { return nil }
        let start = utf16.index(utf16.startIndex, offsetBy: location)
        let end = utf16.index(start, offsetBy: length)
        guard start.samePosition(in: value.unicodeScalars) != nil, end.samePosition(in: value.unicodeScalars) != nil else { return nil }
        let startByte = value.utf8.distance(from: value.utf8.startIndex, to: start)
        let lengthBytes = value.utf8.distance(from: start, to: end)
        guard let s = UInt32(exactly: startByte), let l = UInt32(exactly: lengthBytes) else { return nil }
        return AccessibilityTextSelection(start: s, length: l)
    }

    /// Largest accepted absolute coordinate or dimension in window points (the core's `MAX_POINTS`).
    static let maximumPoints: CGFloat = 1_000_000

    /// Window-local bounds from a global AX position and size, or nil when
    /// they are non-finite, negative or out of range.
    static func windowLocalBounds(position: CGPoint, size: CGSize, windowOrigin: CGPoint) -> CGRect? {
        let rect = CGRect(x: position.x - windowOrigin.x, y: position.y - windowOrigin.y, width: size.width, height: size.height)
        let values = [rect.origin.x, rect.origin.y, rect.width, rect.height]
        guard values.allSatisfy({ $0.isFinite && abs($0) <= maximumPoints }), size.width >= 0, size.height >= 0 else { return nil }
        return rect
    }

    /// Visible when it has area inside the window's own rectangle.
    static func isVisible(bounds: CGRect, windowSize: CGSize, hidden: Bool) -> Bool {
        guard !hidden, bounds.width > 0, bounds.height > 0 else { return false }
        let overlap = bounds.intersection(CGRect(origin: .zero, size: windowSize))
        return !overlap.isNull && overlap.width > 0 && overlap.height > 0
    }

    /// Whether two frames agree within `tolerance` points on every edge.
    static func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}
