import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How one step of a capability test ended. Coarse categories only: no
/// provider text is kept, shown or stored.
public enum ModelVerificationOutcome: String, Hashable, Sendable {
    case passed
    /// The model answered, but the strict local check rejected the answer
    /// (malformed JSON, wrong shape, a tool call or a wrong colour).
    case invalidAnswer
    case refused
    /// The provider rejected the requested output format or input type.
    case formatUnsupported
}

/// The result of one user-initiated model test. `capabilities` is what is
/// now stored for the connection and model.
public struct ModelVerificationReport: Hashable, Sendable {
    public let capabilities: ModelCapabilities
    /// The output mode that was tested.
    public let outputMode: ProposalOutputMode
    public let proposal: ModelVerificationOutcome
    /// `nil` when the image step did not run.
    public let image: ModelVerificationOutcome?
    /// The numbered Guide highlight step; `nil` when it did not run.
    public let numbered: ModelVerificationOutcome?

    public init(capabilities: ModelCapabilities, outputMode: ProposalOutputMode,
                proposal: ModelVerificationOutcome, image: ModelVerificationOutcome?,
                numbered: ModelVerificationOutcome? = nil) {
        self.capabilities = capabilities
        self.outputMode = outputMode
        self.proposal = proposal
        self.image = image
        self.numbered = numbered
    }
}

/// User-initiated capability tests with synthetic content only: fixed text and
/// a generated solid-color image. Never window content, never a user prompt.
enum ModelVerification {
    static let syntheticTarget = "synthetic-check"

    /// A fixed request that a model supporting the strict proposal schema
    /// answers with a valid proposal.
    static func proposalRequest() -> ProviderRequest {
        let draft = ProviderRequestDraft(
            instruction: "Capability check with synthetic data: show me the search field.",
            elements: [
                ProposalElement(id: "e1", role: "searchField", label: "Search", actions: [.highlight, .focus]),
                ProposalElement(id: "e2", role: "button", label: "Filters", actions: [.highlight, .openMenu]),
            ])
        return ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(0), draft: draft)
    }

    /// Built by the production payload builder, in the output mode under test.
    static func proposalBody(model: ModelID,
                             outputMode: ProposalOutputMode = .nativeSchema) throws(ProviderFailure) -> (ProviderRequest, Data) {
        let request = proposalRequest()
        return (request, try ResponsesRequestBuilder.body(for: request, model: model, outputMode: outputMode))
    }

    /// Passes only for a valid proposal, by the shared strict validator,
    /// that points at the synthetic search field: a highlight or focus of
    /// `e1`. A valid but unrelated answer (`done`, `unsupported`, the other
    /// element) does not show that the model follows the request.
    static func checkProposal(_ text: String, request: ProviderRequest) -> Bool {
        guard let proposal = try? ProposalValidator.validate(text, for: request) else { return false }
        switch proposal.action {
        case .highlight(.element("e1")), .focus(elementID: "e1"): return true
        default: return false
        }
    }

    /// A fixed Guide request that allows numbered highlights, so the request
    /// carries the list form of `element_id` exactly as a session would.
    static func numberedRequest() -> ProviderRequest {
        var search = ProposalElement(id: "e1", role: "searchField", label: "Search", actions: [.highlight, .focus])
        search.windowBounds = CGRect(x: 20, y: 20, width: 240, height: 28)
        var filters = ProposalElement(id: "e2", role: "menuButton", label: "Filters", actions: [.highlight, .openMenu])
        filters.windowBounds = CGRect(x: 280, y: 20, width: 90, height: 28)
        var results = ProposalElement(id: "e3", role: "scrollArea", label: "Results", actions: [.highlight, .scroll])
        results.windowBounds = CGRect(x: 20, y: 64, width: 350, height: 300)
        var draft = ProviderRequestDraft(
            instruction: "Capability check with synthetic data: walk me through the search field, then the Filters button.",
            elements: [search, filters, results])
        draft.mode = .guide
        draft.allowsNumberedHighlights = true
        return ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(0), draft: draft)
    }

    static func numberedBody(model: ModelID,
                             outputMode: ProposalOutputMode = .nativeSchema) throws(ProviderFailure) -> (ProviderRequest, Data) {
        let request = numberedRequest()
        return (request, try ResponsesRequestBuilder.body(for: request, model: model, outputMode: outputMode))
    }

    /// Passes only for a valid numbered highlight of exactly the search field,
    /// then the Filters button. A single target, another order or an extra
    /// control does not show that the model uses the list form as asked.
    static func checkNumbered(_ text: String, request: ProviderRequest) -> Bool {
        guard let proposal = try? ProposalValidator.validate(text, for: request) else { return false }
        return proposal.action == .highlight(.element("e1")) && proposal.numberedTargets == ["e2"]
    }

    static var colorFormat: [String: Any] { [
        "type": "json_schema",
        "name": "swoop_image_check",
        "strict": true,
        "schema": [
            "type": "object",
            "additionalProperties": false,
            "required": ["color"],
            "properties": ["color": ["type": "string", "enum": ["red", "green", "blue"]]],
        ] as [String: Any],
    ] }

    /// Asks for the color of a generated solid green image.
    static func imageBody(model: ModelID, outputMode: ProposalOutputMode = .nativeSchema) throws(ProviderFailure) -> Data {
        guard let png = solidPNG(red: 0, green: 0.75, blue: 0) else { throw .invalidRequest(.image) }
        let content: [[String: Any]] = [
            ["type": "input_text", "text": "Capability check: which color fills this synthetic image?"],
            ["type": "input_image", "image_url": "data:image/png;base64,\(png.base64EncodedString())", "detail": "low"],
        ]
        return try ResponsesRequestBuilder.encode(model: model, instructions: "Answer with the dominant color.",
                                                  content: content, format: colorFormat, outputMode: outputMode)
    }

    static func checkImage(_ text: String) -> Bool {
        let data = Data(text.utf8)
        guard data.count <= ProviderRequestLimits.proposalBytes,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (try? ProposalValidator.checkMemberCount(data, expected: 1)) != nil else { return false }
        return object.count == 1 && object["color"] as? String == "green"
    }

    static func solidPNG(red: CGFloat, green: CGFloat, blue: CGFloat, size: Int = 32) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
