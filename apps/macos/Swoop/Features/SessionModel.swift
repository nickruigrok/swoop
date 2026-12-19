import AppKit
import Carbon.HIToolbox
import Combine
import SwoopKit

/// One session bound to one selected window: the panel's model. Commands,
/// modes, approvals, highlights and remote help go through its
/// ``SessionController`` and the single ``CommandSession`` behind it.
@MainActor
final class SessionModel: ObservableObject {
    // All windows share one desktop and provider coordinator.
    private static let commandSequencer = CommandSequencer()

    let target: WindowDescriptor
    let voice: VoiceServices
    let connections: ConnectionsController?
    let controller: SessionController
    /// The editable request. Never written anywhere but memory.
    @Published var draft = ""
    /// Short status from the last voice outcome (failure or cancellation).
    @Published private(set) var voiceNotice: String?
    @Published private(set) var diagnostics: DiagnosticsSession?
    @Published private(set) var screenRecordingGranted = Permissions.screenRecordingGranted
    @Published private(set) var requestedScreenRecording = false
    /// A one-shot window image for remote help is being captured.
    @Published private(set) var isCapturingImage = false
    /// Bumped after an explicit permission request so the panel updates its buttons.
    @Published private(set) var permissionRequests = 0
    @Published var showOverlay = true {
        didSet { overlay?.isVisible = showOverlay }
    }
    /// What happened in the window this session was switched from (the user
    /// took over, the last action may have taken effect). Shown until dismissed.
    @Published private(set) var handoffNotice: String?
    /// The user is choosing another window. This session keeps its window
    /// until a new one is confirmed.
    @Published private(set) var isChoosingTarget = false
    /// Opens the window picker to switch this session's window.
    var onSwitchTarget: (() -> Void)?
    /// Closes that picker and keeps this window.
    var onCancelSwitch: (() -> Void)?

    /// Called once when the session ends, with a message for the next Start
    /// when the session ended on its own (window closed, permission lost).
    var onEnded: ((String?) -> Void)?
    private var overlay: OverlayWindowController?
    private let highlightOverlay = TargetHighlightOverlay()
    private var diagnosticsSubscriptions: Set<AnyCancellable> = []
    private var subscriptions: Set<AnyCancellable> = []
    /// Kept apart from `subscriptions`, which `bind` may replace.
    private var privacySubscriptions: Set<AnyCancellable> = []
    private var voicePhase: PushToTalkPhase = .idle
    /// Bumped whenever the command status changes, so hands-free reads a
    /// response aloud only once and never an earlier one.
    private var responseSerial: UInt64 = 0
    private var lastStatus: CommandStatus?
    private var conversationSyncScheduled = false
    private var endNotice: String?
    /// The ending status said the last action may have taken effect.
    private var endedUncertain = false
    /// Ends the session once on Stop, panel close, lock, sleep or permission loss.
    private lazy var termination = SessionTermination { [weak self] reason in self?.finish(reason: reason) }

    /// - Parameters:
    ///   - draft: a request the user chose to bring from the previous window.
    ///     Shown for editing; never sent on its own.
    ///   - handoffNotice: what happened in the previous window, if switched.
    init(target: WindowDescriptor, voice: VoiceServices, connections: ConnectionsController?,
         exclusions: ExcludedApplicationsStore, draft: String = "", handoffNotice: String? = nil) {
        self.target = target
        self.draft = draft
        self.handoffNotice = handoffNotice
        self.voice = voice
        self.connections = connections
        // Resolved once from the selected process. Unknown fails closed: no remote help.
        let privacy = SessionPrivacyGuard(
            targetBundleIdentifier: NSRunningApplication(processIdentifier: target.processID)?.bundleIdentifier,
            userExclusions: exclusions.identifiers, secureInputActive: { IsSecureEventInputEnabled() })
        let gate = DispatchGate()
        let service = SystemAccessibilityService(gate: gate)
        let accessibility = ScopeRecordingAccessibility(service)
        let exemption = TalkShortcutExemption()
        let stopSignal = SessionStopSignal()
        let input = EventTapInputSource(onDoubleEscape: {
            Task { @MainActor in stopSignal.session?.end() }
        }, keyFilter: exemption.matches)
        let takeover = TakeoverMonitor(source: input, gate: gate, exemption: exemption.isExempt)
        let activity = CaptureActivity()
        let ledger = PayloadImageLedger { capturing in activity.isCapturing = capturing }
        // Window images for model goals come from one stream of this window
        // only under the separate continuous capture opt-in; otherwise, and
        // for everything else, each image is one screenshot.
        let goalImageStream = StreamedVisualFrameSource(
            scale: { frame in await MainActor.run { ScreenCoordinates.backingScale(forGlobal: frame) } },
            captureFactory: StreamedVisualFrameSource.screenCaptureFactory())
        let imageSource = SessionImageSource(
            acquirer: { VisualGuidanceAcquirer(source: goalImageStream, policy: privacy.policy) }, accessibility: accessibility, gate: gate,
            target: target, sessionID: Self.nextSessionID(), ledger: ledger, captureAllowed: { CGPreflightScreenCaptureAccess() })
        controller = SessionController(target: target, connections: connections, dependencies: .init(
            accessibility: accessibility, gate: gate, takeover: takeover,
            assistant: connections?.accounts.coordinator, imageSource: imageSource, imageLedger: ledger, goalImageStream: goalImageStream,
            // The window server query runs off the main thread.
            lookupWindow: { number in await Task.detached { WindowCatalog.lookup(windowNumber: number) }.value },
            returnFocus: { await FocusHandBack.activate($0) },
            isTrusted: { Permissions.accessibilityTrusted },
            inputMonitoringGranted: { Permissions.inputMonitoringGranted },
            capabilityInputs: { [voice] in
                SessionCapabilityInputs(screenRecordingGranted: Permissions.screenRecordingGranted, imageSourceAvailable: true,
                                        voice: voice.pushToTalk.capability, shortcut: voice.shortcut.status)
            }, privacy: privacy,
            handBackStatus: { await service.handBackStatus(geometry: $0) },
            sequencer: Self.commandSequencer))
        stopSignal.session = self
        _ = termination // observe lock and sleep from the start
        voice.attach(self)
        bind(exemption: exemption, activity: activity)
        // Synchronous: the guard and the session see a new exclusion before
        // the Settings action returns.
        exclusions.changes
            .sink { [weak self] identifiers in
                MainActor.assumeIsolated { self?.controller.exclusionsChanged(identifiers) }
            }
            .store(in: &privacySubscriptions)
    }

    private static var lastSessionID: UInt64 = 0
    private static func nextSessionID() -> UInt64 {
        lastSessionID &+= 1
        return lastSessionID
    }

    var isEnded: Bool { termination.isEnded }
    var command: CommandSession? { controller.command }
    var conversation: VoiceConversationController { voice.conversation }

    /// Scopes Accessibility and starts in Guide. Prompts for nothing and
    /// contacts no provider.
    func start() async {
        guard !isEnded else { return }
        await controller.start()
    }

    // MARK: Switching windows (explicit user actions only)

    /// Asks to move to another window. Nothing changes until one is confirmed.
    func switchTarget() {
        guard !isEnded else { return }
        onSwitchTarget?()
    }

    /// Keeps this window and closes the picker.
    func cancelSwitch() {
        onCancelSwitch?()
    }

    /// Set by the app while its picker is open for this session.
    func setChoosingTarget(_ choosing: Bool) {
        isChoosingTarget = choosing && !isEnded
        if isChoosingTarget {
            syncConversation()
            voice.pushToTalk.cancel(.interrupted)
        }
    }

    func dismissHandoffNotice() {
        handoffNotice = nil
    }

    /// Closing `panel` ends the session exactly like Stop.
    func endWhenClosed(_ panel: NSWindow) {
        termination.endWhenClosed(panel)
    }

    // MARK: Permissions (explicit user actions only)

    /// Re-checks permission state without prompting. Picks up access granted
    /// in System Settings (restarting on the same window in Guide if needed).
    func refreshPermissions() {
        screenRecordingGranted = Permissions.screenRecordingGranted
        controller.refreshCapabilities()
        Task { await controller.refreshAccess() }
    }

    /// Asks once, after the panel explained why. Never repeated automatically.
    func requestScreenRecording() {
        requestedScreenRecording = true
        screenRecordingGranted = Permissions.requestScreenRecording()
    }

    var permissionActions: SessionPermissionActions {
        var actions = Permissions.sessionActions
        actions.requestAccessibility = { [weak self] in
            Permissions.requestAccessibility()
            self?.permissionRequests += 1
        }
        actions.requestInputMonitoring = { [weak self] in
            Permissions.requestInputMonitoring()
            self?.permissionRequests += 1
        }
        // Visual help asks from its consent card, once; then the pane opens instead.
        actions.requestScreenRecording = { [weak self] in
            self?.requestScreenRecording()
            self?.refreshPermissions()
            self?.permissionRequests += 1
        }
        actions.requestedScreenRecording = requestedScreenRecording
        return actions
    }

    // MARK: Diagnostics (developer)

    func startDiagnostics() {
        refreshPermissions()
        guard !isEnded, screenRecordingGranted, diagnostics == nil || isFinished(diagnostics) else { return }
        let session = DiagnosticsSession(
            target: target,
            captureFactory: DiagnosticsSession.screenCaptureFactory(target: target)
        )
        diagnostics = session
        let overlay = OverlayWindowController()
        overlay.isVisible = showOverlay
        self.overlay = overlay
        diagnosticsSubscriptions.removeAll()
        session.$windowFrame
            .combineLatest(session.$highlightedRegions)
            .sink { [weak overlay] frame, regions in overlay?.update(windowFrame: frame, regions: regions) }
            .store(in: &diagnosticsSubscriptions)
        session.$phase
            .sink { [weak self] phase in
                switch phase {
                case .ended, .failed: self?.hideOverlay()
                default: break
                }
            }
            .store(in: &diagnosticsSubscriptions)
        // target.bounds is in Core Graphics space; screen frames are AppKit space.
        let scale = ScreenCoordinates.backingScale(forGlobal: target.bounds)
            ?? NSScreen.main?.backingScaleFactor ?? 2
        Task { await session.start(scale: scale, captureAvailable: true) }
        termination.monitorPermission { Permissions.screenRecordingGranted }
    }

    func stopDiagnostics() {
        guard let diagnostics else { return }
        Task { await diagnostics.stop(reason: .userStop) }
        hideOverlay()
    }

    // MARK: Requests

    var canSubmitDraft: Bool {
        !isEnded && command?.status.isActive == true && !voice.pushToTalk.phase.isActive
            && !draft.allSatisfy(\.isWhitespace)
    }

    func submitDraft() {
        guard canSubmitDraft else { return }
        conversation.stop(.typed)
        let text = draft
        voiceNotice = nil
        let controller = controller
        // Bound on Send, before the task runs: a draft typed for a correction
        // that is gone stays unsent, and a scope change before the task starts cancels it.
        guard let scope = controller.bindDraft(text) else { return }
        Task { await controller.submit(text, scope: scope) }
        draft = ""
    }

    /// The user edited the typed request.
    func draftEdited(_ text: String) {
        draft = text
        controller.draftEdited(text)
    }

    /// Escape or Cancel while listening or finishing. The spoken request is
    /// discarded, and hands-free (if on) stops.
    func cancelVoice() {
        voice.pushToTalk.cancel(.user)
    }

    /// Escape without an active voice press: stops hands-free, and cancels the
    /// consent card, an approval or running work. With nothing to cancel and
    /// hands-free off, Escape is Stop.
    func escape() {
        if conversation.phase.isOn {
            conversation.stop(.user)
            controller.escape()
            return
        }
        if !controller.escape() { end() }
    }

    // MARK: Hands-free conversation

    /// Whether the panel offers Start Hands-Free now.
    var canStartConversation: Bool {
        !isEnded && !isChoosingTarget && !controller.blocksConversation
            && command?.status.state == .ready && command?.approval == nil && voice.pushToTalk.capability.isAvailable
            && !voice.pushToTalk.phase.isActive && !conversation.phase.isOn
    }

    /// Explicit user action only. Opens the microphone once the session is
    /// ready for a request; never prompts for permissions.
    func startConversation() {
        guard canStartConversation else { return }
        voiceNotice = nil
        syncConversation()
        conversation.start()
    }

    func stopConversation() {
        conversation.stop(.user)
    }

    /// The user edited the typed request: typing takes over from hands-free.
    func typingTookOver() {
        conversation.stop(.typed)
    }

    /// The Show Swoop shortcut fired, before Swoop activates (see
    /// ``SessionController/showSwoopPressed(_:)``).
    func showSwoopPressed(_ origin: ShowSwoopOrigin) {
        guard !isEnded else { return }
        controller.showSwoopPressed(origin)
    }

    /// One outcome per press, delivered only while this session owns voice.
    func receive(_ outcome: VoiceOutcome) {
        guard !isEnded else { return }
        // A hands-free turn explains its own ending in the hands-free control.
        let handsFreeTurn = conversation.phase == .listening || conversation.phase == .finishing
        switch outcome {
        case .transcript:
            voiceNotice = nil
        case .cancelled(.user):
            voiceNotice = "Spoken request cancelled."
        case .cancelled(.interrupted):
            voiceNotice = nil
        case .failed(let failure):
            voiceNotice = handsFreeTurn ? nil : VoiceText.failure(failure)
        }
        // Bound to the press it belongs to now, before any later press starts.
        let controller = controller
        let press = controller.voicePress
        Task { await controller.receive(outcome, press: press) }
    }

    /// Stop: ends the session immediately and releases capture and buffers.
    /// Idempotent; the session never resumes.
    func end(reason: ScopeEndReason = .userStop) {
        termination.end(reason)
    }

    // MARK: Private

    private func bind(exemption: TalkShortcutExemption, activity: CaptureActivity) {
        controller.onEnded = { [weak self] reason, message, effectUncertain in
            self?.endNotice = message.isEmpty ? nil : message
            self?.endedUncertain = effectUncertain
            self?.end(reason: reason)
        }
        controller.onCancelAudio = { [weak self] in self?.voice.pushToTalk.cancel(.interrupted) }
        // Hands-free follows the session: it opens the microphone only when a
        // request can be taken, and never while an approval waits.
        controller.objectWillChange
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleConversationSync() } }
            .store(in: &subscriptions)
        command?.objectWillChange
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleConversationSync() } }
            .store(in: &subscriptions)
        // `@Published` publishes before the property changes; use the values.
        voice.pushToTalk.$phase
            .sink { [weak self] phase in
                MainActor.assumeIsolated {
                    guard let self, !self.isEnded else { return }
                    let previous = self.voicePhase
                    self.voicePhase = phase
                    self.controller.voicePhaseChanged(from: previous, to: phase)
                }
            }
            .store(in: &subscriptions)
        voice.shortcut.$status
            .sink { status in
                if case .active(let shortcut) = status { exemption.setShortcut(shortcut) } else { exemption.setShortcut(nil) }
            }
            .store(in: &subscriptions)
        // Voice and shortcut availability are capability rows for the engine.
        voice.pushToTalk.$capability
            .combineLatest(voice.shortcut.$status)
            .dropFirst()
            .sink { [weak self] _ in
                // Read the new values after the change has landed.
                Task { @MainActor in self?.controller.refreshCapabilities() }
            }
            .store(in: &subscriptions)
        controller.$visibleHighlight
            .sink { [weak self] highlight in
                MainActor.assumeIsolated { self?.highlightOverlay.show(highlight) }
            }
            .store(in: &subscriptions)
        activity.$isCapturing
            .sink { [weak self] capturing in
                MainActor.assumeIsolated { self?.isCapturingImage = capturing }
            }
            .store(in: &subscriptions)
    }

    /// `objectWillChange` fires before the change lands: read it on the next turn of the main actor.
    private func scheduleConversationSync() {
        guard !conversationSyncScheduled else { return }
        conversationSyncScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.conversationSyncScheduled = false
            self.syncConversation()
        }
    }

    private func syncConversation() {
        // A queued update from a detached window must never change its successor's microphone state.
        guard !isEnded, let command else { return }
        if command.status != lastStatus {
            lastStatus = command.status
            responseSerial &+= 1
        }
        controller.syncConversation(conversation, choosingTarget: isChoosingTarget, responseID: responseSerial)
    }

    private func finish(reason: ScopeEndReason) {
        // Ends the command session: scope, takeover observation, highlight,
        // approvals and remote work.
        let wasUncertain = endedUncertain || command?.status.effectUncertain == true
        controller.shutdown()
        // Cancels any recording, forgets held triggers and unregisters the shortcut.
        voice.detach(self)
        if let diagnostics {
            Task { await diagnostics.stop(reason: reason) }
        }
        hideOverlay()
        highlightOverlay.close()
        isChoosingTarget = false
        onSwitchTarget = nil
        onCancelSwitch = nil
        diagnosticsSubscriptions.removeAll()
        subscriptions.removeAll()
        privacySubscriptions.removeAll()
        let userEnded = reason == .userStop || reason == .quit || reason == .targetChanged
        let notice = endNotice ?? (userEnded ? nil : Self.message(reason))
        if wasUncertain || command?.status.effectUncertain == true {
            onEnded?([notice, CommandStatus.uncertainActionNotice].compactMap { $0 }.joined(separator: " "))
        } else {
            onEnded?(notice)
        }
    }

    private static func message(_ reason: ScopeEndReason) -> String {
        switch reason {
        case .targetLost: "The previous session ended because its window closed or changed."
        case .captureLost: "The previous session ended because screen capture stopped."
        case .permissionRevoked: "The previous session ended because a permission was turned off."
        case .screenLocked: "The previous session ended when the screen locked."
        case .systemSleep: "The previous session ended when the Mac went to sleep."
        case .userStop, .quit, .targetChanged: ""
        }
    }

    private func hideOverlay() {
        overlay?.close()
        overlay = nil
    }

    private func isFinished(_ session: DiagnosticsSession?) -> Bool {
        switch session?.phase {
        case .ended, .failed, nil: true
        default: false
        }
    }
}

/// Main-actor mirror of the image source's capture state.
@MainActor
private final class CaptureActivity: ObservableObject {
    @Published var isCapturing = false
}

/// A late shortcut can only stop the session that installed the tap.
@MainActor
private final class SessionStopSignal {
    weak var session: SessionModel?
}
