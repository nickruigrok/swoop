@preconcurrency import AVFoundation
import os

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
    // Delegate callbacks can arrive off the main actor. Pair object identity with a
    // generation so a delayed callback cannot finish a replacement at a reused address.
    private nonisolated let generation = OSAllocatedUnfairLock(initialState: UInt64(0))

    public init(language: String = "en-US") {
        self.language = language
    }

    public func speak(_ text: String, completion: @escaping @MainActor () -> Void) {
        finishPending()
        let synthesizer = self.synthesizer ?? makeSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        generation.withLock { $0 &+= 1 }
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

    private nonisolated func finished(_ utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let token = generation.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self, let pending = self.pending, ObjectIdentifier(pending.utterance) == id,
                  self.generation.withLock({ $0 == token }) else { return }
            self.finishPending()
        }
    }

    private func finishPending() {
        guard let pending else { return }
        self.pending = nil
        pending.completion()
    }
}

extension SystemSpeechReadback: AVSpeechSynthesizerDelegate {
    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished(utterance)
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished(utterance)
    }
}
