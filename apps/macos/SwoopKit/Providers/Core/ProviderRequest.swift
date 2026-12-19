import Foundation

/// Monotonically increasing counter. Any cancellation, selection, mode or
/// target change starts a new generation; results of older generations are
/// discarded.
public struct ProviderGeneration: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let value: UInt64
    public init(_ value: UInt64) { self.value = value }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
    public var next: ProviderGeneration { ProviderGeneration(value &+ 1) }
    public var description: String { "g\(value)" }
}

public struct ProviderRequestID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString.lowercased() }
}

/// What a proposal may do with an element. A model can only pick from the
/// kinds the local resolver offered for that element.
public enum ProposalElementAction: String, Codable, Sendable, CaseIterable {
    case highlight, focus, scroll, openMenu, insertUserText, press
    /// Submit the focused field (`AXConfirm`). Offered only for that field.
    case confirmField
}

/// A minimal, approved description of one element. `id` is ephemeral and
/// scoped to a single observation; the local session keeps the mapping to the
/// real element, its identity and its revision.
public struct ProposalElement: Hashable, Sendable {
    public let id: String
    /// Short role name such as `button`, `searchField` or `scrollArea`.
    public let role: String
    public let label: String?
    public let actions: Set<ProposalElementAction>
    /// Window-local points, never an absolute desktop position.
    var windowBounds: CGRect?
    var focused: Bool?

    public init(id: String, role: String, label: String?, actions: Set<ProposalElementAction>) {
        self.id = id
        self.role = role
        self.label = label
        self.actions = actions
    }
}

/// Text the user supplied for insertion. The model sees it so it can choose
/// where it belongs, but a proposal can only name `id`; the executor inserts
/// the locally held literal, never generated text.
public struct UserTextReference: Hashable, Sendable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

/// One image the user approved in a preview.
public struct ApprovedImage: Hashable, Sendable {
    public enum Format: String, Sendable { case png = "image/png", jpeg = "image/jpeg" }

    public let data: Data
    public let format: Format
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(data: Data, format: Format, pixelWidth: Int, pixelHeight: Int) {
        self.data = data
        self.format = format
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// Only the last answered text turn, scoped to one consent grant.
struct PreviousExchange: Hashable, Sendable {
    let request: String
    let response: String
}

/// The goal a mid-task correction replaces, and what was verified while
/// working on it. Scoped to one session, window, selection and consent grant,
/// and to the one corrected task (including Resume). Built locally from the
/// person's own earlier instructions and Accessibility-verified step
/// summaries only: never a model response, an element ID or anything read
/// from a window image. The model treats it as untrusted context: it cannot
/// authorize an action or supply insertion text (only `instruction` can).
struct CorrectedGoal: Hashable, Sendable {
    /// Earlier instructions of this task, oldest first: the original goal,
    /// then any earlier corrections. Never empty.
    let earlierGoals: [String]
    /// Local summaries of steps verified toward those goals, such as
    /// `focus searchField "Search": verified`.
    let verifiedProgress: [String]
    /// An earlier step was dispatched but never verified: it may or may not
    /// have taken effect.
    let lastStepUncertain: Bool

    /// Keeps the original goal and the most recent corrections within
    /// ``ProviderRequestLimits/correctedGoalCount``.
    static func goals(_ earlier: [String], adding goal: String) -> [String] {
        let all = earlier + [goal]
        let limit = ProviderRequestLimits.correctedGoalCount
        guard all.count > limit, let original = all.first else { return all }
        return [original] + all.suffix(limit - 1)
    }

    /// The most recent verified steps within ``ProviderRequestLimits/priorOutcomeCount``.
    static func progress(_ earlier: [String], adding outcomes: [String]) -> [String] {
        Array((earlier + outcomes).suffix(ProviderRequestLimits.priorOutcomeCount))
    }
}

/// Everything a remote request may contain. Built by the session from the
/// final user instruction and approved semantic facts. The coordinator adds
/// the generation, request ID and deadline.
public struct ProviderRequestDraft: Hashable, Sendable {
    public var instruction: String
    var previousExchange: PreviousExchange?
    /// Set only for a request that corrects the goal in progress.
    var correction: CorrectedGoal?
    var mode: CommandMode?
    var partialElements = false
    /// Guide only: a highlight may name an ordered list of 2 to
    /// ``ProposalSchema/maxNumberedTargets`` elements with window bounds
    /// (see ``ProviderProposal/numberedTargets``). Off by default.
    var allowsNumberedHighlights = false
    public var elements: [ProposalElement]
    public var userTexts: [UserTextReference]
    /// Short local summaries of relevant earlier outcomes, such as "focus e2: verified".
    public var priorOutcomes: [String]
    public var image: ApprovedImage?
    /// Opt-in: a proposal may also name an exact span of `instruction` as
    /// `text_ref` `literal:<span>` (see ``ProposalSchema/literalTextPrefix``).
    /// The validator resolves it to a UTF-8 byte range of `instruction`; the
    /// model's copy of the text is never kept. Off by default.
    public var allowsInstructionText: Bool

    public init(instruction: String, elements: [ProposalElement] = [], userTexts: [UserTextReference] = [],
                priorOutcomes: [String] = [], image: ApprovedImage? = nil, allowsInstructionText: Bool = false) {
        self.instruction = instruction
        self.elements = elements
        self.userTexts = userTexts
        self.priorOutcomes = priorOutcomes
        self.image = image
        self.allowsInstructionText = allowsInstructionText
    }
}

/// Limits enforced before anything leaves the device.
public enum ProviderRequestLimits {
    public static let instructionBytes = 4_096
    public static let elementCount = 64
    public static let elementLabelCharacters = 256
    public static let userTextCount = 4
    public static let userTextBytes = 4_096
    public static let priorOutcomeCount = 8
    public static let priorOutcomeCharacters = 200
    /// Earlier goals a correction carries: the original and the most recent corrections.
    public static let correctedGoalCount = 3
    public static let imageBytes = 4 * 1_024 * 1_024
    public static let imageDimension = 4_096
    /// Upper bound of a streamed response, including events that are ignored.
    public static let responseBytes = 1 * 1_024 * 1_024
    /// Upper bound of the structured proposal text itself.
    public static let proposalBytes = 8 * 1_024
    public static let defaultDeadline: Duration = .seconds(10)
}

extension ProviderRequestDraft {
    static let idCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")

    static func isValidID(_ id: String) -> Bool {
        (1...32).contains(id.count) && id.unicodeScalars.allSatisfy { idCharacters.contains($0) }
    }

    static func hasControlCharacters(_ text: String, allowingNewlines: Bool = false) -> Bool {
        text.unicodeScalars.contains { scalar in
            if allowingNewlines, scalar == "\n" { return false }
            return CharacterSet.controlCharacters.contains(scalar)
        }
    }

    /// Whether `label` may be described to a provider exactly as it is: the
    /// element-label rule ``validate()`` enforces. Accessibility labels may
    /// hold characters this rejects (such as the zero-width joiner in many
    /// emoji), so the payload omits such a label instead of altering it.
    static func isDescribableLabel(_ label: String) -> Bool {
        label.count <= ProviderRequestLimits.elementLabelCharacters && !hasControlCharacters(label)
    }

    /// Rejects anything malformed instead of truncating it.
    func validate() throws(ProviderFailure) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, instruction.utf8.count <= ProviderRequestLimits.instructionBytes,
              !Self.hasControlCharacters(instruction) else { throw .invalidRequest(.instruction) }
        if let exchange = previousExchange {
            guard exchange.request.utf8.count <= ProviderRequestLimits.instructionBytes,
                  exchange.response.utf8.count <= 500,
                  !Self.hasControlCharacters(exchange.request),
                  !Self.hasControlCharacters(exchange.response) else { throw .invalidRequest(.instruction) }
        }
        if let correction {
            guard (1...ProviderRequestLimits.correctedGoalCount).contains(correction.earlierGoals.count),
                  correction.earlierGoals.allSatisfy({ goal in
                      !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && goal.utf8.count <= ProviderRequestLimits.instructionBytes && !Self.hasControlCharacters(goal)
                  }) else { throw .invalidRequest(.instruction) }
            guard correction.verifiedProgress.count <= ProviderRequestLimits.priorOutcomeCount,
                  correction.verifiedProgress.allSatisfy({
                      $0.count <= ProviderRequestLimits.priorOutcomeCharacters && !Self.hasControlCharacters($0)
                  }) else { throw .invalidRequest(.priorOutcomes) }
        }
        guard elements.count <= ProviderRequestLimits.elementCount else { throw .invalidRequest(.elements) }
        guard !allowsNumberedHighlights || mode == .guide else { throw .invalidRequest(.payload) }
        var elementIDs = Set<String>()
        for element in elements {
            guard Self.isValidID(element.id), elementIDs.insert(element.id).inserted,
                  (1...32).contains(element.role.count),
                  element.role.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) && $0.isASCII }),
                  element.label.map(Self.isDescribableLabel) ?? true else { throw .invalidRequest(.elements) }
        }
        guard userTexts.count <= ProviderRequestLimits.userTextCount else { throw .invalidRequest(.userText) }
        var textIDs = Set<String>()
        for reference in userTexts {
            guard Self.isValidID(reference.id), textIDs.insert(reference.id).inserted,
                  !reference.text.trimmingCharacters(in: .whitespaces).isEmpty,
                  reference.text.utf8.count <= ProviderRequestLimits.userTextBytes,
                  !Self.hasControlCharacters(reference.text) else { throw .invalidRequest(.userText) }
        }
        guard priorOutcomes.count <= ProviderRequestLimits.priorOutcomeCount,
              priorOutcomes.allSatisfy({ $0.count <= ProviderRequestLimits.priorOutcomeCharacters && !Self.hasControlCharacters($0) })
        else { throw .invalidRequest(.priorOutcomes) }
        if let image {
            guard !image.data.isEmpty, image.data.count <= ProviderRequestLimits.imageBytes,
                  (1...ProviderRequestLimits.imageDimension).contains(image.pixelWidth),
                  (1...ProviderRequestLimits.imageDimension).contains(image.pixelHeight),
                  image.format.matchesSignature(of: image.data) else { throw .invalidRequest(.image) }
        }
    }
}

extension ApprovedImage.Format {
    func matchesSignature(of data: Data) -> Bool {
        switch self {
        case .png: data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        case .jpeg: data.starts(with: [0xFF, 0xD8, 0xFF])
        }
    }
}

/// A validated draft bound to a generation and request ID. The coordinator
/// starts the transfer deadline when the request is submitted, so time spent
/// reviewing a preview does not count against it.
public struct ProviderRequest: Hashable, Sendable {
    public let id: ProviderRequestID
    public let generation: ProviderGeneration
    public let draft: ProviderRequestDraft
}
