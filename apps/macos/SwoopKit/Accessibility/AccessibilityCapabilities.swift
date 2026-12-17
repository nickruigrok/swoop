/// The Accessibility and takeover rows of the capability snapshot.
///
/// Act requires every one of them to be available (the core's
/// `ACT_CAPABILITIES`). Reading them never prompts. Prefer
/// ``AccessibilityService/capabilityReport(geometry:takeover:)``, which
/// measures focus tracking and Secure Event Input instead of assuming them.
public struct AccessibilityCapabilityReport: Sendable, Equatable {
    public var semanticAccess: CapabilityStatus
    public var focusTracking: CapabilityStatus
    public var targetVerification: CapabilityStatus
    public var nativeEffects: CapabilityStatus
    public var takeoverDetection: CapabilityStatus

    /// - Parameters:
    ///   - trusted: `AccessibilityService.isTrusted()`.
    ///   - scopeResolved: A scope exists for the selected window and still verifies.
    ///   - focusTracking: The active application can be read, the target's
    ///     focused window is the selected window and its focused element is
    ///     readable and placed. False makes focus tracking temporarily unavailable.
    ///   - takeover: `TakeoverMonitor.status`.
    public init(trusted: Bool, scopeResolved: Bool, focusTracking: Bool, takeover: InputObservationStatus) {
        semanticAccess = trusted ? .available : .permissionRequired
        let scoped: CapabilityStatus = trusted ? (scopeResolved ? .available : .temporarilyUnavailable) : .permissionRequired
        self.focusTracking = scoped == .available && !focusTracking ? .temporarilyUnavailable : scoped
        targetVerification = scoped
        nativeEffects = scoped
        takeoverDetection = switch takeover {
        case .available: .available
        case .permissionRequired: .permissionRequired
        case .unsupported: .unsupported
        case .temporarilyUnavailable: .temporarilyUnavailable
        }
    }

    /// Assumes focus tracking works whenever a scope is resolved.
    @available(*, deprecated, message: "Use AccessibilityService.capabilityReport(geometry:takeover:) or pass focusTracking")
    public init(trusted: Bool, scopeResolved: Bool, takeover: InputObservationStatus) {
        self.init(trusted: trusted, scopeResolved: scopeResolved, focusTracking: true, takeover: takeover)
    }

    public func apply(to snapshot: inout CapabilitySnapshot) {
        snapshot[.semanticAccess] = semanticAccess
        snapshot[.focusTracking] = focusTracking
        snapshot[.targetVerification] = targetVerification
        snapshot[.nativeEffects] = nativeEffects
        snapshot[.takeoverDetection] = takeoverDetection
    }
}
