import CoreGraphics
import Foundation
import Testing
@testable import SwoopKit

@Suite("Visual guidance acquisition")
struct VisualGuidanceAcquirerTests {
    private func acquire(_ source: ScriptedVisualSource, _ request: VisualAcquisitionRequest = VisualFixture.request(),
                         limits: VisualGuidanceLimits = VisualGuidanceLimits(),
                         revalidate: VisualSemanticRevalidation = { VisualFixture.fresh() },
                         isCurrent: @escaping @Sendable () -> Bool = { true }) async -> Result<PreparedVisualImage, VisualGuidanceFailure> {
        let acquirer = VisualGuidanceAcquirer(source: source, limits: limits, ownProcessID: VisualFixture.ownPID, now: { 0 })
        do throws(VisualGuidanceFailure) {
            return .success(try await acquirer.acquire(request, revalidate: revalidate, isCurrent: isCurrent))
        } catch {
            return .failure(error)
        }
    }

    @Test("An overview is one capture of the window, prepared as bytes the provider payload embeds unchanged")
    func overviewPayload() async throws {
        let source = ScriptedVisualSource()
        let revalidation = ScriptedRevalidation(source: source)
        let prepared = try await acquire(source, revalidate: revalidation.closure).get()

        #expect(source.captureCount == 1)
        #expect(revalidation.calls == [1], "one fresh Accessibility read, after the screenshot")
        #expect(source.state.withLockUnchecked { $0.captures } == [1_600])
        #expect(prepared.image.format == .jpeg)
        #expect(prepared.image.pixelWidth == 1_600 && prepared.image.pixelHeight == 1_000)
        #expect(prepared.digest == PreparedProviderRequest.digest(of: prepared.image.data))
        #expect(prepared.residualRisks == [.pixelsNotProvenSafe])
        #expect(prepared.metrics.encodedBytes == prepared.image.data.count && prepared.metrics.encodeAttempts == 1)
        #expect(prepared.metrics.sourcePixelWidth == 1_600)
        let preview = try #require(prepared.previewImage(), "the preview decodes the exact outgoing bytes")
        #expect(preview.width == prepared.image.pixelWidth && preview.height == prepared.image.pixelHeight)

        // The draft accepts the image and the Responses body carries exactly these bytes.
        let draft = ProposalFixtures.draft(image: prepared.image)
        try draft.validate()
        let request = ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(1), draft: draft)
        let body = try ResponsesRequestBuilder.body(for: request, model: try #require(ModelID("gpt-test")))
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let input = try #require(object["input"] as? [[String: Any]])
        let content = try #require(input.first?["content"] as? [[String: Any]])
        let url = try #require(content.first { $0["type"] as? String == "input_image" }?["image_url"] as? String)
        #expect(url.hasPrefix("data:image/jpeg;base64,"))
        #expect(Data(base64Encoded: String(url.dropFirst("data:image/jpeg;base64,".count))) == prepared.image.data)

        // The provider preview names the same digest.
        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Test")
        let selection = ModelSelection(connectionID: connection.id, modelID: try #require(ModelID("gpt-test")))
        let requestPreview = try RequestPreview(body: body, digest: PreparedProviderRequest.digest(of: body), connection: connection,
                                                selection: selection, url: connection.endpoint.responsesURL, draft: draft)
        #expect(requestPreview.imageByteCount == prepared.image.data.count)
        #expect(requestPreview.payloadText.contains("sha256 \(prepared.digest.prefix(12))"))
    }

    @Test("A detail region is a sharper PNG crop whose model regions map back to window and global points")
    func detailTransform() async throws {
        let source = ScriptedVisualSource()
        let region = CGRect(x: 450, y: 50, width: 100, height: 40)
        let prepared = try await acquire(source, VisualFixture.request(purpose: .detail, region: region)).get()

        #expect(source.state.withLockUnchecked { $0.captures } == [2_560])
        #expect(prepared.image.format == .png)
        #expect(prepared.transform.crop == CGRect(x: 420, y: 10, width: 160, height: 120))
        #expect(prepared.image.pixelWidth == 320 && prepared.image.pixelHeight == 240, "2x source, not upscaled")
        let preview = try #require(prepared.previewImage())
        #expect(SyntheticImages.pixel(preview, x: 160, y: 120) == SyntheticImages.green, "top-right quadrant of the window")

        // A validated model proposal for this image maps through the exact transform.
        let request = ProviderRequest(id: ProviderRequestID(), generation: ProviderGeneration(2), draft: ProposalFixtures.draft(image: prepared.image))
        let proposal = try ProposalValidator.validate(
            ProposalFixtures.json(kind: "highlight", region: ["x": 0.25, "y": 0.5, "width": 0.5, "height": 0.25]), for: request)
        guard case .highlight(.imageRegion(let normalized)) = proposal.action else {
            Issue.record("expected an image region")
            return
        }
        let target = VisualFixture.target()
        let transform = prepared.transform
        #expect(try transform.windowRect(for: normalized, imageDigest: prepared.digest, target: target) == CGRect(x: 460, y: 70, width: 80, height: 30))
        #expect(try transform.globalRect(for: normalized, imageDigest: prepared.digest, target: target) == CGRect(x: -740, y: 150, width: 80, height: 30),
                "negative display origin")
        let back = try #require(transform.normalizedRect(forWindowRect: CGRect(x: 460, y: 70, width: 80, height: 30)))
        #expect(abs(back.x - 0.25) < 1e-9 && abs(back.width - 0.5) < 1e-9)
        #expect(transform.normalizedRect(forWindowRect: CGRect(x: 0, y: 300, width: 10, height: 10)) == nil)

        // Any change of geometry, revision, session or image makes the transform map nothing.
        #expect(throws: VisualGuidanceFailure.geometryChanged) {
            try transform.windowRect(for: normalized, imageDigest: prepared.digest, target: VisualFixture.target(revision: 4))
        }
        #expect(throws: VisualGuidanceFailure.geometryChanged) {
            try transform.windowRect(for: normalized, imageDigest: prepared.digest, target: VisualFixture.target(frame: VisualFixture.frame.offsetBy(dx: 10, dy: 0)))
        }
        var otherProcess = target
        otherProcess.processID += 1
        #expect(throws: VisualGuidanceFailure.geometryChanged, "window number reused by another process") {
            try transform.windowRect(for: normalized, imageDigest: prepared.digest, target: otherProcess)
        }
        #expect(!transform.isCurrent(for: otherProcess))
        #expect(transform.processID == VisualFixture.pid)
        var otherSession = target
        otherSession.sessionID += 1
        #expect(throws: VisualGuidanceFailure.geometryChanged) { try transform.windowRect(for: normalized, imageDigest: prepared.digest, target: otherSession) }
        #expect(throws: VisualGuidanceFailure.geometryChanged) { try transform.windowRect(for: normalized, imageDigest: "other", target: target) }
    }

    @Test("Letterboxed frames with a content rectangle map through it; frames without one are disclosed")
    func contentRectangle() async throws {
        let letterboxed = ScriptedVisualSource()
        letterboxed.state.withLockUnchecked {
            $0.result = .success(CapturedWindowImage(image: SyntheticImages.quadrants(width: 1600, height: 1040, border: (0, 20)),
                                                     configuredWidth: 1600, configuredHeight: 1040, status: .complete,
                                                     contentRect: PixelRect(x: 0, y: 20, width: 1600, height: 1000)))
        }
        let boxed = try await acquire(letterboxed, VisualFixture.request(purpose: .detail, region: CGRect(x: 0, y: 0, width: 100, height: 100))).get()
        let preview = try #require(boxed.previewImage())
        #expect(SyntheticImages.pixel(preview, x: 0, y: 0) == SyntheticImages.red, "the black letterbox is not in the crop")
        #expect(!boxed.residualRisks.contains(.geometryFromConfiguration))

        let bare = ScriptedVisualSource()
        bare.state.withLockUnchecked {
            $0.result = .success(CapturedWindowImage(image: SyntheticImages.quadrants(width: 1600, height: 1000), configuredWidth: 1600,
                                                     configuredHeight: 1000, status: nil, contentRect: nil))
        }
        let derived = try await acquire(bare).get()
        #expect(derived.residualRisks.contains(.geometryFromConfiguration))
    }

    @Test("Consent, capability, exclusions and secure content refuse before anything is captured")
    func refusalsBeforeCapture() async {
        let secureField = VisualFixture.element(id: 4, bounds: CGRect(x: 20, y: 20, width: 200, height: 24), secure: true)
        let unreadableSecure = VisualFixture.element(id: 5, bounds: .zero, secure: true, visible: false)
        let cases: [(String, VisualAcquisitionRequest, (inout ScriptedVisualSource.State) -> Void, VisualGuidanceFailure)] = [
            ("images not allowed", VisualFixture.request(imagesAllowed: false), { _ in }, .imagesNotAllowed),
            ("capture denied", VisualFixture.request(capability: .denied), { _ in }, .captureUnavailable(.denied)),
            ("no Screen Recording", VisualFixture.request(capability: .permissionRequired), { _ in }, .captureUnavailable(.permissionRequired)),
            ("Swoop itself", VisualFixture.request(target: VisualTarget(sessionID: 11, targetID: 5, windowNumber: 9001, processID: VisualFixture.ownPID,
                                                                       frame: VisualFixture.frame, geometryRevision: 3)), { _ in }, .ownProcess),
            ("password manager", VisualFixture.request(), { $0.identities = [VisualFixture.identity(bundle: "com.bitwarden.desktop")] }, .excludedApplication),
            ("unknown app", VisualFixture.request(), { $0.identities = [VisualFixture.identity(bundle: nil)] }, .unidentifiedApplication),
            ("window gone", VisualFixture.request(), { $0.identities = [nil] }, .targetGone),
            ("window reused by another app", VisualFixture.request(), { $0.identities = [VisualFixture.identity(pid: 900)] }, .targetChanged),
            ("moved before capture", VisualFixture.request(), { $0.identities = [VisualFixture.identity(frame: VisualFixture.frame.offsetBy(dx: 0, dy: 40))] },
             .geometryChanged),
            ("secure input", VisualFixture.request(), { $0.secureInput = true }, .secureInputActive),
            ("secure field visible", VisualFixture.request(semantics: VisualFixture.snapshot(elements: [secureField])), { _ in }, .secureContentVisible),
            ("no semantics", VisualFixture.request(semantics: .unavailable), { _ in }, .semanticsUnavailable),
            ("stale semantics", VisualFixture.request(semantics: VisualFixture.snapshot(revision: 2)), { _ in }, .semanticsStale),
            ("secure field of unknown bounds, not visible", VisualFixture.request(semantics: VisualFixture.snapshot(elements: [unreadableSecure])),
             { _ in }, .secureContentVisible),
            ("incomplete semantics", VisualFixture.request(semantics: VisualFixture.snapshot(incompleteness: .unreadableSubtree)), { _ in },
             .semanticsIncomplete),
            ("unreadable focus", VisualFixture.request(semantics: VisualFixture.snapshot(focus: .unknown)), { _ in }, .semanticsIncomplete),
            ("semantics of another window", VisualFixture.request(semantics: VisualFixture.snapshot(scope: VisualFixture.scope(windowNumber: 77))),
             { _ in }, .semanticsStale),
            ("semantics of another process", VisualFixture.request(semantics: VisualFixture.snapshot(scope: VisualFixture.scope(pid: 701))),
             { _ in }, .semanticsStale),
            ("semantics of another scope", VisualFixture.request(semantics: VisualFixture.snapshot(scopeID: 4)), { _ in }, .semanticsStale),
            ("semantics of another generation", VisualFixture.request(generation: 2), { _ in }, .semanticsStale),
            ("semantics of an older frame", VisualFixture.request(semantics: VisualFixture.snapshot(scope: VisualFixture.scope(
                frame: VisualFixture.frame.offsetBy(dx: 40, dy: 0)))), { _ in }, .semanticsStale),
            ("region outside", VisualFixture.request(region: CGRect(x: 900, y: 0, width: 10, height: 10)), { _ in }, .invalidRegion),
            ("empty target frame", VisualFixture.request(target: VisualFixture.target(frame: .zero),
                                                         semantics: VisualFixture.snapshot(scope: VisualFixture.scope(frame: .zero))),
             { $0.identities = [VisualFixture.identity(frame: .zero)] }, .ineligibleWindow),
            ("non-finite target frame", VisualFixture.request(target: VisualFixture.target(frame: CGRect(x: CGFloat.nan, y: 0, width: 800, height: 500))),
             { _ in }, .ineligibleWindow),
        ]
        for (name, request, setup, expected) in cases {
            let source = ScriptedVisualSource()
            source.state.withLockUnchecked { setup(&$0) }
            let revalidation = ScriptedRevalidation(source: source)
            let result = await acquire(source, request, revalidate: revalidation.closure)
            #expect(result.failure == expected, "\(name)")
            #expect(source.captureCalls == 0 && source.captureCount == 0, "\(name): nothing enumerated or captured")
            #expect(revalidation.calls.isEmpty, "\(name)")
        }
    }

    @Test("A secure field outside a detail crop does not block it")
    func secureFieldElsewhere() async throws {
        let secureField = VisualFixture.element(id: 4, bounds: CGRect(x: 20, y: 400, width: 200, height: 24), secure: true)
        let request = VisualFixture.request(purpose: .detail, region: CGRect(x: 450, y: 50, width: 100, height: 40),
                                            semantics: VisualFixture.snapshot(elements: [secureField]))
        _ = try await acquire(ScriptedVisualSource(), request).get()
        #expect(await acquire(ScriptedVisualSource(), VisualFixture.request(semantics: VisualFixture.snapshot(elements: [secureField]))).failure
            == .secureContentVisible, "the whole-window overview includes it")
    }

    @Test("Changes while capturing discard the pixels")
    func changesDuringCapture() async {
        let cases: [(String, (inout ScriptedVisualSource.State) -> Void, VisualGuidanceFailure)] = [
            ("moved", { $0.identities = [VisualFixture.identity(), VisualFixture.identity(frame: VisualFixture.frame.offsetBy(dx: 5, dy: 0))] }, .geometryChanged),
            ("resized", { $0.identities = [VisualFixture.identity(), VisualFixture.identity(frame: CGRect(x: -1200, y: 80, width: 900, height: 500))] },
             .geometryChanged),
            ("closed", { $0.identities = [VisualFixture.identity(), nil] }, .targetGone),
            ("owner changed", { $0.identities = [VisualFixture.identity(), VisualFixture.identity(pid: 701)] }, .targetChanged),
            ("bundle changed", { $0.identities = [VisualFixture.identity(), VisualFixture.identity(bundle: "dev.example.other")] }, .targetChanged),
            ("became excluded", { $0.identities = [VisualFixture.identity(), VisualFixture.identity(bundle: "com.apple.SecurityAgent")] }, .excludedApplication),
            ("secure input began", { $0.secureInputAfterCapture = true }, .secureInputActive),
            ("idle frame", { $0.result = .success(CapturedWindowImage(image: SyntheticImages.quadrants(width: 1600, height: 1000), configuredWidth: 1600,
                                                                      configuredHeight: 1000, status: .idle, contentRect: nil)) }, .invalidFrame),
            ("wrong size", { $0.result = .success(CapturedWindowImage(image: SyntheticImages.quadrants(width: 1200, height: 1000), configuredWidth: 1600,
                                                                      configuredHeight: 1000, status: .complete, contentRect: nil)) }, .invalidFrame),
            ("capture failed", { $0.result = .failure(.captureFailed) }, .captureFailed),
            ("permission missing", { $0.result = .failure(.permissionRequired) }, .permissionRequired),
        ]
        for (name, setup, expected) in cases {
            let source = ScriptedVisualSource()
            source.state.withLockUnchecked { setup(&$0) }
            #expect(await acquire(source).failure == expected, "\(name)")
            #expect(source.captureCount == 1, "\(name)")
        }
    }

    @Test("Secure content that appears during capture withholds the image, without any geometry change")
    func revalidatedAfterCapture() async throws {
        let sheetField = VisualFixture.element(id: 30, bounds: CGRect(x: 250, y: 120, width: 300, height: 24), secure: true)
        let cases: [(String, VisualSemanticEvidence, VisualGuidanceFailure)] = [
            ("password sheet appeared", VisualFixture.fresh(elements: [sheetField]), .secureContentVisible),
            ("focus moved into a secure field", VisualFixture.fresh(elements: [sheetField], focus: .element(30)), .secureContentVisible),
            ("cached snapshot returned again", VisualFixture.snapshot(), .semanticsStale),
            ("scope replaced", VisualFixture.snapshot(sequence: 2, scopeID: 3, scope: VisualFixture.scope(id: 3)), .semanticsStale),
            ("re-read incomplete", VisualFixture.snapshot(incompleteness: .timeBudget, sequence: 2), .semanticsIncomplete),
            ("re-read unavailable", .unavailable, .semanticsUnavailable),
        ]
        for (name, evidence, expected) in cases {
            let source = ScriptedVisualSource()
            let revalidation = ScriptedRevalidation(source: source, evidence: { evidence })
            #expect(await acquire(source, revalidate: revalidation.closure).failure == expected, "\(name)")
            #expect(source.captureCount == 1, "\(name)")
            #expect(revalidation.calls == [1], "\(name): read once, after the screenshot")
            #expect(source.state.withLockUnchecked { $0.identities.count == 1 && $0.identityCalls == 1 },
                    "\(name): refused before the post-capture identity check; the window never changed")
        }

        // A secure field that appeared far from a detail crop does not block it.
        let far = VisualFixture.element(id: 31, bounds: CGRect(x: 20, y: 400, width: 200, height: 24), secure: true)
        let source = ScriptedVisualSource()
        let detail = VisualFixture.request(purpose: .detail, region: CGRect(x: 450, y: 50, width: 100, height: 40))
        _ = try await acquire(source, detail, revalidate: { VisualFixture.fresh(elements: [far]) }).get()
    }

    @Test("Stop, cancellation, Secure Event Input or lost permission during window enumeration prevent the screenshot")
    func checkedBeforeScreenshot() async {
        let flag = CurrentFlag()
        let generation = ScriptedVisualSource(onEnumerate: { flag.invalidate() })
        let revalidation = ScriptedRevalidation(source: generation)
        #expect(await acquire(generation, revalidate: revalidation.closure, isCurrent: { flag.value }).failure == .cancelled)
        #expect(generation.captureCalls == 1 && generation.captureCount == 0, "enumerated, never captured")
        #expect(revalidation.calls.isEmpty)

        // The source flips its own state while enumerating.
        let selfFlipping: [(String, @Sendable (ScriptedVisualSource) -> Void, VisualGuidanceFailure)] = [
            ("secure input began", { $0.state.withLockUnchecked { $0.secureInput = true } }, .secureInputActive),
            ("permission revoked", { $0.state.withLockUnchecked { $0.permission = false } }, .permissionRequired),
        ]
        for (name, flip, expected) in selfFlipping {
            let box = SourceBox()
            let source = ScriptedVisualSource(onEnumerate: { box.source.map(flip) })
            box.source = source
            #expect(await acquire(source).failure == expected, "\(name)")
            #expect(source.captureCalls == 1 && source.captureCount == 0, "\(name): enumerated, never captured")
        }

        // Already lost before enumeration: refused at the first check.
        let early = ScriptedVisualSource()
        early.state.withLockUnchecked { $0.permission = false }
        #expect(await acquire(early).failure == .permissionRequired)
        #expect(early.captureCount == 0)
    }

    @Test("The source matches the window against the session's frame with the configured tolerance")
    func captureExpectation() async throws {
        let source = ScriptedVisualSource()
        let drifted = VisualFixture.identity(frame: VisualFixture.frame.offsetBy(dx: 0.75, dy: 0))
        source.state.withLockUnchecked { $0.identities = [drifted] }
        var limits = VisualGuidanceLimits()
        limits.geometryTolerance = 0.8
        _ = try await acquire(source, limits: limits).get()
        #expect(source.state.withLockUnchecked { $0.requestedFrames } == [VisualFixture.frame], "the session's frame, not the drifted one")
        #expect(source.state.withLockUnchecked { $0.tolerances } == [0.8])
    }

    @Test("The final whole-pixel crop is checked for secure fields before anything is encoded")
    func snappedCropCheckedBeforeEncoding() async {
        // A downscaled capture (1 pixel = 1.25 points) widens the crop from x 276...474.1 to 275...475.
        let downscaled = CapturedWindowImage(image: SyntheticImages.quadrants(width: 640, height: 400), configuredWidth: 640, configuredHeight: 400,
                                             status: .complete, contentRect: PixelRect(x: 0, y: 0, width: 640, height: 400))
        // Its 8-point margin starts at x 474.5: clear of the requested crop, inside the snapped one.
        let secure = VisualFixture.element(id: 40, bounds: CGRect(x: 482.5, y: 200, width: 100, height: 20), secure: true)
        let region = CGRect(x: 300, y: 200, width: 150.1, height: 100)
        // No JPEG qualities: reaching the encoder fails with `.encodingFailed`.
        var limits = VisualGuidanceLimits()
        limits.jpegQualities = []
        func run(_ elements: [AccessibilityElement], limits: VisualGuidanceLimits) async -> Result<PreparedVisualImage, VisualGuidanceFailure> {
            let source = ScriptedVisualSource()
            source.state.withLockUnchecked { $0.result = .success(downscaled) }
            return await acquire(source, VisualFixture.request(region: region, semantics: VisualFixture.snapshot(elements: elements)), limits: limits)
        }
        #expect(await run([secure], limits: limits).failure == .secureContentVisible, "refused before the encoder ran")
        #expect(await run([], limits: limits).failure == .encodingFailed, "control: without the field the encoder is reached")
        let prepared = try? await run([], limits: VisualGuidanceLimits()).get()
        #expect(prepared?.transform.crop == CGRect(x: 275, y: 175, width: 200, height: 150))
    }

    @Test("Task cancellation during window enumeration prevents the screenshot")
    func cancelledDuringEnumeration() async {
        let source = ScriptedVisualSource(onEnumerate: { withUnsafeCurrentTask { $0?.cancel() } })
        #expect(await acquire(source).failure == .cancelled)
        #expect(source.captureCalls == 1 && source.captureCount == 0)
    }

    @Test("Stop during the post-capture Accessibility read discards the image")
    func cancelledDuringRevalidation() async {
        let flag = CurrentFlag()
        let source = ScriptedVisualSource()
        #expect(await acquire(source, revalidate: { flag.invalidate(); return VisualFixture.fresh() }, isCurrent: { flag.value }).failure == .cancelled)
        #expect(source.captureCount == 1)
    }

    @Test("Stop or a new generation during capture discards the late image")
    func generationCancelled() async {
        let flag = CurrentFlag()
        let source = ScriptedVisualSource(onCapture: { flag.invalidate() })
        #expect(await acquire(source, isCurrent: { flag.value }).failure == .cancelled)
        #expect(source.captureCount == 1)

        let stopped = CurrentFlag()
        stopped.invalidate()
        let untouched = ScriptedVisualSource()
        #expect(await acquire(untouched, isCurrent: { stopped.value }).failure == .cancelled)
        #expect(untouched.captureCount == 0, "a stopped session never captures")
    }

    @Test("Task cancellation during capture discards the late image")
    func taskCancelled() async {
        let source = ScriptedVisualSource(onCapture: { withUnsafeCurrentTask { $0?.cancel() } })
        #expect(await acquire(source).failure == .cancelled)
        #expect(source.captureCount == 1)
    }

    @Test("Byte limits are enforced on the outgoing image")
    func byteLimit() async {
        let source = ScriptedVisualSource()
        source.state.withLockUnchecked {
            $0.result = .success(CapturedWindowImage(image: SyntheticImages.noise(width: 1600, height: 1000), configuredWidth: 1600,
                                                     configuredHeight: 1000, status: .complete, contentRect: nil))
        }
        var limits = VisualGuidanceLimits()
        limits.maximumBytes = 2_000
        limits.maximumEncodeAttempts = 2
        #expect(await acquire(source, limits: limits).failure == .imageTooLarge)
    }
}

/// Lets a source's hook reach the source itself.
private final class SourceBox: @unchecked Sendable {
    var source: ScriptedVisualSource?
}
