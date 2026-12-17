import SwiftUI
import SwoopKit

/// The interactive session panel: target, mode, request entry, developer
/// diagnostics and an always-available Stop button.
struct SessionPanelView: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Target").font(.caption).foregroundStyle(.secondary)
                Text(model.target.displayName).font(.headline).lineLimit(2)
            }

            Picker("Mode", selection: $model.mode) {
                Text("Guide").tag(SessionMode.guide)
                Text("Act").tag(SessionMode.act).disabled(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: model.mode) { _, mode in
                if mode == .act { model.mode = .guide }
            }
            Text("Guide points and explains. Act stays off until physical takeover detection is available.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Typed requests arrive in the next milestone", text: .constant(""))
                .disabled(true)
                .accessibilityHint("Not available yet")

            Divider()
            DiagnosticsSectionView(model: model)
            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button(role: .destructive) { model.end() } label: {
                    Label("Stop", systemImage: "stop.fill").frame(minWidth: 80)
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                .accessibilityHint("Ends the session and releases capture")
            }
        }
        .padding()
        .frame(minWidth: 400, minHeight: 520)
        .onAppear { model.refreshPermissions() }
    }
}

private struct DiagnosticsSectionView: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Visual diagnostics (developer)").font(.subheadline.bold())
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
