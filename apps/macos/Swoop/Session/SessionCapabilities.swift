import CoreGraphics
import SwoopKit

/// The capability rows the app layer owns, read without prompting.
///
/// ``CommandSession`` owns the Accessibility and takeover rows (trust, scope
/// and ``TakeoverMonitor`` status) and merges them in. Only `.available`
/// enables anything; everything else is reported to the engine unchanged so
/// it can explain the missing capability.
struct SessionCapabilityInputs: Equatable, Sendable {
    /// The user confirmed this window in the picker.
    var targetSelected = true
    /// Screen Recording, from `CGPreflightScreenCaptureAccess()` (never prompts).
    var screenRecordingGranted = false
    /// A payload image source is wired. Without one, visual help is unsupported.
    var imageSourceAvailable = false
    /// The window is on screen, so a highlight can be positioned over it.
    var targetOnScreen = true
    var voice: VoiceCapability = .temporarilyUnavailable(.captureDisabled)
    var shortcut: TalkShortcutStatus = .unassigned
    /// Secure per-user storage for provider credentials (Keychain).
    var credentialStorageAvailable = true

    var snapshot: CapabilitySnapshot {
        var rows = CapabilitySnapshot()
        rows[.targetSelection] = targetSelected ? .available : .temporarilyUnavailable
        rows[.visualCapture] = !imageSourceAvailable ? .unsupported : (screenRecordingGranted ? .available : .permissionRequired)
        rows[.overlayPositioning] = targetOnScreen ? .available : .temporarilyUnavailable
        rows[.localTranscription] = Self.status(voice)
        rows[.talkShortcut] = Self.status(shortcut)
        rows[.credentialStorage] = credentialStorageAvailable ? .available : .unsupported
        return rows
    }

    static func status(_ voice: VoiceCapability) -> CapabilityStatus {
        switch voice {
        case .available: .available
        case .permissionRequired: .permissionRequired
        case .denied: .denied
        case .unsupported: .unsupported
        case .temporarilyUnavailable: .temporarilyUnavailable
        }
    }

    static func status(_ shortcut: TalkShortcutStatus) -> CapabilityStatus {
        switch shortcut {
        case .active: .available
        case .unassigned: .unsupported
        case .inactive, .unavailable: .temporarilyUnavailable
        }
    }
}

/// Why Act is unavailable, derived from the same report ``CommandSession``
/// gives the engine. The engine stays the authority: this only decides
/// whether the panel offers Act at all.
enum ActAvailability: Equatable, Sendable {
    case available
    case missing(Capability, CapabilityStatus)

    /// The capabilities the core requires for Act (its `ACT_CAPABILITIES`), in
    /// the order the panel explains them.
    static let required: [Capability] = [
        .targetSelection, .semanticAccess, .focusTracking, .targetVerification, .nativeEffects, .takeoverDetection,
    ]

    /// - Parameters:
    ///   - report: The Accessibility rows the command session measured, or
    ///     nil before the first measurement (everything unavailable).
    ///   - takeover: The monitor's live status. Like the session, a lost
    ///     observer is never masked by an older measurement.
    init(app: CapabilitySnapshot, report: AccessibilityCapabilityReport?, takeover: InputObservationStatus) {
        var rows = app
        var report = report
            ?? AccessibilityCapabilityReport(trusted: false, scopeResolved: false, focusTracking: false, takeover: .unsupported)
        if report.takeoverDetection == .available {
            report.takeoverDetection = switch takeover {
            case .available: .available
            case .permissionRequired: .permissionRequired
            case .unsupported: .unsupported
            case .temporarilyUnavailable: .temporarilyUnavailable
            }
        }
        report.apply(to: &rows)
        for capability in Self.required where rows[capability] != .available {
            self = .missing(capability, rows[capability])
            return
        }
        self = .available
    }

    var isAvailable: Bool { self == .available }

    var missingCapability: Capability? {
        if case .missing(let capability, _) = self { return capability }
        return nil
    }

    /// One sentence for the panel. Never prompts; the panel offers the
    /// explicit permission button next to it.
    var explanation: String {
        switch self {
        case .available:
            "Act can focus, scroll and open menus in this window. Typing always asks first."
        case .missing(.semanticAccess, _), .missing(.focusTracking, .permissionRequired),
             .missing(.targetVerification, .permissionRequired), .missing(.nativeEffects, .permissionRequired):
            "Act needs Accessibility access so Swoop can read and verify this window. Guide works without acting."
        case .missing(.focusTracking, _), .missing(.targetVerification, _), .missing(.nativeEffects, _):
            "Act is off because Swoop couldn't isolate this window with Accessibility. Guide still works."
        case .missing(.takeoverDetection, .permissionRequired), .missing(.takeoverDetection, .denied):
            "Act needs Input Monitoring so you can always take over by moving the mouse or typing. Swoop never records what you type."
        case .missing(.takeoverDetection, _):
            "Act is off because Swoop can't watch for your takeover right now. Quit and reopen Swoop after allowing Input Monitoring."
        case .missing(.targetSelection, _):
            "Choose a window first."
        case .missing(let capability, _):
            CommandReason.missingCapability.message(capability: capability)
        }
    }
}
