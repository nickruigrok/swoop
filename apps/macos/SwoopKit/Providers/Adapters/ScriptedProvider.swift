import Foundation

/// Deterministic local provider. It can delay, fail, refuse, repeat, return
/// malformed output and deliver an answer after cancellation, so the policy
/// around remote help can be tested offline with the same validator as real
/// adapters. It never contacts the network.
///
/// ``offlineDemo(clock:)`` creates the variant for offline demonstrations in
/// Debug builds: it answers from each request alone and keeps nothing.
public final class ScriptedProvider: ProviderAdapter {
    public enum Step: Sendable {
        /// Answers with `text` (valid or deliberately malformed) after `delay`.
        case respond(String, after: Duration = .zero)
        case fail(ProviderFailure, after: Duration = .zero)
        /// Answers after `delay` even if the request was cancelled meanwhile,
        /// like a response already in flight when the user cancelled.
        case respondIgnoringCancellation(String, after: Duration)
        /// Never answers; ends only through cancellation or a deadline.
        case hang
    }

    private actor Script {
        var steps: [Step]
        let repeatsLastStep: Bool
        var bodies: [Data] = []

        init(steps: [Step], repeatsLastStep: Bool) {
            self.steps = steps
            self.repeatsLastStep = repeatsLastStep
        }

        func next(recording body: Data) -> Step? {
            bodies.append(body)
            guard !steps.isEmpty else { return nil }
            return steps.count == 1 && repeatsLastStep ? steps[0] : steps.removeFirst()
        }
    }

    /// Where answers come from: an ordered script that records every body
    /// (tests), or the stateless offline demonstration that records nothing.
    private enum Source: Sendable {
        case script(Script)
        case offlineDemo
    }

    private let source: Source
    private let clock: any ProviderClock
    private let models: [ModelInfo]

    /// - Parameters:
    ///   - steps: Answers in order. With `repeatsLastStep`, the last one repeats forever.
    ///   - models: The catalog this provider reports.
    public init(steps: [Step], repeatsLastStep: Bool = false, models: [ModelInfo] = ScriptedProvider.defaultModels,
                clock: any ProviderClock = SystemProviderClock()) {
        source = .script(Script(steps: steps, repeatsLastStep: repeatsLastStep))
        self.clock = clock
        self.models = models
    }

    private init(source: Source, models: [ModelInfo], clock: any ProviderClock) {
        self.source = source
        self.clock = clock
        self.models = models
    }

    /// The local provider for offline demonstrations (Debug builds only; the
    /// app composes no scripted adapter in Release). It answers the synthetic
    /// capability checks, any number of times and in any order, and every
    /// other proposal request with the same harmless `unsupported` proposal,
    /// which suggests no action. Each answer depends only on the request in
    /// hand: no body is stored, logged or sent anywhere, and no credential is
    /// involved.
    public static func offlineDemo(clock: any ProviderClock = SystemProviderClock()) -> ScriptedProvider {
        ScriptedProvider(source: .offlineDemo, models: defaultModels, clock: clock)
    }

    public static let defaultModels = [ModelInfo(id: ModelID("scripted-proposals")!, displayName: "Scripted proposals")]

    /// Every body this provider received, in order. Always empty for
    /// ``offlineDemo(clock:)``, which keeps no request.
    public var receivedBodies: [Data] {
        get async {
            switch source {
            case .script(let script): await script.bodies
            case .offlineDemo: []
            }
        }
    }

    public func complete(body: Data) async throws(ProviderFailure) -> String {
        let step: Step
        switch source {
        case .script(let script):
            guard let next = await script.next(recording: body) else { throw .serviceUnavailable }
            step = next
        case .offlineDemo:
            step = OfflineDemo.step(answering: body)
        }
        switch step {
        case .respond(let text, let delay):
            try await wait(delay)
            return text
        case .fail(let failure, let delay):
            try await wait(delay)
            throw failure
        case .respondIgnoringCancellation(let text, let delay):
            let clock = clock
            let deadline = clock.deadline(after: delay)
            // An unstructured task does not inherit cancellation.
            await Task { try? await clock.sleep(until: deadline) }.value
            return text
        case .hang:
            try await sleep(until: .max)
            throw .cancelled
        }
    }

    public func listModels() async throws(ProviderFailure) -> [ModelInfo] { models }

    private func wait(_ delay: Duration) async throws(ProviderFailure) {
        if delay > .zero { try await sleep(until: clock.deadline(after: delay)) }
        try Task.checkCancellation(or: .cancelled)
    }

    private func sleep(until deadline: UInt64) async throws(ProviderFailure) {
        do {
            try await clock.sleep(until: deadline)
        } catch {
            throw .cancelled
        }
    }
}

/// Answers for ``ScriptedProvider/offlineDemo(clock:)``. Pure functions of the
/// request: the body is parsed only to pick an answer and is not kept.
enum OfflineDemo {
    static let message = "Offline demo: the scripted provider runs on this Mac and suggests no action. Connect a model for real help."

    /// The valid, harmless answer to every ordinary proposal request: it
    /// names no element, region or text, so there is nothing to perform.
    static let unsupportedProposal = proposal(kind: "unsupported", elementID: nil, message: message)

    /// The answer to the synthetic proposal check: a highlight, which only
    /// draws, of the check's own synthetic search field.
    static let checkProposal = proposal(kind: "highlight", elementID: "e1", message: "Offline demo: the search field.")

    /// The answer to the synthetic numbered highlight check: the check's own
    /// search field, then its Filters button. It only draws.
    static let numberedCheckProposal = proposal(kind: "highlight", elementID: ["e1", "e2"],
                                                message: "Offline demo: 1 is the search field, 2 is Filters.")

    /// The colour of the generated image in the synthetic image check.
    static let checkColor = #"{"color":"green"}"#

    private static let imageCheckFormat = ModelVerification.colorFormat["name"] as? String

    /// The user content of the synthetic proposal check, which does not
    /// depend on the request ID or model.
    private static let checkContext = try? ResponsesRequestBuilder.contextText(
        for: ModelVerification.proposalRequest().draft)
    private static let numberedCheckContext = try? ResponsesRequestBuilder.contextText(
        for: ModelVerification.numberedRequest().draft)

    static func step(answering body: Data) -> ScriptedProvider.Step {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let text = object["text"] as? [String: Any], let format = text["format"] as? [String: Any],
              let name = format["name"] as? String else {
            return .fail(.invalidRequest(.payload))
        }
        if name == imageCheckFormat { return .respond(checkColor) }
        guard name == ProposalSchema.name else { return .fail(.invalidRequest(.payload)) }
        guard let context = firstInputText(object) else { return .respond(unsupportedProposal) }
        if context == checkContext { return .respond(checkProposal) }
        if context == numberedCheckContext { return .respond(numberedCheckProposal) }
        return .respond(unsupportedProposal)
    }

    private static func firstInputText(_ object: [String: Any]) -> String? {
        guard let input = object["input"] as? [[String: Any]], let content = input.first?["content"] as? [[String: Any]],
              let first = content.first, first["type"] as? String == "input_text" else { return nil }
        return first["text"] as? String
    }

    private static func proposal(kind: String, elementID: Any?, message: String) -> String {
        let object: [String: Any] = [
            "kind": kind, "element_id": elementID ?? NSNull(), "direction": NSNull(),
            "region": NSNull(), "text_ref": NSNull(), "message": message,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
