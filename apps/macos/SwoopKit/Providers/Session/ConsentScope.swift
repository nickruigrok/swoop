import Foundation

/// What the user agreed to before the first transfer: one connection and model,
/// one target and whether images may be sent. Consent ends with the session
/// and is cleared by any change to these.
///
/// Every grant is distinct, even with the same fields: a payload prepared or
/// approved under an earlier grant is never sent under a later one.
public struct ConsentScope: Hashable, Sendable {
    /// Identifies this grant. Two grants with equal fields are still different.
    let grant: UUID
    public let connectionID: ConnectionID
    public let modelID: ModelID
    /// Opaque identifier of the session's target, chosen by the session. A new
    /// target needs new consent.
    public let targetToken: String
    /// Separate opt-in. Each image still needs its own preview approval.
    public let allowsImages: Bool

    public init(selection: ModelSelection, targetToken: String, allowsImages: Bool) {
        grant = UUID()
        connectionID = selection.connectionID
        modelID = selection.modelID
        self.targetToken = targetToken
        self.allowsImages = allowsImages
    }

    func covers(_ selection: ModelSelection, targetToken: String) -> Bool {
        connectionID == selection.connectionID && modelID == selection.modelID && self.targetToken == targetToken
    }

    /// Same connection, model, target and image opt-in, ignoring the grant.
    func hasSameTerms(as other: ConsentScope) -> Bool {
        connectionID == other.connectionID && modelID == other.modelID && targetToken == other.targetToken
            && allowsImages == other.allowsImages
    }
}

/// Durations measured for one submission, in nanoseconds of the coordinator's
/// monotonic clock, and byte counts. Counters only; no content.
///
/// Each value is measured, never estimated. A value is `nil` when its event
/// did not happen (no proposal) or the transport cannot observe it (the
/// scripted provider, a custom transport, an upload progress report URLSession
/// did not deliver). "Transfer start" is when the coordinator starts the
/// transfer, after every admission check; it includes credential lookup.
public struct ProviderTiming: Hashable, Sendable {
    /// From ``ProviderCoordinator/prepare(_:targetToken:)`` start to a built payload.
    public var preparation: UInt64?
    /// From transfer start to the completed response (or failure).
    public var response: UInt64?
    /// Validation of the completed output.
    public var validation: UInt64?
    /// Size of the prepared payload.
    public var bodyBytes: Int?
    /// From the transport handing the request to URLSession to URLSession
    /// reporting the last body byte written. Includes connection setup and
    /// TLS; written to the connection, not acknowledged by the server.
    public var upload: UInt64?
    /// From the transport handing the request to URLSession to the response
    /// status and headers being available. Measured from the same point as
    /// `upload`, so `firstResponse - upload` is the wait after the upload.
    public var firstResponse: UInt64?
    /// Request body bytes URLSession reported as written. Independent of
    /// `bodyBytes`; excludes headers and TLS overhead.
    public var sentBodyBytes: Int?
    /// From transfer start to a validated proposal. `nil` unless this
    /// submission returned a proposal.
    public var validatedProposal: UInt64?
    /// From the call to ``ProviderCoordinator/submit(_:approval:)`` to the
    /// returned result, for every outcome.
    public var total: UInt64?

    public init(preparation: UInt64? = nil, response: UInt64? = nil, validation: UInt64? = nil, bodyBytes: Int? = nil,
                upload: UInt64? = nil, firstResponse: UInt64? = nil, sentBodyBytes: Int? = nil,
                validatedProposal: UInt64? = nil, total: UInt64? = nil) {
        self.preparation = preparation
        self.response = response
        self.validation = validation
        self.bodyBytes = bodyBytes
        self.upload = upload
        self.firstResponse = firstResponse
        self.sentBodyBytes = sentBodyBytes
        self.validatedProposal = validatedProposal
        self.total = total
    }

    /// Takes the transport-reported values from `marks`. Marks out of order are dropped.
    mutating func apply(_ marks: ProviderTransferMarks) {
        if let started = marks.requestStarted {
            if let sent = marks.bodySent, sent >= started { upload = sent - started }
            if let responded = marks.responseStarted, responded >= started { firstResponse = responded - started }
        }
        sentBodyBytes = marks.sentBodyBytes.flatMap { Int(exactly: $0) }
    }
}

public struct ProviderSubmissionResult: Sendable {
    public let requestID: ProviderRequestID
    public let generation: ProviderGeneration
    public let result: Result<ProviderProposal, ProviderFailure>
    public let timing: ProviderTiming
    /// Token counts the provider reported for this transfer, if it reported
    /// any before the result was returned. Also present for failed or
    /// discarded answers. Not billed tokens or a price; kept apart from byte counts.
    public let usage: ProviderTokenUsage?

    public init(requestID: ProviderRequestID, generation: ProviderGeneration,
                result: Result<ProviderProposal, ProviderFailure>, timing: ProviderTiming,
                usage: ProviderTokenUsage? = nil) {
        self.requestID = requestID
        self.generation = generation
        self.result = result
        self.timing = timing
        self.usage = usage
    }
}
