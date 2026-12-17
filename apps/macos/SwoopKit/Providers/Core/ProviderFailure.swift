import Foundation

/// Every way a provider request can end without a proposal. Cases carry no
/// free text from the provider, prompts or credentials, so a failure is safe
/// to show and to count in diagnostics.
public enum ProviderFailure: Error, Hashable, Sendable {
    // Local, before or around the request.
    case cancelled
    /// A newer generation exists; this request's result was discarded.
    case superseded
    case timedOut
    case consentRequired
    case blockedForPrivacy
    case imageNotApproved
    case requestInFlight
    case invalidRequest(InvalidRequestField)
    case noSelection

    // Credentials and eligibility.
    case notSignedIn
    /// The sign-in can no longer be refreshed; the user must sign in again.
    case authorizationExpired
    /// The service did not accept the credential or identity (HTTP 401).
    case authorizationRejected
    case invalidRefreshResponse
    case permissionDenied
    /// The account is signed in but not eligible for this billing path, or
    /// plan usage was not granted.
    case notEligible
    /// The ChatGPT workspace chosen at sign-in does not allow this app (its
    /// admin restricts external apps). Reported only from a validated sign-in
    /// callback; the provider's own text is never kept.
    case workspaceDenied
    /// The keychain could not store, read or delete a credential. The
    /// connection is disabled until the stored state is consistent again.
    case credentialStorage
    case quotaExceeded
    case rateLimited

    // Capability and response.
    case unsupportedCapability(ProviderCapability)
    case invalidResponse(InvalidResponseReason)
    case refusal

    // Transport.
    case serviceUnavailable
    case network(offline: Bool)

    public enum InvalidRequestField: String, Hashable, Sendable {
        case instruction, elements, userText, priorOutcomes, image, payload
    }

    public enum InvalidResponseReason: String, Hashable, Sendable {
        case malformedJSON, unexpectedShape, unknownField, missingField, invalidValue
        case unknownElement, unknownTextReference, actionNotOffered, regionWithoutImage
        case tooLarge, incomplete, toolCall, multipleOutputs, streamEndedEarly, httpStatus
    }
}

/// A feature a model may or may not support.
public enum ProviderCapability: String, Hashable, Sendable {
    case structuredProposals, imageInput, model, other
}

extension ProviderFailure {
    /// A concise explanation for the user. Local commands keep working in every case.
    public var userMessage: String {
        switch self {
        case .cancelled: "Cancelled."
        case .superseded: "The request was replaced by a newer one and its result was discarded."
        case .timedOut: "The provider did not answer in time. Nothing was done."
        case .blockedForPrivacy: "Swoop kept this request on your Mac for privacy."
        case .consentRequired: "Remote help needs your permission for this window, connection and model."
        case .imageNotApproved: "The image was not approved for sending."
        case .requestInFlight: "Another remote request is still running."
        case .invalidRequest: "The request could not be prepared. Nothing was sent."
        case .noSelection: "Choose a connection and model first."
        case .notSignedIn: "This connection has no stored credential. Sign in or add a key."
        case .authorizationExpired: "The sign-in expired. Sign in again to continue."
        case .invalidRefreshResponse: "ChatGPT returned an invalid response while refreshing account access."
        case .authorizationRejected: "The provider did not accept this credential."
        case .permissionDenied: "The provider refused access for this account or region."
        case .notEligible: "This account is not eligible for this billing option. Choose another connection explicitly."
        case .workspaceDenied: "ChatGPT denied access to this workspace. Nothing was stored. Add a new ChatGPT connection using an account in the right workspace, or ask its admin to check External access."
        case .credentialStorage: "Swoop could not update this connection's credentials in the keychain. The connection is disabled until that succeeds."
        case .quotaExceeded: "The usage limit for this connection was reached. Swoop will not switch billing automatically."
        case .rateLimited: "The provider is limiting requests. Try again later."
        case .unsupportedCapability(let capability):
            switch capability {
            case .imageInput: "This model is not verified for images. The request stays text-only or local."
            case .structuredProposals: "This model is not verified for structured proposals. Run the model test first."
            case .model: "This model is not available for this connection."
            case .other: "The provider does not support part of this request."
            }
        case .invalidResponse: "The provider's answer was not a valid proposal. Nothing was done."
        case .refusal: "The provider declined this request."
        case .serviceUnavailable: "The provider is temporarily unavailable."
        case .network(let offline): offline ? "You appear to be offline." : "The network request failed."
        }
    }
}
