import AVFoundation
import Speech
import Testing
@testable import SwoopKit

@Suite("Audio budget")
struct AudioBudgetTests {
    @Test func boundsTotalAudio() {
        var budget = AudioBudget(maxTotalFrames: 3_000, maxFramesPerBuffer: 1_024)
        #expect(budget.admit(frames: 1_024) == .accept)
        #expect(budget.admit(frames: 1_024) == .accept)
        #expect(budget.admit(frames: 952) == .accept)
        #expect(budget.admittedFrames == 3_000)
        #expect(budget.admit(frames: 1) == .overflow)
        #expect(budget.admit(frames: 1) == .closed, "overflow is reported once")
        #expect(budget.admittedFrames == 3_000)
    }

    @Test func oversizedBufferOverflows() {
        var budget = AudioBudget(maxTotalFrames: 100_000, maxFramesPerBuffer: 1_024)
        #expect(budget.admit(frames: 1_025) == .overflow)
        #expect(budget.admittedFrames == 0)
    }

    @Test func arithmeticOverflowIsOverflow() {
        var budget = AudioBudget(maxTotalFrames: .max, maxFramesPerBuffer: .max)
        #expect(budget.admit(frames: .max) == .accept)
        #expect(budget.admit(frames: 1) == .overflow)
    }

    @Test func closeStopsAdmission() {
        var budget = AudioBudget(maxTotalFrames: 10, maxFramesPerBuffer: 10)
        budget.close()
        #expect(budget.admit(frames: 1) == .closed)
    }

    @Test func sizedFromSampleRateAndLimit() {
        let budget = AudioBudget(sampleRate: 48_000, limitNanoseconds: 30_000_000_000)
        #expect(budget.maxTotalFrames == 48_000 * 31)
        #expect(budget.maxFramesPerBuffer == 48_000)
        // Float32 mono at 48 kHz: at most about 6 MB ever reaches the recognizer.
        #expect(budget.maxTotalFrames * 4 < 6_000_000)
    }

    @Test(arguments: [0.0, -1.0, Double.nan, Double.infinity])
    func invalidSampleRateAdmitsNothing(rate: Double) {
        var budget = AudioBudget(sampleRate: rate, limitNanoseconds: 30_000_000_000)
        #expect(budget.admit(frames: 1) == .overflow)
    }

    @Test func gateIsSharedAcrossThreads() async {
        let gate = AudioTapGate(AudioBudget(maxTotalFrames: 1_000, maxFramesPerBuffer: 10))
        let results = await withTaskGroup(of: AudioAdmission.self) { group in
            for _ in 0..<200 { group.addTask { gate.admit(frames: 10) } }
            return await group.reduce(into: [AudioAdmission]()) { $0.append($1) }
        }
        #expect(results.filter { $0 == .accept }.count == 100)
        #expect(results.filter { $0 == .overflow }.count == 1)
        #expect(results.filter { $0 == .closed }.count == 99)
    }
}

@Suite("System speech capability")
struct SystemSpeechCapabilityTests {
    typealias Probe = SystemSpeechEngine.RecognizerProbe
    let ready = Probe(exists: true, supportsOnDevice: true, isAvailable: true)

    func capability(
        microphone: AVAuthorizationStatus = .authorized,
        speech: SFSpeechRecognizerAuthorizationStatus = .authorized,
        recognizer: Probe? = nil,
        input: Bool = true
    ) -> VoiceCapability {
        SystemSpeechEngine.capability(microphone: microphone, speech: speech, recognizer: recognizer ?? ready, hasInputDevice: input)
    }

    @Test func availableOnlyWhenEverythingIsReady() {
        #expect(capability() == .available)
    }

    @Test func neverFallsBackToServerRecognition() {
        let serverOnly = Probe(exists: true, supportsOnDevice: false, isAvailable: true)
        #expect(capability(recognizer: serverOnly) == .unsupported(.onDeviceRecognitionUnsupported))
        let noLocale = Probe(exists: false, supportsOnDevice: false, isAvailable: false)
        #expect(capability(recognizer: noLocale) == .unsupported(.localeUnsupported))
        #expect(capability(microphone: .notDetermined, recognizer: serverOnly) == .unsupported(.onDeviceRecognitionUnsupported),
                "unsupported is reported before asking for anything")
    }

    @Test func denialBeatsAPendingQuestion() {
        #expect(capability(microphone: .denied, speech: .notDetermined) == .denied(.microphone))
        #expect(capability(microphone: .restricted) == .denied(.microphone))
        #expect(capability(microphone: .notDetermined, speech: .denied) == .denied(.speechRecognition))
        #expect(capability(speech: .restricted) == .denied(.speechRecognition))
    }

    @Test func permissionsNotYetAsked() {
        #expect(capability(microphone: .notDetermined, speech: .notDetermined) == .permissionRequired(.microphone))
        #expect(capability(speech: .notDetermined) == .permissionRequired(.speechRecognition))
    }

    @Test func transientStates() {
        #expect(capability(input: false) == .temporarilyUnavailable(.noInputDevice))
        let busy = Probe(exists: true, supportsOnDevice: true, isAvailable: false)
        #expect(capability(recognizer: busy) == .temporarilyUnavailable(.recognizerBusy))
    }

    @Test func recognizerErrors() {
        #expect(SystemSpeechEngine.failure(errorDomain: "kAFAssistantErrorDomain", code: 1110) == .noSpeech)
        #expect(SystemSpeechEngine.failure(errorDomain: "kAFAssistantErrorDomain", code: 216) == .recognitionFailed)
        #expect(SystemSpeechEngine.failure(errorDomain: "Other", code: 1110) == .recognitionFailed)
    }

    @Test func captureIsDisabledUnderTests() {
        #expect(SystemSpeechEngine.captureDisabled(environment: ["XCTestConfigurationFilePath": "/x"]))
        #expect(!SystemSpeechEngine.captureDisabled(environment: ["XCTestConfigurationFilePath": "/x", "SWOOP_ALLOW_LIVE_AUDIO": "1"]))
        #expect(SystemSpeechEngine.captureDisabledInProcess)
    }

    /// Proves the real engine refuses to open the microphone in this process.
    /// Both calls return before any AVFoundation or Speech API is touched.
    @MainActor
    @Test func realEngineIsInertUnderTests() async throws {
        try #require(SystemSpeechEngine.captureDisabledInProcess)
        let engine = SystemSpeechEngine()
        #expect(engine.capability(for: .default) == .temporarilyUnavailable(.captureDisabled))
        await #expect(throws: VoiceFailure.unavailable(.temporarilyUnavailable(.captureDisabled))) {
            _ = try await engine.startCapture(configuration: .default) { _ in }
        }
    }
}
