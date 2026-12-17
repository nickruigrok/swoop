import AppKit
import Combine
import SwoopKit

/// Interaction modes. Guide is the default for every new session; Act stays
/// unavailable until physical takeover detection ships (milestone M3).
enum SessionMode: String, CaseIterable, Identifiable {
    case guide = "Guide"
    case act = "Act"
    var id: String { rawValue }
}

/// One session bound to one selected window.
@MainActor
final class SessionModel: ObservableObject {
    let target: WindowDescriptor
    @Published var mode: SessionMode = .guide
    @Published private(set) var diagnostics: DiagnosticsSession?
    @Published private(set) var screenRecordingGranted = Permissions.screenRecordingGranted
    @Published private(set) var requestedScreenRecording = false
    @Published var showOverlay = true {
        didSet { overlay?.isVisible = showOverlay }
    }

    var onEnded: (() -> Void)?
    private var overlay: OverlayWindowController?
    private var cancellables: Set<AnyCancellable> = []
    /// Ends the session once on Stop, panel close, lock, sleep or permission loss.
    private lazy var termination = SessionTermination { [weak self] reason in self?.finish(reason: reason) }

    init(target: WindowDescriptor) {
        self.target = target
        _ = termination // observe lock and sleep from the start
    }

    var isEnded: Bool { termination.isEnded }

    /// Closing `panel` ends the session exactly like Stop.
    func endWhenClosed(_ panel: NSWindow) {
        termination.endWhenClosed(panel)
    }

    /// Re-checks permission state without prompting.
    func refreshPermissions() {
        screenRecordingGranted = Permissions.screenRecordingGranted
    }

    /// Asks once, after the panel explained why. Never repeated automatically.
    func requestScreenRecording() {
        requestedScreenRecording = true
        screenRecordingGranted = Permissions.requestScreenRecording()
    }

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
        cancellables.removeAll()
        session.$windowFrame
            .combineLatest(session.$highlightedRegions)
            .sink { [weak overlay] frame, regions in overlay?.update(windowFrame: frame, regions: regions) }
            .store(in: &cancellables)
        session.$phase
            .sink { [weak self] phase in
                switch phase {
                case .ended, .failed: self?.hideOverlay()
                default: break
                }
            }
            .store(in: &cancellables)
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

    /// Stop: ends the session immediately and releases capture and buffers.
    /// Idempotent; the session never resumes.
    func end(reason: ScopeEndReason = .userStop) {
        termination.end(reason)
    }

    private func finish(reason: ScopeEndReason) {
        if let diagnostics {
            Task { await diagnostics.stop(reason: reason) }
        }
        hideOverlay()
        cancellables.removeAll()
        onEnded?()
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
