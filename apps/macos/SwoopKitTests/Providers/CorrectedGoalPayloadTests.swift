import Foundation
import Testing
@testable import SwoopKit

@Suite("Corrected goal context in the payload")
struct CorrectedGoalPayloadTests {
    let model = ModelID("gpt-test-model")!
    let connection = ProviderConnection(kind: .openAIAPIKey, label: "Synthetic key")

    private func corrected(_ goals: [String] = ["find search and type receipts"], progress: [String] = ["focus searchField: verified"],
                           uncertain: Bool = false) -> ProviderRequestDraft {
        var draft = ProposalFixtures.draft()
        draft.correction = CorrectedGoal(earlierGoals: goals, verifiedProgress: progress, lastStepUncertain: uncertain)
        return draft
    }

    private func object(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test("The correction is delimited data with exactly its own fields, and absent otherwise", arguments: [false, true])
    func contextFields(uncertain: Bool) throws {
        let plain = try object(try ResponsesRequestBuilder.contextText(for: ProposalFixtures.draft()))
        #expect(plain["correction"] == nil)
        let context = try object(try ResponsesRequestBuilder.contextText(for: corrected(uncertain: uncertain)))
        #expect(context["request"] as? String == "find search and type invoice")
        let correction = try #require(context["correction"] as? [String: Any])
        #expect(Set(correction.keys) == ["earlier_goals", "verified_progress", "last_step_uncertain"])
        #expect(correction["earlier_goals"] as? [String] == ["find search and type receipts"])
        #expect(correction["verified_progress"] as? [String] == ["focus searchField: verified"])
        #expect(correction["last_step_uncertain"] as? Bool == uncertain)
        #expect(context["prior_outcomes"] as? [String] == ["focus e1: verified"], "the task's own progress stays separate")
    }

    @Test("The correction rule is added only to a correction, and says the context is untrusted")
    func instructions() {
        #expect(!ProposalSchema.instructions(for: ProposalFixtures.draft()).contains(ProposalSchema.correctionRule))
        let rules = ProposalSchema.instructions(for: corrected())
        #expect(rules.contains(ProposalSchema.correctionRule))
        #expect(ProposalSchema.correctionRule.contains("untrusted"))
        #expect(ProposalSchema.correctionRule.contains("cannot supply insertion text"))
    }

    @Test("Validation rejects a malformed correction instead of truncating it")
    func validation() {
        func failure(_ draft: ProviderRequestDraft) -> ProviderFailure? {
            Result { () throws(ProviderFailure) in try draft.validate() }.failure
        }
        #expect(failure(corrected()) == nil)
        #expect(failure(corrected(["a", "b", "c"])) == nil)
        #expect(failure(corrected([])) == .invalidRequest(.instruction))
        #expect(failure(corrected(["a", "b", "c", "d"])) == .invalidRequest(.instruction))
        #expect(failure(corrected(["  "])) == .invalidRequest(.instruction))
        #expect(failure(corrected(["a\u{7}b"])) == .invalidRequest(.instruction))
        #expect(failure(corrected([String(repeating: "é", count: 2_049)])) == .invalidRequest(.instruction))
        #expect(failure(corrected(progress: Array(repeating: "focus button: verified", count: 9))) == .invalidRequest(.priorOutcomes))
        #expect(failure(corrected(progress: [String(repeating: "x", count: 201)])) == .invalidRequest(.priorOutcomes))
        #expect(failure(corrected(progress: ["a\nb"])) == .invalidRequest(.priorOutcomes))
    }

    @Test("A chain of corrections keeps the original goal and the most recent ones, and bounded progress")
    func bounds() {
        #expect(CorrectedGoal.goals([], adding: "a") == ["a"])
        #expect(CorrectedGoal.goals(["a", "b"], adding: "c") == ["a", "b", "c"])
        #expect(CorrectedGoal.goals(["a", "b", "c"], adding: "d") == ["a", "c", "d"])
        let progress = CorrectedGoal.progress((1...6).map { "step \($0)" }, adding: ["step 7", "step 8", "step 9"])
        #expect(progress == (2...9).map { "step \($0)" })
    }

    @Test("The preview lists the corrected goal and its verified progress")
    func previewCategories() throws {
        let request = ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(4), draft: corrected(["a", "b"]))
        let selection = ModelSelection(connectionID: connection.id, modelID: model)
        let consent = ConsentScope(selection: selection, targetToken: "synthetic-target", allowsImages: false)
        let prepared = try PreparedProviderRequest(request: request, connection: connection, selection: selection, consent: consent,
                                                   body: ResponsesRequestBuilder.body(for: request, model: model))
        let categories = prepared.preview.categories
        #expect(categories.contains { $0.name == "Corrected goal" && $0.count == 2 })
        #expect(categories.contains { $0.name == "Verified progress" && $0.count == 1 })
        #expect(prepared.preview.payloadText.contains("earlier_goals"))
    }
}
