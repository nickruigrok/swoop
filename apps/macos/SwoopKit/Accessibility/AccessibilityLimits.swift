/// Bounds on Accessibility work. Defaults follow the implementation plan
/// (section 4.1: 200 elements, depth 12, yield between batches).
public struct AccessibilityLimits: Sendable, Equatable {
    /// Nodes visited in one query, 1...200. Reported elements never exceed it.
    public var maximumVisited: Int = 200
    /// Depth below the window, 1...12.
    public var maximumDepth: Int = 12
    /// Children read from one node in one call.
    public var maximumChildrenPerNode: Int = 200
    /// Accessibility windows of one application considered when resolving a scope.
    public var maximumWindows: Int = 64
    /// Parent links followed to decide whether focus is inside the window.
    public var maximumParentWalk: Int = 64
    /// Nodes processed between cooperative yields.
    public var batchSize: Int = 25
    /// Wall-clock budget for one query.
    public var queryBudgetNanoseconds: UInt64 = 750_000_000
    /// `AXUIElementSetMessagingTimeout` for the target application.
    public var messagingTimeoutSeconds: Float = 0.25
    /// Frame comparisons, in points.
    public var frameTolerance: Double = 1
    /// Element bounds comparisons before dispatch, in points.
    public var boundsTolerance: Double = 1
    /// Largest field value read (the core's `MAX_VALUE_BYTES`).
    public var maximumValueBytes: Int = 65_536
    /// Largest label reported (the core's `MAX_ELEMENT_LABEL_BYTES`).
    public var maximumLabelBytes: Int = 512
    /// Scroll bar step when only a settable value is available, as a fraction of the range.
    public var scrollValueStep: Double = 0.05
    /// Scroll bar values this close to 0 or 1 count as an edge.
    public var scrollEdgeEpsilon: Double = 0.0005
    /// Retained element IDs per scope. Older IDs stop resolving.
    public var registryCapacity: Int = 4096

    public init() {}

    public static let `default` = AccessibilityLimits()

    /// Clamps every value into its supported range.
    public var normalized: AccessibilityLimits {
        var limits = self
        limits.maximumVisited = min(max(maximumVisited, 1), 200)
        limits.maximumDepth = min(max(maximumDepth, 1), 12)
        limits.maximumChildrenPerNode = min(max(maximumChildrenPerNode, 1), 1000)
        limits.maximumWindows = min(max(maximumWindows, 1), 256)
        limits.maximumParentWalk = min(max(maximumParentWalk, 1), 256)
        limits.batchSize = min(max(batchSize, 1), 200)
        limits.queryBudgetNanoseconds = min(max(queryBudgetNanoseconds, 1_000_000), 5_000_000_000)
        limits.messagingTimeoutSeconds = messagingTimeoutSeconds.isFinite ? min(max(messagingTimeoutSeconds, 0.01), 2) : 0.25
        limits.frameTolerance = frameTolerance.isFinite ? min(max(frameTolerance, 0), 8) : 1
        limits.boundsTolerance = boundsTolerance.isFinite ? min(max(boundsTolerance, 0), 8) : 1
        limits.maximumValueBytes = min(max(maximumValueBytes, 0), 65_536)
        limits.maximumLabelBytes = min(max(maximumLabelBytes, 1), 512)
        limits.scrollValueStep = scrollValueStep.isFinite ? min(max(scrollValueStep, 0.001), 0.2) : 0.05
        limits.scrollEdgeEpsilon = scrollEdgeEpsilon.isFinite ? min(max(scrollEdgeEpsilon, 0), 0.01) : 0.0005
        limits.registryCapacity = min(max(registryCapacity, 200), 65_536)
        return limits
    }
}
