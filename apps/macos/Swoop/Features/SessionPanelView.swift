import AppKit
import SwiftUI
import SwoopKit

/// The interactive session panel: target, mode, connection, request entry,
/// approvals, the outcome in words, developer diagnostics and an
/// always-available Stop button.
struct SessionPanelView: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var controller: SessionController

    init(model: SessionModel) {
        self.model = model
        self.controller = model.controller
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Target").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Switch Window…") { model.switchTarget() }
                                .controlSize(.small)
                                .disabled(model.isChoosingTarget)
                                .accessibilityHint("Choose another window. This session continues until you confirm one")
                        }
                        Text(model.target.displayName).font(.headline).lineLimit(2)
                        if model.isChoosingTarget {
                            HStack(alignment: .firstTextBaseline) {
                                Label("Choosing another window. Swoop still works only with this one until you switch.",
                                      systemImage: "arrow.left.arrow.right")
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button("Keep This Window") { model.cancelSwitch() }
                                    .controlSize(.small)
                            }
                        }
                        if let handoff = model.handoffNotice {
                            HStack(alignment: .firstTextBaseline) {
                                Label(handoff, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button("Dismiss") { model.dismissHandoffNotice() }
                                    .controlSize(.small)
                                    .buttonStyle(.borderless)
                            }
                        }
                        if let privacy = controller.privacyNotice {
                            Label(privacy, systemImage: "hand.raised")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let command = controller.command {
                        SessionModeView(controller: controller, command: command, permissions: model.permissionActions,
                                        refresh: { model.refreshPermissions() })
                            .id(model.permissionRequests)
                    }
                    if let connections = model.connections {
                        ConnectionPickerView(controller: connections)
                    }

                    Divider()
                    RequestSectionView(model: model)
                    if let command = controller.command {
                        SessionActivityIndicators(command: command, isCapturing: model.isCapturingImage,
                                                  continuousCapture: controller.continuousCaptureActive)
                        CommandCardsView(controller: controller, command: command, permissions: model.permissionActions,
                                         refresh: { model.refreshPermissions() })
                        CommandStatusView(controller: controller, command: command)
                        RemoteSessionView(controller: controller, command: command, permissions: model.permissionActions,
                                          refresh: { model.refreshPermissions() })
                    } else {
                        CommandStatusView.unavailable(controller.engineError)
                    }

                    Divider()
                    DisclosureGroup("Visual diagnostics (developer)") {
                        DiagnosticsSectionView(model: model)
                    }
                    .font(.subheadline)
                }
                .padding()
            }
            Divider()
            StopRow(model: model, controller: controller, pushToTalk: model.voice.pushToTalk,
                    conversation: model.voice.conversation)
                .padding()
        }
        .frame(minWidth: 400, minHeight: 520)
        .onAppear { model.refreshPermissions() }
        // Access changed in System Settings is picked up when Swoop is active again.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissions()
        }
    }
}

/// The consent card and the pending approval, if any. At most one approval
/// exists at a time; it can only be answered from here.
private struct CommandCardsView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var command: CommandSession
    let permissions: SessionPermissionActions
    let refresh: () -> Void

    var body: some View {
        if let prompt = controller.consentPrompt {
            SessionConsentCard(controller: controller, prompt: prompt, permissions: permissions, refresh: refresh).id(prompt.id)
        }
        if let approval = command.approval {
            switch approval.kind {
            case .action: ActionApprovalCard(controller: controller, approval: approval).id(approval.id)
            case .payload: PayloadApprovalCard(controller: controller, approval: approval).id(approval.id)
            }
        }
    }
}

/// Stop is always available. Escape cancels the spoken request while voice
/// is active, then the consent card, approval or running work, then
/// hands-free (its Stop Hands-Free button); with nothing to cancel, Escape is
/// Stop. Exactly one button owns Escape.
private struct StopRow: View {
    let model: SessionModel
    @ObservedObject var controller: SessionController
    @ObservedObject var pushToTalk: PushToTalkController
    @ObservedObject var conversation: VoiceConversationController

    var body: some View {
        if let command = controller.command {
            Observing(command) { row }
        } else {
            row
        }
    }

    private var row: some View {
        // The voice Cancel in the request section owns Escape during a press.
        let voiceActive = pushToTalk.phase.isActive
        let cancelsWork = controller.escapeCancelsWork && !voiceActive
        return HStack {
            if cancelsWork {
                Button("Cancel") { model.escape() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Cancels the current request. Nothing more is done")
            }
            Spacer()
            Button(role: .destructive) { model.end() } label: {
                Label("Stop", systemImage: "stop.fill").frame(minWidth: 80)
            }
            .keyboardShortcut(voiceActive || cancelsWork || conversation.phase.isOn ? nil : .cancelAction)
            .controlSize(.large)
            .help("With Input Monitoring active, press Escape twice to stop from another app.")
            .accessibilityHint("Ends the session, stops listening, cancels remote work and releases capture")
        }
    }
}

/// Re-renders `content` whenever `object` changes, for views that read it
/// through another model (``SessionModel/canSubmitDraft``,
/// ``SessionController/escapeCancelsWork``) and would otherwise miss the change.
struct Observing<Object: ObservableObject, Content: View>: View {
    @ObservedObject private var object: Object
    private let content: () -> Content

    init(_ object: Object, @ViewBuilder content: @escaping () -> Content) {
        self.object = object
        self.content = content
    }

    var body: some View { content() }
}

private struct DiagnosticsSectionView: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let session = model.diagnostics {
                DiagnosticsDetailView(session: session, model: model)
                    .id(ObjectIdentifier(session))
            } else if model.screenRecordingGranted {
                Text("Captures only this window to show changed regions and observation decisions. Nothing is saved or sent, and no input is posted.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Start Visual Diagnostics") { model.startDiagnostics() }
            } else {
                Text("Visual diagnostics needs Screen Recording access so Swoop can capture only the selected window. Nothing is saved or sent.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.requestedScreenRecording {
                    Text("If you just allowed access in System Settings, quit and reopen Swoop.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Open Privacy Settings") { Permissions.openScreenRecordingSettings() }
                } else {
                    Button("Allow Screen Recording…") { model.requestScreenRecording() }
                }
            }
        }
    }
}

private struct DiagnosticsDetailView: View {
    @ObservedObject var session: DiagnosticsSession
    @ObservedObject var model: SessionModel
    @State private var delayMilliseconds: Double = 0

    var body: some View {
        let snapshot = session.snapshot
        VStack(alignment: .leading, spacing: 6) {
            Text(phaseText).font(.caption.bold())
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                row("Capture stream", snapshot.captureRunning ? "running" : "stopped")
                row("Geometry revision", "\(snapshot.geometryRevision)")
                row("Frames complete / idle", "\(snapshot.stats.framesComplete) / \(snapshot.stats.framesIdle)")
                row("Discontinuities", "\(snapshot.stats.discontinuities)")
                row("Last frame decision", snapshot.lastDecision)
                row("Motion", snapshot.motion == .moving ? "moving" : "still")
                row("Last observation", snapshot.lastObservation)
                row("Observation frame age", snapshot.lastObservationAgeMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—")
                row("Delivered / unchanged / suppressed", "\(snapshot.stats.observationsDelivered) / \(snapshot.stats.observationsUnchanged) / \(snapshot.stats.observationsDeferred)")
                row("Frames skipped (superseded)", "\(snapshot.supersededFrames)")
                row("Observations requeued (pixels gone)", "\(snapshot.requeuedObservations)")
                row("Retained pixel buffers", "\(snapshot.retainedBuffers) of 2")
                row("Memory", snapshot.footprintBytes.map(ProcessMetrics.mebibytes) ?? "—")
            }
            .font(.caption.monospacedDigit())

            if session.phase == .running {
                HStack {
                    Text("Consumer delay")
                    Slider(value: $delayMilliseconds, in: 0...2000, step: 100)
                    Text("\(Int(delayMilliseconds)) ms").monospacedDigit().frame(width: 64, alignment: .trailing)
                }
                .font(.caption)
                .onChange(of: delayMilliseconds) { _, value in session.consumerDelay = .milliseconds(Int(value)) }
                Toggle("Hold capture (release stops the stream after 500 ms)", isOn: Binding(
                    get: { session.snapshot.holdingCapture },
                    set: { hold in Task { await session.setHoldingCapture(hold) } }
                ))
                    .font(.caption)
                Toggle("Show changed regions over the window", isOn: $model.showOverlay).font(.caption)
                Button("Stop Diagnostics") { model.stopDiagnostics() }
            } else if model.screenRecordingGranted {
                Button("Restart Visual Diagnostics") { model.startDiagnostics() }
            }
        }
    }

    private var phaseText: String {
        switch session.phase {
        case .idle: "Idle"
        case .starting: "Starting…"
        case .running: "Running"
        case .ended(let reason): "Ended (\(reason)). Stream stopped and buffers released."
        case .failed(let message): "Stopped: \(message)"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).lineLimit(1)
        }
    }
}
