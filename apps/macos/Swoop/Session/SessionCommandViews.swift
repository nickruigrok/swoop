import AppKit
import ImageIO
import SwiftUI
import SwoopKit

/// Explicit permission actions the panel may offer. Each runs only when the
/// user clicks its button; nothing here is called on its own.
struct SessionPermissionActions {
    var requestAccessibility: () -> Void = {}
    var requestInputMonitoring: () -> Void = {}
    var openAccessibilitySettings: () -> Void = {}
    var openInputMonitoringSettings: () -> Void = {}
    /// Screen Recording, for visual help. macOS may need Swoop reopened after it is allowed.
    var requestScreenRecording: () -> Void = {}
    var openScreenRecordingSettings: () -> Void = {}
    /// Accessibility or Input Monitoring was already requested once this run.
    var requestedAccessibility = false
    var requestedInputMonitoring = false
    var requestedScreenRecording = false
}

// MARK: Mode

/// Guide or Act. Act is enabled only when every Act capability is
/// available; otherwise the reason and the one explicit permission action
/// are shown. The engine re-checks on every change.
struct SessionModeView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var command: CommandSession
    let permissions: SessionPermissionActions
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Mode", selection: mode) {
                Text("Guide").tag(CommandMode.guide)
                Text("Act").tag(CommandMode.act)
            }
            .pickerStyle(.segmented)
            .disabled(!command.status.isActive)
            .accessibilityHint(controller.act.isAvailable ? "Guide points and explains. Act lets Swoop do supported steps." : controller.act.explanation)

            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if command.remote.isAvailable || controller.modelFirst {
                Toggle("Use the model for every request", isOn: Binding(
                    get: { controller.modelFirst }, set: { controller.setModelFirst($0) }
                ))
                .disabled(!controller.canChangeInterpretation)
                .font(.caption)
                if command.remote.consentsToText {
                    if command.hasFollowUpContext {
                        HStack {
                            Text("Next request includes the last text exchange.").font(.caption2)
                            Button("New Topic") { command.forgetExchange() }.controlSize(.small)
                        }
                    }
                    Text("Withdraw remote help to change this setting.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let action = permissionAction {
                HStack {
                    Button(action.title, action: action.run)
                    Button("Check Again", action: refresh)
                }
                .controlSize(.small)
            }
        }
    }

    /// A binding that refuses Act while it is unavailable, so the segmented
    /// control can never put the session in Act on its own.
    private var mode: Binding<CommandMode> {
        Binding {
            command.status.mode
        } set: { mode in
            controller.setMode(mode)
        }
    }

    private var caption: String {
        if command.status.mode == .act {
            return "Act: Swoop may focus, scroll and open menus here. Typing, submitting a field and pressing a button require approval. Move the mouse or type to take over. Press Escape twice to stop."
        }
        if controller.act.isAvailable {
            return "Guide points and explains. Switch to Act to let Swoop do supported steps."
        }
        return controller.act.explanation
    }

    private struct PermissionAction {
        let title: String
        let run: () -> Void
    }

    private var permissionAction: PermissionAction? {
        guard case .missing(let capability, let status) = controller.act else { return nil }
        switch (capability, status) {
        case (.semanticAccess, _), (.focusTracking, .permissionRequired), (.targetVerification, .permissionRequired),
             (.nativeEffects, .permissionRequired):
            return permissions.requestedAccessibility
                ? PermissionAction(title: "Open Accessibility Settings", run: permissions.openAccessibilitySettings)
                : PermissionAction(title: "Allow Accessibility…", run: permissions.requestAccessibility)
        case (.takeoverDetection, .permissionRequired), (.takeoverDetection, .denied):
            return permissions.requestedInputMonitoring
                ? PermissionAction(title: "Open Input Monitoring Settings", run: permissions.openInputMonitoringSettings)
                : PermissionAction(title: "Allow Input Monitoring…", run: permissions.requestInputMonitoring)
        default:
            return nil
        }
    }
}

// MARK: Correction

/// The explicit way to steer a model goal mid-task. Correct stops the goal at
/// once; the next typed or spoken request is then its correction. Shown only
/// while a model goal can be corrected, is being corrected, or was corrected.
struct CorrectionView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var command: CommandSession

    var body: some View {
        if let correction = command.correction {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Correcting: \(correction.goal)", systemImage: "arrow.uturn.backward")
                        .font(.caption.bold())
                        .lineLimit(2)
                    Spacer()
                    Button("Cancel Correction") { controller.cancelCorrection() }
                        .controlSize(.small)
                        .accessibilityHint("Keeps the stopped goal as it is. Nothing more is done")
                }
                Text(Self.armedDetail(correction))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .contain)
        } else if controller.canCorrect {
            Button("Correct…") { controller.beginCorrection() }
                .controlSize(.small)
                .help("Stops this goal now. Then type or say what to do instead.")
                .accessibilityHint("Stops the goal now. Your next typed or spoken request corrects it")
        } else if let corrected = command.correctedGoal {
            Text("Corrected from: \(corrected.goal)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    static func armedDetail(_ correction: CommandCorrection) -> String {
        var parts = ["Stopped. Type or say what to do instead; nothing more happens until you send it."]
        // Exactly what is carried: the goal, the earlier goals kept within the
        // limit and the verified steps actually sent.
        let goals = correction.earlierGoals == 1 ? "1 earlier goal" : "\(correction.earlierGoals) earlier goals"
        let steps = correction.verifiedSteps == 1 ? "1 verified step" : "\(correction.verifiedSteps) verified steps"
        switch (correction.earlierGoals, correction.verifiedSteps) {
        case (0, 0): parts.append("The goal goes with your correction as context.")
        case (0, _): parts.append("The goal and its \(steps) go with your correction as context.")
        case (_, 0): parts.append("The goal and \(goals) go with your correction as context.")
        default: parts.append("The goal, \(goals) and \(steps) go with your correction as context.")
        }
        if correction.lastStepUncertain {
            parts.append("The last action may have taken effect; the model is told not to assume either way.")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: Status

/// What Swoop decided, in words: the engine's message, the highlighted target
/// as text (the overlay's equivalent), matching controls for a question,
/// Resume when allowed, and display-only model text.
struct CommandStatusView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var command: CommandSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let request = controller.lastRequest {
                Text("You asked: \(request)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel("Last request: \(request)")
            }
            if command.status.verifiedSteps > 0 {
                let count = command.status.verifiedSteps
                Label(count == 1 ? "1 step verified" : "\(count) steps verified", systemImage: "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !message.isEmpty {
                Label(message, systemImage: symbol)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if let highlight = command.highlight {
                Text(Self.describe(highlight))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !command.candidates.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if let summary = Self.identicalMatchSummary(command.candidates) {
                        Text(summary).font(.caption)
                    } else {
                        Text("Matching controls").font(.caption.bold())
                        ForEach(command.candidates) { candidate in
                            Text("• \(Self.name(label: candidate.label, role: candidate.role))")
                                .font(.caption)
                        }
                    }
                    if command.status.reason == .ambiguous {
                        Text("Choose the control directly in the target window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            // A numbered answer's note goes with its list (never left over without it).
            if let explanation = command.status.displayedExplanation(with: command.highlight) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.status.reason == .modelClarify ? "Reply with more detail" : "Assistant's note (unverified)")
                        .font(.caption.bold())
                    Text(explanation).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if controller.canResume {
                Button("Resume") { Task { await controller.resume() } }
                    .accessibilityHint("Looks at the window again and continues the interrupted request")
            }
            if let notice = controller.notice, notice != message {
                Label(notice, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Shown instead of the status when the command engine could not be created.
    static func unavailable(_ error: CommandEngineError?) -> some View {
        Label("Commands are unavailable in this build\(error.map { " (core error \(String(describing: $0)))" } ?? ""). Stop and report it.",
              systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
    }

    private var message: String {
        if command.status.effectUncertain { return CommandStatus.uncertainActionNotice }
        if controller.modelFirst, command.status.reason == .unrecognized { return "" }
        // The core only knows the image is missing; the image source knows why.
        if let withheld = imageWithheld { return withheld.message }
        if case .invalidRequest? = command.status.providerFailure {
            return "Swoop couldn't prepare that request for remote help. Nothing was sent."
        }
        if command.status.state == .listening { return CommandReason.listeningStarted.message() }
        // A text payload under review: the engine is still resolving, but nothing happens until Send.
        if command.approval?.kind == .payload { return CommandReason.approvalRequired.message() }
        if command.status.state.isActing, command.status.reason == .none || command.status.reason == .sessionStarted {
            return "Working…"
        }
        return command.status.message
    }

    /// Why the image for the visual request just explained was withheld, while
    /// the engine is still in the generation it was requested in.
    private var imageWithheld: PayloadImageWithholding? {
        guard let withheld = controller.imageWithheld, withheld.generation == command.status.generation,
              command.status.reason == .missingCapability, command.status.capability == .visualCapture else { return nil }
        return withheld.reason
    }

    private var symbol: String {
        if command.status.effectUncertain { return "exclamationmark.triangle" }
        if imageWithheld != nil { return "eye.slash" }
        return switch command.status.reason {
        case .verified, .stepVerified, .located: "checkmark.circle"
        case .interrupted, .stopped, .approvalRejected: "hand.raised"
        default: command.status.state.isActing ? "hourglass" : "info.circle"
        }
    }

    static func identicalMatchSummary(_ candidates: [CommandCandidate]) -> String? {
        guard candidates.count > 1, let first = candidates.first,
              candidates.allSatisfy({ $0.label == first.label && $0.role == first.role }) else { return nil }
        return "\(candidates.count) matches for \(name(label: first.label, role: first.role))"
    }

    static func name(label: String?, role: AccessibilityRole?) -> String {
        let roleName: String = switch role {
        case .button?: "button"
        case .menuButton?: "menu button"
        case .textField?: "text field"
        case .searchField?: "search field"
        case .textArea?: "text area"
        case .scrollArea?: "scroll area"
        case .checkBox?: "checkbox"
        case .radioButton?: "radio button"
        case .link?: "link"
        case .tab?: "tab"
        case .toggleSwitch?: "switch"
        case .other?, nil: "control"
        }
        guard let label, !label.isEmpty else { return "Unlabeled \(roleName)" }
        return "“\(label)” \(roleName)"
    }

    static func describe(_ highlight: CommandHighlight) -> String {
        // A region located in the window image need not be any control
        // Accessibility knows (an unlabeled icon, a canvas, a custom view).
        let subject = highlight.isVisualEstimate && highlight.elementID == 0
            ? "an area of the window" : name(label: highlight.label, role: highlight.role)
        var parts = ["Highlighted: \(subject)"]
        if !highlight.numbered.isEmpty {
            let names = [subject] + highlight.numbered.map { name(label: $0.label, role: $0.role) }
            parts = ["Highlighted in order: " + names.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "; ")]
        }
        if let direction = highlight.direction { parts.append("scroll \(direction == .up ? "up" : "down")") }
        if highlight.isTentative { parts.append("visible match, other matches may exist") }
        if highlight.isVisualEstimate { parts.append("approximate, from the window image") }
        if highlight.isModelProposed { parts.append("suggested by the assistant") }
        if !highlight.canDraw { parts.append("Swoop can't draw over this window right now") }
        return parts.joined(separator: " · ")
    }
}

// MARK: Approval

/// The single-use approval for a native step: the exact target, effect and
/// text. Approving hands focus back to the window first.
struct ActionApprovalCard: View {
    @ObservedObject var controller: SessionController
    let approval: CommandApproval

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(title, systemImage: "checkmark.shield").font(.headline)
                if case .action(let action, _) = approval.kind, action != .press {
                    Text(CommandStatusView.name(label: approval.label, role: approval.role))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let text = approval.text {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isConfirm ? "Contents to submit" : "Exact text").font(.caption.bold())
                        Text(text)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(isConfirm ? "Contents to submit: \(text)" : "Text to type: \(text)")
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ApprovalCountdown(controller: controller, approval: approval)
                HStack {
                    Spacer()
                    Button("Cancel") { controller.reject(approval) }
                    Button(approveTitle) { Task { await controller.approve(approval) } }
                        .disabled(controller.isReturningFocus)
                }
            }
            .padding(4)
        }
    }

    private var title: String {
        guard case .action(let action, let direction) = approval.kind else { return "Approve" }
        switch action {
        case .insertText: return "Type into the field?"
        case .focus: return "Focus this control?"
        case .scroll: return direction == .up ? "Scroll up once?" : "Scroll down once?"
        case .openMenu: return "Open this menu?"
        case .press: return "Press \(CommandStatusView.name(label: approval.label, role: approval.role))?"
        case .confirmField: return "Submit this field?"
        }
    }

    private var isConfirm: Bool {
        if case .action(.confirmField, _) = approval.kind { return true }
        return false
    }

    private var approveTitle: String {
        if case .action(.insertText, _) = approval.kind { return "Type It" }
        if case .action(.press, _) = approval.kind { return "Press It" }
        if isConfirm { return "Submit Once" }
        return "Do It"
    }

    private var detail: String {
        var parts: [String] = []
        if approval.isModelProposed { parts.append("Suggested by the assistant. Check it before approving.") }
        if isConfirm {
            parts.append("This submits the field as if you pressed Return in it: \(controller.target.applicationName) decides what happens, "
                + "such as sending a message, running a search or saving, and Swoop can't undo it. "
                + "If the contents change before it happens, nothing is submitted.")
        }
        if case .action(.press, _) = approval.kind {
            parts.append("Swoop switches back to \(controller.target.applicationName) and presses this button once. "
                + "What it does is up to the app, so Swoop can't check the result: look at the window afterwards. Moving the mouse or typing stops it.")
        } else {
            parts.append("Swoop switches back to \(controller.target.applicationName), does this once and checks the result. Moving the mouse or typing afterwards stops it.")
        }
        return parts.joined(separator: " ")
    }
}

/// The exact outgoing payload: every payload with an image, and text-only
/// payloads when the user chose to review text on the consent card. Send
/// transmits exactly these bytes once; Cancel sends nothing. With an image,
/// Send is offered only after the exact image bytes in the payload decoded at
/// their stated size, so the user saw what is sent; a full-size view shows
/// every pixel.
struct PayloadApprovalCard: View {
    @ObservedObject var controller: SessionController
    let approval: CommandApproval
    @State private var showsPayload = false
    @State private var inspecting = false

    // The panel keys this view by approval.id. SwiftUI creates the image
    // once for that approval, including when decoding fails.
    @StateObject private var previewImage: PreviewImage

    @MainActor
    private final class PreviewImage: ObservableObject {
        let decoded: CGImage?

        init(_ image: ApprovedImage?) {
            decoded = image.flatMap(PayloadApprovalCard.decode)
        }
    }

    init(controller: SessionController, approval: CommandApproval) {
        self.controller = controller
        self.approval = approval
        _previewImage = StateObject(wrappedValue: PreviewImage(approval.image))
    }

    private var decoded: CGImage? { previewImage.decoded }

    private var canSend: Bool {
        guard let preview = approval.preview else { return false }
        return preview.imageByteCount == nil ? approval.image == nil : decoded != nil
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Send this request?", systemImage: "paperplane").font(.headline)
                if let preview = approval.preview {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                        row("Sends to", preview.destination)
                        row("Connection", preview.connectionLabel)
                        row("Billing", ConnectionPresentation.billing(preview.billingSource))
                        row("Model", preview.modelID.rawValue)
                        row("Window", controller.target.displayName + WindowImageText.nameNote(withImage: preview.imageByteCount != nil))
                        row("Size", ConnectionPresentation.bytes(preview.byteCount))
                        row("Contains", preview.categories.map { "\($0.count) × \($0.name.lowercased())" }.joined(separator: ", "))
                    }
                    .font(.caption)
                    if let image = approval.image, let decoded {
                        Image(decorative: decoded, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 160)
                            .border(Color.secondary.opacity(0.4))
                            .accessibilityLabel("The window image that will be sent, \(image.pixelWidth) by \(image.pixelHeight) pixels")
                        Button("View Full Size…") { inspecting = true }
                            .controlSize(.small)
                    } else if preview.imageByteCount != nil {
                        Label("The image in this request couldn't be shown, so it can't be sent. Cancel and ask again.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if preview.imageByteCount == nil {
                        Label("Text only. No image of the window is included.", systemImage: "text.alignleft")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let bytes = preview.imageByteCount {
                        Label("Includes 1 window image (\(ConnectionPresentation.bytes(bytes))). \(WindowImageText.shows)",
                              systemImage: "photo")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    DisclosureGroup("Exact request", isExpanded: $showsPayload) {
                        ScrollView {
                            Text(preview.payloadText)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                        Text("Digest \(preview.digest.prefix(12))…").font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    Text(ConnectionPresentation.sendTerms(for: preview.billingSource))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("The request preview is unavailable, so it can't be approved.").font(.caption)
                }
                ApprovalCountdown(controller: controller, approval: approval)
                HStack {
                    Spacer()
                    Button("Cancel") { controller.reject(approval) }
                    Button("Send") { Task { await controller.approve(approval) } }
                        .disabled(!canSend)
                }
            }
            .padding(4)
        }
        .sheet(isPresented: $inspecting) {
            if let decoded {
                FullSizeImageView(image: decoded) { inspecting = false }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Decodes `image.data` and checks it has exactly the stated pixel size.
    static func decode(_ image: ApprovedImage) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(image.data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              decoded.width == image.pixelWidth, decoded.height == image.pixelHeight else { return nil }
        return decoded
    }
}

/// The payload image at one image pixel per point, scrollable, for inspection
/// before Send.
private struct FullSizeImageView: View {
    let image: CGImage
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Exactly what would be sent: \(image.width) × \(image.height) pixels").font(.headline)
            ScrollView([.horizontal, .vertical]) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .accessibilityLabel("The window image that will be sent")
            }
            .frame(minWidth: 480, idealWidth: 900, minHeight: 320, idealHeight: 640)
            .border(Color.secondary.opacity(0.4))
            HStack {
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }
}

private struct ApprovalCountdown: View {
    let controller: SessionController
    let approval: CommandApproval

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let seconds = controller.secondsRemaining(for: approval) {
                Text(seconds > 0 ? "Expires in \(seconds) s. Nothing happens unless you approve." : "Expired. Nothing was done.")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: Remote consent

/// Asked once per session, window, connection and model, before the first
/// remote request. Shows where the request goes, who pays and exactly what
/// leaves this Mac. Images are a separate opt-in, and each image is still
/// shown for approval before it is sent.
struct SessionConsentCard: View {
    @ObservedObject var controller: SessionController
    let prompt: SessionController.ConsentPrompt
    var permissions = SessionPermissionActions()
    /// Re-reads permissions without prompting (Check Again).
    var refresh: () -> Void = {}
    @State private var allowImages = false
    /// On by default: each text request is shown exactly before it is sent.
    @State private var reviewText = true

    private var provider: String { ConnectionPresentation.providerName(prompt.connection.kind) }
    private var visual: Bool { prompt.purpose == .visualFallback }
    private var captureReady: Bool { controller.visualCapture == .available }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(title, systemImage: visual ? "eye" : "cloud")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if visual {
                    Text("Swoop read this whole window and found no control named “Settings”. An unlabeled icon may still be there, and \(provider) can look for it in one image of this window.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                    row("Sends to", ConnectionPresentation.destination(prompt.connection.endpoint))
                    row("Connection", prompt.connection.label)
                    row("Billing", ConnectionPresentation.billing(prompt.connection.billingSource))
                    row("Model", prompt.selection.modelID.rawValue)
                    row("Window", controller.target.displayName + WindowImageText.nameNote(withImage: visual || allowImages))
                }
                .font(.caption)
                VStack(alignment: .leading, spacing: 2) {
                    Text("What leaves this Mac").font(.caption.bold())
                    if prompt.modelFirst {
                        Text("This includes local commands. Each task can make up to nine requests. For follow-ups, the next task includes your last text request and the model’s reply. Choose New Topic to omit them. You approve each action separately.")
                            .font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("• Your instruction, exactly: “\(prompt.request)”").font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("• Role, label and allowed actions of up to 64 controls in this window. Model interpretation also includes their positions and focus. The text never includes field values, passwords or the window title.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    if visual || allowImages {
                        Text("• At most one image of this window per request, only after you approve that exact image. \(WindowImageText.shows) \(WindowImageText.screenshotChecks)")
                            .font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    if prompt.modelFirst, allowImages {
                        Text("• \(WindowImageText.goalSteps)")
                            .font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if visual {
                    if !captureReady { ScreenRecordingGuidance(permissions: permissions, refresh: refresh) }
                } else {
                    Toggle(isOn: $allowImages) {
                        Text(prompt.modelFirst ? WindowImageText.goalToggle : "Also allow window images this session")
                    }
                    .disabled(!prompt.imagesAvailable)
                    .font(.caption)
                    if !prompt.imagesAvailable {
                        Text("This model isn't verified for images, so requests stay text-only.")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else if allowImages, !captureReady {
                        ScreenRecordingGuidance(permissions: permissions, refresh: refresh)
                    }
                }
                Toggle(isOn: $reviewText) {
                    Text("Show me each text request before it's sent")
                }
                .font(.caption)
                .accessibilityHint("When on, Swoop shows the exact request and waits for Send. When off, text requests are sent right away.")
                Text(terms)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Keep Local") { controller.declineConsent() }
                    if visual {
                        Button("Allow Window Image") {
                            Task { await controller.allowRemoteAndSend(prompt, allowingImages: true, reviewingText: reviewText) }
                        }
                        .disabled(!captureReady)
                        .accessibilityHint("Allows one image of this window per request for this session. Each image is shown for approval before it is sent.")
                    } else {
                        Button(reviewText ? "Allow and Review" : "Allow and Send") {
                            Task { await controller.allowRemoteAndSend(prompt, allowingImages: allowImages, reviewingText: reviewText) }
                        }
                        .disabled(allowImages && !captureReady)
                    }
                }
            }
            .padding(4)
        }
    }

    private var title: String {
        if prompt.modelFirst { return "Let \(provider) interpret typed and spoken requests for this window?" }
        return visual ? "Look for the Settings icon in an image of this window?" : "Swoop doesn't know this request locally. Ask \(provider)?"
    }

    private var terms: String {
        let text = reviewText ? "Each text request shows the exact payload and waits for Send." : "Text requests are sent right away, without a preview."
        let image = visual
            ? "Every image is captured fresh for its request and shown to you exactly before it is sent; nothing is sent until you approve it."
            : "Each image request always shows the exact payload first."
        return "Permission lasts until this session ends or you change window, connection or model. \(text) \(image) \(ConnectionPresentation.sendTerms(for: prompt.connection.billingSource))"
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ScreenRecordingGuidance: View {
    let permissions: SessionPermissionActions
    let refresh: () -> Void

    /// Visual help needs Screen Recording. Asked only from this explicit
    /// button; after one request the privacy pane is opened instead.
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Screen Recording is off for Swoop, so it can't take the image. Allow it, then check again. macOS may ask you to reopen Swoop first.",
                  systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if permissions.requestedScreenRecording {
                    Button("Open Screen Recording Settings", action: permissions.openScreenRecordingSettings)
                } else {
                    Button("Allow Screen Recording…", action: permissions.requestScreenRecording)
                }
                Button("Check Again", action: refresh)
            }
            .controlSize(.small)
        }
    }
}

/// What a window image can reveal. Text payloads leave out the window title
/// and field values; an image shows whatever is visible, so the cards never
/// promise more for images.
enum WindowImageText {
    static let shows = "An image shows everything visible in the window, including its title and the values of ordinary fields."

    static func nameNote(withImage: Bool) -> String {
        withImage ? " (not sent as text, but an image shows it)" : " (name stays on this Mac)"
    }

    /// The explicit opt-in to window images for model goals.
    static let goalToggle = "Include a fresh image of this window with each model step"

    static let goalSteps = "With model interpretation, every step asks for a new image of this window as it is then, so the model can point at unlabeled icons and areas. Pointing is shown as an outline only; Swoop never clicks at a position from an image."

    /// The separate opt-in to continuous capture, with its idle time.
    static func continuousToggle(idle: Duration) -> String {
        "Keep capturing this window between steps (stops \(SessionController.seconds(idle)) after the last one)"
    }

    /// What is checked before each one-screenshot image.
    static let screenshotChecks = "Right before each capture Swoop checks that no password field is showing in this window and no password is being typed, and takes nothing if one is."

    static func continuousHint(idle: Duration) -> String {
        "Off, each step takes one screenshot. On, Swoop records this window while a step needs an image and for \(SessionController.seconds(idle)) after it, and uses only frames taken after that step's privacy checks. You still approve every image."
    }

    /// Shown beside the continuous capture toggle, before it is turned on.
    static func continuousLimitation(idle: Duration) -> String {
        "Privacy checks run for each step, not each frame. For up to \(SessionController.seconds(idle)) after a step the stream keeps receiving this window, including a password field that appears in it. Those frames are dropped on arrival and never sent. While it is on, Swoop checks about four times a second, separately from tracking the window, for a password being typed or a password field in its last read of the window, and stops the stream if it finds one. A busy Mac can delay a check."
    }
}

/// Remote help state for this session: the permission currently granted and
/// a way to withdraw it, plus the last provider failure.
struct RemoteSessionView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var command: CommandSession

    let permissions: SessionPermissionActions
    let refresh: () -> Void

    var body: some View {
        if command.remote.consentsToText {
            HStack(alignment: .firstTextBaseline) {
                Label(Self.consentSummary(command.remote), systemImage: "cloud")
                    .font(.caption)
                Spacer()
                Button("Withdraw") { Task { await controller.revokeConsent() } }
                    .controlSize(.small)
            }
            if controller.modelFirst, command.remote.selection?.capabilities.imageInput.isVerified == true {
                Toggle(WindowImageText.goalToggle, isOn: Binding(
                    get: { controller.goalImagesEnabled },
                    set: { enabled in Task { await controller.setGoalImages(enabled) } }
                ))
                .font(.caption)
                .disabled(!controller.canChangeGoalImages)
                .accessibilityHint("Each image is captured fresh for its step and shown for your approval before it is sent.")
                if let restriction = controller.goalImageRestriction {
                    Text(restriction)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let idle = controller.continuousCaptureIdle, controller.goalImagesEnabled || controller.continuousCapture {
                    Toggle(WindowImageText.continuousToggle(idle: idle), isOn: Binding(
                        get: { controller.continuousCapture },
                        set: { controller.setContinuousCapture($0) }
                    ))
                    .font(.caption)
                    .disabled(!controller.canChangeContinuousCapture)
                    .help(WindowImageText.continuousHint(idle: idle))
                    .accessibilityHint(WindowImageText.continuousHint(idle: idle))
                    Text(WindowImageText.continuousLimitation(idle: idle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if controller.visualCapture != .available {
                    ScreenRecordingGuidance(permissions: permissions, refresh: refresh)
                }
            }
        }
        if let timing = command.remote.lastTiming {
            DisclosureGroup("Last provider request") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Self.measurements(timing, usage: command.remote.lastUsage), id: \.self) { row in
                        Text(row).monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
        }
        if let failure = command.status.providerFailure {
            Label(failure.userMessage, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func consentSummary(_ remote: CommandRemoteState) -> String {
        let scope = remote.consentsToImages ? "Remote help allowed, with images" : "Remote help allowed, text only"
        return scope + (remote.reviewsText ? " · you review each request" : " · text sent without review")
    }

    /// Show measured values only. A prepared body may never have left the Mac.
    static func measurements(_ timing: ProviderTiming, usage: ProviderTokenUsage?) -> [String] {
        var rows: [String] = []
        func duration(_ label: String, _ nanoseconds: UInt64?) {
            guard let nanoseconds else { return }
            let ms = Double(nanoseconds) / 1_000_000
            rows.append("\(label) · \(ms.formatted(.number.precision(.fractionLength(0...2)))) ms")
        }
        duration("Preparation", timing.preparation)
        duration("Connection and upload", timing.upload)
        duration("Time to response headers", timing.firstResponse)
        duration("Time to validated proposal", timing.validatedProposal)
        duration("Total submission", timing.total)
        if let bytes = timing.sentBodyBytes { rows.append("Body sent · \(bytes.formatted()) bytes") }
        if let tokens = usage?.inputTokens { rows.append("Reported input tokens · \(tokens.formatted())") }
        if let tokens = usage?.outputTokens { rows.append("Reported output tokens · \(tokens.formatted())") }
        if let tokens = usage?.totalTokens { rows.append("Reported total tokens · \(tokens.formatted())") }
        return rows
    }
}

// MARK: Indicators

/// Separate indicators for screen capture and remote transfer. The
/// microphone indicator is in the request section.
struct SessionActivityIndicators: View {
    @ObservedObject var command: CommandSession
    let isCapturing: Bool
    /// The continuous capture stream is running (a step or its idle time).
    var continuousCapture = false

    var body: some View {
        HStack(spacing: 8) {
            if continuousCapture {
                badge("Continuously capturing this window", systemImage: "record.circle", tint: .purple)
            } else if isCapturing {
                badge("Capturing this window", systemImage: "camera.viewfinder", tint: .purple)
            }
            switch command.remotePhase {
            case .sending:
                badge("Sending to \(provider)", systemImage: "arrow.up.circle", tint: .blue)
            case .preparing:
                badge("Preparing a request for \(provider)", systemImage: "arrow.up.circle.dotted", tint: .blue)
            case .awaitingSend:
                badge("Waiting for you to approve sending", systemImage: "paperplane", tint: .blue)
            case .idle, .failed:
                EmptyView()
            }
        }
    }

    private var provider: String {
        command.remote.connection.map { ConnectionPresentation.providerName($0.kind) } ?? "the provider"
    }

    private func badge(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .accessibilityElement(children: .combine)
    }
}
