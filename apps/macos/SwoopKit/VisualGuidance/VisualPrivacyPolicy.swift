import CoreGraphics

/// Fresh window-server facts about the selected window.
public struct VisualWindowIdentity: Sendable, Equatable {
    public var windowNumber: CGWindowID
    public var processID: pid_t
    /// Bundle identifier of the owning application, nil when unknown.
    public var bundleIdentifier: String?
    /// Core Graphics global points.
    public var frame: CGRect
    public var layer: Int
    public var isOnScreen: Bool

    public init(windowNumber: CGWindowID, processID: pid_t, bundleIdentifier: String?, frame: CGRect, layer: Int = 0, isOnScreen: Bool = true) {
        self.windowNumber = windowNumber
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.frame = frame
        self.layer = layer
        self.isOnScreen = isOnScreen
    }
}

/// Fail-closed rules deciding whether pixels of a window may become an image.
/// Pure, so every rule is unit-tested without capture.
public struct VisualPrivacyPolicy: Sendable, Equatable {
    /// Password managers and system authentication UI. A starting list, not a
    /// guarantee: unknown password managers must be added as user exclusions.
    public static let defaultExcludedBundleIdentifiers: Set<String> = [
        // System authentication, credentials and lock screen
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.SecurityAgent",
        "com.apple.loginwindow",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.CoreAuthUI",
        "com.apple.ScreenSaver.Engine",
        // Password managers
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc",
        "com.keepersecurity.passwordmanager",
        "in.sinew.Enpass-Desktop",
        "me.proton.pass.electron",
    ]

    /// Compared case-insensitively.
    public var excludedBundleIdentifiers: Set<String>
    /// Points added around each secure field before checking overlap with the crop.
    public var secureFieldMargin: CGFloat

    /// There is deliberately no option to proceed without, or with incomplete,
    /// Accessibility evidence: both withhold the image.
    public init(userExcludedBundleIdentifiers: Set<String> = [], secureFieldMargin: CGFloat = 8) {
        excludedBundleIdentifiers = Self.defaultExcludedBundleIdentifiers.union(userExcludedBundleIdentifiers)
        self.secureFieldMargin = secureFieldMargin
    }

    /// The window still is the selected one, at the session's geometry, and is
    /// an application Swoop may show to a provider.
    func check(identity: VisualWindowIdentity?, target: VisualTarget, ownProcessID: pid_t, tolerance: CGFloat) throws(VisualGuidanceFailure) {
        guard target.processID != ownProcessID else { throw .ownProcess }
        guard let identity else { throw .targetGone }
        guard identity.windowNumber == target.windowNumber, identity.processID == target.processID else { throw .targetChanged }
        guard identity.processID != ownProcessID else { throw .ownProcess }
        guard identity.layer == 0, identity.isOnScreen else { throw .ineligibleWindow }
        guard AccessibilityClassifier.framesMatch(identity.frame, target.frame, tolerance: tolerance) else { throw .geometryChanged }
        guard let bundle = identity.bundleIdentifier, !bundle.isEmpty else { throw .unidentifiedApplication }
        let lowered = bundle.lowercased()
        guard !excludedBundleIdentifiers.contains(where: { $0.lowercased() == lowered }) else { throw .excludedApplication }
    }

    /// Checks Accessibility evidence read before capture against a crop in window-local points.
    /// - Returns: The bound snapshot, the baseline for ``checkRevalidated(_:baseline:target:generation:crop:tolerance:)``.
    func check(semantics: VisualSemanticEvidence, target: VisualTarget, generation: UInt64, crop: CGRect,
               tolerance: CGFloat) throws(VisualGuidanceFailure) -> AccessibilitySnapshot {
        let snapshot = try bound(semantics, target: target, generation: generation, tolerance: tolerance)
        try checkSecureFields(snapshot, crop: crop)
        return snapshot
    }

    /// Checks evidence read after the capture: bound like the first, of the
    /// same scope, strictly newer than `baseline` (never a cached copy), and
    /// free of secure fields near the crop. Catches a password sheet or a
    /// secure field that appeared while the pixels were taken, with or
    /// without a geometry change.
    func checkRevalidated(_ semantics: VisualSemanticEvidence, baseline: AccessibilitySnapshot, target: VisualTarget, generation: UInt64,
                          crop: CGRect, tolerance: CGFloat) throws(VisualGuidanceFailure) -> AccessibilitySnapshot {
        let snapshot = try bound(semantics, target: target, generation: generation, tolerance: tolerance)
        guard snapshot.scopeID == baseline.scopeID, snapshot.observationSequence > baseline.observationSequence else { throw .semanticsStale }
        try checkSecureFields(snapshot, crop: crop)
        return snapshot
    }

    /// The snapshot, if it describes exactly the target window (number and
    /// process), the same scope, generation, geometry revision and frame, and
    /// is complete with readable focus.
    func bound(_ semantics: VisualSemanticEvidence, target: VisualTarget, generation: UInt64, tolerance: CGFloat) throws(VisualGuidanceFailure) -> AccessibilitySnapshot {
        guard case .snapshot(let snapshot, let scope) = semantics else { throw .semanticsUnavailable }
        guard scope.windowNumber == target.windowNumber, scope.processID == target.processID, snapshot.scopeID == scope.scopeID,
              snapshot.generation == generation, snapshot.geometryRevision == target.geometryRevision,
              scope.geometry.revision == target.geometryRevision,
              AccessibilityClassifier.framesMatch(scope.geometry.frame, target.frame, tolerance: tolerance) else { throw .semanticsStale }
        // Caps, time budget, unreadable subtrees or cancellation: a secure field may be unlisted.
        guard snapshot.isComplete else { throw .semanticsIncomplete }
        switch snapshot.focus {
        case .unknown:
            // Focus may be in a secure field that is not listed.
            throw .semanticsIncomplete
        case .element(let id):
            guard snapshot.elements.contains(where: { $0.id == id }) else { throw .semanticsIncomplete }
        case .outsideScope:
            break
        }
        return snapshot
    }

    /// Withholds for a focused secure field anywhere, a secure field with
    /// unknown bounds (unreadable frames are reported as an empty rectangle and
    /// not visible), or one whose bounds plus margin meet the crop. Visibility
    /// never exempts a secure field: hidden or not, its bounds must be known
    /// and clear of the crop.
    func checkSecureFields(_ snapshot: AccessibilitySnapshot, crop: CGRect) throws(VisualGuidanceFailure) {
        for element in snapshot.elements where element.isSecure {
            // A focused secure field is withheld wherever it is: typing may show it.
            if case .element(let focused) = snapshot.focus, focused == element.id { throw .secureContentVisible }
            let bounds = element.bounds
            let values = [bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height]
            guard values.allSatisfy(\.isFinite), bounds.width > 0, bounds.height > 0 else { throw .secureContentVisible }
            let guarded = bounds.standardized.insetBy(dx: -secureFieldMargin, dy: -secureFieldMargin)
            if guarded.intersects(crop) { throw .secureContentVisible }
        }
    }
}
