import Combine
import CoreGraphics
import Foundation
import SwoopKit

/// The app side of one selected window's session: the glue between the
/// panel, voice, connections, window tracking and the single
/// ``CommandSession`` that owns every command decision.
///
/// Single source of truth:
/// * Commands, modes, approvals, highlights, consent and remote transfers live
///   in ``CommandSession`` (and the portable engine behind it). This class
///   holds no policy: it forwards user actions and native events, and mirrors
///   what the panel needs to explain.
/// * The connection and model live in ``ConnectionsController``. This class
///   reports them to the session and never selects, signs in or fetches.
/// * Voice lives in ``PushToTalkController``. This class turns its lifecycle
///   into listening events and its outcomes into the same request path as
///   typing.
///
/// ``CommandSession`` is the only sender: remote payloads are prepared,
/// approved and transmitted only by its `PREPARE_PAYLOAD` / `TRANSMIT`
/// effects. No ``RemoteRequestController`` is created for a session.
@MainActor
final class SessionController: ObservableObject {
    /// Everything native the session uses. Production values come from
    /// `SessionModel`; tests substitute fakes with no permissions, capture,
    /// input or network.
    struct Dependencies {
        /// The session's Accessibility, wrapped so the scope and measured
        /// capability rows the command session received can be read back.
        var accessibility: ScopeRecordingAccessibility
        var gate: DispatchGate
        /// Physical takeover observation. Without it Act stays unavailable.
        var takeover: TakeoverMonitor?
        /// Remote help (the app's ``ProviderCoordinator``), or nil for local only.
        var assistant: (any CommandRemoteAssistant)?
        /// Scoped window images for payloads, or nil for text-only remote help.
        var imageSource: (any CommandImageSource)?
        /// The image source's ledger: why an image was withheld, for the panel.
        var imageLedger: PayloadImageLedger?
        /// The image source's window stream, armed only while continuous
        /// capture is on (``continuousCapture``) on top of window images.
        var goalImageStream: StreamedVisualFrameSource?
        var clock: any CommandClock = SystemCommandClock()
        var configuration: CommandEngine.Configuration = {
            var configuration = CommandEngine.Configuration()
            // Eight actions, a fresh observation after each, and a final answer.
            configuration.maximumModelRequests = 9
            configuration.maximumResolutions = 12
            configuration.providerTimeout = 30_000_000_000
            configuration.taskBudget = 90_000_000_000
            return configuration
        }()
        /// Fresh window-server metadata for the selected window. Never prompts.
        /// Production reads it off the main thread.
        var lookupWindow: @MainActor (CGWindowID) async -> WindowDescriptor?
        /// Activates the target application and reports whether it became
        /// frontmost.
        var returnFocus: @MainActor (pid_t) async -> Bool
        /// Accessibility trust, read without prompting.
        var isTrusted: @MainActor () -> Bool
        /// Input Monitoring, read without prompting (`CGPreflightListenEventAccess`).
        var inputMonitoringGranted: @MainActor () -> Bool
        /// App-owned capability rows, read without prompting.
        var capabilityInputs: @MainActor () -> SessionCapabilityInputs
        /// How often window identity, geometry and capabilities are re-read
        /// while the session is active. Nil disables polling (tests call
        /// ``refreshTarget()`` instead). Nothing is polled once the session ends.
        var pollInterval: Duration? = .milliseconds(250)
        /// How often Secure Event Input, exclusions and the newest
        /// Accessibility evidence are re-checked while continuous capture is
        /// on (see ``checkContinuousCapturePrivacy()``). On its own task and
        /// `clock`, never behind a window lookup or geometry update, and only
        /// while continuous capture is on. A target, not a guarantee: a busy
        /// main actor or a suspended Mac delays a check. Nil disables it.
        var privacyCheckInterval: Duration? = .milliseconds(250)
        /// Exclusions, secure input and secure fields. When set, every remote path, field read and typing
        /// step goes through it; an excluded or unidentified target stays
        /// local. Production always sets it.
        var privacy: SessionPrivacyGuard?
        /// After the target application was activated: whether the selected
        /// window itself is ready to be acted on (``AccessibilityService/handBackStatus(geometry:)``).
        /// Nil skips the check (tests without Accessibility).
        var handBackStatus: (@MainActor (AccessibilityGeometry) async -> Result<AccessibilityHandBack, AccessibilityFailure>)?
        /// How long a hand-back waits for the selected window to become ready.
        var handBackTimeout: Duration = .milliseconds(500)
        var sequencer: CommandSequencer? = nil
    }

    /// A request outside the local grammar that remote help could answer,
    /// waiting for the user's consent. The exact text is shown and only sent
    /// after "Allow and Send".
    struct ConsentPrompt: Equatable, Identifiable {
        /// What the card asks for.
        enum Purpose: Equatable {
            /// A request outside the local grammar, sent as text.
            case text
            /// "find the settings icon" found no labeled control in a complete
            /// Accessibility snapshot: one image of this window may locate it.
            /// Needs the image opt-in and Screen Recording; every image is
            /// still shown for approval before it is sent.
            case visualFallback
        }

        let id: UInt64
        let request: String
        let offer: CommandConsentOffer
        var purpose: Purpose = .text
        var modelFirst = false
        var connection: ProviderConnection { offer.connection }
        var selection: ModelSelection { offer.selection }
        var imagesAvailable: Bool { offer.imagesAvailable }
    }

    let target: WindowDescriptor
    /// Nil only when the command engine could not be created (ABI mismatch).
    let command: CommandSession?
    let connections: ConnectionsController?
    let engineError: CommandEngineError?

    @Published private(set) var act: ActAvailability = .missing(.semanticAccess, .permissionRequired)
    @Published private(set) var consentPrompt: ConsentPrompt?
    @Published private(set) var modelFirst = false {
        didSet { syncGoalImageStream() }
    }
    private var interpretationChosen = false
    @Published private var grantingConsent = false

    /// A local-first grant must never silently expand to cover every request.
    var canChangeInterpretation: Bool {
        guard let command else { return false }
        return command.status.state == .ready && !command.hasQueuedAction && !isReturningFocus
            && !grantingConsent && consentPrompt == nil && pendingConsent == nil && !command.remote.consentsToText
            && (command.remote.isAvailable || modelFirst)
    }

    func setModelFirst(_ enabled: Bool) {
        guard canChangeInterpretation else { return }
        interpretationChosen = true
        guard enabled != modelFirst else { return }
        endInteraction()
        modelFirst = enabled
    }
    /// A short local status that is not an engine decision (focus hand-back,
    /// connection changes, discarded voice requests).
    @Published private(set) var notice: String?
    @Published private(set) var windowFrame: CGRect
    @Published private(set) var geometryRevision: UInt64 = 1
    /// The last request the panel submitted, shown locally only.
    @Published private(set) var lastRequest: String?
    /// The session ended; the reason it gives the app.
    @Published private(set) var endReason: ScopeEndReason?
    /// Approval hand-back is in progress (the target app is being activated).
    @Published private(set) var isReturningFocus = false
    /// Why remote help is off for this target (excluded or unidentified app), if it is.
    @Published private(set) var privacyNotice: String?
    /// The visual capture row as last read (Screen Recording), for the visual consent card.
    @Published private(set) var visualCapture: CapabilityStatus = .unsupported
    /// Why the image for the current request was withheld, if it was. Holds
    /// only while the engine is still in the generation it was requested in.
    @Published private(set) var imageWithheld: PayloadImageLedger.Withheld?
    /// The window images opt-in is being changed (see ``setGoalImages(_:)``).
    @Published private(set) var changingGoalImages = false
    /// The separate opt-in to keep one stream of this window running between
    /// goal steps (see ``setContinuousCapture(_:)``). Off by default: every
    /// step then takes one screenshot.
    @Published private(set) var continuousCapture = false {
        didSet { syncPrivacyWatch() }
    }
    /// The window's stream is capturing now: while a step uses it and during
    /// its idle time afterwards. Drives the panel's indicator.
    @Published private(set) var continuousCaptureActive = false
    /// The connection and model continuous capture was turned on for.
    private var continuousCaptureScope: ContinuousCaptureScope?
    /// The engine's highlight while the overlay can place it: the window is
    /// on screen and the scope holds its current frame. Once placement is
    /// lost it stays hidden until the engine publishes a highlight again.
    @Published private(set) var visibleHighlight: CommandHighlight?
    /// Called once when the session ends for a reason other than the panel
    /// asking (target lost, capture revoked, idle expiry, engine failure),
    /// with whether the last action may have taken effect. That flag comes
    /// from the ending status itself, which `command.status` may not hold yet.
    var onEnded: (@MainActor (ScopeEndReason, String, Bool) -> Void)?
    /// The engine cancelled audio: cancel push to talk.
    var onCancelAudio: (@MainActor () -> Void)?
    /// The current push-to-talk press. Its outcome carries it to ``receive(_:press:)``.
    private(set) var voicePress: UInt64 = 0
    /// A press is recording or finalizing (push to talk is not idle).
    private var voiceActive = false
    /// The last press discarded by Correct or Cancel Correction: its late outcome is dropped silently.
    private var discardedPress: UInt64?

    private let dependencies: Dependencies
    private var appInputs: SessionCapabilityInputs
    private var trustedAtLastCheck = false
    private var wasActive = false
    /// Set while (re)starting, when the session passes through Inactive on purpose.
    private var starting = false
    /// Why the app itself is ending the session (window gone), when it knows better than the engine's reason.
    private var pendingEndReason: ScopeEndReason?
    /// The request just submitted, until the engine's first settled answer
    /// to it, and its interaction. Only that answer may offer the consent
    /// card, once, and only while the interaction is current.
    private var consentCandidate: (request: String, interaction: UInt64)?
    func syncConversation(_ conversation: VoiceConversationController, choosingTarget: Bool, responseID: UInt64) {
        guard let command, !shutDown else { return }
        self.conversation = conversation
        // Before hands-free starts, so typing counts from its start.
        conversation.typingSource = self
        if choosingTarget || command.status.state == .interrupted { conversation.stop(.interrupted) }
        conversation.update(VoiceConversationSession(
            status: command.status, hasApproval: command.approval != nil,
            blocked: choosingTarget || blocksConversation, responseID: responseID))
    }

    var blocksConversation: Bool {
        starting || shutDown || isReturningFocus || grantingConsent || changingGoalImages
            || consentPrompt != nil || pendingConsent != nil || command?.hasQueuedAction == true
            // Speech never becomes a correction by itself: only a held press or typing gives one.
            || command?.correction != nil
    }

    /// A consent card that waits for the offer to be re-issued (a provider
    /// change is still running), bound to its interaction.
    @Published private var pendingConsent: (request: String, interaction: UInt64, purpose: ConsentPrompt.Purpose)?
    private var pollTask: Task<Void, Never>?
    /// Re-checks privacy while continuous capture is on (``syncPrivacyWatch()``).
    private var privacyWatch: Task<Void, Never>?
    private var remoteTail: Task<Void, Never>?
    /// Updates on `remoteTail` (selection, accounts, exclusions,
    /// invalidations) not yet applied. Continuous capture can't be turned on
    /// while any is queued: until it runs, `command.remote` still describes
    /// the pair before it.
    @Published private var queuedRemoteUpdates = 0
    private var cancellables: Set<AnyCancellable> = []
    private var lastPrompt: UInt64 = 0
    private var shutDown = false
    /// The current interaction: a typed request, spoken request, approval,
    /// consent send or Resume that may wait for the focus hand-back. See
    /// ``beginInteraction()`` and ``endInteraction()``.
    private var interaction: UInt64 = 0
    private var observedMode: CommandMode = .guide
    /// Set while Swoop itself ends an earlier press's listening, so the new
    /// press's audio is not cancelled with it.
    private var endingStaleListening = false
    /// The hands-free conversation last synced, so a takeover during a focus
    /// hand-back can end it at once, before the session is ready again.
    private weak var conversation: VoiceConversationController?
    /// The hands-free press and the gate's ``DispatchGate/State/typingRevision``
    /// when its conversation explicitly started. A key press observed after
    /// that, in any app and at any point of the conversation (listening,
    /// working, reading aloud, between turns), ends hands-free and discards
    /// that press's transcript, even one that arrives late. Never set for the
    /// hold button or talk shortcut.
    private var handsFreeTyping: (press: UInt64, revision: UInt64)?
    /// Only the latest start may end the session or report its outcome.
    private var startToken: UInt64 = 0
    private var refreshingAccess = false
    private var inputMonitoringGrantedAtLastCheck = false
    /// The Accessibility scope has not accepted the current frame yet (it
    /// can lag the window server at the end of a drag): retried on the next poll.
    private var geometryPending = false
    /// Connections signed out while their account summary had not caught up:
    /// the summary seen then. Treated as signed out until it changes.
    private var signingOut: [ConnectionID: PlanAccountSummary?] = [:]

    init(target: WindowDescriptor, connections: ConnectionsController?, dependencies: Dependencies) {
        self.target = target
        self.connections = connections
        self.dependencies = dependencies
        windowFrame = target.bounds
        appInputs = dependencies.capabilityInputs()
        let privacy = dependencies.privacy
        let accessibility: any CommandAccessibility = privacy.map { SessionPrivacyAccessibility(dependencies.accessibility, privacy: $0) }
            ?? dependencies.accessibility
        let assistant = dependencies.assistant.map { base in privacy.map { SessionPrivacyAssistant(base, privacy: $0) } ?? base }
        let imageSource = dependencies.imageSource.map { base in
            privacy.map { SessionPrivacyImageSource(base, privacy: $0, ledger: dependencies.imageLedger) } ?? base
        }
        privacyNotice = privacy?.targetRefusal?.message
        do throws(CommandEngineError) {
            command = try CommandSession(accessibility: accessibility, gate: dependencies.gate,
                                         takeover: dependencies.takeover, assistant: assistant,
                                         imageSource: imageSource, clock: dependencies.clock,
                                         configuration: dependencies.configuration, sequencer: dependencies.sequencer)
            engineError = nil
        } catch {
            command = nil
            engineError = error
        }
        privacy?.onRefusal { [weak self] refusal in
            Task { @MainActor in self?.privacyRefused(refusal) }
        }
        dependencies.imageLedger?.onWithheld { [weak self] withheld in self?.imageWasWithheld(withheld) }
        if let stream = dependencies.goalImageStream {
            // Read the state on the main actor, so a late hop never shows an
            // old one. Weak: the stream keeps this handler until shutdown.
            stream.onCaptureActivity { [weak self, weak stream] _ in
                Task { @MainActor in
                    guard let self, let stream else { return }
                    let active = stream.isCapturing
                    if self.continuousCaptureActive != active { self.continuousCaptureActive = active }
                }
            }
        }
        observe()
    }

    // MARK: Lifecycle

    /// Starts Guide at the selected window’s current bounds without prompting
    /// or contacting a provider. A superseded start returns false and leaves
    /// the outcome to its replacement.
    @discardableResult
    func start() async -> Bool {
        guard let command, !shutDown else { return false }
        startToken &+= 1
        let token = startToken
        endInteraction()
        appInputs = dependencies.capabilityInputs()
        if let current = await dependencies.lookupWindow(target.windowNumber), current.processID == target.processID,
           current.bounds != windowFrame {
            windowFrame = current.bounds
            geometryRevision &+= 1
        }
        guard token == startToken, !shutDown else { return false }
        geometryPending = false
        let descriptor = WindowDescriptor(windowNumber: target.windowNumber, processID: target.processID,
                                          applicationName: target.applicationName, title: target.title, bounds: windowFrame,
                                          layer: target.layer, alpha: target.alpha, isOnScreen: target.isOnScreen)
        let geometry = AccessibilityGeometry(revision: geometryRevision, frame: windowFrame)
        trustedAtLastCheck = dependencies.isTrusted()
        inputMonitoringGrantedAtLastCheck = dependencies.inputMonitoringGranted()
        starting = true
        wasActive = false
        let started = await command.start(target: descriptor, geometry: geometry, capabilities: appInputs.snapshot)
        guard token == startToken else { return false }
        starting = false
        guard !shutDown else { return false }
        observedMode = command.status.mode
        refreshAct()
        guard started else {
            finish(.targetLost, message: command.status.message)
            return false
        }
        wasActive = true
        await syncRemote()
        guard token == startToken, !shutDown else { return false }
        startPolling()
        return command.status.isActive
    }

    /// Stop, panel close, lock, sleep, quit or a new target. Releases the
    /// scope, takeover observation, highlights, approvals and remote work.
    /// Idempotent.
    func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        endInteraction()
        pollTask?.cancel()
        pollTask = nil
        consentPrompt = nil
        cancellables.removeAll()
        command?.shutdown()
        syncGoalImageStream()
        if let stream = dependencies.goalImageStream {
            // The indicator follows the stream until its native stop returned,
            // then the handler is removed.
            goalStreamShutdown = Task { [weak self] in
                await stream.stop()
                stream.onCaptureActivity(nil)
                self?.continuousCaptureActive = stream.isCapturing
            }
        }
    }

    /// The window stream's stop after ``shutdown()``: done once it stopped
    /// and its activity handler was removed.
    private(set) var goalStreamShutdown: Task<Void, Never>?

    /// Re-reads trust and Input Monitoring after the user changed them in
    /// System Settings (an explicit Refresh). If access was gained while
    /// nothing is in progress, the session restarts on the same window in
    /// Guide so the new access is used. Never prompts and never loops:
    /// overlapping refreshes do nothing while one runs, and Input Monitoring
    /// granted in a way only a relaunch can use restarts once.
    func refreshAccess() async {
        guard !refreshingAccess else { return }
        refreshingAccess = true
        defer { refreshingAccess = false }
        if let command, !shutDown {
            await command.refreshCapabilities()
        }
        refreshAct()
        guard let command, !shutDown, command.status.isActive, !command.status.isBusy,
              command.status.state != .listening, consentPrompt == nil, !isReturningFocus else { return }
        let trusted = dependencies.isTrusted()
        let inputGranted = dependencies.inputMonitoringGranted()
        let gainedTrust = !trustedAtLastCheck && trusted
        let gainedInputMonitoring = !inputMonitoringGrantedAtLastCheck && inputGranted
            && dependencies.takeover != nil && dependencies.takeover?.status != .available
        trustedAtLastCheck = trusted
        inputMonitoringGrantedAtLastCheck = inputGranted
        guard gainedTrust || gainedInputMonitoring else { return }
        notice = nil
        guard await start() else { return }
        if gainedInputMonitoring, dependencies.takeover?.status != .available {
            notice = "Input Monitoring is on, but Swoop can't use it yet. Quit and reopen Swoop to use Act."
        }
    }

    // MARK: Interactions

    /// Starts a new interaction and ends the previous one. A focus hand-back
    /// still in flight for an ended interaction returns to nothing: it never
    /// submits, approves, rejects, resumes or cancels on behalf of what
    /// replaced it.
    private func beginInteraction() -> UInt64 {
        endInteraction()
        return interaction
    }

    /// Cancellation, superseding input, another voice press, a mode, target,
    /// model or consent change, and teardown end the current interaction.
    private func endInteraction() {
        interaction &+= 1
        consentCandidate = nil
        pendingConsent = nil
        if isReturningFocus { isReturningFocus = false }
    }

    /// The interaction is still the current one, in the mode it began in.
    private func isCurrent(_ id: UInt64, mode: CommandMode) -> Bool {
        id == interaction && !shutDown && command?.status.isActive == true && command?.status.mode == mode
    }

    // MARK: Requests

    // MARK: Typed draft

    /// What the panel's typed draft was begun for: bound by the edit that
    /// starts it, cleared when it is sent or emptied. A draft typed for a
    /// correction is never sent once that correction is gone.
    private var draftScope: CommandSession.RequestScope?

    /// The panel's request field changed to `text`.
    func draftEdited(_ text: String) {
        guard let command else { return }
        if text.allSatisfy(\.isWhitespace) {
            draftScope = nil
        } else if draftScope?.isCorrection != true {
            // A paste can replace an ordinary draft without clearing it first.
            // Keep an earlier correction binding until Send or an empty edit.
            draftScope = command.requestScope
        }
        command.draftEdited()
    }

    /// Send in the panel: binds the draft, synchronously, to what it is sent
    /// for (see ``CommandSession/scope(forDraftBegunIn:)``), before any task
    /// runs. Pass the result to ``submit(_:scope:)``. Nil when the draft was
    /// typed for a correction that was cancelled, dropped or used since:
    /// nothing is sent, the draft stays for the user to read, and sending it
    /// again sends it for what is armed then.
    func bindDraft(_ text: String) -> CommandSession.RequestScope? {
        guard let command, command.status.isActive, !text.allSatisfy(\.isWhitespace) else { return nil }
        guard let scope = command.scope(forDraftBegunIn: draftScope ?? command.requestScope) else {
            draftScope = command.requestScope
            notice = command.correction == nil
                ? "This request was typed for a correction that was cancelled, so it was not sent. Send it again to start it as a new goal."
                : "This request was typed for an earlier correction, so it was not sent. Send it again to use it as the current correction."
            return nil
        }
        draftScope = nil
        return scope
    }

    /// A typed request. Goes through the same path as a final transcript.
    /// In Act, keyboard focus goes back to the target application first,
    /// because every native step requires it to be frontmost.
    ///
    /// - Parameter bound: The scope read when the user sent it (see
    ///   ``bindDraft(_:)``; nil: now). Checked before anything is superseded:
    ///   a request sent for a correction dropped meanwhile, or sent as a new
    ///   goal before Correct, is cancelled and changes nothing.
    func submit(_ text: String, scope bound: CommandSession.RequestScope? = nil) async {
        guard let command, command.status.isActive, !text.allSatisfy(\.isWhitespace) else { return }
        // Bound at Send, or now: a correction dropped during the hand-back takes this request with it.
        let scope = bound ?? command.requestScope
        guard scope == command.requestScope else {
            notice = scope.isCorrection
                ? "The correction you sent was discarded because it was cancelled or the session changed before it started. Nothing was sent."
                : "The request you sent was discarded because Correct was chosen before it started. Nothing was sent."
            return
        }
        let id = beginInteraction()
        let mode = command.status.mode
        notice = nil
        consentPrompt = nil
        lastRequest = text
        command.supersedeRequest()
        await withTargetFocus(id, mode: mode) {
            consentCandidate = (text, id)
            command.submit(text, modelFirst: modelFirst, scope: scope)
        }
    }

    /// Push to talk changed phase (hold button or talk shortcut). Partial
    /// speech never reaches the engine; only listening, release and the
    /// final outcome do.
    func voicePhaseChanged(from old: PushToTalkPhase, to new: PushToTalkPhase) {
        voiceActive = new.isActive
        if case (.idle, .listening(let trigger)) = (old, new) {
            // A new press supersedes everything waiting, including an earlier
            // press's transcript still waiting for the focus hand-back.
            voicePress &+= 1
            endInteraction()
            // Typing is watched for hands-free turns only: push to talk keeps
            // its transcript whatever is typed meanwhile. A hands-free turn
            // counts from the conversation's start, not from this press.
            handsFreeTyping = trigger == .conversation
                ? (voicePress, conversation?.typingCountAtStart(of: self) ?? observedTypingCount) : nil
        } else if case .listening(let trigger) = new, trigger != .conversation {
            handsFreeTyping = nil
        }
        guard let command, command.status.isActive else { return }
        switch (old, new) {
        case (.idle, .listening):
            notice = nil
            consentPrompt = nil
            if command.status.state == .listening {
                // The engine still listens for an earlier press whose outcome
                // never arrived or was superseded: end that one, keeping this
                // press's audio.
                endingStaleListening = true
                command.cancelListening()
                endingStaleListening = false
            }
            command.beginListening()
        case (.listening, .finalizing):
            command.releaseListening()
        default:
            break
        }
    }

    /// One outcome per press. A transcript is a request; a failure or
    /// cancellation discards the draft. In Act the transcript waits for the
    /// focus hand-back, inside the engine's finalization window.
    ///
    /// - Parameter press: The ``voicePress`` the outcome belongs to, read when
    ///   it was delivered (nil: the current press). An outcome of an earlier
    ///   press is discarded and never touches the current press's listening.
    func receive(_ outcome: VoiceOutcome, press: UInt64? = nil) async {
        guard let command, command.status.isActive else { return }
        let press = press ?? voicePress
        guard press == voicePress else {
            if case .transcript = outcome, press != discardedPress {
                notice = "A newer spoken request replaced this one, so it was discarded. Nothing was done."
            }
            return
        }
        guard case .transcript(let transcript) = outcome else {
            endInteraction()
            command.submitVoiceOutcome(outcome)
            return
        }
        guard command.status.state == .listening else {
            notice = "Swoop wasn't listening when the spoken request finished, so it was discarded. Nothing was done."
            return
        }
        // Typed over: the notice may not have arrived yet, the gate counted it.
        guard !typedDuringHandsFree(press) else {
            endInteraction()
            conversation?.stop(.typed)
            command.cancelListening()
            notice = "You typed while hands-free was on, so the spoken request was discarded. Nothing was done."
            return
        }
        let id = beginInteraction()
        let mode = command.status.mode
        lastRequest = transcript.text
        let handedBack = await withTargetFocus(id, mode: mode) {
            guard press == voicePress, command.status.state == .listening else { return }
            consentCandidate = (transcript.text, id)
            command.submitVoiceOutcome(outcome, modelFirst: modelFirst)
        }
        // Shut down, or a newer press owns the engine's listening: touch nothing.
        guard !shutDown, press == voicePress else { return }
        guard !handedBack else { return }
        if command.status.state == .listening { command.cancelListening() }
        if id != interaction {
            notice = "The spoken request was cancelled before it could be used. Nothing was done."
        }
    }

    /// A key press was observed while no task was active
    /// (``CommandSession/onTyping``). Ends hands-free in any phase: a
    /// listening turn's transcript is discarded, a response being read aloud
    /// stops, and the microphone never reopens until the user starts
    /// hands-free again. A request already handed over keeps running. The
    /// conversation also checks the count itself, so a dropped or late notice
    /// still stops it before the microphone opens.
    /// Push to talk, the talk shortcut and Swoop's own panel are unaffected:
    /// their keys are exempt or never watched.
    func typingObserved() {
        guard !shutDown, let conversation, conversation.phase.isOn, conversation.typingSource === self,
              conversation.typedSinceStart else { return }
        conversation.stop(.typed)
    }

    /// The Show Swoop shortcut fired. Called synchronously from its callback,
    /// before Swoop activates or shows anything, with where it was pressed
    /// (read before activation).
    ///
    /// Pressed in another app it is an ordinary key press there, although
    /// the window server delivers it to Swoop and input observation exempts
    /// it like a key in the panel (``CommandSession/keyPressedOutsideSwoop()``):
    /// Act, an approval and a request waiting for the focus hand-back or an
    /// outstanding dispatch stop as for any takeover. Hands-free ends now as
    /// for typing, in any phase and also without input observation, and a
    /// transcript of its turn that arrives later is discarded. Push to talk
    /// keeps its transcript, as for any typing. Pressed in one of Swoop's own
    /// windows it changes nothing, like any key in the panel.
    func showSwoopPressed(_ origin: ShowSwoopOrigin) {
        guard origin == .otherApplication, !shutDown, let command else { return }
        command.keyPressedOutsideSwoop()
        // An idle gate already reported typing; a running request or an
        // approval does not, and hands-free must not wait for the next sync.
        if let conversation, conversation.phase.isOn, conversation.typingSource === self { conversation.stop(.typed) }
    }

    /// Whether a key press was observed since the conversation of hands-free `press` started.
    private func typedDuringHandsFree(_ press: UInt64) -> Bool {
        guard let watch = handsFreeTyping, watch.press == press else { return false }
        return observedTypingCount != watch.revision
    }

    /// Whether typing outside Swoop's panel can stop hands-free now: only
    /// while input observation runs (Input Monitoring granted). Otherwise
    /// only typing in the panel's request field does.
    var typingStopsHandsFree: Bool { dependencies.takeover?.isReliable == true }

    /// ``VoiceConversationTypingSource``: the gate's count of non-exempt key
    /// presses (only that a key went down), read without any new observation.
    var observedTypingCount: UInt64 { dependencies.gate.state.typingRevision }

    /// ``VoiceConversationTypingSource``: the count at an explicit
    /// hands-free start, forgetting a modifier held from before it.
    func typingCountForExplicitStart() -> UInt64 { dependencies.gate.typingRevisionForExplicitStart() }

    /// Escape in the panel: declines a consent card, or cancels the voice
    /// draft, an approval or running work, then an armed correction. Returns
    /// false when there is nothing to cancel (the panel then treats Escape as Stop).
    @discardableResult
    func escape() -> Bool {
        if consentPrompt != nil {
            declineConsent()
            return true
        }
        // A request still waiting for the focus hand-back is cancelled too.
        let wasReturningFocus = isReturningFocus
        endInteraction()
        guard let command, command.status.isActive else { return wasReturningFocus }
        if Self.cancelsWork(command) {
            command.escape()
            return true
        }
        if wasReturningFocus { return true }
        guard command.correction != nil else { return false }
        cancelCorrection()
        return true
    }

    /// Whether Escape currently cancels something rather than stopping.
    var escapeCancelsWork: Bool {
        if consentPrompt != nil || isReturningFocus { return true }
        guard let command else { return false }
        return Self.cancelsWork(command) || command.correction != nil
    }

    private static func cancelsWork(_ command: CommandSession) -> Bool {
        let state = command.status.state
        return command.hasQueuedAction || state == .listening || state == .awaitingApproval || state.isActing
    }

    // MARK: Mid-task correction

    /// Correct is offered: a model goal is running, waiting for approval or
    /// interrupted, and nothing else is asking the user first.
    var canCorrect: Bool {
        guard let command, !shutDown, !starting, !grantingConsent, !changingGoalImages,
              consentPrompt == nil, pendingConsent == nil else { return false }
        return command.canCorrect
    }

    /// The explicit Correct action, for typing and push to talk alike. Earlier
    /// work is invalidated at once: an approval or request still waiting for
    /// the focus hand-back returns to nothing, a pending approval or text
    /// review is declined, and remote and native work is cancelled. The next
    /// typed or spoken request is then the correction (see
    /// ``CommandSession/beginCorrection()``). Which words the user says
    /// never decides this; only this action does.
    func beginCorrection() {
        guard let command, canCorrect else { return }
        endInteraction()
        discardVoice(command)
        notice = nil
        command.beginCorrection()
    }

    /// Keeps the stopped goal as it is and takes the next request as a new one.
    /// A correction still waiting for the focus hand-back, being recorded or
    /// finalizing is cancelled too: nothing said for it is ever submitted.
    func cancelCorrection() {
        guard let command, command.correction != nil else { return }
        endInteraction()
        discardVoice(command)
        command.cancelCorrection()
        notice = "Correction cancelled. Nothing more was done."
    }

    /// Correct and Cancel Correction change what the next spoken request
    /// means, so speech already under way is discarded: hands-free stops (it
    /// never reopens by itself), the engine stops listening, capture is
    /// cancelled and a transcript of the current press arriving later is dropped.
    private func discardVoice(_ command: CommandSession) {
        conversation?.stop(.user)
        // Listening ends with CANCEL_AUDIO; a press still queued behind a dispatch is dropped.
        command.cancelListening()
        if voiceActive { onCancelAudio?() }
        // Already discarded, with no press since: keep that press's late outcome silent.
        if let discardedPress, voicePress == discardedPress &+ 1 { return }
        discardedPress = voicePress
        voicePress &+= 1
    }

    /// The command session dropped an armed correction without using it:
    /// its scope changed (window images, consent, model, mode, window or
    /// session), or Cancel Correction. Whatever was started for it returns
    /// to nothing, the same as Cancel Correction: a request or transcript
    /// waiting for the focus hand-back, the press being recorded or
    /// finalized and its late transcript. Nothing said or typed for it is
    /// ever submitted, as a correction or as a new goal.
    private func correctionDropped(inputDiscarded: Bool) {
        guard !shutDown, let command else { return }
        let discarded = inputDiscarded || voiceActive || isReturningFocus
        endInteraction()
        discardVoice(command)
        notice = discarded
            ? "The correction in progress was discarded because the session changed. Nothing was sent."
            : "The correction was discarded because the session changed. Nothing was sent."
    }

    /// A notice for a change that also dropped the armed correction.
    private static func dropping(_ hadCorrection: Bool, _ message: String) -> String {
        hadCorrection ? message + " The correction in progress was discarded and nothing was sent for it." : message
    }

    /// Resumes exactly the interruption the user saw: a newer interruption,
    /// a cancellation or any other change while focus is handed back makes it stale.
    func resume() async {
        guard let command, canResume else { return }
        let id = beginInteraction()
        let mode = command.status.mode
        let generation = command.status.generation
        notice = nil
        await withTargetFocus(id, mode: mode) {
            guard canResume, command.status.generation == generation else { return }
            command.resume()
        }
    }

    /// Resume is offered: the engine allows it, no replacement superseded that
    /// interruption and no correction of it is armed (Cancel Correction first).
    var canResume: Bool {
        guard let command else { return false }
        return command.status.allowsResume && command.correction == nil
    }

    /// Guide or Act. Act is offered only when every Act capability is
    /// available; the engine re-checks and refuses otherwise.
    func setMode(_ mode: CommandMode) {
        guard let command, command.status.isActive, mode != command.status.mode else { return }
        refreshAct()
        if mode == .act, !act.isAvailable { return }
        consentPrompt = nil
        endInteraction()
        command.setMode(mode)
    }

    // MARK: Approval and focus hand-back

    /// Approves exactly `approval`, once. For a native action Swoop first
    /// hands keyboard focus back to the target application (the panel
    /// borrowed it for the click) and only approves once that application is
    /// frontmost again. If it can't, the approval is rejected and nothing is
    /// done. Payload approvals send the exact previewed bytes.
    func approve(_ approval: CommandApproval) async {
        guard let command, command.approval?.id == approval.id, !isReturningFocus else { return }
        let id = beginInteraction()
        let mode = command.status.mode
        if case .action = approval.kind {
            let handBack = await returnFocus(id)
            // Expired, rejected, cancelled, superseded or replaced meanwhile: do nothing.
            guard isCurrent(id, mode: mode), command.approval?.id == approval.id else { return }
            guard handBack == .ready else {
                command.reject(approval)
                notice = handBackNotice(handBack)
                return
            }
        }
        command.approve(approval)
    }

    /// Keep watching until the command has armed its own gate. Submission
    /// runs synchronously on the main actor, so a takeover during submission
    /// can still cancel the work before any asynchronous effect starts.
    @discardableResult
    private func withTargetFocus(_ id: UInt64, mode: CommandMode, perform: () -> Void) async -> Bool {
        guard isCurrent(id, mode: mode) else { return false }
        guard mode == .act else {
            perform()
            return true
        }
        let gate = dependencies.gate
        guard let watch = gate.beginHandBack() else {
            conversation?.stop(.interrupted)
            notice = "Swoop can't detect the mouse and keyboard right now, so nothing was done. Try again."
            return false
        }
        let handBack = await returnFocus(id, watch: watch)
        let ready = isCurrent(id, mode: mode) && handBack == .ready && gate.handBackIsClear(watch)
        if ready { perform() }
        let clear = gate.endHandBack(watch)
        guard !shutDown else { return false }
        // Taken over (input or lost observation), even if the interaction
        // ended meanwhile: hands-free stops before anything can make the
        // session ready again, so it never reopens the microphone or reads aloud.
        if !clear { conversation?.stop(.interrupted) }
        guard id == interaction else { return false }
        guard clear else {
            if ready { command?.escape() }
            notice = "You used the mouse or keyboard while Swoop was switching back to \(target.applicationName), so nothing was done."
            return false
        }
        if handBack != .ready { notice = handBackNotice(handBack) }
        return ready
    }

    /// How a focus hand-back ended.
    private enum HandBack: Equatable {
        case ready
        /// The target application did not come to the front.
        case notFrontmost
        /// It did, but the selected window was not ready within the wait.
        case notReady(AccessibilityHandBack)
        /// The scope no longer verifies.
        case failed(AccessibilityFailure)
    }

    /// Activates the target application, then waits (bounded) until its
    /// selected window is focused and readable, or `watch` is taken over.
    private func returnFocus(_ id: UInt64, watch: UInt64? = nil) async -> HandBack {
        isReturningFocus = true
        var handBack: HandBack = await dependencies.returnFocus(target.processID) ? .ready : .notFrontmost
        if handBack == .ready, let status = dependencies.handBackStatus {
            handBack = await waitUntilReady(id, watch: watch, status: status)
        }
        if id == interaction, isReturningFocus { isReturningFocus = false }
        return handBack
    }

    private func waitUntilReady(
        _ id: UInt64, watch: UInt64?,
        status: @MainActor (AccessibilityGeometry) async -> Result<AccessibilityHandBack, AccessibilityFailure>
    ) async -> HandBack {
        let deadline = ContinuousClock.now + dependencies.handBackTimeout
        while true {
            let result = await status(AccessibilityGeometry(revision: geometryRevision, frame: windowFrame))
            // Ended or taken over meanwhile: the caller discards whatever this says.
            guard id == interaction, !shutDown, watch.map(dependencies.gate.handBackIsClear) ?? true else {
                return .notReady(.focusUnknown)
            }
            let expired = ContinuousClock.now >= deadline
            switch result {
            case .success(.ready): return .ready
            case .success(let reason): if expired { return .notReady(reason) }
            // The window may still be settling after activation.
            case .failure(.geometryChanged) where !expired: break
            case .failure(let failure): return .failed(failure)
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    private func handBackNotice(_ handBack: HandBack) -> String {
        let app = target.applicationName
        return switch handBack {
        case .ready, .notFrontmost, .notReady(.applicationInactive):
            "Couldn't switch back to \(app), so nothing was done. Click its window, then try again."
        case .notReady(.dialogFocused):
            "A dialog or sheet in \(app) is in front of the selected window, so nothing was done. Close it, then try again."
        case .notReady(.otherWindowFocused):
            "Another \(app) window is in front of the selected window, so nothing was done. Click the selected window, then try again."
        case .notReady(.focusUnknown), .notReady(.ready):
            "Swoop couldn't tell what is focused in \(app), so nothing was done. Click the selected window, then try again."
        case .failed:
            "Swoop couldn't confirm the selected window in \(app), so nothing was done. Click its window, then try again."
        }
    }

    func reject(_ approval: CommandApproval) {
        endInteraction()
        command?.reject(approval)
    }

    /// Seconds until `approval` expires, from the engine clock.
    func secondsRemaining(for approval: CommandApproval) -> Int? {
        guard let expiresAt = approval.expiresAt else { return nil }
        let now = dependencies.clock.now()
        guard expiresAt > now else { return 0 }
        return Int((expiresAt - now + 999_999_999) / 1_000_000_000)
    }

    // MARK: Remote consent (one path, through CommandSession)

    /// Allows remote help for this session, window, connection and model, then
    /// sends the request the card showed through the command session. Images
    /// are a separate opt-in and every image still needs its own approval.
    /// `reviewingText` (the card's default) shows every text-only payload of
    /// this consent for approval before it is sent; off sends text directly.
    func allowRemoteAndSend(_ prompt: ConsentPrompt, allowingImages: Bool, reviewingText: Bool = true) async {
        guard let command, consentPrompt == prompt, !grantingConsent else { return }
        grantingConsent = true
        defer { grantingConsent = false }
        // The visual card grants exactly one thing: images, which also need
        // Screen Recording now. Without both the card stays and nothing is granted.
        if prompt.purpose == .visualFallback || (allowingImages && prompt.imagesAvailable) {
            refreshCapabilities()
            guard allowingImages, prompt.imagesAvailable else { return }
            guard visualCapture == .available else {
                notice = PayloadImageWithholding.screenRecordingRequired.message
                return
            }
        }
        let id = beginInteraction()
        let mode = command.status.mode
        consentPrompt = nil
        // The card must bind exactly the pair the user saw.
        guard command.remote.selection?.binds(prompt.selection) == true,
              command.remote.connection?.id == prompt.connection.id else {
            notice = "The connection changed while permission was shown. Nothing was sent."
            return
        }
        do throws(ProviderFailure) {
            try await command.grantConsent(prompt.offer, allowingImages: allowingImages && prompt.imagesAvailable,
                                           reviewingText: reviewingText)
        } catch {
            notice = "Remote help was not allowed: \(error.userMessage) Nothing was sent."
            return
        }
        guard !shutDown, command.status.isActive else { return }
        // The selection may have changed while consent was being recorded:
        // consent must cover exactly what the card showed, or nothing.
        guard command.remote.selection?.binds(prompt.selection) == true, command.remote.connection?.id == prompt.connection.id,
              connections?.selection?.binds(prompt.selection) == true else {
            await command.revokeConsent()
            notice = "The connection changed while permission was shown. Nothing was sent."
            return
        }
        guard isCurrent(id, mode: mode) else { return }
        lastRequest = prompt.request
        command.supersedeRequest()
        await withTargetFocus(id, mode: mode) {
            command.submit(prompt.request, modelFirst: prompt.modelFirst)
        }
    }

    /// Keep Local: nothing is sent and no consent is recorded.
    func declineConsent() {
        guard let prompt = consentPrompt else { return }
        consentPrompt = nil
        if prompt.modelFirst {
            setModelFirst(false)
            notice = "Nothing was sent. Local commands are on. Submit again to try locally."
        } else {
            notice = "Kept local. Nothing was sent."
        }
    }

    // MARK: Window images for model goals

    /// Whether every model step of this session asks for one fresh image of
    /// the selected window: model interpretation is on and image consent was
    /// granted (on the consent card or with ``setGoalImages(_:)``). Each
    /// image is still captured for its own step, checked for privacy and
    /// shown for approval before it is sent.
    var goalImagesEnabled: Bool {
        guard let command else { return false }
        return modelFirst && command.remote.consentsToText && command.remote.consentsToImages
    }

    /// The window images opt-in can be changed now: model interpretation
    /// with remote help allowed and a model verified for images. Turning it
    /// off is always possible then (it cancels any image work); turning it
    /// on also needs nothing in progress that the change would alter.
    var canChangeGoalImages: Bool {
        guard let command, let offer = command.remote.consentOffer, modelFirst, command.remote.consentsToText,
              offer.imagesAvailable, !shutDown, !grantingConsent, !changingGoalImages else { return false }
        if goalImagesEnabled { return true }
        guard goalImageRestriction == nil else { return false }
        let state = command.status.state
        return (state == .ready || state == .interrupted) && !command.hasQueuedAction && !isReturningFocus && consentPrompt == nil
    }

    /// Turning window images on waits while a correction is armed, while an
    /// interrupted corrected task's last dispatch is not reported yet (the
    /// report decides whether it can be resumed), or while a corrected task
    /// can still be resumed: the wider grant would drop the correction (or
    /// the context its task is resumed with). Turning them off stays
    /// possible, and says what it drops.
    var goalImageRestriction: String? {
        guard let command, !goalImagesEnabled else { return nil }
        if command.correction != nil {
            return "Finish or cancel the correction before turning on window images."
        }
        guard command.correctedGoal != nil else { return nil }
        if command.status.state == .interrupted, command.hasUnreportedDispatch {
            return "Wait until the interrupted step of the corrected task is reported before turning on window images."
        }
        if command.status.allowsResume {
            return "Resume the corrected task or start a new request before turning on window images."
        }
        return nil
    }

    /// The explicit, per-session opt-in (or opt-out) to window images for
    /// model goals after remote help was allowed text-only. Turning it on
    /// needs Screen Recording now; without it nothing changes and the panel
    /// says why. Binds exactly the current offer (window, connection, model)
    /// and keeps the text review choice. Turning it off withdraws image
    /// consent at once: a capture in progress is cancelled and nothing it
    /// took is used. Never captures or sends anything by itself.
    func setGoalImages(_ enabled: Bool) async {
        guard let command, enabled != goalImagesEnabled else { return }
        // Read when the change runs, not when the toggle was drawn: Correct may have come first.
        if enabled, let restriction = goalImageRestriction {
            notice = restriction
            return
        }
        guard canChangeGoalImages, let offer = command.remote.consentOffer else { return }
        if enabled {
            if let refusal = dependencies.privacy?.remoteRefusal {
                notice = PayloadImageWithholding.privacy(refusal).message
                return
            }
            refreshCapabilities()
            guard readVisualCapture() == .available else {
                notice = PayloadImageWithholding.screenRecordingRequired.goalImagesMessage
                return
            }
        }
        changingGoalImages = true
        defer { changingGoalImages = false }
        let hadCorrection = command.correction != nil
        endInteraction()
        do throws(ProviderFailure) {
            try await command.grantConsent(offer, allowingImages: enabled, reviewingText: command.remote.reviewsText)
        } catch {
            guard enabled else {
                // Fail closed: images must stop even if the narrower change failed.
                await command.revokeConsent()
                notice = Self.dropping(hadCorrection, "Window images couldn't be turned off on their own, so remote help was withdrawn for this session. Nothing more is sent.")
                return
            }
            guard command.remote.consentsToText else {
                // Refused after the coordinator recorded it: withdrawn entirely (fail closed).
                notice = "Window images were not turned on, and remote help was withdrawn for this session. Nothing was captured or sent."
                return
            }
            // Held back for a corrected task that changed meanwhile: say why, as the toggle does.
            notice = goalImageRestriction ?? "Window images were not turned on: \(error.userMessage) Nothing was captured or sent."
            return
        }
        guard !shutDown else { return }
        notice = enabled
            ? "Each model step now asks for a fresh image of this window. You approve every image before it is sent."
            : Self.dropping(hadCorrection, "Window images are off. Model steps send text only.")
    }

    // MARK: Continuous capture

    private struct ContinuousCaptureScope: Equatable {
        let connection: ProviderConnection?
        let selection: ModelSelection?
    }

    /// How long the stream keeps capturing this window after a step, when
    /// continuous capture is on; nil without a stream.
    var continuousCaptureIdle: Duration? { dependencies.goalImageStream?.idleGrace }

    /// Continuous capture can be turned on now: window images are on for an
    /// active session, the current consent offer is for the pair consent was
    /// recorded for (no connection or model change, cancellation or scope
    /// change is still being applied or queued), Screen Recording is granted
    /// and nothing refuses this window. Turning it off is always possible.
    var canChangeContinuousCapture: Bool {
        if continuousCapture { return true }
        guard let command, queuedRemoteUpdates == 0, let offer = command.remote.consentOffer, !command.remote.isChangingSelection,
              offer.imagesAvailable, offer.connection == command.remote.connection,
              offer.selection == command.remote.selection else { return false }
        return dependencies.goalImageStream != nil && goalImagesEnabled && !shutDown && endReason == nil
            && !changingGoalImages && visualCapture == .available && dependencies.privacy?.remoteRefusal == nil
    }

    /// The explicit opt-in to continuous capture of this window while window
    /// images for model goals are on. On, one stream of this window runs
    /// while a step needs an image and for ``continuousCaptureIdle`` after
    /// it, so a step can use a frame presented after its own checks instead
    /// of a new screenshot. Each image is still checked for privacy and shown
    /// for approval. Off (the default, and on any change of window images,
    /// connection, model, session, permission or privacy) stops the stream at
    /// once and releases its buffers.
    func setContinuousCapture(_ enabled: Bool) {
        guard enabled != continuousCapture else { return }
        if enabled {
            guard let command else { return }
            readVisualCapture()
            guard canChangeContinuousCapture else { return }
            continuousCaptureScope = ContinuousCaptureScope(connection: command.remote.connection, selection: command.remote.selection)
        } else {
            continuousCaptureScope = nil
        }
        continuousCapture = enabled
        syncGoalImageStream()
        if enabled, let idle = continuousCaptureIdle {
            notice = "Swoop now keeps capturing this window while a step needs an image and for \(Self.seconds(idle)) after it. You still approve every image."
        } else if !enabled {
            notice = "Continuous capture is off. Each step takes one screenshot."
        }
    }

    /// Ends continuous capture because something it depended on changed.
    private func resetContinuousCapture(_ message: String? = nil) {
        guard continuousCapture else { return }
        continuousCapture = false
        continuousCaptureScope = nil
        syncGoalImageStream()
        if let message { notice = message }
    }

    nonisolated static func seconds(_ duration: Duration) -> String {
        let seconds = max(duration.components.seconds, 0)
        return seconds == 1 ? "1 second" : "\(seconds) seconds"
    }

    /// The window stream runs only while continuous capture is on and
    /// ``goalImagesEnabled`` holds for an active session on the connection and
    /// model it was turned on for. Anything else turns continuous capture off
    /// and stops the stream at once. `remote` is the value being published
    /// (`$remote` delivers it before the property changes).
    ///
    /// A connection or model change counts from the moment it is reported,
    /// not when it lands: until then the old pair's consent flags still read
    /// true, but its offer is already withdrawn. An offer withdrawn only for
    /// a cancellation or scope change of the same pair (every new step
    /// cancels the previous one's provider work) keeps continuous capture on;
    /// an offer that is published must be for the pair it was turned on for.
    private func syncGoalImageStream(_ remote: CommandRemoteState? = nil) {
        guard let stream = dependencies.goalImageStream else { return }
        let remote = remote ?? command?.remote
        let scope = ContinuousCaptureScope(connection: remote?.connection, selection: remote?.selection)
        let offerMatches = remote.map { remote in
            remote.consentOffer.map { ContinuousCaptureScope(connection: $0.connection, selection: $0.selection) == scope } ?? true
        } ?? false
        let eligible = !shutDown && endReason == nil && modelFirst
            && remote?.consentsToText == true && remote?.consentsToImages == true
            && remote?.isChangingSelection == false && remote?.isAvailable == true && offerMatches
            && continuousCaptureScope == scope
            && continuousCaptureRefusal == nil
        if continuousCapture, !eligible {
            continuousCapture = false
            continuousCaptureScope = nil
        }
        stream.setArmed(continuousCapture && eligible)
    }

    /// Withdraws remote help for this session. Pending remote work is cancelled.
    func revokeConsent() async {
        guard let command else { return }
        let hadCorrection = command.correction != nil
        endInteraction()
        consentPrompt = nil
        await command.revokeConsent()
        notice = Self.dropping(hadCorrection, "Remote help permission was withdrawn for this session.")
    }

    // MARK: Privacy

    /// The user changed the excluded apps in Settings. Applied synchronously:
    /// the privacy guard holds the new list before this returns, so no later
    /// remote step, field read or typing step passes under the old one. If
    /// this target became excluded, the session ends at once, releasing its
    /// scope, approvals, highlights, consent and remote work; a new session
    /// on it stays local.
    func exclusionsChanged(_ identifiers: Set<String>) {
        guard let privacy = dependencies.privacy, !shutDown else { return }
        let before = privacy.targetRefusal
        let after = privacy.updateUserExclusions(identifiers)
        privacyNotice = after?.message
        guard before == nil, after != nil else {
            if before != after {
                endInteraction()
                enqueueRemoteSync()
            }
            return
        }
        consentPrompt = nil
        shutdown()
        finish(.permissionRevoked, message: "The session ended because \(target.applicationName) is now excluded. Nothing more was sent.")
    }

    /// An Accessibility refresh temporarily clears the last observation.
    /// Preserve an existing opt-in during that gap. Enabling capture and
    /// preparing an image still require a checked window.
    private var continuousCaptureRefusal: SessionPrivacyRefusal? {
        let refusal = dependencies.privacy?.remoteRefusal
        return refusal == .unchecked ? nil : refusal
    }

    /// Between steps the stream keeps capturing for its idle time with no
    /// step checking privacy, so every tick of the privacy watch re-reads the
    /// refusal (Secure Event Input, exclusions, a password field in the newest
    /// Accessibility read) and turns continuous capture off at once. `.unchecked` alone does not:
    /// it holds during every Accessibility read, and no frame is used before
    /// the next step's own read of the window.
    private func checkContinuousCapturePrivacy() {
        guard continuousCapture, let refusal = continuousCaptureRefusal else { return }
        resetContinuousCapture("Continuous capture stopped. \(refusal.message)")
    }

    /// Runs the privacy watch exactly while continuous capture is on for a
    /// live session, separately from window polling: a held window lookup or
    /// geometry update never delays a refusal. Each tick is one synchronous
    /// check on the main actor. The task holds the controller only during
    /// that check, so it never keeps a released session alive.
    private func syncPrivacyWatch() {
        guard continuousCapture, !shutDown, endReason == nil,
              let interval = dependencies.privacyCheckInterval.map(Self.nanoseconds), interval > 0 else {
            privacyWatch?.cancel()
            privacyWatch = nil
            return
        }
        guard privacyWatch == nil else { return }
        let clock = dependencies.clock
        privacyWatch = Task { [weak self] in
            while !Task.isCancelled {
                let (deadline, overflow) = clock.now().addingReportingOverflow(interval)
                do { try await clock.sleep(until: overflow ? .max : deadline) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.checkContinuousCapturePrivacy()
            }
        }
    }

    nonisolated static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let (whole, overflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { return .max }
        let (total, carry) = whole.addingReportingOverflow(UInt64(attoseconds / 1_000_000_000))
        return carry ? .max : total
    }

    /// A remote step was refused for privacy (see ``SessionPrivacyRefusal``).
    private func privacyRefused(_ refusal: SessionPrivacyRefusal) {
        resetContinuousCapture()
        guard !shutDown else { return }
        notice = refusal.message
    }

    // MARK: Window identity and geometry

    /// Re-reads the selected window. A closed window or a new owner ends the
    /// session; a move or resize starts a new geometry revision so stale
    /// highlights, approvals and proposals are rejected.
    /// A frame the Accessibility scope did not accept (AX lagging the window
    /// server, a window briefly missing) is offered again, under a new
    /// revision, on the next refresh until the scope takes it.
    /// Privacy is not checked here: the privacy watch does that on its own
    /// schedule, so a slow lookup can't hold it back.
    func refreshTarget() async {
        guard let command, !shutDown, command.status.isActive else { return }
        let current = await dependencies.lookupWindow(target.windowNumber)
        guard !shutDown, command.status.isActive else { return }
        guard let current, current.processID == target.processID else {
            pendingEndReason = .targetLost
            endInteraction()
            command.targetLost()
            return
        }
        refreshCapabilities(onScreen: current.isOnScreen)
        // The command session retries a refused frame itself: once the scope
        // holds the current revision there is nothing left to offer.
        if geometryPending, dependencies.accessibility.currentScope?.geometry.revision == geometryRevision {
            geometryPending = false
        }
        defer { placementChanged() }
        guard current.bounds != windowFrame || geometryPending else { return }
        if windowFrame != current.bounds { windowFrame = current.bounds }
        geometryRevision &+= 1
        let revision = geometryRevision
        placementChanged()
        await command.updateGeometry(AccessibilityGeometry(revision: revision, frame: current.bounds))
        guard revision == geometryRevision, !shutDown else { return }
        geometryPending = dependencies.accessibility.currentScope?.geometry.revision != revision
    }

    /// Hides the highlight while the window is off screen, its frame is not
    /// in the scope yet or the highlight belongs to an older frame. Never
    /// shows one again: only the engine's next highlight does.
    private func placementChanged() {
        // A numbered highlight also needs scrolling to stay observable.
        command?.revalidateNumberedHighlight()
        updateVisibleHighlight(visibleHighlight)
    }

    private func updateVisibleHighlight(_ highlight: CommandHighlight?) {
        // A request can resync Accessibility before the next window poll.
        // Only a new highlight for the accepted frame may become visible.
        let placeable = appInputs.targetOnScreen && dependencies.accessibility.currentScope?.geometry.revision == geometryRevision
        let next = highlight.flatMap { placeable && $0.geometryRevision == geometryRevision ? $0 : nil }
        if next != visibleHighlight { visibleHighlight = next }
    }

    /// Re-reads the app-owned capability rows (voice, shortcut, screen
    /// recording, overlay) and reports a change to the engine.
    func refreshCapabilities(onScreen: Bool? = nil) {
        guard let command, !shutDown, command.status.isActive else { return }
        var inputs = dependencies.capabilityInputs()
        if inputs.snapshot[.visualCapture] != .available {
            resetContinuousCapture("Continuous capture is off because Screen Recording is no longer allowed for Swoop.")
        }
        inputs.targetOnScreen = onScreen ?? appInputs.targetOnScreen
        guard inputs != appInputs else { return refreshAct() }
        appInputs = inputs
        command.updateCapabilities(inputs.snapshot)
        refreshAct()
    }

    // MARK: Private

    private func observe() {
        guard let command else { return }
        command.onDecision = { [weak self] decision in self?.decided(decision) }
        command.onTyping = { [weak self] in self?.typingObserved() }
        command.onCorrectionDropped = { [weak self] discarded in self?.correctionDropped(inputDiscarded: discarded) }
        command.onCancelAudio = { [weak self] in
            guard let self, !self.endingStaleListening else { return }
            self.onCancelAudio?()
        }
        command.$status
            .sink { [weak self] status in
                // `$status` publishes before the property changes; use the value.
                MainActor.assumeIsolated { self?.statusChanged(status) }
            }
            .store(in: &cancellables)
        command.$remote
            .sink { [weak self] remote in
                MainActor.assumeIsolated {
                    self?.remoteChanged(remote)
                    self?.syncGoalImageStream(remote)
                }
            }
            .store(in: &cancellables)
        command.$highlight
            .sink { [weak self] highlight in
                MainActor.assumeIsolated { self?.updateVisibleHighlight(highlight) }
            }
            .store(in: &cancellables)
        guard let connections else { return }
        connections.$selection
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] selection in
                MainActor.assumeIsolated { self?.selectionChanged(selection) }
            }
            .store(in: &cancellables)
        connections.$planAccounts
            .dropFirst()
            .sink { [weak self] accounts in
                MainActor.assumeIsolated { self?.planAccountsChanged(accounts) }
            }
            .store(in: &cancellables)
        connections.invalidations
            .sink { [weak self] invalidation in
                MainActor.assumeIsolated { self?.connectionInvalidated(invalidation) }
            }
            .store(in: &cancellables)
    }

    private func statusChanged(_ status: CommandStatus) {
        guard !shutDown, !starting else { return }
        if status.mode != observedMode {
            observedMode = status.mode
            endInteraction()
        }
        if status.isActive {
            wasActive = true
        } else if wasActive {
            wasActive = false
            finish(pendingEndReason ?? Self.endReason(status), message: status.message, effectUncertain: status.effectUncertain)
            return
        }
        refreshAct()
        if status.state == .ready {
            // @Published delivers the new value before updating the property.
            Task { [weak self] in self?.updateInterpretationDefault() }
        }
    }

    /// The engine's answer to the request just submitted, as one whole
    /// decision (`status` is published field by field). If it is
    /// "unrecognized" and remote help could answer it, offer the consent card
    /// for exactly that text, once.
    private func decided(_ decision: CommandDecision) {
        guard let candidate = consentCandidate, !decision.isStale, !Self.notAnAnswer.contains(decision.reason),
              Self.answers.contains(decision.effect) else { return }
        consentCandidate = nil
        let request = candidate.request
        guard candidate.interaction == interaction, consentPrompt == nil, let command else { return }
        if Self.offersVisualFallback(decision) { return offerVisualFallback(candidate, remote: command.remote) }
        // Already consented: text the provider layer can never accept failed
        // before anything was sent. The core can only call that an
        // unsupported capability; say what it was.
        if decision.effect == .explain, decision.reason == .providerUnsupportedCapability,
           let problem = CommandRemoteInstructionProblem(request: request) {
            notice = problem.message
            return
        }
        guard decision.effect == .explain, decision.reason == .unrecognized else { return }
        guard command.remote.isAvailable else {
            if modelFirst { notice = "Choose a verified model or turn off model interpretation. Nothing was sent." }
            return
        }
        guard !command.remote.consentsToText else { return }
        // Never ask to allow a send that would be refused: say why instead.
        if let problem = CommandRemoteInstructionProblem(request: request) {
            notice = problem.message
            return
        }
        guard let offer = command.remote.consentOffer else {
            // Withdrawn while a provider change runs: offer the card once it is re-issued.
            pendingConsent = (candidate.request, candidate.interaction, .text)
            return
        }
        lastPrompt &+= 1
        consentPrompt = ConsentPrompt(id: lastPrompt, request: request, offer: offer, modelFirst: modelFirst)
    }

    /// Shows a waiting consent card once the offer is re-issued. Remote help
    /// becoming unavailable or consented, or a newer interaction, drops it.
    /// `$remote` publishes before the property changes: `remote` is the new value.
    private func remoteChanged(_ remote: CommandRemoteState) {
        guard let pending = pendingConsent else { return }
        let consented = pending.purpose == .visualFallback ? remote.consentsToImages : remote.consentsToText
        guard pending.interaction == interaction, !shutDown, consentPrompt == nil, remote.isAvailable, !consented else {
            pendingConsent = nil
            return
        }
        guard let offer = remote.consentOffer else { return }
        pendingConsent = nil
        switch pending.purpose {
        case .text:
            lastPrompt &+= 1
            consentPrompt = ConsentPrompt(id: lastPrompt, request: pending.request, offer: offer, modelFirst: modelFirst)
        case .visualFallback:
            offerVisualFallback((pending.request, pending.interaction), remote: remote)
        }
    }

    /// Only "find the settings icon" (the one request the core may answer from
    /// pixels) that found no labeled control in a complete Accessibility
    /// snapshot. A missing capability, an incomplete or unreadable window, an
    /// ambiguous or hidden match and every other request are not eligible.
    static func offersVisualFallback(_ decision: CommandDecision) -> Bool {
        decision.effect == .explain && decision.reason == .notFound && decision.intent == .findSettings
            && decision.capability == nil
    }

    /// Offers one image of this window for the settings request, or explains
    /// why visual help can't be offered. Remote help must be available with a
    /// model verified for images; a visible password field, secure input or an
    /// unchecked window refuse it. Screen Recording is explained on the card.
    /// An offer withdrawn while a provider change runs is retried once it is re-issued.
    private func offerVisualFallback(_ candidate: (request: String, interaction: UInt64), remote: CommandRemoteState) {
        let request = candidate.request
        guard remote.isAvailable, !remote.consentsToImages, let offer = remote.consentOffer else {
            if remote.isAvailable, !remote.consentsToImages {
                pendingConsent = (request, candidate.interaction, .visualFallback)
            } else if remote.consentsToImages, readVisualCapture() != .available {
                // Images already allowed: only Screen Recording can have kept the core text-only.
                notice = PayloadImageWithholding.screenRecordingRequired.message
            }
            return
        }
        guard offer.imagesAvailable else {
            notice = "Visual help needs a model verified for images. This one isn't, so nothing was sent."
            return
        }
        if let refusal = dependencies.privacy?.remoteRefusal {
            notice = PayloadImageWithholding.privacy(refusal).message
            return
        }
        readVisualCapture()
        lastPrompt &+= 1
        consentPrompt = ConsentPrompt(id: lastPrompt, request: request, offer: offer, purpose: .visualFallback)
    }

    /// Screen Recording as of now, read without prompting. Runs inside an
    /// engine decision, so it updates only what the card shows; the engine
    /// hears about a change through ``refreshCapabilities(onScreen:)``.
    @discardableResult
    private func readVisualCapture() -> CapabilityStatus {
        let capture = dependencies.capabilityInputs().snapshot[.visualCapture]
        if visualCapture != capture { visualCapture = capture }
        return capture
    }

    /// The image source withheld the image for the payload of `withheld.generation`.
    private func imageWasWithheld(_ withheld: PayloadImageLedger.Withheld) {
        // Privacy and permission refusals end continuous capture, whichever
        // step they were for. So does missing Accessibility evidence (an
        // incomplete, stale or unreadable read before or after the capture):
        // the image source reads unwrapped Accessibility, so the privacy
        // guard never sees it, and the stream would keep receiving a window
        // that could not be cleared of password fields.
        switch withheld.reason {
        case .privacy, .screenRecordingRequired, .accessibilityEvidence: resetContinuousCapture()
        default: break
        }
        guard !shutDown, command?.status.generation == withheld.generation else { return }
        imageWithheld = withheld
        // Image-enabled goals stop rather than silently switching to text.
        if goalImagesEnabled { notice = withheld.reason.goalStepMessage }
    }

    private static let answers: Set<CommandEffect> = [
        .highlight, .clarify, .explain, .complete, .requestApproval, .preparePayload, .interrupted, .ended,
    ]

    /// Decisions that clear the way for a request (Escape of earlier work,
    /// bookkeeping) rather than answer it.
    private static let notAnAnswer: Set<CommandReason> = [
        .none, .approvalRejected, .interrupted, .listeningCancelled, .listeningStarted, .stopped, .modeChanged,
        .consentChanged, .sessionStarted, .staleResultIgnored, .resumed,
    ]

    private func finish(_ reason: ScopeEndReason, message: String, effectUncertain: Bool? = nil) {
        guard endReason == nil else { return }
        endReason = reason
        syncGoalImageStream()
        endInteraction()
        pollTask?.cancel()
        pollTask = nil
        consentPrompt = nil
        onEnded?(reason, message, effectUncertain ?? (command?.status.effectUncertain == true))
    }

    static func endReason(_ status: CommandStatus) -> ScopeEndReason {
        switch (status.reason, status.capability) {
        case (.targetLost, _), (_, .targetSelection?): .targetLost
        case (.captureRevoked, _), (.capabilityLost, .visualCapture?): .captureLost
        case (.capabilityLost, _), (.missingCapability, _): .permissionRevoked
        default: .userStop
        }
    }

    /// Publishes only a change, so idle polling never re-renders the panel.
    private func refreshAct() {
        let report = command?.target == nil ? nil : dependencies.accessibility.latestReport
        let next = ActAvailability(app: appInputs.snapshot, report: report, takeover: dependencies.takeover?.status ?? .unsupported)
        if next != act { act = next }
        let capture = appInputs.snapshot[.visualCapture]
        if visualCapture != capture { visualCapture = capture }
    }

    private func startPolling() {
        pollTask?.cancel()
        guard let interval = dependencies.pollInterval else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.refreshTarget()
            }
        }
    }

    // MARK: Remote selection

    /// `$selection` delivers the new value. A different pair, or the same
    /// pair with other verified capabilities (image support lost), turns
    /// continuous capture off now: the update may wait behind earlier ones on
    /// `remoteTail` before ``CommandSession/selectModel(_:_:signedIn:)``
    /// withdraws anything. The same selection keeps it.
    private func selectionChanged(_ selection: ModelSelection?) {
        endInteraction()
        if selection != continuousCaptureScope?.selection { resetContinuousCapture() }
        enqueueRemoteSync()
    }

    /// `$planAccounts` delivers the new value. A plan account that is no
    /// longer usable (missing, signed out, plan usage off) for the connection
    /// continuous capture is on for turns it off now, as ``selectionChanged(_:)``
    /// does; an ordinary refresh, and any other kind of connection, keeps it.
    private func planAccountsChanged(_ accounts: [ConnectionID: PlanAccountSummary]) {
        if let connection = continuousCaptureScope?.connection, !Self.isSignedIn(connection, planAccounts: accounts) {
            resetContinuousCapture()
        }
        enqueueRemoteSync()
    }

    private func connectionInvalidated(_ invalidation: ConnectionInvalidation) {
        endInteraction()
        consentPrompt = nil
        // Consent is revoked once the queue reaches this update; capture
        // stops now.
        resetContinuousCapture()
        notice = invalidation.message
        if let id = invalidation.connectionID, let connections {
            switch invalidation.reason {
            case .signedOut:
                // Sent before the account summary changes: hold the old one as signed out.
                signingOut.updateValue(connections.planAccounts[id], forKey: id)
            case .signedIn:
                signingOut.removeValue(forKey: id)
            default:
                break
            }
        }
        enqueueRemote { controller in
            guard let command = controller.command, !controller.shutDown else { return }
            // The service already ended the coordinator's scope. Clear the
            // engine's consent too (a re-sign-in keeps the same IDs), return
            // to Guide and report the new selection. Nothing is resent.
            await command.revokeConsent()
            if command.status.mode == .act { command.setMode(.guide) }
            await controller.syncRemote()
        }
    }

    private func enqueueRemoteSync() {
        enqueueRemote { await $0.syncRemote() }
    }

    /// Runs `update` after every update queued before it, counted in
    /// ``queuedRemoteUpdates`` until it returns.
    private func enqueueRemote(_ update: @escaping @MainActor (SessionController) async -> Void) {
        let previous = remoteTail
        queuedRemoteUpdates += 1
        remoteTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await update(self)
            self.queuedRemoteUpdates -= 1
        }
    }

    /// Reports the connection and model to the session. Selecting nothing
    /// keeps every request local.
    func syncRemote() async {
        guard let command, let connections, !shutDown else { return }
        // A persisted selection whose service this build may not contact is
        // treated as no selection: nothing can be consented to or sent.
        // An excluded or unidentified target is never offered remote help.
        let excluded = dependencies.privacy.map { $0.targetRefusal != nil } ?? false
        let connection = excluded ? nil : connections.selectedConnection.flatMap { connections.allowsNetwork($0) ? $0 : nil }
        let selection = connection == nil ? nil : connections.selection
        let signedIn = connection.map {
            !isSigningOut($0.id, connections: connections) && Self.isSignedIn($0, planAccounts: connections.planAccounts)
        } ?? false
        await command.selectModel(connection, selection, signedIn: signedIn)
        // Choose the default only between interactions. A previously granted
        // local-first scope never expands to cover every request.
        if let prompt = consentPrompt, command.remote.selection?.binds(prompt.selection) != true || !command.remote.isAvailable {
            consentPrompt = nil
        }
        updateInterpretationDefault()
    }

    private func updateInterpretationDefault() {
        guard !interpretationChosen, canChangeInterpretation, let command,
              modelFirst != command.remote.isAvailable else { return }
        modelFirst = command.remote.isAvailable
    }

    /// Signed out from this session's view until the account summary seen at
    /// the sign-out changes (it then speaks for itself).
    private func isSigningOut(_ id: ConnectionID, connections: ConnectionsController) -> Bool {
        guard let before = signingOut[id] else { return false }
        guard connections.planAccounts[id] == before else {
            signingOut.removeValue(forKey: id)
            return false
        }
        return true
    }

    /// API key and scripted connections hold a credential while they exist.
    /// A plan connection is usable when signed in with plan usage granted;
    /// an unchecked account cannot be offered for remote work.
    static func isSignedIn(_ connection: ProviderConnection, planAccounts: [ConnectionID: PlanAccountSummary]) -> Bool {
        guard connection.kind == .chatGPTPlan else { return true }
        guard let summary = planAccounts[connection.id] else { return false }
        return summary.isSignedIn && summary.planUsageEnabled
    }

    // MARK: Testing support

    /// Waits for queued remote selection updates.
    func settleRemote() async {
        while let tail = remoteTail {
            await tail.value
            if remoteTail == tail { return }
        }
    }
}

extension CommandStatus {
    static let uncertainActionNotice = "The last action may have taken effect. Check the window before trying again."

    var allowsResume: Bool {
        state == .interrupted && canResume && !effectUncertain
    }
}

extension SessionController: VoiceConversationTypingSource {}
