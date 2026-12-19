import Foundation

public enum ProposalScrollDirection: String, Hashable, Sendable {
    case up, down
}

/// A rectangle in the supplied image, normalized to 0...1 on both axes with
/// the origin at the top left.
public struct NormalizedImageRect: Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init?(x: Double, y: Double, width: Double, height: Double) {
        let tolerance = 1e-9
        guard [x, y, width, height].allSatisfy(\.isFinite),
              x >= 0, y >= 0, width > 0, height > 0,
              x + width <= 1 + tolerance, y + height <= 1 + tolerance else { return nil }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum ProposalHighlightTarget: Hashable, Sendable {
    case element(String)
    case imageRegion(NormalizedImageRect)
}

/// One validated proposal. It is a suggestion only: the session's policy
/// evaluator decides whether anything happens, and it never contains text to
/// type or a command to run.
public struct ProviderProposal: Hashable, Sendable {
    public enum Action: Hashable, Sendable {
        case highlight(ProposalHighlightTarget)
        case focus(elementID: String)
        case scroll(elementID: String?, direction: ProposalScrollDirection)
        case openMenu(elementID: String)
        /// Press one labeled button the request offered `press` for. Always
        /// asks the person first; its effect is never verified.
        case press(elementID: String)
        /// Names a ``UserTextReference`` the user supplied; never literal text.
        case insertUserText(elementID: String, textReference: String)
        /// Names an exact span of the user's own instruction, as the UTF-8
        /// byte range of ``ProviderRequestDraft/instruction`` it occupies.
        /// Only produced when the draft opted in with
        /// ``ProviderRequestDraft/allowsInstructionText``; never literal text.
        case insertInstructionText(elementID: String, utf8Range: Range<Int>)
        /// Submits the focused field the element names, once, after the
        /// person approves the exact contents. Never key input.
        case confirmField(elementID: String)
        case clarify(question: String)
        case done
        case unsupported
    }

    public let requestID: ProviderRequestID
    public let generation: ProviderGeneration
    public let action: Action
    /// Guide only: the elements numbered 2, 3, … after the highlighted one,
    /// in order. Each is a distinct supplied element offering `highlight`
    /// with window bounds. Display only: never planned, approved or performed.
    public internal(set) var numberedTargets: [String] = []
    /// Short explanation shown to the user. Untrusted model output: display only.
    public let explanation: String

    public init(requestID: ProviderRequestID, generation: ProviderGeneration, action: Action, explanation: String) {
        self.requestID = requestID
        self.generation = generation
        self.action = action
        self.explanation = explanation
    }
}
