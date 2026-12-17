@preconcurrency import AVFoundation

/// Reads short responses aloud with the system's on-device voices.
///
/// Creating it speaks nothing and touches no audio device; the synthesizer
/// is made on the first ``speak(_:completion:)``. Each utterance's completion
/// is called exactly once, when it finishes or is stopped.
@MainActor
public final class SystemSpeechReadback: NSObject, VoiceReadback {
    private var synthesizer: AVSpeechSynthesizer?
    private var pending: (utterance: AVSpeechUtterance, completion: @MainActor () -> Void)?
    private let language: String

    public init(language: String = "en-US") {
        self.language = language
    }

    public func speak(_ text: String, completion: @escaping @MainActor () -> Void) {
        finishPending()
        let synthesizer = self.synthesizer ?? makeSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        pending = (utterance, completion)
        synthesizer.speak(utterance)
    }

    public func stop() {
        synthesizer?.stopSpeaking(at: .immediate)
        finishPending()
    }

    private func makeSynthesizer() -> AVSpeechSynthesizer {
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        self.synthesizer = synthesizer
        return synthesizer
    }

    private func finished(_ utterance: AVSpeechUtterance) {
        guard let pending, pending.utterance === utterance else { return }
        finishPending()
    }

    private func finishPending() {
        guard let pending else { return }
        self.pending = nil
        pending.completion()
    }
}

extension SystemSpeechReadback: AVSpeechSynthesizerDelegate {
    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished(utterance) }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished(utterance) }
    }
}
