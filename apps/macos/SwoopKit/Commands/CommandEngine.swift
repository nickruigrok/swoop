import CoreGraphics
internal import CSwoopCore

/// Swift wrapper around one command decision engine (`swoop_commands_*`).
///
/// Not thread-safe and deliberately not `Sendable`: exactly one serialized
/// owner may use an instance (``CommandSession`` on the main actor). Times are
/// monotonic nanoseconds that never decrease between calls (except `stop`).
///
/// The wrapper only converts types. Every policy decision (grammar, target
/// matching, Guide/Act, approvals, budgets, verification) stays in the core.
public final class CommandEngine {
    private let handle: OpaquePointer

    public static let expectedABIVersion = UInt32(SWOOP_COMMANDS_ABI_VERSION)
    public static var linkedABIVersion: UInt32 { swoop_commands_abi_version() }

    /// Engine timing and budgets. Zero (the default) selects the plan default.
    public struct Configuration: Sendable, Equatable {
        public var idleTimeout: UInt64 = 0
        public var approvalTimeout: UInt64 = 0
        public var verificationTimeout: UInt64 = 0
        public var verificationRequery: UInt64 = 0
        public var providerTimeout: UInt64 = 0
        public var taskBudget: UInt64 = 0
        public var maximumRecording: UInt64 = 0
        public var maximumPrimitives: UInt32 = 0
        public var maximumModelRequests: UInt32 = 0
        public var maximumResolutions: UInt32 = 0

        public init() {}
    }

    public init(configuration: Configuration = Configuration()) throws(CommandEngineError) {
        guard Self.linkedABIVersion == Self.expectedABIVersion else { throw .abiMismatch }
        var config = SwoopCommandsConfig()
        config.abi_version = Self.expectedABIVersion
        config.struct_size = UInt32(MemoryLayout<SwoopCommandsConfig>.size)
        config.idle_timeout_ns = configuration.idleTimeout
        config.approval_timeout_ns = configuration.approvalTimeout
        config.verification_timeout_ns = configuration.verificationTimeout
        config.verification_requery_ns = configuration.verificationRequery
        config.provider_timeout_ns = configuration.providerTimeout
        config.task_budget_ns = configuration.taskBudget
        config.max_recording_ns = configuration.maximumRecording
        config.max_primitives = configuration.maximumPrimitives
        config.max_model_requests = configuration.maximumModelRequests
        config.max_resolutions = configuration.maximumResolutions
        var created: OpaquePointer?
        try Self.check(swoop_commands_create(&config, &created))
        guard let created else { throw .nullPointer }
        handle = created
    }

    deinit {
        swoop_commands_destroy(handle)
    }

    // MARK: Queries

    public struct Snapshot: Sendable, Equatable {
        public var state: CommandState
        public var mode: CommandMode
        public var generation: UInt64
    }

    public func current() throws(CommandEngineError) -> Snapshot {
        var state: UInt32 = 0, mode: UInt32 = 0, generation: UInt64 = 0
        try Self.check(swoop_commands_state(handle, &state, &mode, &generation))
        return Snapshot(state: try Self.decode(CommandState.self, state, "state"),
                        mode: try Self.decode(CommandMode.self, mode, "mode"), generation: generation)
    }

    // MARK: Session

    public func start(sessionID: UInt64, targetID: UInt64, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_start(handle, sessionID, targetID, now, $0) }
    }

    /// Never fails in the core; a structural error is still reported.
    public func stop(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_stop(handle, now, $0) }
    }

    public func setCapabilities(_ capabilities: CapabilitySnapshot, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        var bytes = [UInt8](repeating: CapabilityStatus.unsupported.rawValue, count: Int(SWOOP_CMD_CAPABILITY_SLOTS))
        for capability in Capability.allCases { bytes[capability.rawValue] = capabilities[capability].rawValue }
        return try decide { out in
            bytes.withUnsafeBufferPointer { swoop_commands_set_capabilities(handle, $0.baseAddress, $0.count, now, out) }
        }
    }

    public func setMode(_ mode: CommandMode, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_set_mode(handle, mode.rawValue, now, $0) }
    }

    public func updateGeometry(revision: UInt64, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_update_geometry(handle, revision, now, $0) }
    }

    // MARK: Remote selection and consent

    public func setRemote(connectionID: UInt64, modelID: UInt64, available: Bool, supportsImages: Bool, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        var selection = SwoopRemoteSelection()
        selection.connection_id = connectionID
        selection.model_id = modelID
        selection.flags = (available ? UInt32(SWOOP_CMD_REMOTE_AVAILABLE) : 0) | (supportsImages ? UInt32(SWOOP_CMD_REMOTE_IMAGES) : 0)
        return try decide { swoop_commands_set_remote(handle, &selection, now, $0) }
    }

    public func setConsent(connectionID: UInt64, modelID: UInt64, text: Bool, images: Bool, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        let flags = (text ? UInt32(SWOOP_CMD_CONSENT_TEXT) : 0) | (images ? UInt32(SWOOP_CMD_CONSENT_IMAGES) : 0)
        return try decide { swoop_commands_set_consent(handle, connectionID, modelID, flags, now, $0) }
    }

    // MARK: Voice and requests

    public func beginListening(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_begin_listening(handle, now, $0) }
    }

    /// Listening for speech that may replace a resumable interrupted task (a
    /// correction of it): the task is kept until the transcript starts a new
    /// one, and every other end of the draft returns to it (ABI v11).
    public func beginListeningKeepingTask(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_begin_listening_keeping_task(handle, now, $0) }
    }

    /// The talk trigger went up: the draft gets a short finalization window (ABI v2).
    public func releaseListening(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_release_listening(handle, now, $0) }
    }

    public func cancelListening(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_cancel_listening(handle, now, $0) }
    }

    public func listeningFailed(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_listening_failed(handle, now, $0) }
    }

    public enum Source: UInt32, Sendable {
        case typed = 1
        /// A final transcript only. Partial transcripts never cross the ABI.
        case voice = 2
    }

    public func submitRequest(_ text: String, source: Source, modelFirst: Bool = false, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        let bytes = Array(text.utf8)
        return try decide { out in
            bytes.withUnsafeBufferPointer { buffer in
                if modelFirst {
                    return swoop_commands_submit_goal(handle, buffer.baseAddress, buffer.count, source.rawValue, now, out)
                }
                return swoop_commands_submit_request(handle, buffer.baseAddress, buffer.count, source.rawValue, now, out)
            }
        }
    }

    // MARK: Elements, facts, approval, dispatch, evidence

    /// Answers `QUERY_ELEMENTS`. Elements beyond the ABI cap, or whose label
    /// cannot be passed unchanged, make the snapshot incomplete instead of
    /// silently changing what uniqueness means. A link label the provider is
    /// never shown is left out, so the core never ranks candidates by a name
    /// that is then withheld; the local grammar never names links, and native
    /// checks still compare the full label the snapshot read.
    public func submitElements(_ snapshot: AccessibilitySnapshot, requestID: UInt64, generation: UInt64, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        var complete = snapshot.isComplete
        let maximumElements = Int(SWOOP_CMD_MAX_ELEMENTS)
        let maximumLabel = Int(SWOOP_CMD_MAX_LABEL_BYTES)
        if snapshot.elements.count > maximumElements { complete = false }
        var labels: [UInt8] = []
        var elements: [SwoopCommandElement] = []
        elements.reserveCapacity(min(snapshot.elements.count, maximumElements))
        for element in snapshot.elements.prefix(maximumElements) {
            var raw = SwoopCommandElement()
            raw.id = element.id
            raw.parent_id = element.parentID
            raw.bounds = Self.rect(element.bounds)
            raw.role = element.role.rawValue
            raw.actions = element.actions.rawValue
            raw.flags = Self.elementFlags(enabled: element.isEnabled, visible: element.isVisible, secure: element.isSecure)
            if let label = element.label, !label.isEmpty, !CommandRemotePayload.withholdsLinkLabel(element) {
                let bytes = Array(label.utf8)
                if bytes.count <= maximumLabel, let offset = UInt32(exactly: labels.count) {
                    raw.label_offset = offset
                    raw.label_length = UInt32(bytes.count)
                    labels.append(contentsOf: bytes)
                } else {
                    complete = false
                }
            }
            elements.append(raw)
        }
        var header = SwoopCommandSnapshot()
        header.request_id = requestID
        header.generation = generation
        header.observation_sequence = snapshot.observationSequence
        header.geometry_revision = snapshot.geometryRevision
        header.focused_element_id = snapshot.focus.coreElementID ?? 0
        header.flags = complete ? UInt32(SWOOP_CMD_SNAPSHOT_COMPLETE) : 0
        return try decide { out in
            elements.withUnsafeBufferPointer { e in
                labels.withUnsafeBufferPointer { l in
                    swoop_commands_submit_elements(handle, &header, e.baseAddress, e.count, l.baseAddress, l.count, now, out)
                }
            }
        }
    }

    /// `labelChanged`: the element's label is no longer the one in the
    /// snapshot the action was planned from (`SWOOP_CMD_FACT_LABEL_CHANGED`).
    public func submitFacts(_ facts: AccessibilityFacts, requestID: UInt64, generation: UInt64, labelChanged: Bool = false,
                            now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try withFacts(facts, labelChanged: labelChanged) { raw, value, count, out in
            swoop_commands_submit_facts(handle, requestID, generation, raw, value, count, now, out)
        }
    }

    /// `payloadDigest` must match `payloadReady` for payload approvals; ignored otherwise.
    public func approve(approvalID: UInt64, payloadDigest: UInt64 = 0, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_approve(handle, approvalID, payloadDigest, now, $0) }
    }

    public func reject(approvalID: UInt64, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_reject(handle, approvalID, now, $0) }
    }

    /// The dispatch boundary: only a `.perform` result authorizes the primitive.
    public func authorizeDispatch(_ facts: AccessibilityFacts, actionID: UInt64, generation: UInt64, labelChanged: Bool = false,
                                  now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try withFacts(facts, labelChanged: labelChanged) { raw, value, count, out in
            swoop_commands_authorize_dispatch(handle, actionID, generation, raw, value, count, now, out)
        }
    }

    public func reportDispatch(actionID: UInt64, submitted: Bool, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        let outcome = submitted ? UInt32(SWOOP_CMD_DISPATCH_SUBMITTED) : UInt32(SWOOP_CMD_DISPATCH_NOT_PERFORMED)
        return try decide { swoop_commands_report_dispatch(handle, actionID, outcome, now, $0) }
    }

    public func submitEvidence(_ facts: AccessibilityFacts, actionID: UInt64, generation: UInt64, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try withFacts(facts) { raw, value, count, out in
            swoop_commands_submit_evidence(handle, actionID, generation, raw, value, count, now, out)
        }
    }

    // MARK: Remote payloads and proposals

    public struct PayloadImage: Sendable, Equatable {
        public var geometryRevision: UInt64
        public var width: UInt32
        public var height: UInt32

        public init(geometryRevision: UInt64, width: UInt32, height: UInt32) {
            self.geometryRevision = geometryRevision
            self.width = width
            self.height = height
        }
    }

    public func payloadReady(requestID: UInt64, generation: UInt64, digest: UInt64, image: PayloadImage?, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        guard let image else {
            return try decide { swoop_commands_payload_ready(handle, requestID, generation, digest, nil, now, $0) }
        }
        var raw = SwoopCommandImage(geometry_revision: image.geometryRevision, width: image.width, height: image.height)
        return try decide { swoop_commands_payload_ready(handle, requestID, generation, digest, &raw, now, $0) }
    }

    public func providerFailed(requestID: UInt64, generation: UInt64, failure: CommandProviderFailure, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_provider_failed(handle, requestID, generation, failure.rawValue, now, $0) }
    }

    /// A decoded, untrusted proposal. Absent fields are zero.
    public struct Proposal: Sendable, Equatable {
        public enum Kind: UInt32, Sendable {
            case highlight = 1, focus = 2, scroll = 3, openMenu = 4, insertUserText = 5, clarify = 6, done = 7, unsupported = 8
            /// Since ABI 9: press one labeled, actionable button.
            case press = 9
            case confirmField = 10
        }

        public var requestID: UInt64
        public var generation: UInt64
        public var kind: Kind
        /// 1-based index into the supplied candidates; 0 when absent.
        public var elementReference: UInt32 = 0
        public var direction: AccessibilityScrollDirection?
        /// UTF-8 byte range of the request text.
        public var text: Range<UInt32>?
        /// Normalized 0...1 rectangle in the supplied image.
        public var rect: CGRect?

        public init(requestID: UInt64, generation: UInt64, kind: Kind) {
            self.requestID = requestID
            self.generation = generation
            self.kind = kind
        }
    }

    public func submitProposal(_ proposal: Proposal, explanation: String, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        var raw = SwoopCommandProposal()
        raw.request_id = proposal.requestID
        raw.generation = proposal.generation
        raw.kind = proposal.kind.rawValue
        var fields: UInt32 = 0
        if proposal.elementReference != 0 {
            fields |= UInt32(SWOOP_CMD_FIELD_ELEMENT)
            raw.element_ref = proposal.elementReference
        }
        if let direction = proposal.direction {
            fields |= UInt32(SWOOP_CMD_FIELD_DIRECTION)
            raw.direction = direction.rawValue
        }
        if let text = proposal.text {
            fields |= UInt32(SWOOP_CMD_FIELD_TEXT)
            raw.text_offset = text.lowerBound
            raw.text_length = text.upperBound - text.lowerBound
        }
        if let rect = proposal.rect {
            fields |= UInt32(SWOOP_CMD_FIELD_RECT)
            raw.rect = Self.rect(rect)
        }
        raw.fields = fields
        let bytes = Array(explanation.utf8)
        return try decide { out in
            bytes.withUnsafeBufferPointer { swoop_commands_submit_proposal(handle, &raw, $0.baseAddress, $0.count, now, out) }
        }
    }

    // MARK: Interruption and time

    public func input(_ input: ObservedInput, now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_input(handle, input.kind.rawValue, input.destination.rawValue, input.provenance.rawValue, now, $0) }
    }

    public func escape(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_escape(handle, now, $0) }
    }

    public func resume(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_resume(handle, now, $0) }
    }

    public func draftEdited(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_draft_edited(handle, now, $0) }
    }

    public func poll(now: UInt64) throws(CommandEngineError) -> CommandDecision {
        try decide { swoop_commands_poll(handle, now, $0) }
    }

    // MARK: Copy-out

    /// The request (payload request or approval ID) or the literal (insertion
    /// request, approval or action ID). Nil when `id` is not current. Never log it.
    public func text(for id: UInt64) throws(CommandEngineError) -> String? {
        var length = 0
        let probe = swoop_commands_copy_text(handle, id, nil, 0, &length)
        if probe == SWOOP_CMD_ERR_STALE { return nil }
        if probe == SWOOP_CMD_OK || length == 0 {
            guard probe == SWOOP_CMD_OK || probe == SWOOP_CMD_ERR_CAPACITY else { throw CommandEngineError(status: probe) }
            return ""
        }
        guard probe == SWOOP_CMD_ERR_CAPACITY else { throw CommandEngineError(status: probe) }
        var buffer = [UInt8](repeating: 0, count: length)
        var written = 0
        let status = buffer.withUnsafeMutableBufferPointer { swoop_commands_copy_text(handle, id, $0.baseAddress, $0.count, &written) }
        if status == SWOOP_CMD_ERR_STALE { return nil }
        try Self.check(status)
        defer { for index in buffer.indices { buffer[index] = 0 } }
        let bytes = buffer.prefix(written)
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(bytes) else { throw .invalidArgument }
        return text
    }

    /// Element IDs for the latest Clarify/Explain (matches) or PreparePayload
    /// (elements to describe; proposal reference `n` is index `n - 1`).
    public func candidates() throws(CommandEngineError) -> [UInt64] {
        var count = 0
        let probe = swoop_commands_copy_candidates(handle, nil, 0, &count)
        guard count > 0 else {
            guard probe == SWOOP_CMD_OK || probe == SWOOP_CMD_ERR_CAPACITY else { throw CommandEngineError(status: probe) }
            return []
        }
        var ids = [UInt64](repeating: 0, count: count)
        var written = 0
        try Self.check(ids.withUnsafeMutableBufferPointer { swoop_commands_copy_candidates(handle, $0.baseAddress, $0.count, &written) })
        return Array(ids.prefix(written))
    }

    // MARK: Conversion

    private func decide(_ call: (UnsafeMutablePointer<SwoopCommandDecision>) -> Int32) throws(CommandEngineError) -> CommandDecision {
        var raw = SwoopCommandDecision()
        try Self.check(call(&raw))
        return try Self.decision(raw)
    }

    private func withFacts(_ facts: AccessibilityFacts, labelChanged: Bool = false,
                           _ call: (UnsafePointer<SwoopCommandFacts>, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<SwoopCommandDecision>) -> Int32) throws(CommandEngineError) -> CommandDecision {
        var raw = SwoopCommandFacts()
        raw.element_id = facts.elementID
        raw.observation_sequence = facts.observationSequence
        raw.geometry_revision = facts.geometryRevision
        raw.focused_element_id = facts.focus.coreElementID ?? 0
        raw.bounds = Self.rect(facts.bounds)
        raw.role = facts.role.rawValue
        raw.actions = facts.actions.rawValue
        var flags = Self.elementFlags(enabled: facts.isEnabled, visible: facts.isVisible, secure: facts.isSecure)
        if facts.isBlocked { flags |= UInt32(SWOOP_CMD_FACT_BLOCKED) }
        if labelChanged { flags |= UInt32(SWOOP_CMD_FACT_LABEL_CHANGED) }
        // A secure field's value is never passed, whatever was read.
        var value: [UInt8] = []
        if !facts.isSecure, let text = facts.value, text.utf8.count <= Int(SWOOP_CMD_MAX_VALUE_BYTES) {
            flags |= UInt32(SWOOP_CMD_FACT_VALUE_READABLE)
            value = Array(text.utf8)
            if let selection = facts.selection {
                flags |= UInt32(SWOOP_CMD_FACT_SELECTION_READABLE)
                raw.selection_start = selection.start
                raw.selection_length = selection.length
            }
        }
        if let scroll = facts.scroll, scroll.position.isFinite {
            flags |= UInt32(SWOOP_CMD_FACT_SCROLL_READABLE)
            raw.scroll_position = scroll.position
            if scroll.atStart { flags |= UInt32(SWOOP_CMD_FACT_AT_SCROLL_START) }
            if scroll.atEnd { flags |= UInt32(SWOOP_CMD_FACT_AT_SCROLL_END) }
        }
        if let open = facts.menuOpen {
            flags |= UInt32(SWOOP_CMD_FACT_MENU_STATE_READABLE)
            if open { flags |= UInt32(SWOOP_CMD_FACT_MENU_OPEN) }
        }
        raw.flags = flags
        var out = SwoopCommandDecision()
        let status = value.withUnsafeBufferPointer { call(&raw, $0.count == 0 ? nil : $0.baseAddress, $0.count, &out) }
        for index in value.indices { value[index] = 0 }
        try Self.check(status)
        return try Self.decision(out)
    }

    private static func elementFlags(enabled: Bool, visible: Bool, secure: Bool) -> UInt32 {
        (enabled ? UInt32(SWOOP_CMD_ELEMENT_ENABLED) : 0) | (visible ? UInt32(SWOOP_CMD_ELEMENT_VISIBLE) : 0)
            | (secure ? UInt32(SWOOP_CMD_ELEMENT_SECURE) : 0)
    }

    private static func rect(_ rect: CGRect) -> SwoopCommandRect {
        SwoopCommandRect(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
    }

    static func decision(_ raw: SwoopCommandDecision) throws(CommandEngineError) -> CommandDecision {
        let flags = CommandDecisionFlags(rawValue: raw.flags)
        let cleanup = CommandCleanup(rawValue: raw.cleanup)
        guard CommandDecisionFlags.known.isSuperset(of: flags) else { throw .unknownValue(field: "flags", value: raw.flags) }
        guard CommandCleanup.known.isSuperset(of: cleanup) else { throw .unknownValue(field: "cleanup", value: raw.cleanup) }
        let capability: Capability?
        if raw.capability == UInt32.max {
            capability = nil
        } else if let known = Capability(rawValue: Int(raw.capability)) {
            capability = known
        } else {
            throw .unknownValue(field: "capability", value: raw.capability)
        }
        return CommandDecision(
            sessionID: raw.session_id,
            generation: raw.generation,
            requestID: raw.request_id,
            actionID: raw.action_id,
            approvalID: raw.approval_id,
            elementID: raw.element_id,
            geometryRevision: raw.geometry_revision,
            deadline: raw.deadline_ns == UInt64.max ? nil : raw.deadline_ns,
            bounds: flags.contains(.hasBounds) ? CGRect(x: raw.bounds.x, y: raw.bounds.y, width: raw.bounds.width, height: raw.bounds.height) : nil,
            effect: try decode(CommandEffect.self, raw.effect, "effect"),
            reason: try decode(CommandReason.self, raw.reason, "reason"),
            state: try decode(CommandState.self, raw.state, "state"),
            mode: try decode(CommandMode.self, raw.mode, "mode"),
            intent: try decode(CommandIntent.self, raw.intent, "intent"),
            action: raw.action == 0 ? nil : try decode(CommandAction.self, raw.action, "action"),
            direction: raw.direction == 0 ? nil : try decode(AccessibilityScrollDirection.self, raw.direction, "direction"),
            cleanup: cleanup,
            flags: flags.subtracting(.hasBounds),
            candidateCount: Int(raw.candidate_count),
            textLength: Int(raw.text_length),
            capability: capability
        )
    }

    private static func decode<T: RawRepresentable>(_ type: T.Type, _ value: UInt32, _ field: String) throws(CommandEngineError) -> T where T.RawValue == UInt32 {
        guard let decoded = T(rawValue: value) else { throw .unknownValue(field: field, value: value) }
        return decoded
    }

    private static func check(_ status: Int32) throws(CommandEngineError) {
        guard status == SWOOP_CMD_OK else { throw CommandEngineError(status: status) }
    }
}
