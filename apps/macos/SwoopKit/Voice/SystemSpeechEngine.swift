@preconcurrency import AVFoundation
import Foundation
import os
@preconcurrency import Speech

/// Microphone capture with AVAudioEngine and on-device recognition with the
/// Speech framework.
///
/// - Recognition always sets `requiresOnDeviceRecognition`; a locale or device
///   without on-device support reports ``VoiceCapability/unsupported(_:)``.
///   There is no cloud fallback.
/// - ``capability(for:)`` reads authorization status, a cached recognizer and
///   the last known input-device answer. It never creates an audio engine or
///   touches a device on the main actor, so it cannot open the microphone,
///   prompt or stall. Device presence is probed on the audio worker after each
///   check and, only while voice is in use (``setInUse(_:)``), on device
///   connect and disconnect; a change calls ``capabilityDidChange``. Until the
///   first probe completes a device is assumed present, and a start without
///   one fails with `.noInputDevice`. While not in use no observer is held.
/// - Audio engine creation, `prepare`, `start`, `stop` and tap removal run on
///   a serial ``VoiceAudioWorker`` queue, never on the main actor.
/// - The recording limit (`recordingLimitNanoseconds`, measured from
///   ``startCapture(configuration:events:)``) is enforced off the main actor by
///   a ``VoiceAudioDeadline``: at the deadline a pending device start is
///   cancelled, admission closes and the device stop is queued on the worker,
///   then `.failed(.recordingLimitReached)` is delivered.
/// - Prompts appear only from ``requestAuthorization(for:)``.
/// - Under unit tests capture is disabled (``VoiceTemporaryReason/captureDisabled``)
///   unless `SWOOP_ALLOW_LIVE_AUDIO=1` is set for a permission-based integration run.
@MainActor
public final class SystemSpeechEngine: SpeechCaptureEngine {
    public var capabilityDidChange: (@MainActor () -> Void)?

    private let worker: VoiceAudioWorker
    private let audioClock: any VoiceAudioClock
    private let relay = EngineRelay()
    private let inputDevices: InputDevicePresence
    private let deviceChanges: DeviceChangeObserver
    /// Recognizers by locale identifier; nil records a locale without one.
    private var recognizers: [String: SFSpeechRecognizer?] = [:]

    public convenience init() {
        self.init(worker: .shared)
    }

    init(worker: VoiceAudioWorker, audioClock: any VoiceAudioClock = ContinuousVoiceAudioClock()) {
        self.worker = worker
        self.audioClock = audioClock
        let relay = self.relay
        inputDevices = InputDevicePresence(
            worker: worker,
            probe: { AVCaptureDevice.default(for: .audio) != nil },
            onChange: { MainActor.assumeIsolated { relay.engine?.capabilityDidChange?() } }
        )
        // Connect and disconnect notifications need no permission and open nothing.
        let devices = inputDevices
        deviceChanges = DeviceChangeObserver(
            center: .default,
            names: [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification],
            onChange: { devices.refresh() }
        )
        relay.engine = self
    }

    /// Observes device changes only while a session uses voice.
    public func setInUse(_ inUse: Bool) {
        guard inUse, !Self.captureDisabledInProcess else {
            deviceChanges.stop()
            return
        }
        deviceChanges.start()
    }

    public func capability(for configuration: VoiceConfiguration) -> VoiceCapability {
        if Self.captureDisabledInProcess { return .temporarilyUnavailable(.captureDisabled) }
        // Keep the cached device answer current without blocking this check.
        inputDevices.refresh()
        return Self.capability(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio),
            speech: SFSpeechRecognizer.authorizationStatus(),
            recognizer: RecognizerProbe(recognizer(for: configuration.locale)),
            hasInputDevice: inputDevices.lastKnown ?? true
        )
    }

    public func requestAuthorization(for configuration: VoiceConfiguration) async -> VoiceCapability {
        if Self.captureDisabledInProcess { return .temporarilyUnavailable(.captureDisabled) }
        // One prompt at a time, each only if never asked. Denials are final here.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
        }
        return capability(for: configuration)
    }

    public func startCapture(
        configuration: VoiceConfiguration,
        events: @escaping @MainActor (SpeechCaptureEvent) -> Void
    ) async throws(VoiceFailure) -> any SpeechCaptureHandle {
        let current = capability(for: configuration)
        guard current.isAvailable else { throw .unavailable(current) }
        guard let recognizer = recognizer(for: configuration.locale) else {
            throw .unavailable(.unsupported(.localeUnsupported))
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw .unavailable(.unsupported(.onDeviceRecognitionUnsupported))
        }
        let capture = SystemSpeechCapture(
            recognizer: recognizer,
            configuration: configuration,
            worker: worker,
            audioClock: audioClock,
            events: events
        )
        do {
            try await capture.start()
        } catch {
            if case .unavailable(.temporarilyUnavailable(.noInputDevice)) = error {
                inputDevices.refresh()
            }
            throw error
        }
        return capture
    }

    /// One recognizer per locale, created on first use. Its availability is read live.
    private func recognizer(for locale: Locale) -> SFSpeechRecognizer? {
        if let cached = recognizers[locale.identifier] { return cached }
        let recognizer = SFSpeechRecognizer(locale: locale)
        recognizers[locale.identifier] = .some(recognizer)
        return recognizer
    }

    // MARK: Pure decision logic (unit tested)

    /// What the recognizer for a locale can do, read without prompting.
    struct RecognizerProbe: Equatable {
        var exists: Bool
        var supportsOnDevice: Bool
        var isAvailable: Bool

        init(exists: Bool, supportsOnDevice: Bool, isAvailable: Bool) {
            self.exists = exists
            self.supportsOnDevice = supportsOnDevice
            self.isAvailable = isAvailable
        }

        init(_ recognizer: SFSpeechRecognizer?) {
            if let recognizer {
                self.init(exists: true, supportsOnDevice: recognizer.supportsOnDeviceRecognition, isAvailable: recognizer.isAvailable)
            } else {
                self.init(exists: false, supportsOnDevice: false, isAvailable: false)
            }
        }
    }

    /// Unsupported first (asking would be pointless), then denials (only the
    /// user can fix them), then permissions never asked, then transient state.
    nonisolated static func capability(
        microphone: AVAuthorizationStatus,
        speech: SFSpeechRecognizerAuthorizationStatus,
        recognizer: RecognizerProbe,
        hasInputDevice: Bool
    ) -> VoiceCapability {
        guard recognizer.exists else { return .unsupported(.localeUnsupported) }
        guard recognizer.supportsOnDevice else { return .unsupported(.onDeviceRecognitionUnsupported) }
        switch microphone {
        case .denied, .restricted: return .denied(.microphone)
        default: break
        }
        switch speech {
        case .denied, .restricted: return .denied(.speechRecognition)
        default: break
        }
        guard microphone == .authorized else { return .permissionRequired(.microphone) }
        guard speech == .authorized else { return .permissionRequired(.speechRecognition) }
        guard hasInputDevice else { return .temporarilyUnavailable(.noInputDevice) }
        guard recognizer.isAvailable else { return .temporarilyUnavailable(.recognizerBusy) }
        return .available
    }

    /// The Speech framework's "no speech detected" error.
    nonisolated static func failure(errorDomain: String, code: Int) -> VoiceFailure {
        if errorDomain == "kAFAssistantErrorDomain", code == 1110 { return .noSpeech }
        return .recognitionFailed
    }

    nonisolated static var captureDisabledInProcess: Bool {
        captureDisabled(environment: ProcessInfo.processInfo.environment)
    }

    nonisolated static func captureDisabled(environment: [String: String]) -> Bool {
        if environment["SWOOP_ALLOW_LIVE_AUDIO"] == "1" { return false }
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }
}

/// Lets callbacks built before `self` exists reach the engine on the main actor.
private final class EngineRelay: @unchecked Sendable {
    /// Written once on the main actor during init, read only on the main actor.
    weak var engine: SystemSpeechEngine?
}

/// One recording: an audio engine tap feeding a buffer recognition request.
///
/// Audio device work runs on the ``VoiceAudioWorker``; recognition state and
/// events stay on the main actor. Cancelling while starting stops the device
/// as soon as its start completes, and nothing is delivered afterwards. The
/// recording limit counts from `init` and is enforced off the main actor.
@MainActor
final class SystemSpeechCapture: SpeechCaptureHandle {
    private enum State { case idle, starting, running, finishing, ended }

    private let recognizer: SFSpeechRecognizer
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let input: AVAudioEngineInput
    private let audio: VoiceAudioCapture
    private let deadline: VoiceAudioDeadline
    private let events: @MainActor (SpeechCaptureEvent) -> Void
    private var task: SFSpeechRecognitionTask?
    private var state = State.idle
    /// A failure reported by the device while starting, thrown by ``start()``.
    private var startFailure: VoiceFailure?

    init(
        recognizer: SFSpeechRecognizer,
        configuration: VoiceConfiguration,
        worker: VoiceAudioWorker,
        audioClock: any VoiceAudioClock,
        events: @escaping @MainActor (SpeechCaptureEvent) -> Void
    ) {
        self.recognizer = recognizer
        self.events = events
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        // Punctuation would break whole-request command matching ("Scroll down.").
        request.addsPunctuation = false
        request.taskHint = .unspecified
        request.contextualStrings = configuration.contextualStrings
        self.request = request
        let relay = CaptureRelay()
        // Audio, timer and notification threads hop to the main queue (FIFO).
        let report: @Sendable (VoiceFailure) -> Void = { failure in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { relay.capture?.fail(failure) }
            }
        }
        let deadline = VoiceAudioDeadline(
            clock: audioClock,
            limitNanoseconds: configuration.recordingLimitNanoseconds,
            onExpired: { report(.recordingLimitReached) }
        )
        let input = AVAudioEngineInput(
            request: request,
            limitNanoseconds: configuration.recordingLimitNanoseconds,
            deadline: deadline,
            onFailure: report
        )
        self.input = input
        self.deadline = deadline
        self.audio = VoiceAudioCapture(input: input, worker: worker, deadline: deadline)
        relay.capture = self
    }

    func start() async throws(VoiceFailure) {
        precondition(state == .idle)
        state = .starting
        do {
            try await audio.start()
        } catch {
            state = .ended
            throw startFailure ?? (deadline.hasPassed ? .recordingLimitReached : error)
        }
        guard state == .starting else {
            // Cancelled or failed while the worker was starting; audio is already stopping.
            throw startFailure ?? .startFailed
        }
        if deadline.hasPassed {
            // The limit expired while the start was returning; its report is queued.
            cancel()
            throw .recordingLimitReached
        }
        state = .running
        task = recognizer.recognitionTask(with: request, resultHandler: Self.makeResultHandler(owner: self))
    }

    func finishAudio() {
        guard state == .running else { return }
        state = .finishing
        // `endAudio` runs after any append in progress, so it is the last
        // call on the request, without the main actor waiting for the audio
        // thread. The device stops on the worker.
        nonisolated(unsafe) let request = self.request
        input.closeAdmission { request.endAudio() }
        audio.stop()
    }

    func cancel() {
        guard state != .ended else { return }
        state = .ended
        input.closeAdmission()
        audio.stop()
        task?.cancel()
        task = nil
    }

    // MARK: Callbacks (hopped to the main actor)

    fileprivate func received(text: String, isFinal: Bool) {
        guard state == .running || state == .finishing else { return }
        if isFinal {
            state = .ended
            input.closeAdmission()
            audio.stop()
            task = nil
            events(.final(text))
        } else {
            events(.partial(text))
        }
    }

    fileprivate func received(errorDomain: String, code: Int) {
        guard state == .running || state == .finishing else { return }
        fail(SystemSpeechEngine.failure(errorDomain: errorDomain, code: code))
    }

    fileprivate func fail(_ failure: VoiceFailure) {
        switch state {
        case .starting:
            // Reported by `start()` once the worker returns.
            startFailure = failure
            cancel()
        case .running, .finishing:
            cancel()
            events(.failed(failure))
        case .idle, .ended:
            break
        }
    }

    // Runs on a Speech thread, so it is built outside the main actor and hops
    // back with the main queue (FIFO, preserving order).
    private nonisolated static func makeResultHandler(
        owner: SystemSpeechCapture
    ) -> @Sendable (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { [weak owner] result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { owner?.received(text: text, isFinal: isFinal) }
                }
            } else if let error {
                let nsError = error as NSError
                let domain = nsError.domain
                let code = nsError.code
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { owner?.received(errorDomain: domain, code: code) }
                }
            }
        }
    }
}

/// Lets device callbacks built before `self` exists reach the capture.
private final class CaptureRelay: @unchecked Sendable {
    /// Written once on the main actor during init, read only on the main actor.
    weak var capture: SystemSpeechCapture?
}

/// AVAudioEngine input for one recording. ``start()`` and ``stop()`` run on
/// the ``VoiceAudioWorker`` queue; ``closeAdmission()`` may run on any thread.
/// Buffers at or after the recording deadline are never forwarded.
final class AVAudioEngineInput: VoiceAudioInput, @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let limitNanoseconds: UInt64
    private let onFailure: @Sendable (VoiceFailure) -> Void
    private let admission: VoiceAudioAdmission
    // Worker queue only.
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var observer: (any NSObjectProtocol)?

    init(
        request: SFSpeechAudioBufferRecognitionRequest,
        limitNanoseconds: UInt64,
        deadline: VoiceAudioDeadline?,
        onFailure: @escaping @Sendable (VoiceFailure) -> Void
    ) {
        self.request = request
        self.limitNanoseconds = limitNanoseconds
        self.admission = VoiceAudioAdmission(deadline: deadline)
        self.onFailure = onFailure
    }

    func start() throws(VoiceFailure) {
        let engine = AVAudioEngine()
        self.engine = engine
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw .unavailable(.temporarilyUnavailable(.noInputDevice))
        }
        guard admission.open(AudioBudget(sampleRate: format.sampleRate, limitNanoseconds: limitNanoseconds)) else {
            throw .startFailed
        }
        node.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeTap(request: request, admission: admission, onFailure: onFailure))
        tapInstalled = true
        let onFailure = self.onFailure
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            onFailure(.audioInterrupted)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw .startFailed
        }
    }

    /// Stops forwarding buffers to the request. Never waits for an append in progress.
    func closeAdmission() {
        admission.close()
    }

    /// Stops forwarding, then runs `action` after any append in progress.
    func closeAdmission(then action: @escaping @Sendable () -> Void) {
        admission.close(then: action)
    }

    func stop() {
        closeAdmission()
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        if tapInstalled, let engine {
            engine.inputNode.removeTap(onBus: 0)
        }
        tapInstalled = false
        engine?.stop()
        engine = nil
    }

    // Runs on the realtime audio thread.
    private static func makeTap(
        request: SFSpeechAudioBufferRecognitionRequest,
        admission: VoiceAudioAdmission,
        onFailure: @escaping @Sendable (VoiceFailure) -> Void
    ) -> AVAudioNodeTapBlock {
        nonisolated(unsafe) let request = request
        return { buffer, _ in
            let result = admission.admit(frames: UInt64(buffer.frameLength)) { request.append(buffer) }
            if result == .overflow { onFailure(.audioOverflow) }
        }
    }
}
