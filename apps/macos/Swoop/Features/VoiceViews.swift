import AppKit
import SwiftUI
import SwoopKit

/// The panel's request entry: typed field, hold-to-talk, opt-in hands-free,
/// microphone indicator, live caption and the local-only status of a held request.
struct RequestSectionView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var pushToTalk: PushToTalkController
    @ObservedObject var shortcut: TalkShortcutService
    @ObservedObject var conversation: VoiceConversationController

    init(model: SessionModel) {
        self.model = model
        self.pushToTalk = model.voice.pushToTalk
        self.shortcut = model.voice.shortcut
        self.conversation = model.voice.conversation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Request").font(.subheadline.bold())
                Spacer()
                if conversation.phase.isOn {
                    Label("Hands-free", systemImage: "waveform")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Hands-free on")
                }
                MicrophoneIndicator(phase: pushToTalk.phase)
            }

            if let command = model.command {
                CorrectionView(controller: model.controller, command: command)
            }

            HStack(spacing: 8) {
                TextField("Type a request", text: Binding(
                    get: { model.draft },
                    set: { value in
                        guard model.draft != value else { return }
                        model.draftEdited(value)
                        // Typing takes over from hands-free at once.
                        model.typingTookOver()
                    }
                ))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.submitDraft() }
                    .accessibilityLabel("Request")
                if let command = model.command {
                    // Whether the session can take a request is the command session's state.
                    Observing(command) { submitButton }
                } else {
                    submitButton
                }
            }

            HStack(spacing: 8) {
                if pushToTalk.capability.isAvailable {
                    HoldToTalkButton(pushToTalk: pushToTalk, shortcut: activeShortcut)
                }
                // Shown whenever a press is active, even if voice just became
                // unavailable, because Stop gives up Escape while voice is active.
                if pushToTalk.phase.isActive {
                    Button("Cancel") { model.cancelVoice() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityHint("Discards the spoken request")
                }
            }
            if pushToTalk.capability.isAvailable {
                if case .unavailable = shortcut.status {
                    note(VoiceText.shortcutStatus(shortcut.status), systemImage: "keyboard")
                }
                if case .unavailable(let combination, _) = shortcut.cancelKeyStatus, pushToTalk.phase.isActive {
                    note(VoiceText.cancelKeyUnavailable(combination), systemImage: "escape")
                }
            } else {
                VoiceCapabilityView(pushToTalk: pushToTalk)
            }
            if pushToTalk.capability.isAvailable || conversation.phase.isOn {
                HandsFreeControl(model: model, conversation: conversation, pushToTalk: pushToTalk)
            }

            if pushToTalk.phase.isActive, !pushToTalk.partialTranscript.isEmpty {
                // Live caption only. Never submitted or acted on.
                Text(pushToTalk.partialTranscript)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .italic()
                    .lineLimit(3)
                    .accessibilityLabel("Hearing: \(pushToTalk.partialTranscript)")
                    .accessibilityAddTraits(.updatesFrequently)
            }

            if let notice = model.voiceNotice, !pushToTalk.phase.isActive {
                note(notice, systemImage: "exclamationmark.circle")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pushToTalk.refreshCapability()
        }
    }

    private var submitButton: some View {
        Button("Submit") { model.submitDraft() }
            .disabled(!model.canSubmitDraft)
    }

    private var activeShortcut: TalkShortcut? {
        if case .active(let shortcut) = shortcut.status { return shortcut }
        return nil
    }

    private func note(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Opt-in hands-free conversation: start and stop, what the microphone is
/// doing between turns, and the opt-in to hear short responses. Stop owns
/// Escape while hands-free is on and nothing else does (see `StopRow`).
struct HandsFreeControl: View {
    let model: SessionModel
    @ObservedObject var conversation: VoiceConversationController
    @ObservedObject var pushToTalk: PushToTalkController

    var body: some View {
        if let command = model.command {
            // Start depends on the command session; Escape on the controller.
            Observing(command) { Observing(model.controller) { content } }
        } else {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if conversation.phase.isOn {
                    Button(role: .destructive) { model.stopConversation() } label: {
                        Label("Stop Hands-Free", systemImage: "stop.circle")
                    }
                    .keyboardShortcut(ownsEscape ? .cancelAction : nil)
                    .accessibilityHint("Turns the microphone off and stops listening for spoken requests")
                    if conversation.phase == .listening {
                        Button("Done") { conversation.finishTurn() }
                            .accessibilityHint("Finishes the spoken request now instead of waiting for a pause")
                    }
                    if conversation.phase == .speaking {
                        Button("Skip") { conversation.skipReadback() }
                            .accessibilityHint("Stops reading the response aloud")
                    }
                } else {
                    Button { model.startConversation() } label: {
                        Label("Start Hands-Free", systemImage: "waveform")
                    }
                    .disabled(!model.canStartConversation)
                    .accessibilityHint("Listens for one spoken request at a time until you stop. Pauses end each request. Approvals still need a click.")
                }
                Spacer(minLength: 0)
            }
            if conversation.phase.isOn {
                Text(VoiceText.conversationPhase(conversation.phase))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            } else if let end = conversation.lastEnd, let text = VoiceText.conversationEnd(end) {
                Label(text, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.controller.typingStopsHandsFree {
                // Honest about the limit: only typing in the request field is seen.
                Label(VoiceText.handsFreeTypingUnwatched, systemImage: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if conversation.canReadBack {
                Toggle("Read short responses aloud", isOn: $conversation.readsResponsesAloud)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .accessibilityHint("Speaks Swoop's own short status after each hands-free request, on this Mac. The microphone stays off while it speaks.")
            }
        }
    }

    /// Hands-free Stop owns Escape only when no voice press or cancellable work does.
    private var ownsEscape: Bool {
        HandsFreeControl.ownsEscape(conversation: conversation.phase, pushToTalk: pushToTalk.phase,
                                    escapeCancelsWork: model.controller.escapeCancelsWork)
    }

    static func ownsEscape(conversation: VoiceConversationPhase, pushToTalk: PushToTalkPhase, escapeCancelsWork: Bool) -> Bool {
        conversation.isOn && !pushToTalk.isActive && !escapeCancelsWork
    }
}

/// Press and hold to talk. Release anywhere finishes; VoiceOver and the
/// keyboard get start and stop actions because holding isn't practical there.
/// Input handling lives in ``HoldToTalkInput`` (unit tested in SwoopKit).
struct HoldToTalkButton: View {
    @ObservedObject var pushToTalk: PushToTalkController
    let shortcut: TalkShortcut?
    @StateObject private var input: HoldToTalkInput
    @FocusState private var isFocused: Bool

    init(pushToTalk: PushToTalkController, shortcut: TalkShortcut?) {
        self.pushToTalk = pushToTalk
        self.shortcut = shortcut
        _input = StateObject(wrappedValue: HoldToTalkInput(controller: pushToTalk))
    }

    // `body` is built in stages so each modifier chain type-checks on its own.
    var body: some View {
        interactive
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(accessibilityTitle)
            .accessibilityValue(accessibilityStatus)
            .accessibilityHint("Hold to speak a request, then release. Or use the Start talking and Stop talking actions.")
            .accessibilityAction { input.accessibilityToggle() }
            .accessibilityAction(named: "Start talking") { input.accessibilityStart() }
            .accessibilityAction(named: "Stop talking") { input.accessibilityStop() }
            .onDisappear { input.inputLost() }
    }

    private var appearance: some View {
        Label(title, systemImage: isListening ? "mic.fill" : "mic")
            .font(.callout.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .foregroundStyle(isListening ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isListening ? Color.accentColor : Color(nsColor: .controlColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor))
            )
            .contentShape(Rectangle())
    }

    private var interactive: some View {
        appearance
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in input.pointerDown() }
                    .onEnded { _ in input.pointerUp() }
            )
            .focusable()
            .focused($isFocused)
            .onKeyPress(keys: [.space], phases: [.down, .repeat, .up]) { press in handleSpace(press) }
            .onChange(of: isFocused) { _, focused in
                // Space's key-up goes elsewhere once focus moves.
                if !focused { input.focusLost() }
            }
            .onChange(of: pushToTalk.phase) { _, _ in input.phaseChanged() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                // Mouse-up and key-up never arrive after deactivation.
                input.inputLost()
            }
    }

    private func handleSpace(_ press: KeyPress) -> KeyPress.Result {
        switch press.phase {
        case .down, .repeat:
            // Only plain Space holds to talk; ⌥Space, ⇧Space and
            // others pass through. Repeats of a held Space are ignored.
            guard press.modifiers.isEmpty || input.keyHeld else { return .ignored }
            if press.phase == .down { input.keyDown() }
            return .handled
        case .up:
            // A held Space releases even if a modifier went down meanwhile.
            guard input.keyHeld else { return .ignored }
            input.keyUp()
            return .handled
        default:
            return .ignored
        }
    }

    private var isListening: Bool { pushToTalk.phase == .listening(.holdButton) }
    private var isFinishing: Bool { pushToTalk.phase == .finalizing(.holdButton) }

    private var title: String {
        if isListening { return "Listening… release to finish" }
        if isFinishing { return "Finishing…" }
        if let shortcut { return "Hold to talk (\(shortcut.displayString))" }
        return "Hold to talk"
    }

    private var accessibilityStatus: String {
        if isListening { return "Listening" }
        if isFinishing { return "Finishing" }
        return ""
    }

    private var accessibilityTitle: String {
        if let shortcut { return "Hold to talk, or hold \(shortcut.accessibilityLabel)" }
        return "Hold to talk"
    }
}

/// Visible while the microphone is open, and while finishing after it closed.
struct MicrophoneIndicator: View {
    let phase: PushToTalkPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if phase.isCapturingAudio {
            badge("Microphone on", systemImage: "mic.fill", tint: .orange)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
        } else if phase.isActive {
            badge("Microphone off · finishing", systemImage: "mic.slash", tint: .secondary)
        }
    }

    private func badge(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.12)))
            .accessibilityElement(children: .combine)
    }
}

/// Explains why voice is unavailable and offers the one user action that can
/// change it. The only place that asks for microphone and speech access.
struct VoiceCapabilityView: View {
    @ObservedObject var pushToTalk: PushToTalkController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(VoiceText.capability(pushToTalk.capability))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            switch pushToTalk.capability {
            case .permissionRequired:
                Button("Enable Voice…") { Task { await pushToTalk.enableVoice() } }
                    .disabled(pushToTalk.isRequestingAuthorization)
                    .accessibilityHint("macOS asks for Microphone and Speech Recognition access")
            case .denied(let permission):
                Button(permission == .microphone ? "Open Microphone Settings" : "Open Speech Recognition Settings") {
                    Permissions.openVoiceSettings(permission)
                }
            case .temporarilyUnavailable(.noInputDevice), .temporarilyUnavailable(.recognizerBusy):
                Button("Check Again") { pushToTalk.refreshCapability() }
            default:
                EmptyView()
            }
        }
    }
}

/// Settings control that records the talk shortcut. While recording, the
/// current shortcut is unregistered so pressing it records instead of talking.
struct TalkShortcutRecorder: View {
    @ObservedObject var service: TalkShortcutService
    @StateObject private var recorder: TalkShortcutRecording

    init(service: TalkShortcutService) {
        self.service = service
        _recorder = StateObject(wrappedValue: TalkShortcutRecording(service: service))
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                if recorder.isRecording {
                    Text("Press a shortcut…")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor))
                        .accessibilityLabel("Recording. Press the new talk shortcut, or Escape to cancel.")
                    Button("Cancel") { recorder.stop() }
                } else {
                    Text(service.currentShortcut?.displayString ?? "Unassigned")
                        .monospaced()
                        .accessibilityLabel(service.currentShortcut?.accessibilityLabel ?? "Unassigned")
                    Button(service.currentShortcut == nil ? "Choose…" : "Change…") { recorder.start() }
                    if service.currentShortcut != nil {
                        Button("Clear") { try? service.setShortcut(nil) }
                    }
                }
            }
            if let message = recorder.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { recorder.stop() }
        // Closing or leaving the recorder's window ends recording, so the
        // shortcut is restored. Other windows resigning key are ignored.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            recorder.windowResignedKey(notification.object as? NSWindow)
        }
    }
}

@MainActor
final class TalkShortcutRecording: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var message: String?
    private weak var service: TalkShortcutService?
    /// The window that was key when recording started.
    private weak var window: NSWindow?
    // Read in `deinit`, which is nonisolated; written only on the main actor.
    private nonisolated(unsafe) var monitor: Any?
    private nonisolated(unsafe) var recordingService: TalkShortcutService?

    init(service: TalkShortcutService) {
        self.service = service
    }

    deinit {
        // Never leave a key monitor installed or the shortcut unregistered.
        guard monitor != nil || recordingService != nil else { return }
        nonisolated(unsafe) let monitor = monitor
        let service = recordingService
        Task { @MainActor in
            if let monitor { NSEvent.removeMonitor(monitor) }
            service?.endRecording()
        }
    }

    func start() {
        guard !isRecording, let service else { return }
        isRecording = true
        message = nil
        window = NSApp.keyWindow
        recordingService = service
        service.beginRecording()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated {
                self?.handle(keyCode: keyCode, flags: flags, isRepeat: isRepeat) ?? false
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        window = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recordingService = nil
        service?.endRecording()
    }

    /// Stops only when the recorder's own window (or, if unknown, any window) resigns key.
    func windowResignedKey(_ resigned: NSWindow?) {
        guard isRecording else { return }
        if let window, let resigned, resigned !== window { return }
        stop()
    }

    private func handle(keyCode: UInt16, flags: NSEvent.ModifierFlags, isRepeat: Bool) -> Bool {
        guard isRecording, let service else { return false }
        if isRepeat { return true }
        let candidate = TalkShortcut(keyCode: keyCode, modifierFlags: flags)
        if candidate.rejection == .escapeReserved {
            // Escape is never a talk shortcut; it cancels recording.
            message = nil
            stop()
            return true
        }
        do {
            try service.setShortcut(candidate)
            message = nil
            stop()
        } catch {
            message = error.message
        }
        return true
    }
}
