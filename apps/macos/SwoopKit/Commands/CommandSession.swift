import CoreGraphics
import Foundation
import Combine
import os

/// What a consent prompt binds to. Read ``CommandRemoteState/consentOffer``
/// at the moment the prompt is actually displayed, keep it with the prompt,
/// and pass it back to ``CommandSession/grantConsent(_:allowingImages:)``.
///
/// An offer is good for exactly one session, target, connection, model,
/// verified capabilities, availability and provider generation. Any change of
/// these (a model switch, even A to B and back to A; a sign-out or credential
/// change; Stop, Escape or any other provider cancellation; a new session)
/// replaces the offer with one carrying a new `id`, and a prompt holding the
/// old one can no longer grant anything.
public struct CommandConsentOffer: Sendable, Equatable, Identifiable {
    /// Changes whenever anything below changes, and every time an offer
    /// becomes available again after there was none.
    public let id: UInt64
    public let connection: ProviderConnection
    public let selection: ModelSelection
    /// The coordinator generation the grant must still find.
    public let providerGeneration: ProviderGeneration
    /// The model is verified for images; the prompt may offer the image opt-in.
    public var imagesAvailable: Bool { selection.capabilities.imageInput.isVerified }
    let sessionID: UInt64
    let targetToken: String
}

/// The remote selection the session reports to the panel.
public struct CommandRemoteState: Sendable, Equatable {
    public var connection: ProviderConnection?
    public var selection: ModelSelection?
    /// Signed in and verified for structured proposals.
    public var isAvailable = false
    /// Consent for the current session and exactly this selection.
    public var consentsToText = false
    public var consentsToImages = false
    /// The user chose, on the consent prompt, to review every text-only
    /// payload before it is sent. Holds for exactly this consent and is cleared with it.
    /// Image payloads always need approval, whatever this says.
    public var reviewsText = false
    /// A payload is being prepared or a request is in flight.
    public var isBusy = false
    /// What a consent prompt shown now would bind to, or nil when consent
    /// cannot be granted (no active session, no available selection) or a
    /// selection, scope or cancellation is still being applied. Don't show a
    /// consent prompt while it is nil; show it when it is published.
    public var consentOffer: CommandConsentOffer?
    /// A different connection or model (or a lost availability) was reported
    /// and is still waiting on the remote queue. Set synchronously, before
    /// the selection suspends, while `connection`, `selection` and the
    /// consent flags above still describe the old pair: nothing may start,
    /// or keep running, under that pair's consent meanwhile. Clears when
    /// every such selection was applied.
    public var isChangingSelection = false
    /// Timing of the last transfer whose answer (proposal or failure) the
    /// engine accepted as current. Cleared by a new request, a selection or
    /// scope change, withdrawn consent and shutdown; never restored by a late answer.
    public var lastTiming: ProviderTiming?
    /// Token counts the provider reported for that same transfer, if any.
    public var lastUsage: ProviderTokenUsage?

    public init() {}
}

/// A mid-task correction of a model goal, for the panel. Local only: the
/// goal text is shown here and travels only inside the corrected request's
/// payload, under the consent that already covers it.
public struct CommandCorrection: Sendable, Equatable {
    /// The goal being corrected, as the person gave it.
    public let goal: String
    /// Earlier goals carried along with `goal` (the original goal and earlier
    /// corrections, within ``ProviderRequestLimits/correctedGoalCount``).
    public let earlierGoals: Int
    /// Verified steps carried as context: exactly the summaries sent, the most
    /// recent within ``ProviderRequestLimits/priorOutcomeCount``.
    public let verifiedSteps: Int
    /// An earlier step was dispatched but never verified: it may or may not have taken effect.
    /// While armed it follows the settled report of any dispatch still outstanding.
    public let lastStepUncertain: Bool

    func uncertain(_ uncertain: Bool) -> Self {
        Self(goal: goal, earlierGoals: earlierGoals, verifiedSteps: verifiedSteps, lastStepUncertain: uncertain)
    }
}

/// One selected window's command session: the single owner of the command
/// engine, and the only object the app layer talks to for commands.
///
/// It drives the portable engine (`swoop_commands_*`) and performs exactly
/// the effects the engine decides: scoped Accessibility queries and facts,
/// highlights, approvals, one native primitive per `PERFORM` through
/// ``AccessibilityService`` behind the shared ``DispatchGate``, evidence
/// gathering, polling at each decision's deadline, and remote payloads and
/// proposals through a ``CommandRemoteAssistant``. It holds no policy of its
/// own: grammar, matching, Guide/Act gates, approvals, budgets and
/// verification verdicts all come from the core.
///
/// Concurrency: main-actor isolated. Engine calls are synchronous and cheap;
/// Accessibility and provider work is awaited off the main thread. Results
/// that come back after the user moved on are rejected by the engine's
/// generation and ID checks, and the native gate is re-armed (or cancelled)
/// synchronously with every decision, so a late step can never dispatch.
@MainActor
public final class CommandSession: ObservableObject {
    // MARK: Observable state

    @Published public private(set) var status = CommandStatus() {
        didSet { if armedCorrection != nil { refreshCorrectionUncertainty() } }
    }
    /// The target to outline, if any. Hide the overlay when nil.
    @Published public private(set) var highlight: CommandHighlight?
    /// The approval to present, if any.
    @Published public private(set) var approval: CommandApproval?
    /// Matching controls for a clarification.
    @Published public private(set) var candidates: [CommandCandidate] = []
    @Published public private(set) var remote = CommandRemoteState()
    /// The window the session is scoped to.
    @Published public private(set) var target: WindowDescriptor?

    /// Remote help for the panel: preparing, waiting for Send, sending or failed.
    public var remotePhase: CommandRemotePhase {
        if let approval, approval.kind == .payload { return .awaitingSend(approval) }
        if remote.isBusy { return status.effect == .transmit ? .sending : .preparing }
        if let failure = status.providerFailure { return .failed(failure) }
        return .idle
    }

    // MARK: Hooks (main actor)

    /// The engine cancelled voice capture (cleanup `CANCEL_AUDIO`): cancel push to talk.
    public var onCancelAudio: (@MainActor () -> Void)?
    /// The engine released capture (cleanup `RELEASE_CAPTURE`).
    public var onReleaseCapture: (@MainActor () -> Void)?
    /// Every decision, for diagnostics. Decisions carry IDs and tags only, never text.
    public var onDecision: (@MainActor (CommandDecision) -> Void)?
    /// A key was pressed while no task was active (``TakeoverSignal/typing``).
    /// Nothing about the key. The engine is not told; hands-free stops on it.
    public var onTyping: (@MainActor () -> Void)?

    /// An armed correction was dropped without being used (its scope
    /// changed, or it was cancelled). `true` when input started for it was
    /// discarded with it: speech being recorded or finalized, or a request
    /// waiting for an outstanding dispatch. Nothing of it is ever submitted.
    public var onCorrectionDropped: (@MainActor (Bool) -> Void)?

    // MARK: Dependencies

    private let engine: CommandEngine
    private let accessibility: any CommandAccessibility
    private let gate: DispatchGate
    private let takeover: TakeoverMonitor?
    private let clock: any CommandClock
    private let assistant: (any CommandRemoteAssistant)?
    private let imageSource: (any CommandImageSource)?
    /// Shared with every other session of the app: one remote queue and one dispatch barrier.
    private let sequencer: CommandSequencer
    /// This session in `sequencer`.
    private let sequencerID: UInt64

    // MARK: Session context

    private struct PendingPayload {
        let requestID: UInt64
        let prepared: PreparedProviderRequest
        let digest: UInt64
        let mapping: CommandRemotePayload
    }

    private var geometry: AccessibilityGeometry?
    /// The latest Accessibility geometry update; work waits for it before using `geometry`.
    private var geometryUpdate: Task<Void, Never>?
    private var baseCapabilities = CapabilitySnapshot()
    /// The Accessibility rows as last measured by the service.
    private var accessibilityReport: AccessibilityCapabilityReport?
    private var lastSessionID: UInt64 = 0
    private var startEpoch: UInt64 = 0
    private var targetToken: String?
    /// Elements of the latest accepted snapshot, by scoped ID.
    private var elements: [UInt64: AccessibilityElement] = [:]
    private var observedFocus: AccessibilityFocus = .unknown
    private var elementsRevision: UInt64 = 0
    /// The gate's ``DispatchGate/State/takeoverRevision`` sampled before
    /// `elements` was read: any click, key or scroll since may have moved
    /// what it describes, so a numbered highlight from it is stale.
    private var elementsTakeoverRevision: UInt64 = 0
    /// The model's numbered Guide targets after the first, by scoped ID,
    /// only while its proposal is submitted (see ``showHighlight(_:)``).
    private var pendingNumbered: (generation: UInt64, first: UInt64, rest: [UInt64], list: UInt64)?
    /// Numbers each numbered answer, binding its note to its own list.
    private var lastNumberedList: UInt64 = 0
    /// Facts the engine authorized dispatch with, by action ID.
    private var authorized: [UInt64: AccessibilityFacts] = [:]
    private var payload: PendingPayload?
    /// A text-only payload held for the user's review before `payload_ready`.
    /// The engine sends text right after `payload_ready`, so the review lives
    /// here, between the exact prepared bytes and that call. It is bound to
    /// the request, engine generation, digest, session, target, selection and
    /// provider generation it was shown for, single-use, and expires.
    private struct TextReview {
        let approvalID: UInt64
        let requestID: UInt64
        let generation: UInt64
        let digest: UInt64
        let expiresAt: UInt64
        let sessionID: UInt64
        let targetToken: String
        let selection: ModelSelection
        let providerGeneration: ProviderGeneration?
    }

    private var textReview: TextReview?
    private var reviewTimer: Task<Void, Never>?
    private var lastReviewID: UInt64 = 0
    /// How long a text review stays approvable (the engine's approval timeout).
    private let reviewTimeout: UInt64
    /// Local review IDs never collide with engine approval IDs.
    private static let localApprovalBit: UInt64 = 1 << 63
    private var payloadImage: CommandEngine.PayloadImage?
    private var remoteWork = false
    /// Local summaries of verified steps in the current task, for the next model request.
    private var priorOutcomes: [String] = []
    /// Bound to the submitted task, including any continuation after Resume.
    private var modelFirstTask = false
    private var taskSentImage = false
    private var previousExchange: PreviousExchange?
    private var taskContext: PreviousExchange?
    @Published public private(set) var hasFollowUpContext = false

    /// A new topic starts with no earlier user instruction or model response.
    public func forgetExchange() {
        previousExchange = nil
        taskContext = nil
        if hasFollowUpContext { hasFollowUpContext = false }
    }

    private var requestSuperseded = false

    // MARK: Mid-task correction

    /// The instruction of the current model-first task (kept across Resume),
    /// so that it can be corrected. Nil for local tasks.
    private var taskGoal: String?
    /// What the current task corrects, if it is a correction (kept across Resume).
    private var taskCorrection: CorrectedGoal?
    /// A correction armed by ``beginCorrection()``, bound to exactly the
    /// session, window and selection it was armed in. The next typed or
    /// spoken request consumes it; anything that changes that scope drops it.
    private struct ArmedCorrection {
        let id: UInt64
        /// A correction is scoped to the mode it was armed in, however the mode changes.
        let mode: CommandMode
        let earlierGoals: [String]
        let verifiedProgress: [String]
        /// Uncertainty inherited from the goal this one corrected. The current
        /// goal's own uncertainty is read from `status`, once its dispatch is reported.
        let inheritedUncertain: Bool
        let sessionID: UInt64
        let targetToken: String
        let selection: ModelSelection
    }

    private var armedCorrection: ArmedCorrection?
    private var lastCorrectionID: UInt64 = 0
    /// The scope the engine's current listening began in (see ``beginListening()``).
    private var listeningScope = RequestScope(correctionID: nil)
    /// The engine keeps the interrupted task while a correction is spoken
    /// (every listening decision carries `RESUMABLE` then). Its correction
    /// context is still the task's until the transcript is taken up.
    private var listeningKeepsTask = false
    /// The correction waiting for its text or speech, if one is armed.
    @Published public private(set) var correction: CommandCorrection?
    /// What the current task corrected, while it is the current task.
    @Published public private(set) var correctedGoal: CommandCorrection?

    /// Whether Correct can be offered: a model goal of this session is
    /// running, waiting for an approval or interrupted, under text consent.
    public var canCorrect: Bool {
        guard status.isActive, armedCorrection == nil, modelFirstTask, let goal = taskGoal, Self.isCarriableGoal(goal),
              remote.consentsToText, targetToken != nil, remote.selection != nil else { return false }
        let state = status.state
        return hasQueuedAction || textReview != nil || state.isActing || state == .awaitingApproval || state == .interrupted
    }

    /// The explicit Correct action. Stops the goal at once, as Escape would:
    /// a pending approval or text review is declined, preparation, image
    /// capture and any transfer are cancelled, the native gate is cancelled
    /// and a queued request is dropped. A dispatch already in flight is still
    /// reported, and the correction waits for that report. Then the next typed
    /// or spoken request is taken as the correction: it is sent with the
    /// earlier goals and their verified steps as untrusted context, and the
    /// earlier task can no longer be resumed. Nothing is sent until then.
    @discardableResult
    public func beginCorrection() -> Bool {
        guard canCorrect, let goal = taskGoal, let token = targetToken, let selection = remote.selection else { return false }
        let earlier = taskCorrection
        // Exactly what the correction will carry, so the panel discloses what is sent.
        let goals = CorrectedGoal.goals(earlier?.earlierGoals ?? [], adding: goal)
        let progress = CorrectedGoal.progress(earlier?.verifiedProgress ?? [], adding: priorOutcomes)
        let inherited = earlier?.lastStepUncertain ?? false
        if hasQueuedAction || textReview != nil || status.state.isActing || status.state == .awaitingApproval { escape() }
        guard status.isActive else { return false }
        lastCorrectionID &+= 1
        armedCorrection = ArmedCorrection(id: lastCorrectionID, mode: status.mode, earlierGoals: goals,
                                          verifiedProgress: progress, inheritedUncertain: inherited,
                                          sessionID: lastSessionID, targetToken: token, selection: selection)
        // A dispatch still outstanding is provisionally uncertain; the banner
        // follows its report (see `refreshCorrectionUncertainty()`).
        correction = CommandCorrection(goal: goal, earlierGoals: goals.count - 1, verifiedSteps: progress.count,
                                       lastStepUncertain: inherited || status.effectUncertain)
        return true
    }

    /// Keeps the armed correction's disclosure on the current, settled uncertainty.
    private func refreshCorrectionUncertainty() {
        guard let armed = armedCorrection, let shown = correction else { return }
        let uncertain = armed.inheritedUncertain || status.effectUncertain
        if shown.lastStepUncertain != uncertain { correction = shown.uncertain(uncertain) }
    }

    /// Drops the armed correction with everything started for it: a
    /// correction request still waiting for an earlier dispatch to be
    /// reported, and speech being recorded or finalized for it (listening is
    /// cancelled, so its transcript can never start a new goal). The stopped
    /// goal stays as it was (resumable if the engine allows it). Every scope
    /// change that invalidates a correction ends here.
    public func cancelCorrection() {
        guard armedCorrection != nil || correction != nil else { return }
        let id = armedCorrection?.id
        armedCorrection = nil
        correction = nil
        var discarded = hasQueuedAction
        dropQueuedAction()
        if status.state == .listening, id != nil, listeningScope.correctionID == id {
            discarded = true
            apply { [engine, clock] () throws(CommandEngineError) in try engine.cancelListening(now: clock.now()) }
        }
        onCorrectionDropped?(discarded)
    }

    /// What a request is started for: a new goal, or exactly the correction
    /// armed when its input began. Read it when input begins (a typed
    /// request waiting for the focus hand-back) and pass it with the
    /// request; push to talk binds its own when listening begins.
    public struct RequestScope: Sendable, Equatable {
        fileprivate let correctionID: UInt64?

        /// Started for a correction, not a new goal.
        public var isCorrection: Bool { correctionID != nil }
    }

    /// The scope a request beginning now is started in.
    public var requestScope: RequestScope { RequestScope(correctionID: armedCorrection?.id) }

    /// The scope a typed draft begun in `begun` is sent in now. A draft
    /// begun for a new goal follows a correction armed since (Correct makes
    /// the next request the correction); one begun for a correction is sent
    /// only for exactly that correction. Nil when that correction was
    /// cancelled, dropped or consumed: the draft is stale, and is never sent
    /// as a new goal or as another correction.
    public func scope(forDraftBegunIn begun: RequestScope) -> RequestScope? {
        !begun.isCorrection || begun == requestScope ? requestScope : nil
    }

    /// The single check every typed or spoken request passes before it
    /// starts: it was started for exactly what is armed now, and an armed
    /// correction is still in the session, window, selection and consent it
    /// was armed under. A request started for a correction that was dropped
    /// meanwhile is discarded, never started as a new goal; a correction
    /// found out of scope is dropped, with its request.
    private func admits(_ scope: RequestScope, modelFirst: Bool) -> Bool {
        guard scope == requestScope else { return false }
        guard let armed = armedCorrection else { return true }
        guard modelFirst, inScope(armed) else {
            cancelCorrection()
            return false
        }
        return true
    }

    private func inScope(_ armed: ArmedCorrection) -> Bool {
        remote.consentsToText && status.isActive && status.mode == armed.mode && armed.sessionID == lastSessionID
            && armed.targetToken == targetToken && remote.selection?.binds(armed.selection) == true
    }

    /// Consumes the armed correction for the request starting now, if it is
    /// still in scope. Reads uncertainty before the new request clears it and
    /// after any outstanding dispatch was reported: a dispatch made before the
    /// correction counts only if it was submitted, and uncertainty inherited
    /// from an earlier correction always counts. Its banner (``correction``)
    /// is withdrawn by the caller, with the rest of its publications.
    private func takeCorrection() -> (CorrectedGoal, CommandCorrection)? {
        guard let armed = armedCorrection, let shown = correction else { return nil }
        armedCorrection = nil
        // Checked by `admits(_:modelFirst:)` just before; every goal was checked when it was armed (see `canCorrect`).
        guard modelFirstTask, inScope(armed) else { return nil }
        let uncertain = armed.inheritedUncertain || status.effectUncertain
        return (CorrectedGoal(earlierGoals: armed.earlierGoals, verifiedProgress: armed.verifiedProgress, lastStepUncertain: uncertain),
                shown.uncertain(uncertain))
    }

    private static func isCarriableGoal(_ goal: String) -> Bool {
        !goal.isEmpty && goal.utf8.count <= ProviderRequestLimits.instructionBytes
            && !ProviderRequestDraft.hasControlCharacters(goal)
    }

    /// The mode can change without ``setMode(_:)``: Act losing a capability
    /// falls back to Guide in the engine. Checked once the outermost decision
    /// is fully handled and published, never from a status observer.
    private func dropCorrectionOutsideMode() {
        guard let armed = armedCorrection, status.mode != armed.mode else { return }
        cancelCorrection()
    }

    /// Forgets the correction state of this session (scope, selection or consent changed).
    /// A corrected task is correctable only with the chain it carries: once
    /// that is discarded, its latest (often relative) instruction alone would
    /// stand for the goal, so the task can no longer be corrected (see
    /// ``canCorrect``). An uncorrected goal stays correctable.
    private func dropCorrections() {
        cancelCorrection()
        if taskCorrection != nil { taskGoal = nil }
        taskCorrection = nil
        if correctedGoal != nil { correctedGoal = nil }
    }

    /// Image consent narrowed without the opt-out: the same model lost image
    /// verification. Handled like the manual opt-out: no capture starts, the
    /// follow-up exchange and any correction armed under the wider grant end,
    /// and a corrected task ends as the opt-out ends it (see
    /// ``endCorrectedTask()``). Other model work keeps running, text only.
    /// Synchronous, so it runs before ``selectModel(_:_:signedIn:)`` suspends:
    /// nothing admitted meanwhile can consume that correction or capture an image.
    @discardableResult
    private func narrowImageConsent() -> Bool {
        guard remote.consentsToImages else { return false }
        remote.consentsToImages = false
        cancelImageAcquisition()
        forgetExchange()
        endCorrectedTask()
        dropCorrections()
        return true
    }

    /// A corrected task never outlives its correction context: once that is
    /// dropped, its next step (a query awaiting elements, a payload, Resume)
    /// would send the latest instruction standalone, as a new goal. The
    /// engine still holds the wider image consent here, so withdrawing images
    /// from it ends every model-driven task, exactly as the manual opt-out
    /// does. Text consent is kept.
    private func endCorrectedTask() {
        guard taskCorrection != nil, status.isActive, remote.consentsToText else { return }
        let ids = remoteBinding
        apply { [engine, clock] () throws(CommandEngineError) in
            try engine.setConsent(connectionID: ids.0, modelID: ids.1, text: true, images: false, now: clock.now())
        }
    }

    /// Whether the current corrected task can still take a step with its
    /// correction context: it is running or waiting, a dispatch of it is not
    /// reported yet (the report decides whether it can be resumed), or it can
    /// be resumed. A wider grant drops that context (see ``commitGrant``)
    /// while the engine keeps the task, so its next step or Resume would send
    /// the latest instruction standalone. Narrowing never waits for this: it
    /// ends the corrected task instead (see ``endCorrectedTask()``).
    private var holdsCorrectionContext: Bool {
        guard taskCorrection != nil, status.isActive else { return false }
        if hasQueuedAction || textReview != nil { return true }
        switch status.state {
        case .inactive, .ready: return false
        case .listening: return listeningKeepsTask
        case .interrupted: return status.canResume || hasUnreportedDispatch
        case .resolving, .awaitingApproval, .executing, .verifying: return true
        }
    }

    /// Image consent would widen while the corrected task holds its context.
    private func widensOverCorrection(_ images: Bool) -> Bool {
        images && !remote.consentsToImages && holdsCorrectionContext
    }

    /// The last primitive performed: (action, direction, element).
    private var lastPerformed: (CommandAction, AccessibilityScrollDirection?, UInt64)?
    private var transmission: Task<ProviderSubmissionResult?, Never>?
    /// The request the current transmission sends. Each request is sent at most once.
    private var transmittedRequest: UInt64?
    private var remoteIDs: [String: UInt64] = [:]
    private var remoteBinding: (connection: UInt64, model: UInt64) = (0, 0)
    /// The coordinator generation as last observed on the remote queue.
    private var providerGeneration: ProviderGeneration?
    /// Queued provider calls that will change the generation; no offer meanwhile.
    private var generationChanges = 0
    /// Selections queued that change the pair (see ``CommandRemoteState/isChangingSelection``).
    private var selectionChanges = 0
    private var lastOfferID: UInt64 = 0

    // MARK: Serialized background work

    private var work: [Int: Task<Void, Never>] = [:]
    /// Work that may be cancelled when the session moves on (everything but
    /// PERFORM steps, whose dispatch must always be reported), by work ID.
    private var cancellableWork: Set<Int> = []
    /// PERFORM steps whose dispatch result is not yet reported, by action ID.
    private var performs: [UInt64: Task<Void, Never>] = [:]

    /// A native dispatch of this session is still waiting to be reported.
    /// Until then the engine cannot say whether an interrupted task may be resumed.
    public var hasUnreportedDispatch: Bool { !performs.isEmpty }
    private var lastWorkID = 0
    private var scopeTail: Task<Void, Never>?
    private var openingScope: Task<Result<AccessibilityScope, AccessibilityFailure>, Never>?
    /// Takeover start and stop, run off the main actor in the order requested.
    private var takeoverTransition: Task<Void, Never>?
    /// The window image being captured for a payload, cancelled the moment
    /// what it was captured for is withdrawn.
    private var imageAcquisition: Task<CommandPayloadImage?, Never>?
    /// The latest payload preparation; an older one never clears `isBusy`.
    private var lastPreparation: UInt64 = 0

    /// A request waiting for an outstanding native dispatch (of this or any
    /// other session) to be reported. Anything the user does meanwhile
    /// (Escape, Stop, a mode or model change, another request, voice
    /// release or cancel, a physical takeover) drops it.
    private struct QueuedAction {
        let id: UInt64
        let generation: UInt64
        let takeoverRevision: UInt64
        let task: Task<Void, Never>
    }

    @Published private var queuedAction: QueuedAction?

    /// A request can still be cancelled while a previous dispatch is being reported.
    public var hasQueuedAction: Bool { queuedAction != nil }

    private var lastQueuedID: UInt64 = 0
    /// Counts published decisions, to notice a re-entrant one.
    private var decisionSerial: UInt64 = 0
    /// The engine's latest decision, to recognize one that only repeats it.
    private var lastDecision: CommandDecision?
    /// Counts requests begun, to notice a newer one begun by an observer.
    private var requestEpoch: UInt64 = 0
    /// The status ``store(_:)`` last stored, put back over an older decision.
    private var newestStatus = CommandStatus()

    /// Accessibility geometry the scope has not accepted yet (a transient
    /// `updateGeometry` failure). It is retried until accepted or replaced.
    private var unscopedGeometry: AccessibilityGeometry?
    private var geometryRetry: Task<Void, Never>?
    private var geometryRetryDeadline: UInt64?
    private var geometryRetries = 0
    /// Retry delays after a transient geometry failure (engine time).
    static let geometryRetryDelays: [UInt64] = [100_000_000, 250_000_000, 500_000_000, 1_000_000_000, 2_000_000_000]
    private var timer: Task<Void, Never>?
    private var timerDeadline: UInt64?
    private var signalTask: Task<Void, Never>?
    /// The newest generation whose work the engine has left: a decision at
    /// that generation or later was neither acting nor awaiting an approval.
    /// Input forwarded for it (or anything older) was observed before any
    /// later work existed, however late its signal is read.
    private var retiredGeneration: UInt64?

    /// - Parameters:
    ///   - accessibility: Scoped Accessibility (``AccessibilityService``).
    ///   - gate: The dispatch gate shared with `accessibility` and `takeover`.
    ///   - takeover: Physical input observation. Without it Act stays unavailable.
    ///   - assistant: Remote assistance (``ProviderCoordinator``), or nil for local only.
    ///   - imageSource: Scoped window images for payloads, or nil for text only.
    ///   - sequencer: The app's one ``CommandSequencer``, shared by every
    ///     session it creates over the same provider coordinator. Nil gives
    ///     this session its own (isolated; for tests and single sessions).
    public init(accessibility: any CommandAccessibility, gate: DispatchGate, takeover: TakeoverMonitor?,
                assistant: (any CommandRemoteAssistant)? = nil, imageSource: (any CommandImageSource)? = nil,
                clock: any CommandClock = SystemCommandClock(),
                configuration: CommandEngine.Configuration = CommandEngine.Configuration(),
                sequencer: CommandSequencer? = nil) throws(CommandEngineError) {
        engine = try CommandEngine(configuration: configuration)
        self.accessibility = accessibility
        self.gate = gate
        self.takeover = takeover
        self.assistant = assistant
        self.imageSource = imageSource
        self.clock = clock
        let sequencer = sequencer ?? CommandSequencer()
        self.sequencer = sequencer
        sequencerID = sequencer.register()
        reviewTimeout = configuration.approvalTimeout == 0 ? 30_000_000_000 : configuration.approvalTimeout
        if let takeover {
            let signals = takeover.signals
            signalTask = Task { [weak self] in
                for await signal in signals {
                    guard let self else { return }
                    self.receive(signal)
                }
            }
        }
    }

    /// Ends the session and stops listening to takeover signals. Call before releasing the session.
    public func shutdown() {
        stop()
        clearMeasurements()
        signalTask?.cancel()
        signalTask = nil
        gate.end()
    }

    // MARK: Session lifecycle

    /// Scopes Accessibility to `descriptor` and starts a fresh Guide session.
    /// Any previous session ends first. Returns whether a session is active.
    ///
    /// - Parameter capabilities: Target selection, capture, overlay, voice and
    ///   credential rows. The session itself owns the Accessibility and
    ///   takeover rows (trust, scope and ``TakeoverMonitor`` status).
    @discardableResult
    public func start(target descriptor: WindowDescriptor, geometry: AccessibilityGeometry, capabilities: CapabilitySnapshot) async -> Bool {
        if status.isActive || target != nil || openingScope != nil { stop() }
        dropQueuedAction()
        startEpoch &+= 1
        let epoch = startEpoch
        baseCapabilities = capabilities
        let accessibility = accessibility
        await scopeTail?.value
        guard epoch == startEpoch else { return false }
        let opening = Task { await accessibility.beginScope(for: descriptor, geometryRevision: geometry.revision) }
        openingScope = opening
        let scope = await opening.value
        guard epoch == startEpoch else { return false }
        openingScope = nil

        var failure: AccessibilityFailure?
        if case .failure(let error) = scope { failure = error }
        // An effect that may have happened in the previous session (reported
        // by its stop or a late dispatch report) stays visible until the user
        // starts a new request. Published once, complete.
        var next = CommandStatus()
        next.effectUncertain = status.effectUncertain
        next.accessibilityFailure = failure
        clearMeasurements()
        switch failure {
        case .windowGone?, .ownerChanged?, .ownProcess?:
            next.reason = .targetLost
            next.effect = .explain
            status = next
            enqueueEndScope()
            return false
        default:
            status = next
        }
        target = descriptor
        self.geometry = geometry
        clearUnscopedGeometry()
        targetToken = UUID().uuidString
        // Off the main actor: starting observation may wait for its thread.
        // A Stop meanwhile is queued behind it, so Stop always wins.
        await startTakeover(processID: descriptor.processID)
        guard epoch == startEpoch else { return false }
        let report = await accessibility.capabilityReport(geometry: geometry, takeover: takeover?.status ?? .unsupported)
        guard epoch == startEpoch else { return false }
        accessibilityReport = report
        // This session now owns the shared coordinator: anything a replaced
        // session queued after this point is skipped.
        if assistant != nil { enqueueGenerationChange(claim: true) { await $0.endScope() } }
        lastSessionID &+= 1
        let sessionID = lastSessionID
        let capabilities = effectiveCapabilities
        apply { [engine, clock] () throws(CommandEngineError) in try engine.setCapabilities(capabilities, now: clock.now()) }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.start(sessionID: sessionID, targetID: sessionID, now: clock.now()) }
        if status.isActive {
            apply { [engine, clock] () throws(CommandEngineError) in try engine.updateGeometry(revision: geometry.revision, now: clock.now()) }
        } else {
            releaseSession()
        }
        refreshOffer()
        return status.isActive
    }

    /// Stop: ends the session from any state. Always available.
    public func stop() {
        startEpoch &+= 1
        dropQueuedAction()
        gate.cancel(.requested)
        apply { [engine, clock] () throws(CommandEngineError) in try engine.stop(now: clock.now()) }
        if target != nil { releaseSession() }
        if openingScope != nil { enqueueEndScope() }
        cancelWork()
    }

    /// Replaces the app-owned capability rows (see ``start(target:geometry:capabilities:)``).
    public func updateCapabilities(_ capabilities: CapabilitySnapshot) {
        baseCapabilities = capabilities
        pushCapabilities()
    }

    /// The selected window moved or resized: a strictly newer revision and its frame.
    public func updateGeometry(_ newGeometry: AccessibilityGeometry) async {
        guard status.isActive, let current = geometry, newGeometry.revision > current.revision else { return }
        geometry = newGeometry
        if let highlight, highlight.geometryRevision < newGeometry.revision { self.highlight = nil }
        let epoch = startEpoch
        let previous = geometryUpdate
        let accessibility = accessibility
        let update = Task { () async -> Result<AccessibilityScope, AccessibilityFailure> in
            await previous?.value
            return await accessibility.updateGeometry(newGeometry)
        }
        geometryUpdate = Task { _ = await update.value }
        clearUnscopedGeometry()
        let result = await update.value
        guard epoch == startEpoch, status.isActive, geometry == newGeometry else { return }
        if case .failure(let failure) = result {
            status.accessibilityFailure = failure
            if Self.losesTarget(failure) { return targetLost() }
            // Transient (Accessibility lags the window server at the end of a
            // drag, or the window is briefly gone while minimizing): the scope
            // still has the old geometry. Retry, so later work never runs
            // against a scope that can only refuse it.
            unscopedGeometry = newGeometry
            scheduleGeometryRetry()
        }
        let report = await accessibility.capabilityReport(geometry: newGeometry, takeover: takeover?.status ?? .unsupported)
        guard epoch == startEpoch, status.isActive, geometry == newGeometry else { return }
        accessibilityReport = report
        pushCapabilities()
        apply { [engine, clock] () throws(CommandEngineError) in try engine.updateGeometry(revision: newGeometry.revision, now: clock.now()) }
    }

    /// Hands `unscopedGeometry` to Accessibility again, after any update in
    /// progress. On success the measured rows are refreshed. Returns whether
    /// the scope now has the session's geometry.
    @discardableResult
    private func resyncGeometry() async -> Bool {
        guard let pending = unscopedGeometry else { return true }
        let epoch = startEpoch
        let previous = geometryUpdate
        let accessibility = accessibility
        let update = Task { () async -> Result<AccessibilityScope, AccessibilityFailure> in
            await previous?.value
            return await accessibility.updateGeometry(pending)
        }
        geometryUpdate = Task { _ = await update.value }
        let result = await update.value
        guard epoch == startEpoch, status.isActive, geometry == pending, unscopedGeometry == pending else {
            return unscopedGeometry == nil
        }
        switch result {
        case .success:
            clearUnscopedGeometry()
            if status.accessibilityFailure == .geometryChanged || status.accessibilityFailure == .windowNotFound {
                status.accessibilityFailure = nil
            }
            let report = await accessibility.capabilityReport(geometry: pending, takeover: takeover?.status ?? .unsupported)
            guard epoch == startEpoch, status.isActive, geometry == pending else { return true }
            accessibilityReport = report
            pushCapabilities()
            return true
        case .failure(let failure):
            status.accessibilityFailure = failure
            if Self.losesTarget(failure) {
                clearUnscopedGeometry()
                targetLost()
            }
            return false
        }
    }

    private func scheduleGeometryRetry() {
        geometryRetry?.cancel()
        geometryRetry = nil
        geometryRetryDeadline = nil
        guard unscopedGeometry != nil, geometryRetries < Self.geometryRetryDelays.count else { return }
        let delay = Self.geometryRetryDelays[geometryRetries]
        geometryRetries += 1
        let now = clock.now()
        let deadline = now > UInt64.max - delay ? UInt64.max : now + delay
        geometryRetryDeadline = deadline
        let clock = clock
        geometryRetry = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self, self.geometryRetryDeadline == deadline else { return }
            self.geometryRetryDeadline = nil
            if await !self.resyncGeometry(), self.unscopedGeometry != nil { self.scheduleGeometryRetry() }
        }
    }

    private func clearUnscopedGeometry() {
        unscopedGeometry = nil
        geometryRetries = 0
        geometryRetryDeadline = nil
        geometryRetry?.cancel()
        geometryRetry = nil
    }

    /// Re-measures the Accessibility rows (trust, scope, focus tracking, Secure
    /// Event Input) and pushes them. Call when the app becomes active again or
    /// permissions may have changed.
    public func refreshCapabilities() async {
        guard status.isActive, let geometry = await settledGeometry() else { return }
        let epoch = startEpoch
        let report = await accessibility.capabilityReport(geometry: geometry, takeover: takeover?.status ?? .unsupported)
        guard epoch == startEpoch, status.isActive else { return }
        accessibilityReport = report
        pushCapabilities()
    }

    /// The selected window closed, its owner changed, or the screen locked or slept.
    public func targetLost() {
        dropCorrections()
        dropQueuedAction()
        guard status.isActive else { return }
        gate.cancel(.sessionEnded)
        baseCapabilities[.targetSelection] = .temporarilyUnavailable
        pushCapabilities()
    }

    /// Guide or Act. Act is refused (with the missing capability) unless every
    /// Act capability is available. Any change cancels active work.
    public func setMode(_ mode: CommandMode) {
        guard status.isActive else { return }
        // The engine's mode again is no change, and cancels nothing (an
        // observer can see a published status lag the engine's mode).
        if let current = try? engine.current(), current.mode == mode { return }
        // A correction is scoped to the mode it was armed in.
        cancelCorrection()
        dropQueuedAction()
        if status.state.isActing { gate.cancel(.requested) }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.setMode(mode, now: clock.now()) }
    }

    // MARK: Requests

    /// Only the edit event crosses the bridge. Draft contents stay in the field.
    public func draftEdited() {
        guard status.state == .ready else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.draftEdited(now: clock.now()) }
    }

    /// A typed request. Work in progress (a draft, an approval or a running
    /// task) is cancelled first, as Escape would.
    ///
    /// - Parameter scope: The ``requestScope`` read when the request was
    ///   started (nil: now). A request started for a correction that has
    ///   since been dropped changes nothing and is never sent.
    public func submit(_ text: String, modelFirst: Bool = false, scope: RequestScope? = nil) {
        let scope = scope ?? requestScope
        guard status.isActive, scope == requestScope else { return }
        switch status.state {
        case .listening:
            apply { [engine, clock] () throws(CommandEngineError) in try engine.cancelListening(now: clock.now()) }
        case .resolving, .executing, .verifying, .awaitingApproval:
            escape()
        default:
            break
        }
        // Presentation is cleared when the request actually starts: a late
        // report of the outstanding dispatch still belongs to the old one.
        afterOutstandingDispatch { [weak self] in
            guard let self, self.status.isActive, self.admits(scope, modelFirst: modelFirst) else { return }
            if self.status.state != .ready, self.status.state != .interrupted { self.escape() }
            self.modelFirstTask = modelFirst
            guard self.beginRequest(instruction: text) else { return }
            self.apply { [engine, clock] () throws(CommandEngineError) in
                try engine.submitRequest(text, source: .typed, modelFirst: modelFirst, now: clock.now())
            }
        }
    }

    /// Push to talk began (the panel button or the talk shortcut). Listening
    /// is bound to the ``requestScope`` of this moment: its transcript is
    /// submitted only while that scope still holds. Speech for a correction
    /// keeps the stopped goal until the correction is taken up: cancelling,
    /// a recognition failure, a timeout or a transcript the engine does not
    /// take up leave it as it was (resumable if the engine allows it).
    public func beginListening() {
        guard status.isActive else { return }
        let scope = requestScope
        if status.state.isActing || status.state == .awaitingApproval { escape() }
        afterOutstandingDispatch { [weak self] in
            guard let self, self.status.state == .ready || self.status.state == .interrupted, scope == self.requestScope else { return }
            self.listeningScope = scope
            // Superseded work is never kept, so it can never be resumed.
            let keep = scope.isCorrection && !self.requestSuperseded
            self.apply { [engine, clock] () throws(CommandEngineError) in
                keep ? try engine.beginListeningKeepingTask(now: clock.now()) : try engine.beginListening(now: clock.now())
            }
        }
    }

    /// The talk trigger went up. The final transcript may still arrive within
    /// the core's finalization window; a repeated release changes nothing.
    public func releaseListening() {
        // Released before listening could begin: it never begins.
        dropQueuedAction()
        guard status.state == .listening else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.releaseListening(now: clock.now()) }
    }

    /// The final transcript. Takes the same path as typed text. A transcript
    /// the engine does not take up (it came after the finalization deadline,
    /// or it was refused while the stopped goal was kept for it) changes
    /// nothing here either: the stopped goal, its correction context and an
    /// armed correction stay as they were. Nothing is put back afterwards, so
    /// whatever ends or replaces the work meanwhile (an engine error, or Stop
    /// or a new request from an observer) is never undone.
    public func submitTranscript(_ text: String, modelFirst: Bool = false) {
        guard status.isActive, status.state == .listening else { return }
        // Speech for a correction dropped meanwhile is discarded, never a new goal.
        guard admits(listeningScope, modelFirst: modelFirst) else { return cancelListening() }
        dropQueuedAction()
        apply({ [engine, clock] () throws(CommandEngineError) in
            try engine.submitRequest(text, source: .voice, modelFirst: modelFirst, now: clock.now())
        }, prepare: { d in
            // Only a transcript the engine took up starts a new request.
            guard d.reason != .voiceFailed, d.state != .interrupted else { return true }
            self.modelFirstTask = modelFirst
            return self.beginRequest(instruction: text)
        })
    }

    public func cancelListening() {
        dropQueuedAction()
        guard status.state == .listening else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.cancelListening(now: clock.now()) }
    }

    /// Recognition failed, audio was lost or overflowed: the draft is discarded.
    public func listeningFailed() {
        dropQueuedAction()
        guard status.state == .listening else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.listeningFailed(now: clock.now()) }
    }

    /// Routes a ``PushToTalkController`` outcome.
    public func submitVoiceOutcome(_ outcome: VoiceOutcome, modelFirst: Bool = false) {
        switch outcome {
        case .transcript(let transcript): submitTranscript(transcript.text, modelFirst: modelFirst)
        case .cancelled: cancelListening()
        case .failed: listeningFailed()
        }
    }

    // MARK: Approval, Escape and Resume

    /// Approves exactly `approval` once. Ignored unless it is the current approval.
    public func approve(_ approval: CommandApproval) {
        guard let current = self.approval, current.id == approval.id else { return }
        // The gate is cancelled on the input observer's thread before the
        // engine hears of a takeover (and the signal may have been dropped):
        // a takeover already seen there wins over Send.
        let generation = textReview.map(\.generation) ?? status.generation
        if let reason = gate.cancellation(forGeneration: generation), reason != .requested {
            return takenOverBeforeApproval()
        }
        if let review = textReview, review.approvalID == current.id { return approveReview(review) }
        let digest = current.kind == .payload ? (payload?.digest ?? 0) : 0
        self.approval = nil
        apply { [engine, clock] () throws(CommandEngineError) in try engine.approve(approvalID: current.id, payloadDigest: digest, now: clock.now()) }
    }

    public func reject(_ approval: CommandApproval) {
        guard let current = self.approval, current.id == approval.id else { return }
        if let review = textReview, review.approvalID == current.id { return endReview(review, .rejected) }
        self.approval = nil
        apply { [engine, clock] () throws(CommandEngineError) in try engine.reject(approvalID: current.id, now: clock.now()) }
    }

    /// End the previous request before waiting for a replacement. A capability
    /// change can advance the engine generation without replacing the task.
    public func supersedeRequest() {
        requestSuperseded = true
        if hasQueuedAction || status.state.isActing || status.state == .awaitingApproval { escape() }
        if status.canResume { status.canResume = false }
    }

    /// Escape: cancels a voice draft, rejects a pending approval or interrupts work.
    public func escape() {
        dropQueuedAction()
        guard status.isActive else { return }
        // A text payload under review is declined like any other approval.
        if let review = textReview { return endReview(review, .rejected) }
        if status.state.isActing { gate.cancel(.requested) }
        cancelWork()
        apply { [engine, clock] () throws(CommandEngineError) in try engine.escape(now: clock.now()) }
    }

    /// Resumes an interrupted task from a fresh query. Refused when an effect may have happened.
    public func resume() {
        guard !requestSuperseded, status.state == .interrupted else { return }
        // Resuming the stopped goal gives up its correction.
        cancelCorrection()
        // The core refuses resume until an outstanding dispatch is reported.
        afterOutstandingDispatch { [weak self] in
            guard let self, self.status.state == .interrupted else { return }
            guard self.beginRequest(resuming: true) else { return }
            self.apply { [engine, clock] () throws(CommandEngineError) in try engine.resume(now: clock.now()) }
        }
    }

    // MARK: Remote selection and consent

    /// Selects the connection and model for remote help (nil for none).
    /// Changing either clears consent and cancels remote work. Reporting the
    /// same pair again (new verification results, availability) keeps
    /// consent; losing image support clears image consent for good.
    ///
    /// - Parameter signedIn: The connection has a usable credential.
    public func selectModel(_ connection: ProviderConnection?, _ selection: ModelSelection?, signedIn: Bool) async {
        guard let assistant else { return }
        let binding = (connection != nil && selection?.connectionID == connection?.id) ? selection : nil
        let connection = binding == nil ? nil : connection
        // A different pair always advances the provider generation: withdraw
        // the offer now, so a prompt shown meanwhile cannot bind to the old pair.
        // The same connection is the same ID and kind (a label is display
        // text only), exactly as the coordinator and the core compare it.
        let samePair = Self.sameConnection(remote.connection, connection)
            && Self.sameModel(remote.selection, binding)
        let available = signedIn && binding?.capabilities.structuredProposals.isVerified == true
        // `remote` still shows the pair before any selection queued earlier:
        // while one is pending, this one is a change as well.
        let changing = !samePair || !available || selectionChanges > 0
        if changing {
            // Published before anything else, so an observer stops work
            // bound to the old pair's consent before the offer is withdrawn.
            selectionChanges += 1
            if !remote.isChangingSelection { remote.isChangingSelection = true }
        }
        dropQueuedAction()
        if !samePair || !available || !(binding?.capabilities.imageInput.isVerified ?? false) {
            // Consent (or image support) is withdrawn: no capture may start now.
            cancelImageAcquisition()
        }
        if !samePair || !available {
            generationChanges += 1
            refreshOffer()
            // A correction is bound to the selection and its availability: dropped now, before suspending.
            cancelCorrection()
        } else if binding?.capabilities.imageInput.isVerified != true, narrowImageConsent() {
            // Image support lost for the same pair: narrowed now, before
            // suspending, so nothing admitted meanwhile uses the wider grant.
            // The engine is told as `remoteSelected` tells it: it requests no
            // image, and other text-only model work keeps running.
            let ids = remoteBinding
            apply { [engine, clock] () throws(CommandEngineError) in
                try engine.setRemote(connectionID: ids.0, modelID: ids.1, available: available, supportsImages: false, now: clock.now())
            }
        }
        let sequencer = sequencer, me = sequencerID
        await enqueueRemote { [weak self] in
            // A replaced session never changes the selection of its replacement.
            let generation: ProviderGeneration
            if await sequencer.owns(me) {
                let selected = await assistant.select(connection, binding)
                if !available, binding != nil {
                    await assistant.revokeConsent()
                    generation = await assistant.generation
                } else {
                    generation = selected
                }
            } else {
                generation = await assistant.generation
            }
            await self?.remoteSelected(connection, binding, signedIn: signedIn, generation: generation,
                                       counted: !samePair || !available, changing: changing)
        }.value
    }

    /// Same connection ID and kind; the label never matters.
    static func sameConnection(_ a: ProviderConnection?, _ b: ProviderConnection?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): a.id == b.id && a.kind == b.kind
        default: false
        }
    }

    // The core must also see a format change as a new selection, so consent
    // and approvals cannot follow the model into a different request format.
    private static func sameModel(_ a: ModelSelection?, _ b: ModelSelection?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.binds(b) && a.capabilities.outputMode == b.capabilities.outputMode
    }

    /// Applies a selection on the remote queue, in the order selections were made.
    private func remoteSelected(_ connection: ProviderConnection?, _ binding: ModelSelection?, signedIn: Bool,
                                generation: ProviderGeneration, counted: Bool, changing: Bool) {
        if counted { generationChanges -= 1 }
        if changing { selectionChanges -= 1 }
        providerGeneration = generation
        let ids = binding.map { (remoteID("c/\($0.connectionID)"), remoteID("m/\($0.connectionID)/\($0.modelID)/\($0.capabilities.outputMode.rawValue)")) } ?? (0, 0)
        remoteBinding = ids
        let verified = binding?.capabilities.structuredProposals.isVerified ?? false
        let images = binding?.capabilities.imageInput.isVerified ?? false
        let selectionChanged = !Self.sameModel(remote.selection, binding)
            || !Self.sameConnection(remote.connection, connection)
        remote.connection = connection
        remote.selection = binding
        remote.isAvailable = signedIn && verified
        revalidateNumberedHighlight()
        if selectionChanged || !images || !remote.isAvailable { cancelImageAcquisition() }
        if selectionChanged || !remote.isAvailable {
            // Its numbers refer to the earlier model's answer.
            dropNumberedHighlight()
            forgetExchange()
            dropCorrections()
            remote.consentsToText = false
            remote.consentsToImages = false
            remote.reviewsText = false
            dropReview()
            clearMeasurements()
        }
        // The core re-validates flags for the same pair: losing image support
        // clears image consent for good (it does not return with the flag).
        // Consent actually narrowed is handled like the manual opt-out: the
        // follow-up exchange, any correction armed under the wider grant and
        // a corrected task end. Usually already done before the selection was queued.
        if !images { narrowImageConsent() }
        let available = remote.isAvailable
        // Availability can change without changing either ID. The engine
        // otherwise preserves its grant even after the UI has withdrawn it.
        if !available, status.isActive, !selectionChanged {
            apply { [engine, clock] () throws(CommandEngineError) in
                try engine.setConsent(connectionID: ids.0, modelID: ids.1, text: false, images: false, now: clock.now())
            }
        }
        apply { [engine, clock] () throws(CommandEngineError) in
            try engine.setRemote(connectionID: ids.0, modelID: ids.1, available: available, supportsImages: images, now: clock.now())
        }
        // Cleared only once consent and availability above describe the new pair.
        if remote.isChangingSelection, selectionChanges == 0 { remote.isChangingSelection = false }
        refreshOffer()
    }

    /// Grants remote help for this session, window, connection and model,
    /// after the user saw the consent prompt that `offer` was read for (see
    /// ``CommandRemoteState/consentOffer``). Images are a separate opt-in
    /// (ignored unless `offer.imagesAvailable`), and every image still needs
    /// its own approval.
    ///
    /// `reviewingText` is the user's choice to review text-only payloads too
    /// (default on). While it holds, every text-only payload of this consent
    /// stops at a payload approval with the exact prepared bytes, exactly like
    /// an image payload; off keeps the direct path (text is sent right after
    /// the engine's `payload_ready`).
    ///
    /// Nothing is granted unless the offer is still current at every step:
    /// when called, when its turn on the remote queue comes (after every
    /// selection, cancellation and scope change made before it), inside the
    /// coordinator (selection and generation checked atomically with the
    /// grant), and when the grant is recorded in the engine. A grant found
    /// stale after the coordinator recorded it is withdrawn again before any
    /// other provider call runs.
    ///
    /// - Throws: `.superseded` when the offer is stale (show a new prompt with
    ///   the current offer), `.cancelled` when the calling task was cancelled
    ///   (nothing is granted; the offer stays usable unless the coordinator
    ///   had already recorded the grant), `.requestInFlight` when images
    ///   would be added while a corrected task still holds its correction
    ///   context (nothing is granted; checked again at every step, and a
    ///   grant the coordinator already recorded is withdrawn), `.noSelection` without remote help,
    ///   `.consentRequired` when the engine refused the grant.
    public func grantConsent(_ offer: CommandConsentOffer, allowingImages: Bool,
                             reviewingText: Bool = true) async throws(ProviderFailure) {
        guard let assistant else { throw .noSelection }
        guard !Task.isCancelled else { throw .cancelled }
        guard isCurrent(offer) else { throw .superseded }
        let images = allowingImages && offer.imagesAvailable
        // Already granted on these exact terms: only the review choice of
        // this current prompt is applied.
        if remote.consentsToText, remote.consentsToImages == images {
            remote.reviewsText = reviewingText
            return
        }
        // Adding images would drop the corrected task's context while that
        // task can still continue, or become resumable once its dispatch is
        // reported. Removing them is never held back.
        if widensOverCorrection(images) { throw .requestInFlight }

        let cancelled = OSAllocatedUnfairLock(initialState: false)
        if remote.consentsToImages && !images {
            // Narrow local authority before yielding. The coordinator update
            // below cancels its own work, so don't queue a competing cancel.
            cancelRemoteWork(notifyProvider: false)
            if let failure = commitGrant(offer, images: false, reviewingText: reviewingText, cancelled: cancelled) {
                throw failure
            }
        }
        let grant = enqueueRemote { [weak self] () async -> ProviderFailure? in
            guard let self else { return .cancelled }
            // Everything queued earlier has now been applied.
            if let failure = await self.grantRefusal(offer, cancelled: cancelled) { return failure }
            if await self.widensOverCorrection(images) { return .requestInFlight }
            guard await self.ownsCoordinator() else { return .superseded }
            do throws(ProviderFailure) {
                try await assistant.grantConsent(targetToken: offer.targetToken, allowsImages: images,
                                                 expectedSelection: offer.selection,
                                                 expectedGeneration: offer.providerGeneration)
            } catch {
                // Stale in the coordinator (another caller changed it): learn
                // the generation so the next offer can bind to it.
                await self.observeGeneration(await assistant.generation)
                return error
            }
            let generation = await assistant.generation
            if let failure = await self.commitGrant(offer, images: images, reviewingText: reviewingText, cancelled: cancelled) {
                // Withdraw before any later provider call can use it.
                await assistant.revokeConsent()
                await self.grantWithdrawn(offer)
                await self.observeGeneration(await assistant.generation)
                return failure
            }
            await self.observeGeneration(generation)
            return nil
        }
        let failure = await withTaskCancellationHandler {
            await grant.value
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        if let failure { throw failure }
    }

    public func revokeConsent() async {
        // Withdrawn now: a capture in progress never reaches the screenshot.
        cancelImageAcquisition()
        forgetExchange()
        dropCorrections()
        remote.consentsToText = false
        remote.consentsToImages = false
        remote.reviewsText = false
        dropReview()
        clearMeasurements()
        if status.isActive {
            let ids = remoteBinding
            apply { [engine, clock] () throws(CommandEngineError) in
                try engine.setConsent(connectionID: ids.0, modelID: ids.1, text: false, images: false, now: clock.now())
            }
        }
        guard assistant != nil else { return }
        // The coordinator cancels prepared and running work with the consent.
        cancelRemoteWork(notifyProvider: false)
        await enqueueGenerationChange { assistant in
            await assistant.revokeConsent()
            return await assistant.generation
        }.value
    }

    /// Whether this session owns the shared coordinator (inside a queued call).
    private func ownsCoordinator() -> Bool {
        sequencer.owns(sequencerID)
    }

    /// Whether `offer` is exactly what is offered now.
    private func isCurrent(_ offer: CommandConsentOffer) -> Bool {
        remote.consentOffer == offer && status.isActive && targetToken == offer.targetToken && lastSessionID == offer.sessionID
    }

    private func grantRefusal(_ offer: CommandConsentOffer, cancelled: OSAllocatedUnfairLock<Bool>) -> ProviderFailure? {
        if cancelled.withLock({ $0 }) { return .cancelled }
        return isCurrent(offer) ? nil : .superseded
    }

    /// Records a grant the coordinator accepted in the engine, if the offer is
    /// still current and the caller still wants it. Returns why not otherwise.
    private func commitGrant(_ offer: CommandConsentOffer, images: Bool, reviewingText: Bool,
                             cancelled: OSAllocatedUnfairLock<Bool>) -> ProviderFailure? {
        if let refusal = grantRefusal(offer, cancelled: cancelled) { return refusal }
        // A corrected task resumed, or a correction started, while the coordinator recorded the grant.
        if widensOverCorrection(images) { return .requestInFlight }
        let ids = remoteBinding
        let decision = apply { [engine, clock] () throws(CommandEngineError) in
            try engine.setConsent(connectionID: ids.0, modelID: ids.1, text: true, images: images, now: clock.now())
        }
        guard let decision, decision.reason == .consentChanged else { return .consentRequired }
        forgetExchange()
        // A correction is bound to the grant it was armed under.
        dropCorrections()
        remote.consentsToText = true
        remote.consentsToImages = decision.flags.contains(.includeImage)
        if !remote.consentsToImages { cancelImageAcquisition() }
        remote.reviewsText = reviewingText
        return nil
    }

    /// The coordinator's grant was withdrawn: the engine must not keep any
    /// consent for this session either (fail closed).
    private func grantWithdrawn(_ offer: CommandConsentOffer) {
        guard status.isActive, lastSessionID == offer.sessionID, targetToken == offer.targetToken else { return }
        cancelImageAcquisition()
        forgetExchange()
        dropCorrections()
        remote.consentsToText = false
        remote.consentsToImages = false
        remote.reviewsText = false
        dropReview()
        let ids = remoteBinding
        apply { [engine, clock] () throws(CommandEngineError) in
            try engine.setConsent(connectionID: ids.0, modelID: ids.1, text: false, images: false, now: clock.now())
        }
    }

    // MARK: Provider generation and the consent offer

    /// Queues a provider call that changes the generation. The offer is
    /// withdrawn until it has run, then re-issued for the new generation.
    ///
    /// With `claim`, this session takes the shared coordinator over in that
    /// turn of the queue (a new scope). Otherwise the call is skipped when
    /// another session owns the coordinator by then: a replaced session's
    /// late cancellation, revocation or end of scope never reaches its
    /// successor's consent, prepared payload or transfer.
    @discardableResult
    private func enqueueGenerationChange(claim: Bool = false,
                                         _ operation: @escaping @Sendable (any CommandRemoteAssistant) async -> ProviderGeneration) -> Task<Void, Never> {
        guard let assistant else { return Task {} }
        generationChanges += 1
        refreshOffer()
        let sequencer = sequencer, me = sequencerID
        return enqueueRemote { [weak self] in
            if claim { await sequencer.claim(me) }
            let generation: ProviderGeneration
            if await sequencer.owns(me) {
                generation = await operation(assistant)
            } else {
                generation = await assistant.generation
            }
            await self?.generationChanged(to: generation)
        }
    }

    private func generationChanged(to generation: ProviderGeneration) {
        generationChanges -= 1
        observeGeneration(generation)
    }

    private func observeGeneration(_ generation: ProviderGeneration) {
        providerGeneration = generation
        refreshOffer()
    }

    /// Publishes what a consent prompt would bind to now. Keeps the same offer
    /// (and `id`) while nothing it binds changes, so re-reporting the same
    /// selection does not invalidate a prompt on screen.
    private func refreshOffer() {
        guard assistant != nil, status.isActive, let token = targetToken, generationChanges == 0, selectionChanges == 0,
              remote.isAvailable,
              let connection = remote.connection, let selection = remote.selection, let generation = providerGeneration else {
            if remote.consentOffer != nil { remote.consentOffer = nil }
            return
        }
        if let current = remote.consentOffer, current.sessionID == lastSessionID, current.targetToken == token,
           current.connection == connection, current.selection == selection, current.providerGeneration == generation {
            return
        }
        lastOfferID &+= 1
        remote.consentOffer = CommandConsentOffer(id: lastOfferID, connection: connection, selection: selection,
                                                  providerGeneration: generation, sessionID: lastSessionID, targetToken: token)
    }

    // MARK: Decisions

    /// Calls the engine and handles its decision. Engine errors stop the affected work.
    ///
    /// - Parameter annotate: Presentation that belongs to this decision (a
    ///   provider failure, how a review ended), published with it, never after.
    /// - Parameter prepare: Runs once the decision's own bookkeeping is done,
    ///   before it is reported and published (a request the engine took up
    ///   clears the previous one's presentation). Preparing may publish, and
    ///   so re-enter: it returns false when the request it began was
    ///   superseded meanwhile, and the decision is then never presented.
    @discardableResult
    private func apply(_ call: () throws(CommandEngineError) -> CommandDecision,
                       annotate: ((inout CommandStatus) -> Void)? = nil,
                       prepare: ((CommandDecision) -> Bool)? = nil) -> CommandDecision? {
        applyDepth += 1
        let result: CommandDecision?
        do throws(CommandEngineError) {
            let decision = try call()
            if let latest = lastDecision, decision.repeats(latest) {
                // Nothing to do (the current mode again, unchanged capabilities
                // from an observer): handling it would only displace the
                // decision it repeats, which may still be in progress.
                onDecision?(decision)
            } else {
                lastDecision = decision
                handle(decision, annotate: annotate, prepare: prepare)
            }
            result = decision
        } catch {
            fail(error)
            result = nil
        }
        applyDepth -= 1
        if applyDepth == 0 { dropCorrectionOutsideMode() }
        return result
    }

    /// Engine calls in progress (an observer can re-enter `apply`).
    private var applyDepth = 0

    /// Settles the decision's own bookkeeping, then prepares, reports and
    /// publishes it. Preparing, reporting and publishing may re-enter (Stop
    /// or a new request from an observer): a decision handled meanwhile is
    /// newer and owns the session, so the rest of this one is skipped.
    private func handle(_ d: CommandDecision, annotate: ((inout CommandStatus) -> Void)? = nil,
                        prepare: ((CommandDecision) -> Bool)? = nil) {
        let entry = decisionSerial
        settle(d)
        guard entry == decisionSerial, prepare?(d) ?? true, entry == decisionSerial else { return superseded(d) }
        onDecision?(d)
        guard entry == decisionSerial else { return superseded(d) }

        // The whole decision is published at once: observers that act on a
        // state (the app ends the session on `inactive`) always see its own
        // reason, capability, message and uncertainty, never the previous one.
        var next = status
        next.state = d.state
        next.mode = d.mode
        next.generation = d.generation
        Self.applyOutcomeFlags(d, to: &next)
        if requestSuperseded { next.canResume = false }
        if !d.isStale {
            if d.flags.contains(.stepVerified) {
                next.verifiedSteps += 1
                recordVerifiedStep()
            }
            switch d.effect {
            case .none:
                if d.reason != .none { Self.record(d, in: &next) }
            case .highlight, .clarify, .explain, .complete, .interrupted, .requestApproval, .ended:
                Self.record(d, in: &next)
            case .queryElements, .readFacts, .prepareDispatch, .verify, .preparePayload:
                if d.reason != .none { Self.record(d, in: &next) } else { next.effect = d.effect }
            case .perform, .transmit:
                next.effect = d.effect
            }
            annotate?(&next)
        }
        let superseded = publish(next)
        guard !d.isStale else { return }
        // Publishing may re-enter (Stop from an observer): a newer decision
        // then owns the presentation. A PERFORM was dispatched when settled.

        switch d.effect {
        case .none, .complete, .interrupted, .perform:
            break
        case .highlight:
            if !superseded { showHighlight(d) }
        case .clarify, .explain:
            if !superseded { loadCandidates(d) }
        case .requestApproval:
            if !superseded { showApproval(d) }
        case .ended:
            if !superseded || target != nil { releaseSession() }
        case .queryElements, .readFacts, .prepareDispatch, .verify, .preparePayload:
            if !superseded { spawn(cancellable: true) { [weak self] in await self?.run(d) } }
        case .transmit:
            if !superseded { transmit(d) }
        }
    }

    /// The decision's own bookkeeping, done before any observer hears of it,
    /// so that one replacing the work (Stop, a new request) never skips it
    /// and it never lands on that newer work. A PERFORM is outstanding from
    /// here on: a request an observer starts waits for its report (the gate
    /// refuses the dispatch if it is stale, and it is always reported). Then
    /// its cleanup, gate and deadline. A cleanup step can publish or call a
    /// hook: a decision handled meanwhile is newer and owns the rest.
    private func settle(_ d: CommandDecision) {
        if d.effect == .perform, !d.isStale { dispatch(d) }
        let entry = decisionSerial
        // A text review is only good while the engine still waits for exactly
        // that payload: any newer generation or any end of the task drops it.
        if let review = textReview, d.generation != review.generation || (!d.isStale && d.state != .resolving) {
            dropReview()
        }
        guard entry == decisionSerial, applyCleanup(d.cleanup) else { return }
        // Only a decision that ends the work retires its generation; moving on
        // to newer acting work does not (a takeover of it is still to be heard).
        if !d.state.isActing, d.state != .awaitingApproval, d.generation >= retiredGeneration ?? 0 {
            retiredGeneration = d.generation
        }
        syncGate(state: d.state, generation: d.generation)
        schedule(d.deadline)
        listeningKeepsTask = d.state == .listening && d.flags.contains(.resumable)
    }

    /// A newer decision was handled while `d` was settled, prepared or
    /// reported, and owns the session and its presentation. Only an end is
    /// still carried out, unless that newer decision released the session.
    private func superseded(_ d: CommandDecision) {
        if d.effect == .ended, target != nil { releaseSession() }
    }

    /// Runs a PERFORM. Outstanding for every session until reported.
    private func dispatch(_ d: CommandDecision) {
        if let action = d.action { lastPerformed = (action, d.direction, d.elementID) }
        let sequencer = sequencer
        let dispatch = sequencer.beginDispatch()
        let task = spawn { [weak self] in
            await self?.perform(d)
            sequencer.endDispatch(dispatch)
        }
        sequencer.track(dispatch, task)
        performs[d.actionID] = task
    }

    /// Publishes the status of a new decision.
    /// - Returns: Whether an observer published a newer one meanwhile (see ``store(_:)``).
    private func publish(_ next: CommandStatus) -> Bool {
        decisionSerial &+= 1
        return store(next)
    }

    /// Stores `next`, unless an observer publishes a newer decision while it
    /// is delivered: `@Published` delivers a value before storing it, so this
    /// store would overwrite that decision (Stop would leave the session
    /// active). The newer status is put back instead. An end stays as
    /// published when the newer decision only ends the ended session again
    /// (the app stops the session it sees end).
    /// - Returns: Whether a newer decision was published meanwhile.
    @discardableResult
    private func store(_ next: CommandStatus) -> Bool {
        var serial = decisionSerial
        status = next
        guard serial != decisionSerial else {
            newestStatus = status
            return false
        }
        if next.state == .inactive, newestStatus.state == .inactive {
            newestStatus = status
            return true
        }
        repeat {
            serial = decisionSerial
            status = newestStatus
        } while serial != decisionSerial
        return true
    }

    private static func record(_ d: CommandDecision, in status: inout CommandStatus) {
        status.reason = d.reason
        status.effect = d.effect
        status.intent = d.intent
        status.capability = d.capability
        status.payloadReviewEnd = nil
        if !d.reason.isProviderFailure { status.providerFailure = nil }
    }

    /// Resumability and uncertain effects, from every decision: stale ones
    /// (a late `SUBMITTED` report), `ENDED`, session start, mode and provider
    /// changes and decisions without a reason included. Uncertainty is cleared
    /// only when the engine says the interrupted work had no effect
    /// (`RESUMABLE`), or when the user starts a new request or resumes.
    private static func applyOutcomeFlags(_ d: CommandDecision, to status: inout CommandStatus) {
        // A draft spoken for a correction ended and returned to the task it kept.
        let returned = d.state == .interrupted && d.flags.contains(.resumable)
        let interruption = d.effect == .interrupted || d.reason == .interrupted || d.reason == .resumeNotAllowed || returned
        if d.flags.contains(.uncertainEffect) {
            status.effectUncertain = true
        } else if interruption, d.flags.contains(.resumable) {
            status.effectUncertain = false
        }
        if d.state != .interrupted {
            status.canResume = false
        } else if interruption {
            status.canResume = d.flags.contains(.resumable)
        }
    }

    /// Clears per-request presentation before a new request or resume. The
    /// request's own state is set first and published last: each publication
    /// can re-enter, and Stop or a newer request from an observer then owns
    /// the session. That tears down or replaces this state, and nothing more
    /// of this request is published or started.
    /// - Parameter instruction: The new request's text (nil when resuming).
    /// - Returns: Whether the request still begins (false: superseded).
    @discardableResult
    private func beginRequest(resuming: Bool = false, instruction: String? = nil) -> Bool {
        requestEpoch &+= 1
        let request = requestEpoch
        requestSuperseded = false
        let corrected = resuming ? nil : takeCorrection()
        payload = nil
        payloadImage = nil
        observedFocus = .unknown
        lastPerformed = nil
        if !resuming {
            taskSentImage = false
            priorOutcomes = []
            // A correction carries its own context, never an earlier exchange.
            taskContext = corrected == nil && modelFirstTask && remote.consentsToText ? previousExchange : nil
            previousExchange = nil
            taskGoal = modelFirstTask ? instruction?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            taskCorrection = corrected?.0
        }
        let publications: [() -> Void] = [
            { if self.armedCorrection == nil, self.correction != nil { self.correction = nil } },
            {
                // Read now: a decision handled by an observer is never overwritten.
                var next = self.status
                if !resuming { next.verifiedSteps = 0 }
                next.modelExplanation = nil
                next.explainedNumberedList = nil
                next.providerFailure = nil
                next.accessibilityFailure = nil
                next.engineError = nil
                next.effectUncertain = false
                next.payloadReviewEnd = nil
                self.store(next)
            },
            { self.clearMeasurements() },
            { if !self.candidates.isEmpty { self.candidates = [] } },
            { if !resuming, self.hasFollowUpContext { self.hasFollowUpContext = false } },
            { if !resuming, self.correctedGoal != corrected?.1 { self.correctedGoal = corrected?.1 } },
        ]
        for publish in publications {
            publish()
            guard request == requestEpoch, status.isActive else { return false }
        }
        return true
    }

    /// Reports the verified step to the model's next request
    /// (see ``CommandRemotePayload/verifiedOutcome(_:direction:element:)``).
    private func recordVerifiedStep() {
        guard let (action, direction, elementID) = lastPerformed else { return }
        lastPerformed = nil
        guard let outcome = CommandRemotePayload.verifiedOutcome(action, direction: direction, element: elements[elementID])
        else { return }
        priorOutcomes = Array((priorOutcomes + [outcome]).suffix(ProviderRequestLimits.priorOutcomeCount))
    }

    /// Applies `cleanup` in order. A step can publish or call a hook, and so
    /// re-enter: once a newer decision is handled meanwhile, the remaining
    /// steps would clean up that newer work, and are skipped.
    /// - Returns: Whether no newer decision was handled meanwhile.
    private func applyCleanup(_ cleanup: CommandCleanup) -> Bool {
        let steps: [(CommandCleanup, () -> Void)] = [
            (.hideHighlight, { self.highlight = nil }),
            ([.discardApproval, .discardPayload], { self.dropReview() }),
            (.discardApproval, { self.approval = nil }),
            (.discardPayload, { self.payload = nil }),
            (.cancelProvider, { self.cancelRemoteWork() }),
            (.cancelAudio, { self.onCancelAudio?() }),
            (.releaseCapture, { self.onReleaseCapture?() }),
        ]
        let entry = decisionSerial
        for (flags, step) in steps where !cleanup.isDisjoint(with: flags) {
            guard entry == decisionSerial else { return false }
            step()
        }
        return entry == decisionSerial
    }

    private func fail(_ error: CommandEngineError) {
        lastDecision = nil
        var next = status
        next.engineError = error
        if error.isFatal {
            gate.end()
            next.state = .inactive
            _ = publish(next)
            releaseSession()
            return
        }
        // The core cancels a task whose data it rejected; mirror its state.
        guard let current = try? engine.current() else {
            status = next
            return
        }
        next.state = current.state
        next.mode = current.mode
        next.generation = current.generation
        _ = publish(next)
        if let review = textReview, review.generation != current.generation || current.state != .resolving { dropReview() }
        syncGate(state: current.state, generation: current.generation)
        if !current.state.isActing, current.state != .awaitingApproval { approval = nil }
    }

    // MARK: Native gate

    /// Arms the gate for the engine's generation: acting while resolving,
    /// executing or verifying, suspended while awaiting approval, idle
    /// otherwise. A newer generation supersedes (and so cancels) the old one;
    /// a natively cancelled generation never re-arms.
    private func syncGate(state: CommandState, generation: UInt64) {
        var phase: DispatchGate.Phase = state.isActing ? .acting : (state == .awaitingApproval ? .awaitingApproval : .idle)
        // A text payload under review waits for the user like any approval
        // (nothing can be dispatched while the engine waits for a payload),
        // so pointer travel to the panel does not cancel it.
        if state == .resolving, textReview?.generation == generation { phase = .awaitingApproval }
        // A request waiting for an outstanding dispatch watches for takeover
        // the same way (no dispatch is ever authorized in this phase).
        if phase == .idle, queuedAction != nil, state != .inactive { phase = .awaitingApproval }
        gate.arm(generation: generation, phase: phase)
    }

    /// The input observer cancels the gate on its own thread before the engine
    /// hears about it. When the engine is still acting or awaiting an approval
    /// in that generation, interrupt it now, so later steps (and Send) are
    /// refused by the engine as well.
    private func reconcileGate() {
        let gateState = gate.state
        guard let reason = gateState.cancellation, !gateState.isEnded,
              let current = try? engine.current(), current.generation == gateState.generation else { return }
        if reason == .observationLost { pushCapabilities() }
        guard let now = try? engine.current(), now.generation == gateState.generation,
              now.state.isActing || now.state == .awaitingApproval else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.escape(now: clock.now()) }
    }

    /// Send after a takeover the gate saw first: nothing is approved or sent;
    /// the task is interrupted as the takeover would have.
    private func takenOverBeforeApproval() {
        dropReview()
        approval = nil
        guard let current = try? engine.current(), current.state.isActing || current.state == .awaitingApproval else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.escape(now: clock.now()) }
    }

    /// A key press in another app that input observation could not attribute
    /// there: a global shortcut (Show Swoop) that the window server delivers
    /// to Swoop's own process, which the monitor exempts like a key in the
    /// panel. Call it synchronously when the shortcut fires, before Swoop
    /// activates or shows anything.
    ///
    /// It is decided exactly as such a key press observed by the monitor:
    /// the same gate step, then the same signals in the same order, handled
    /// now instead of from the lossy stream. Acting work is interrupted (and
    /// may be resumed as after any takeover), a pending approval or text
    /// review is withdrawn, a request waiting for an outstanding dispatch or
    /// for a focus hand-back never starts, and the gate counts the press as
    /// typing, which ends hands-free and discards a later transcript of its
    /// turn. The gate counts it also while input observation is not running.
    /// Nothing about the key is kept.
    ///
    /// When observation already took this press (or earlier input) over (the
    /// gate was cancelled first), the gate is not cancelled again, but that
    /// recorded takeover is reconciled now, exactly as its `.cancelled`
    /// notice would be: the monitor's notices are lossy and can all have been
    /// pushed out by typing notices. Work already interrupted or retired is
    /// not interrupted a second time, by this or by the late notices.
    public func keyPressedOutsideSwoop() {
        let now: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
        let key = ObservedInput(kind: .key, destination: .otherApplication, provenance: .physical, isRelease: false,
                                uptimeNanoseconds: now())
        let decided = gate.handleInput(key, isExempt: false, now: now)
        if let cancelled = decided.cancelled {
            receive(.cancelled(generation: cancelled, reason: .userInput))
        } else if let recorded = gate.cancellation(forGeneration: decided.generation),
                  recorded == .userInput || recorded == .observationLost {
            receive(.cancelled(generation: decided.generation, reason: recorded))
        }
        if decided.phase != .idle { receive(.input(key, generation: decided.generation)) }
        if decided.phase == .idle, decided.typed { receive(.typing) }
    }

    private func receive(_ signal: TakeoverSignal) {
        guard status.isActive else { return }
        // Any notice may follow input that moved the controls. Notices can be
        // coalesced or dropped; the gate's revision is what is compared.
        revalidateNumberedHighlight()
        switch signal {
        case .input(let input, let generation):
            // Signals arrive late: input observed for work the engine already
            // left (reconciled from the gate, Send or Escape) can be read
            // after a Resume or a new request. It was observed before that
            // work existed and must not interrupt it. Each input carries its
            // own gate generation, so this never depends on which other
            // signals were read or dropped.
            if let retiredGeneration, generation <= retiredGeneration { return }
            // The engine lets pointer travel through while it awaits an
            // approval; a text review is one, but the engine sees `resolving`.
            // Anything else (a click, key or scroll outside the panel) is
            // forwarded and interrupts, which drops the review: nothing is sent.
            if textReview != nil, input.kind == .pointerMove { return }
            // Observed only because a queued request armed the gate: the
            // engine has no task to interrupt (the cancellation drops it).
            if queuedAction != nil, !status.state.isActing, status.state != .awaitingApproval { return }
            apply { [engine, clock] () throws(CommandEngineError) in try engine.input(input, now: clock.now()) }
        case .cancelled(let generation, let reason):
            // A takeover while a request waits for an outstanding dispatch:
            // the user took the window back, so the request never starts.
            if let queued = queuedAction, generation >= queued.generation, reason != .requested { dropQueuedAction() }
            reconcileGate()

        case .typing:
            onTyping?()
        case .scrolled:
            break
        }
    }

    // MARK: Capabilities

    /// The app's rows plus the measured Accessibility rows. Takeover also
    /// follows the monitor live, so losing input observation is never masked
    /// by an older measurement.
    private var effectiveCapabilities: CapabilitySnapshot {
        var capabilities = baseCapabilities
        let live = Self.status(takeover?.status ?? .unsupported)
        var report = accessibilityReport
            ?? AccessibilityCapabilityReport(trusted: false, scopeResolved: false, focusTracking: false, takeover: .unsupported)
        if report.takeoverDetection == .available { report.takeoverDetection = live }
        report.apply(to: &capabilities)
        return capabilities
    }

    private static func status(_ observation: InputObservationStatus) -> CapabilityStatus {
        switch observation {
        case .available: .available
        case .permissionRequired: .permissionRequired
        case .unsupported: .unsupported
        case .temporarilyUnavailable: .temporarilyUnavailable
        }
    }

    private func pushCapabilities() {
        revalidateNumberedHighlight()
        let capabilities = effectiveCapabilities
        apply { [engine, clock] () throws(CommandEngineError) in try engine.setCapabilities(capabilities, now: clock.now()) }
    }

    // MARK: Deadlines

    /// Polls exactly at the latest decision's deadline. Every decision reports
    /// the engine's current next deadline, so the newest one always wins.
    private func schedule(_ deadline: UInt64?) {
        guard deadline != timerDeadline else { return }
        timer?.cancel()
        timer = nil
        timerDeadline = deadline
        guard let deadline else { return }
        let clock = clock
        timer = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled else { return }
            self?.deadlineReached(deadline)
        }
    }

    private func deadlineReached(_ deadline: UInt64) {
        guard timerDeadline == deadline else { return }
        timerDeadline = nil
        timer = nil
        guard status.isActive else { return }
        // A review ends no later than the task budget: report it first, so
        // the user learns the review expired rather than "took too long".
        expireReviewIfDue()
        guard status.isActive else { return }
        apply { [engine, clock] () throws(CommandEngineError) in try engine.poll(now: clock.now()) }
    }

    // MARK: Effects

    /// The geometry to use, after any Accessibility geometry update in progress.
    /// A geometry the scope refused transiently is handed to it once more first.
    private func settledGeometry() async -> AccessibilityGeometry? {
        await geometryUpdate?.value
        if unscopedGeometry != nil, unscopedGeometry == geometry { await resyncGeometry() }
        return geometry
    }

    private func run(_ d: CommandDecision) async {
        guard let geometry = await settledGeometry(), isCurrent(d), !Task.isCancelled else { return }
        switch d.effect {
        case .queryElements:
            var used = geometry
            // Sampled before the read: input during it makes the snapshot stale.
            let takeovers = gate.state.takeoverRevision
            var result = await accessibility.snapshot(generation: d.generation, geometry: used)
            if case .failure(.geometryChanged) = result, let latest = await settledGeometry(), latest.revision > used.revision {
                used = latest
                result = await accessibility.snapshot(generation: d.generation, geometry: used)
            }
            reconcileGate()
            guard isCurrent(d) else { return }
            switch result {
            case .success(let snapshot):
                // A shown numbered highlight is checked against the snapshot it came from.
                revalidateNumberedHighlight()
                let previous = (elements, elementsRevision, observedFocus, elementsTakeoverRevision)
                observedFocus = snapshot.focus
                elements = Dictionary(snapshot.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                elementsRevision = snapshot.geometryRevision
                elementsTakeoverRevision = takeovers
                let decision = apply { [engine, clock] () throws(CommandEngineError) in
                    try engine.submitElements(snapshot, requestID: d.requestID, generation: d.generation, now: clock.now())
                }
                if decision?.isStale ?? true { (elements, elementsRevision, observedFocus, elementsTakeoverRevision) = previous }
            case .failure(let failure):
                accessibilityFailed(failure, during: d, geometry: used)
            }
        case .readFacts, .prepareDispatch, .verify:
            guard let action = d.action else { return }
            let purpose: AccessibilityFactsPurpose = d.effect == .verify
                ? .verification(actionID: d.actionID, generation: d.generation) : .precondition
            let result = await accessibility.facts(for: d.elementID, content: action.factsContent,
                                                   geometry: geometry, purpose: purpose)
            reconcileGate()
            guard isCurrent(d) else { return }
            switch result {
            case .success(let facts):
                // Bind both the button and the submission destination to what
                // the user saw, even when the element ID and contents survive.
                let plannedLabel = elements[d.elementID]?.label
                let labelChanged = (action == .press && !Self.sameLabel(facts.label, plannedLabel))
                    || (action == .confirmField && facts.label != plannedLabel)
                switch d.effect {
                case .readFacts:
                    apply { [engine, clock] () throws(CommandEngineError) in
                        try engine.submitFacts(facts, requestID: d.requestID, generation: d.generation, labelChanged: labelChanged, now: clock.now())
                    }
                case .prepareDispatch:
                    authorized[d.actionID] = facts
                    let decision = apply { [engine, clock] () throws(CommandEngineError) in
                        try engine.authorizeDispatch(facts, actionID: d.actionID, generation: d.generation, labelChanged: labelChanged, now: clock.now())
                    }
                    if decision?.effect != .perform { authorized[d.actionID] = nil }
                default:
                    apply { [engine, clock] () throws(CommandEngineError) in
                        try engine.submitEvidence(facts, actionID: d.actionID, generation: d.generation, now: clock.now())
                    }
                }
            case .failure(let failure):
                // Unreadable evidence is inconclusive: wait for the re-query or
                // the verification deadline ("Couldn't verify").
                if d.effect == .verify, !Self.losesTarget(failure), failure != .notTrusted { return }
                accessibilityFailed(failure, during: d, geometry: geometry)
            }
        case .preparePayload:
            await preparePayload(d)
        default:
            break
        }
    }

    /// The dispatch boundary on the adapter side: one native primitive through
    /// Accessibility, which re-reads the target and checks the gate for this
    /// exact generation immediately before the call.
    private func perform(_ d: CommandDecision) async {
        let facts = authorized.removeValue(forKey: d.actionID)
        var primitive: NativePrimitive?
        switch d.action {
        case .focus?: primitive = .focus
        case .scroll?: primitive = d.direction.map(NativePrimitive.scroll)
        case .openMenu?: primitive = .openMenu
        case .insertText?: primitive = (try? engine.text(for: d.actionID)).flatMap { $0 }.map(NativePrimitive.insertText)
        case .press?: primitive = .press
        case .confirmField?: primitive = .confirmField
        case nil: primitive = nil
        }
        let geometry = await settledGeometry()
        reconcileGate()
        var submitted = false
        if let primitive, let facts, let geometry {
            let request = NativeDispatchRequest(generation: d.generation, actionID: d.actionID, elementID: d.elementID,
                                                primitive: primitive, geometry: geometry, authorized: facts)
            let report = await accessibility.perform(request)
            if case .submitted = report.outcome { submitted = true }
            // A takeover during the call interrupts first; the report below
            // then only records whether the interrupted step may have happened.
            reconcileGate()
        }
        performs[d.actionID] = nil
        apply { [engine, clock] () throws(CommandEngineError) in try engine.reportDispatch(actionID: d.actionID, submitted: submitted, now: clock.now()) }
    }

    /// Runs `body` once every outstanding dispatch, of this session or any
    /// other one sharing the sequencer, has been reported. The core refuses
    /// new requests while a PERFORM result is outstanding (ABI v2), and a
    /// replaced session's native effect must never overlap new work; the
    /// dispatcher always reports, so the wait is bounded by one Accessibility
    /// call. Only the latest request waits: anything the user does meanwhile
    /// (see ``QueuedAction``) drops it, and a dropped request never runs.
    private func afterOutstandingDispatch(_ body: @escaping @MainActor () -> Void) {
        dropQueuedAction()
        guard sequencer.hasOutstandingDispatch else { return body() }
        lastQueuedID &+= 1
        let id = lastQueuedID
        let epoch = startEpoch
        let sequencer = sequencer
        let task = spawn { [weak self] in
            await sequencer.waitForDispatches()
            guard let self, let queued = self.queuedAction, queued.id == id else { return }
            self.queuedAction = nil
            self.syncGate(state: self.status.state, generation: self.status.generation)
            // The new generation clears the previous inhibition. Check the
            // independent input revision on both sides of that transition.
            guard self.startEpoch == epoch, self.gate.state.takeoverRevision == queued.takeoverRevision else { return }
            body()
            if self.gate.state.takeoverRevision != queued.takeoverRevision { self.escape() }
        }
        queuedAction = QueuedAction(id: id, generation: status.generation, takeoverRevision: gate.state.takeoverRevision, task: task)
        syncGate(state: status.state, generation: status.generation)
    }

    /// Forgets the request waiting for an outstanding dispatch, if any.
    private func dropQueuedAction() {
        guard let queued = queuedAction else { return }
        queuedAction = nil
        queued.task.cancel()
        if status.isActive { syncGate(state: status.state, generation: status.generation) }
    }

    /// Cancels observation, evidence and payload work that is still running
    /// (never a PERFORM step, whose dispatch is always reported).
    private func cancelWork() {
        for id in cancellableWork { work[id]?.cancel() }
        cancellableWork.removeAll()
        cancelImageAcquisition()
    }

    /// Cancels the window capture for a payload, synchronously, before it can
    /// start the screenshot.
    private func cancelImageAcquisition() {
        imageAcquisition?.cancel()
        imageAcquisition = nil
    }

    private func accessibilityFailed(_ failure: AccessibilityFailure, during d: CommandDecision, geometry used: AccessibilityGeometry) {
        if failure == .geometryChanged, let latest = geometry, latest.revision != used.revision {
            return // A newer geometry already re-resolves this work.
        }
        status.accessibilityFailure = failure
        if Self.losesTarget(failure) { return targetLost() }
        if failure == .notTrusted {
            accessibilityReport = AccessibilityCapabilityReport(trusted: false, scopeResolved: false, focusTracking: false, takeover: .unsupported)
            pushCapabilities()
        }
        // Anything else (timeout, unreadable, destroyed element, moved window)
        // interrupts with nothing performed; Resume re-resolves from a fresh query.
        guard isCurrent(d), status.state.isActing else { return }
        gate.cancel(.requested)
        apply { [engine, clock] () throws(CommandEngineError) in try engine.escape(now: clock.now()) }
    }

    /// Both labels present, non-blank and identical. A missing label never matches.
    static func sameLabel(_ fresh: String?, _ planned: String?) -> Bool {
        guard let fresh, let planned, !fresh.allSatisfy(\.isWhitespace) else { return false }
        return fresh == planned
    }

    private func isCurrent(_ d: CommandDecision) -> Bool {
        (try? engine.current().generation) == d.generation && status.isActive
    }

    static func losesTarget(_ failure: AccessibilityFailure) -> Bool {
        switch failure {
        case .windowGone, .ownerChanged, .scopeLost, .noScope, .ownProcess: true
        default: false
        }
    }

    // MARK: Presentation

    private func showHighlight(_ d: CommandDecision) {
        guard var bounds = d.bounds else {
            highlight = nil
            return
        }
        let frame = geometry.flatMap { $0.revision == d.geometryRevision ? $0.frame : nil }
        var visual = false
        if d.flags.contains(.imagePixels) {
            guard let image = payloadImage, image.width > 0, image.height > 0, let frame else {
                highlight = nil
                return
            }
            let sx = frame.width / CGFloat(image.width), sy = frame.height / CGFloat(image.height)
            bounds = CGRect(x: bounds.minX * sx, y: bounds.minY * sy, width: bounds.width * sx, height: bounds.height * sy)
            visual = true
        }
        let element = elements[d.elementID]
        var next = CommandHighlight(elementID: d.elementID, bounds: bounds, geometryRevision: d.geometryRevision,
                                    windowFrame: frame ?? .zero, textOnly: d.flags.contains(.noOverlay) || frame == nil,
                                    isModelProposed: d.flags.contains(.modelProposed), isVisualEstimate: visual,
                                    isTentative: d.reason == .incompleteEnumeration,
                                    label: element?.label, role: element?.role, direction: d.direction)
        // A numbered answer names each control as the model saw it, also when
        // it is shown as one highlight or as text: a withheld link caption stays withheld.
        if let pending = pendingNumbered, pending.generation == d.generation, pending.first == d.elementID,
           d.flags.contains(.modelProposed) {
            next.label = element.flatMap(CommandRemotePayload.describedLabel)
        }
        // Without the overlay (`noOverlay`) the same list is kept for the
        // panel's text; `textOnly` keeps it from being drawn.
        if !visual, let element, let frame {
            next.numbered = numberedTargets(for: d, first: element, bounds: bounds, window: CGRect(origin: .zero, size: frame.size))
            if !next.numbered.isEmpty { next.numberedList = pendingNumbered?.list }
        }
        highlight = next
    }

    /// The numbered targets after the first of the model's Guide highlight
    /// `d`: all of them, in the model's order, or none. Every one must be a
    /// distinct, non-secure element of the snapshot the request described, of
    /// the highlight's own window frame, visible in it, with no click, key or
    /// scroll observed since that snapshot was read and input still observable.
    private func numberedTargets(for d: CommandDecision, first: AccessibilityElement, bounds: CGRect,
                                 window: CGRect) -> [CommandHighlight.NumberedTarget] {
        guard let pending = pendingNumbered, pending.generation == d.generation, pending.first == d.elementID,
              d.mode == .guide, d.flags.contains(.modelProposed),
              elementsRevision == d.geometryRevision, numberedHighlightIsCurrent,
              !first.isSecure, Self.isVisible(bounds, in: window) else { return [] }
        var seen: Set<UInt64> = [d.elementID]
        var targets: [CommandHighlight.NumberedTarget] = []
        for id in pending.rest {
            guard seen.insert(id).inserted, let element = elements[id], !element.isSecure,
                  Self.isVisible(element.bounds, in: window) else { return [] }
            targets.append(.init(elementID: id, bounds: element.bounds,
                                 label: CommandRemotePayload.describedLabel(element), role: element.role))
        }
        return targets
    }

    private static func isVisible(_ rect: CGRect, in window: CGRect) -> Bool {
        [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) && !rect.isEmpty && window.intersects(rect)
    }

    /// Numbered highlights need a verified model and observed scrolling:
    /// without seeing a scroll, Swoop could not tell when their positions go stale.
    private var numberedHighlightsAvailable: Bool {
        remote.selection?.capabilities.numberedHighlights.isVerified == true && takeover?.isReliable == true
    }

    /// Still available, and no input the gate counts as a takeover (a click,
    /// key or scroll outside Swoop's panel; never pointer travel) since the
    /// snapshot was read.
    private var numberedHighlightIsCurrent: Bool {
        numberedHighlightsAvailable && gate.state.takeoverRevision == elementsTakeoverRevision
    }

    /// Hides a numbered highlight that can no longer be kept current. Never
    /// shows one again: only the engine's next highlight does. Called on every
    /// takeover notice and on the app's periodic window check, so a dropped or
    /// coalesced notice is caught within one check.
    public func revalidateNumberedHighlight() {
        if highlight?.numbered.isEmpty == false, !numberedHighlightIsCurrent { highlight = nil }
    }

    /// Hides any numbered highlight at once (a changed model or connection).
    private func dropNumberedHighlight() {
        if highlight?.numbered.isEmpty == false { highlight = nil }
    }

    private func showApproval(_ d: CommandDecision) {
        let text = d.textLength > 0 ? (try? engine.text(for: d.approvalID)).flatMap { $0 } : nil
        if d.flags.contains(.approvalPayload) {
            approval = CommandApproval(id: d.approvalID, kind: .payload, elementID: 0, bounds: nil, geometryRevision: d.geometryRevision,
                                       text: text, preview: payload?.prepared.preview, image: payload?.prepared.request.draft.image,
                                       isModelProposed: false, expiresAt: d.deadline)
            return
        }
        guard let action = d.action else { return }
        if action == .confirmField || action == .insertText {
            guard let text, !text.isEmpty, text.utf8.count == d.textLength else {
                escape()
                return
            }
        }
        let element = elements[d.elementID]
        approval = CommandApproval(id: d.approvalID, kind: .action(action, direction: d.direction), elementID: d.elementID,
                                   bounds: d.bounds, geometryRevision: d.geometryRevision, text: text, preview: nil, image: nil,
                                   isModelProposed: d.flags.contains(.modelProposed), expiresAt: d.deadline,
                                   label: element?.label, role: element?.role)
        showHighlight(d)
    }

    private func loadCandidates(_ d: CommandDecision) {
        guard d.candidateCount > 0, let ids = try? engine.candidates() else {
            candidates = []
            return
        }
        candidates = ids.compactMap { id in
            elements[id].map { CommandCandidate(id: id, label: $0.label, role: $0.role, bounds: $0.bounds, geometryRevision: elementsRevision) }
        }
    }

    // MARK: Remote

    private func preparePayload(_ d: CommandDecision) async {
        guard remote.isAvailable, remote.consentsToText, let assistant, let token = targetToken else {
            apply { [engine, clock] () throws(CommandEngineError) in
                try engine.providerFailed(requestID: d.requestID, generation: d.generation, failure: .permissionDenied, now: clock.now())
            }
            return
        }
        guard let request = (try? engine.text(for: d.requestID)).flatMap({ $0 }) else { return }
        // Taken over before anything is captured or prepared.
        guard !takenOver(d) else { return }
        // Anything still prepared or running belongs to an earlier request:
        // cancel it in the coordinator before this request's work is queued.
        if remoteWork || transmission != nil { cancelRemoteWork() }
        payload = nil
        payloadImage = nil
        let ids = (try? engine.candidates()) ?? []
        remoteWork = true
        remote.isBusy = true
        lastPreparation &+= 1
        let preparation = lastPreparation
        var image: CommandPayloadImage?
        if d.flags.contains(.includeImage), let imageSource, let geometry = await settledGeometry() {
            guard isCurrent(d), targetToken == token, !takenOver(d) else { return preparationEnded(preparation) }
            // Its own task, so withdrawing consent (or images) cancels the
            // capture synchronously, even when the engine generation stays.
            cancelImageAcquisition()
            let acquisition = Task { await imageSource.payloadImage(geometry: geometry, generation: d.generation) }
            imageAcquisition = acquisition
            image = await withTaskCancellationHandler {
                await acquisition.value
            } onCancel: {
                acquisition.cancel()
            }
            let withdrawn = acquisition.isCancelled
            if imageAcquisition == acquisition { imageAcquisition = nil }
            if withdrawn {
                // Nothing captured after the withdrawal is used or sent.
                preparationEnded(preparation)
                if isCurrent(d), targetToken == token, preparation == lastPreparation { providerFailed(.cancelled, d) }
                return
            }
        }
        // A takeover during the capture: the image is never used.
        guard isCurrent(d), targetToken == token, !takenOver(d) else { return preparationEnded(preparation) }
        if modelFirstTask, remote.consentsToImages, image == nil {
            preparationEnded(preparation)
            providerFailed(.cancelled, d)
            return
        }
        // Visual guidance is the image: without one nothing is prepared,
        // reviewed or sent. The engine explains (no prepared bytes exist, so
        // the non-zero digest it requires is never used).
        if image == nil, d.reason == .visualGuidance {
            preparationEnded(preparation)
            apply { [engine, clock] () throws(CommandEngineError) in
                try engine.payloadReady(requestID: d.requestID, generation: d.generation, digest: 1, image: nil, now: clock.now())
            }
            return
        }
        let mapping = CommandRemotePayload(request: request, candidates: ids, elements: elements, image: image?.image,
                                           priorOutcomes: priorOutcomes, allowsUnquotedText: modelFirstTask,
                                           mode: modelFirstTask ? d.mode : nil, focus: observedFocus,
                                           partialElements: d.flags.contains(.partialElements), previousExchange: taskContext,
                                           correction: modelFirstTask ? taskCorrection : nil,
                                           numberedHighlights: modelFirstTask && numberedHighlightsAvailable)
        let draft = mapping.draft
        let sequencer = sequencer, me = sequencerID
        let result = await enqueueRemote { [weak self] () async -> Result<PreparedProviderRequest, ProviderFailure>? in
            // Its turn may come after the user moved on: prepare nothing then.
            guard let self, await self.stillPreparing(d, token: token) else { return nil }
            // A replaced session never replaces its successor's prepared payload.
            guard await sequencer.owns(me) else { return .failure(.superseded) }
            do throws(ProviderFailure) {
                let prepared = try await assistant.prepare(draft, targetToken: token)
                guard await self.stillPreparing(d, token: token) else {
                    // Discard the stale payload before any later call can see it.
                    await self.observeGeneration(await assistant.cancelActiveWork())
                    return nil
                }
                return .success(prepared)
            } catch {
                return .failure(error)
            }
        }.value
        // Nothing prepared for taken-over work is reviewed, approved or sent.
        guard let result, isCurrent(d), targetToken == token, !takenOver(d) else { return preparationEnded(preparation) }
        preparationEnded(preparation)
        switch result {
        case .success(let prepared):
            let digest = CommandRemotePayload.digest(of: prepared)
            payload = PendingPayload(requestID: d.requestID, prepared: prepared, digest: digest, mapping: mapping)
            let info = image.flatMap { image -> CommandEngine.PayloadImage? in
                guard let width = UInt32(exactly: image.image.pixelWidth), let height = UInt32(exactly: image.image.pixelHeight) else { return nil }
                return CommandEngine.PayloadImage(geometryRevision: image.geometryRevision, width: width, height: height)
            }
            payloadImage = info
            // Text-only, and the user chose to review text: show these exact
            // bytes first. Images always go through the engine's approval.
            if remote.reviewsText, image == nil, !prepared.containsImage {
                return holdForReview(d, request: request, prepared: prepared, digest: digest)
            }
            let decision = apply { [engine, clock] () throws(CommandEngineError) in
                try engine.payloadReady(requestID: d.requestID, generation: d.generation, digest: digest, image: info, now: clock.now())
            }
            // Not taken up (stale, or refused): never keep the bytes around.
            if decision.map({ $0.isStale || $0.effect != .requestApproval }) ?? true, payload?.requestID == d.requestID {
                payload = nil
            }
        case .failure(let failure):
            providerFailed(failure, d)
        }
    }

    // MARK: Text review (optional local preview of text-only payloads)

    /// Presents the exact prepared text-only payload as a payload approval
    /// and waits for the user before `payload_ready`. Expires with the
    /// engine's approval timeout, and never later than the task budget the
    /// engine is enforcing for this request.
    private func holdForReview(_ d: CommandDecision, request: String, prepared: PreparedProviderRequest, digest: UInt64) {
        guard let token = targetToken, let selection = remote.selection, status.state == .resolving else {
            // Can't bind a review: fail closed, nothing is sent.
            payload = nil
            providerFailed(.cancelled, d)
            return
        }
        let now = clock.now()
        var expiresAt = now > UInt64.max - reviewTimeout ? UInt64.max : now + reviewTimeout
        if let budget = d.deadline { expiresAt = min(expiresAt, budget) }
        lastReviewID &+= 1
        let id = Self.localApprovalBit | lastReviewID
        textReview = TextReview(approvalID: id, requestID: d.requestID, generation: d.generation, digest: digest,
                                expiresAt: expiresAt, sessionID: lastSessionID, targetToken: token, selection: selection,
                                providerGeneration: providerGeneration)
        approval = CommandApproval(id: id, kind: .payload, elementID: 0, bounds: nil, geometryRevision: d.geometryRevision,
                                   text: request, preview: prepared.preview, image: nil, isModelProposed: false,
                                   expiresAt: expiresAt)
        syncGate(state: status.state, generation: d.generation)
        reviewTimer?.cancel()
        let clock = clock
        reviewTimer = Task { [weak self] in
            do { try await clock.sleep(until: expiresAt) } catch { return }
            guard !Task.isCancelled else { return }
            self?.expireReviewIfDue()
        }
    }

    /// Send on a text review: everything it was shown for must still hold,
    /// then the engine gets `payload_ready` for exactly those bytes, once.
    private func approveReview(_ review: TextReview) {
        clearReview()
        guard clock.now() < review.expiresAt else { return endReview(review, .expired) }
        guard reviewStillHolds(review), let pending = payload, pending.requestID == review.requestID,
              pending.digest == review.digest, !pending.prepared.containsImage,
              CommandRemotePayload.digest(of: pending.prepared) == review.digest else {
            return endReview(review, .changed)
        }
        syncGate(state: status.state, generation: review.generation)
        let decision = apply { [engine, clock] () throws(CommandEngineError) in
            try engine.payloadReady(requestID: review.requestID, generation: review.generation, digest: review.digest,
                                    image: nil, now: clock.now())
        }
        // Not taken up (stale, or explained instead): never keep the bytes around.
        if decision.map({ $0.isStale || $0.effect != .transmit }) ?? true, payload?.requestID == review.requestID {
            payload = nil
        }
    }

    /// The session, target, consent, selection, provider generation and the
    /// engine's pending payload are exactly those the review was shown for.
    private func reviewStillHolds(_ review: TextReview) -> Bool {
        guard status.isActive, status.state == .resolving, lastSessionID == review.sessionID,
              targetToken == review.targetToken, remote.consentsToText, remote.reviewsText, remote.isAvailable,
              remote.selection?.binds(review.selection) == true, generationChanges == 0,
              providerGeneration == review.providerGeneration,
              let current = try? engine.current(), current.generation == review.generation,
              current.state == .resolving else { return false }
        return true
    }

    /// Ends the task without sending: the engine explains and cancels the
    /// prepared payload in the coordinator (`CANCEL_PROVIDER`, `DISCARD_PAYLOAD`).
    private func endReview(_ review: TextReview, _ end: CommandPayloadReviewEnd) {
        clearReview()
        if payload?.requestID == review.requestID { payload = nil }
        apply({ [engine, clock] () throws(CommandEngineError) in
            try engine.providerFailed(requestID: review.requestID, generation: review.generation, failure: .cancelled,
                                      now: clock.now())
        }, annotate: { status in
            status.providerFailure = .cancelled
            status.payloadReviewEnd = end
        })
    }

    /// Expires the review at (or after) its deadline. Nothing is sent.
    private func expireReviewIfDue() {
        guard let review = textReview, clock.now() >= review.expiresAt else { return }
        endReview(review, .expired)
    }

    /// Forgets the review and its approval card without telling the engine
    /// (the engine already moved on, or is being told by the caller).
    private func dropReview() {
        guard let review = textReview else { return }
        clearReview()
        if payload?.requestID == review.requestID { payload = nil }
    }

    private func clearReview() {
        guard let review = textReview else { return }
        textReview = nil
        reviewTimer?.cancel()
        reviewTimer = nil
        if approval?.id == review.approvalID { approval = nil }
    }

    private func stillPreparing(_ d: CommandDecision, token: String) -> Bool {
        isCurrent(d) && targetToken == token && !takenOver(d)
    }

    /// Whether the gate already cancelled `d`'s generation (a takeover, lost
    /// observation, Stop or Escape). The input observer cancels the gate on its
    /// own thread, and ``TakeoverMonitor/signals`` is bounded and lossy: the
    /// `.cancelled` and input that would tell the engine can be pushed out (by
    /// typing notices, which the cancelled, idle gate yields for every key). So
    /// each remote boundary asks the gate itself and, when it was cancelled,
    /// interrupts the engine now (``reconcileGate()``), exactly as the dropped
    /// signal would have. Consent, the review choice and any newer generation
    /// are untouched; work the user already cancelled is not interrupted twice.
    private func takenOver(_ d: CommandDecision) -> Bool {
        guard gate.cancellation(forGeneration: d.generation) != nil else { return false }
        reconcileGate()
        return true
    }

    /// Preparation `preparation` is over; the transfer (if any) reports its
    /// own progress. An older preparation never clears a newer one's progress.
    private func preparationEnded(_ preparation: UInt64) {
        guard preparation == lastPreparation else { return }
        if transmission == nil { remote.isBusy = false }
    }

    private func transmit(_ d: CommandDecision) {
        // Each request is sent at most once, whatever the engine repeats.
        if transmittedRequest == d.requestID, transmission != nil { return }
        // Taken over since the payload was ready or approved: never sent.
        if takenOver(d) {
            if payload?.requestID == d.requestID { payload = nil }
            return
        }
        guard remote.isAvailable, remote.consentsToText, let assistant, transmission == nil,
              let pending = payload, pending.requestID == d.requestID else {
            apply { [engine, clock] () throws(CommandEngineError) in
                try engine.providerFailed(requestID: d.requestID, generation: d.generation, failure: .cancelled, now: clock.now())
            }
            return
        }
        // The payload is consumed: nothing can send these bytes again.
        payload = nil
        transmittedRequest = d.requestID
        let prepared = pending.prepared
        if prepared.containsImage { taskSentImage = true }
        let approval = prepared.containsImage ? prepared.approve() : nil
        remoteWork = true
        remote.isBusy = true
        let sequencer = sequencer, me = sequencerID, gate = gate, generation = d.generation
        let task = enqueueRemote { () async -> ProviderSubmissionResult? in
            if Task.isCancelled { return nil }
            // A replaced session sends nothing on its successor's coordinator.
            guard await sequencer.owns(me) else { return nil }
            // Taken over (or superseded) while the send waited its turn:
            // nothing goes out, and exactly these prepared bytes are dropped
            // from the coordinator now. The takeover's signals may have been
            // lost, and once this send is over nothing else would cancel
            // them; dropping only this payload never touches newer work.
            guard gate.permitsRemoteSend(forGeneration: generation) else {
                await assistant.discardPrepared(prepared)
                return nil
            }
            // The gate is asked again, synchronously, at every send boundary
            // after this one (adapter resolution, credential lookup, the
            // transport), so a takeover during any of them sends nothing even
            // when none of its signals reach the session.
            return await assistant.submit(prepared, approval: approval, admission: {
                gate.permitsRemoteSend(forGeneration: generation) ? nil : .cancelled
            })
        }
        transmission = task
        spawn { [weak self] in
            let result = await task.value
            guard let self else { return }
            if self.transmission == task {
                // The coordinator consumed the payload and ended the transfer.
                self.transmission = nil
                self.transmittedRequest = nil
                self.remoteWork = false
                self.remote.isBusy = false
            }
            // An answer (or failure) for work taken over meanwhile is never
            // taken up: the task is interrupted instead, as the takeover was.
            if self.takenOver(d) { return }
            guard let result else {
                self.providerFailed(.cancelled, d)
                return
            }
            // Only the answer to exactly this prepared request counts.
            guard result.requestID == prepared.request.id, result.generation == prepared.request.generation else {
                self.providerFailed(.superseded, d)
                return
            }
            let accepted: Bool
            switch result.result {
            case .success(let proposal):
                let explanation = CommandRemotePayload.explanation(proposal.explanation)
                let input = pending.mapping.proposal(for: proposal, requestID: d.requestID, generation: d.generation)
                // Only shown with this proposal's own highlight, if the engine
                // makes one; its note only with that list (see ``CommandStatus/displayedExplanation(with:)``).
                var list: UInt64?
                if case .highlight(.element(let firstID)) = proposal.action, let first = pending.mapping.elementIDs[firstID],
                   let rest = pending.mapping.numberedElements(for: proposal), !rest.isEmpty {
                    self.lastNumberedList &+= 1
                    list = self.lastNumberedList
                    self.pendingNumbered = (d.generation, first, rest, self.lastNumberedList)
                }
                let decision = self.apply({ [engine, clock] () throws(CommandEngineError) in
                    try engine.submitProposal(input, explanation: explanation, now: clock.now())
                }, annotate: { status in
                    if !explanation.isEmpty {
                        status.modelExplanation = explanation
                        status.explainedNumberedList = list
                    }
                })
                self.pendingNumbered = nil
                accepted = decision.map { !$0.isStale } ?? false
                // Retain one completed text turn only. Never carry images, element IDs,
                // rejected proposals, or an answer that lost its consent or task.
                if let decision, accepted, self.modelFirstTask, !self.taskSentImage,
                   self.remote.consentsToText, self.status.state == .ready,
                   self.status.generation == decision.generation, self.targetToken == prepared.consent.targetToken,
                   [.modelClarify, .modelDone, .located, .guideOnly].contains(decision.reason) {
                    self.previousExchange = PreviousExchange(request: prepared.request.draft.instruction, response: explanation)
                    self.taskContext = nil
                    self.hasFollowUpContext = true
                }
            case .failure(let failure):
                accepted = self.providerFailed(failure, d)
            }
            // Only the current request's answer is measured; a late one never
            // replaces (or restores) what the panel shows.
            if accepted {
                self.remote.lastTiming = result.timing
                self.remote.lastUsage = result.usage
            }
        }
    }

    /// Reports a provider failure; returns whether the engine took it as current.
    @discardableResult
    private func providerFailed(_ failure: ProviderFailure, _ d: CommandDecision) -> Bool {
        let decision = apply({ [engine, clock] () throws(CommandEngineError) in
            try engine.providerFailed(requestID: d.requestID, generation: d.generation,
                                      failure: CommandRemotePayload.failureCode(failure), now: clock.now())
        }, annotate: { status in
            status.providerFailure = failure
        })
        guard let decision, !decision.isStale else { return false }
        return true
    }

    private func clearMeasurements() {
        if remote.lastTiming != nil { remote.lastTiming = nil }
        if remote.lastUsage != nil { remote.lastUsage = nil }
    }

    /// Cancels the transfer and, unless the provider already did so itself,
    /// prepared and running work in the coordinator (queued in order, so it
    /// always lands before any later request's work).
    private func cancelRemoteWork(notifyProvider: Bool = true) {
        cancelImageAcquisition()
        transmission?.cancel()
        transmission = nil
        transmittedRequest = nil
        remote.isBusy = false
        guard remoteWork, assistant != nil else { return }
        remoteWork = false
        if notifyProvider { enqueueGenerationChange { await $0.cancelActiveWork() } }
    }

    /// Runs provider calls one at a time, in order, so a cancellation can
    /// never overtake (and wipe) a later request.
    /// The queue is the app's one ``CommandSequencer`` queue, shared with
    /// every other session on the same coordinator.
    private func enqueueRemote<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> Task<T, Never> {
        sequencer.enqueueRemote(operation)
    }

    private func remoteID(_ key: String) -> UInt64 {
        if let id = remoteIDs[key] { return id }
        let id = UInt64(remoteIDs.count + 1)
        remoteIDs[key] = id
        return id
    }

    // MARK: Teardown

    private func releaseSession() {
        dropReview()
        highlight = nil
        approval = nil
        candidates = []
        elements = [:]
        observedFocus = .unknown
        authorized = [:]
        payload = nil
        payloadImage = nil
        // The coordinator's end of scope cancels its work with the consent.
        cancelRemoteWork(notifyProvider: targetToken == nil)
        schedule(nil)
        gate.cancel(.sessionEnded)
        stopTakeover()
        clearUnscopedGeometry()
        cancelWork()
        if assistant != nil, targetToken != nil { enqueueGenerationChange { await $0.endScope() } }
        forgetExchange()
        dropCorrections()
        taskGoal = nil
        remote.consentsToText = false
        remote.consentsToImages = false
        remote.reviewsText = false
        clearMeasurements()
        target = nil
        geometry = nil
        geometryUpdate = nil
        targetToken = nil
        accessibilityReport = nil
        refreshOffer()
        enqueueEndScope()
    }

    /// Starts takeover observation off the main actor (the input source may
    /// wait for its thread to come up), after any earlier start or stop.
    private func startTakeover(processID: pid_t) async {
        guard let takeover else { return }
        let previous = takeoverTransition
        let transition = Task.detached {
            await previous?.value
            takeover.start(targetProcessID: processID)
        }
        takeoverTransition = transition
        await transition.value
        if takeoverTransition == transition { takeoverTransition = nil }
    }

    /// Stops takeover observation. Never blocks the main actor on a start in
    /// progress: the stop then runs right after it, so it always wins.
    private func stopTakeover() {
        guard let takeover else { return }
        guard let previous = takeoverTransition else { return takeover.stop() }
        let transition = Task.detached {
            await previous.value
            takeover.stop()
        }
        takeoverTransition = transition
        Task { [weak self] in
            await transition.value
            if self?.takeoverTransition == transition { self?.takeoverTransition = nil }
        }
    }

    private func enqueueEndScope() {
        let previous = scopeTail
        let opening = openingScope
        openingScope = nil
        let accessibility = accessibility
        scopeTail = Task {
            await previous?.value
            _ = await opening?.value
            await accessibility.endScope()
        }
    }

    @discardableResult
    private func spawn(cancellable: Bool = false, _ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        lastWorkID += 1
        let id = lastWorkID
        let task = Task { [weak self] in
            await body()
            self?.work[id] = nil
            self?.cancellableWork.remove(id)
        }
        work[id] = task
        if cancellable { cancellableWork.insert(id) }
        return task
    }

    // MARK: Testing support

    /// Waits until no command work is in flight and no deadline that has
    /// already passed is pending. For deterministic tests with a manual clock.
    func settle() async {
        while true {
            if let task = work.values.first {
                await task.value
                continue
            }
            if let timer, let deadline = timerDeadline, clock.now() >= deadline {
                await timer.value
                continue
            }
            if let reviewTimer, let review = textReview, clock.now() >= review.expiresAt {
                await reviewTimer.value
                continue
            }
            if let geometryRetry, let deadline = geometryRetryDeadline, clock.now() >= deadline {
                await geometryRetry.value
                continue
            }
            if let takeoverTransition { await takeoverTransition.value }
            if let scopeTail { await scopeTail.value }
            if let geometryUpdate { await geometryUpdate.value }
            if let remoteTail = sequencer.remoteQueueTail { await remoteTail.value }
            if work.isEmpty { return }
        }
    }

    /// The deadline the session is waiting for, in engine time.
    var scheduledDeadline: UInt64? { timerDeadline }

    /// The next transient-geometry retry, in engine time.
    var scheduledGeometryRetry: UInt64? { geometryRetryDeadline }
}

private extension CommandDecision {
    /// Whether this decision only reports again the work `latest` reported:
    /// it asks for nothing, cleans nothing up and keeps the session (or its
    /// absence: an end names the session it ended), generation, state, mode,
    /// deadline and resumability (the current mode chosen again, unchanged
    /// capabilities).
    func repeats(_ latest: CommandDecision) -> Bool {
        effect == .none && reason == .none && cleanup.isEmpty && capability == nil
            && flags.subtracting(.resumable).isEmpty && flags.contains(.resumable) == latest.flags.contains(.resumable)
            && (sessionID == latest.sessionID || state == .inactive) && generation == latest.generation
            && state == latest.state && mode == latest.mode && deadline == latest.deadline
    }
}
