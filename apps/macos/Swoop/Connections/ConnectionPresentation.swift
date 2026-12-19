import Foundation
import SwoopKit

/// User-facing text for provider values. Pure functions, so the wording is
/// testable without a window.
enum ConnectionPresentation {
    static let reviewTerms = "You allow remote help for one window at a time. Text review is on by default and can be turned off. Every image needs your approval."

    static func kindTitle(_ kind: ProviderKind) -> String {
        switch kind {
        case .scripted: "Scripted provider"
        case .openAIAPIKey: "OpenAI API key"
        case .chatGPTPlan: "ChatGPT plan"
        }
    }

    static func systemImage(_ kind: ProviderKind) -> String {
        switch kind {
        case .scripted: "testtube.2"
        case .openAIAPIKey: "key"
        case .chatGPTPlan: "person.crop.circle"
        }
    }

    static func billing(_ source: BillingSource) -> String {
        switch source {
        case .none: "No charge · runs on this Mac"
        case .openAIAPI: "Billed to your OpenAI API account"
        case .chatGPTPlan: "Counts toward your ChatGPT plan's usage limits"
        }
    }

    static func shortBilling(_ source: BillingSource) -> String {
        switch source {
        case .none: "Local"
        case .openAIAPI: "API billing"
        case .chatGPTPlan: "ChatGPT plan"
        }
    }

    static func destination(_ endpoint: ServiceEndpoint) -> String {
        switch endpoint {
        case .local: "This Mac only"
        case .openAIV1: endpoint.baseURL?.host() ?? "OpenAI"
        }
    }

    static func providerName(_ kind: ProviderKind) -> String {
        kind == .scripted ? "the scripted provider" : "OpenAI"
    }

    static func capability(_ verification: CapabilityVerification) -> String {
        switch verification {
        case .unverified: "Not tested"
        case .unsupported: "Not supported"
        case .verified(let date): "Verified \(date.formatted(date: .abbreviated, time: .omitted))"
        }
    }

    static func capabilitySymbol(_ verification: CapabilityVerification) -> String {
        switch verification {
        case .unverified: "questionmark.circle"
        case .unsupported: "xmark.circle"
        case .verified: "checkmark.circle.fill"
        }
    }

    /// A model entry in pickers: its name, marked when it has not passed the
    /// structured proposal test or is known not to work for the connection.
    static func modelLabel(_ name: String, _ capabilities: ModelCapabilities) -> String {
        switch capabilities.structuredProposals {
        case .verified: capabilities.outputMode == .nativeSchema ? name : "\(name) · \(outputMode(capabilities.outputMode))"
        case .unsupported: "\(name) · not supported"
        case .unverified: "\(name) · not tested"
        }
    }

    static func apiKeyProblem(_ problem: ProviderAccounts.APIKeyProblem) -> String {
        switch problem {
        case .format(.empty): "Paste an API key."
        case .format(.tooLong): "That is longer than an API key can be."
        case .format(.invalidCharacters): "That does not look like an API key. Keys are at least 20 characters without spaces."
        case .storage: "The key could not be saved in your Keychain. Nothing was stored."
        }
    }

    static func revocation(_ outcome: PlanRevocationOutcome) -> String {
        switch outcome {
        case .confirmed: "ChatGPT confirmed that Swoop's access was revoked."
        case .nothingToRevoke: "There was no active sign-in to revoke."
        // Whether the tokens were deleted is reported separately: it can fail.
        case .unconfirmed: "ChatGPT did not confirm revocation. You can disconnect Swoop in ChatGPT settings."
        }
    }

    static func outputMode(_ mode: ProposalOutputMode) -> String {
        switch mode {
        case .nativeSchema: "Native structured output"
        case .instructedJSON: "JSON by instructions"
        }
    }

    static func outputModeDetail(_ mode: ProposalOutputMode) -> String {
        switch mode {
        case .nativeSchema:
            "Use this when the provider can enforce Swoop’s response format."
        case .instructedJSON:
            "Swoop describes the required JSON in the prompt. Both formats use the same local checks and approval rules."
        }
    }

    /// The outcome of a model test, by category only. No provider text.
    static func verificationSummary(_ report: ModelVerificationReport, testedImage: Bool) -> String {
        let mode = outputMode(report.outputMode)
        var parts: [String] = []
        switch report.proposal {
        case .passed:
            parts.append("Proposals: verified (\(mode)).")
        case .invalidAnswer:
            parts.append("The model answered, but not with a valid proposal (\(mode)). Nothing from it was used.")
        case .refused:
            parts.append("The model declined the test request (\(mode)).")
        case .formatUnsupported:
            parts.append(report.outputMode == .nativeSchema
                         ? "This model or connection does not accept native structured output. You can test JSON by instructions instead."
                         : "This model or connection did not accept the request format.")
        }
        if report.proposal != .passed {
            parts.append(report.capabilities.structuredProposals.isVerified
                         ? "Its verified result (\(outputMode(report.capabilities.outputMode))) is kept."
                         : "It is marked not supported for remote help. Guide keeps working on this Mac.")
        }
        switch report.numbered {
        case .passed?: parts.append("Numbered Guide highlights: verified.")
        case .invalidAnswer?, .refused?, .formatUnsupported?:
            parts.append("Numbered Guide highlights: not verified, so Guide highlights one control at a time.")
        case nil: break
        }
        if testedImage {
            switch report.image {
            case .passed?: parts.append("Images: verified.")
            case .invalidAnswer?: parts.append("Images: the answer was wrong, so images stay off.")
            case .refused?: parts.append("Images: the model declined, so images stay off.")
            case .formatUnsupported?: parts.append("Images: not accepted by this model or connection.")
            case nil: parts.append("The image test was skipped because the proposal test did not pass.")
            }
        }
        return parts.joined(separator: " ")
    }

    /// A test that ended without a result. Account access problems are named
    /// as such: they say nothing about the model.
    static func verificationFailure(_ failure: ProviderFailure) -> String {
        switch failure {
        case .notSignedIn, .authorizationExpired, .authorizationRejected, .permissionDenied, .notEligible,
             .invalidRefreshResponse, .workspaceDenied, .credentialStorage:
            "Account access: \(failure.userMessage) The model was not tested and no result was recorded."
        case .quotaExceeded, .rateLimited:
            "Usage limit: \(failure.userMessage) No result was recorded."
        default:
            "The test could not finish: \(failure.userMessage) No result was recorded."
        }
    }

    /// Requests a capability test sends: one for structured proposals, plus
    /// one each for numbered Guide highlights and image input when asked.
    static func verificationRequestCount(includeImage: Bool, includeNumbered: Bool = false) -> Int {
        1 + (includeImage ? 1 : 0) + (includeNumbered ? 1 : 0)
    }

    /// The numbered highlight test's detail. Skipping it keeps the result
    /// stored for the chosen format, so a verified one stays verified.
    static func numberedTestDetail(alreadyVerified: Bool) -> String {
        alreadyVerified
            ? "Already verified. Testing again uses one more request."
            : "Lets Guide number several controls in one answer. Until this test passes, Guide highlights one control at a time."
    }

    static func spendingTerms(for kind: ProviderKind) -> String {
        switch kind {
        case .scripted:
            "Runs on this Mac. Nothing is sent and nothing is charged."
        case .openAIAPIKey:
            "Each test request is billed to your OpenAI API account at the model's standard rate. Swoop does not know your prices; check OpenAI's pricing and your usage page. Swoop never uses another connection to pay for it."
        case .chatGPTPlan:
            "Test requests count toward your ChatGPT plan's usage limits. If a limit is reached, the test stops; Swoop never switches to an API key or another connection."
        }
    }

    static func sendTerms(for billing: BillingSource) -> String {
        switch billing {
        case .none: "Stays on this Mac. No charge."
        case .openAIAPI: "One request, billed to your OpenAI API account. Swoop will not retry automatically."
        case .chatGPTPlan: "One request, counted toward your ChatGPT plan's usage limits. Swoop will not retry automatically."
        }
    }

    static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}
