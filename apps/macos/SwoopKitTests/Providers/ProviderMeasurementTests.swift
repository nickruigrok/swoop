import Foundation
import os
import Testing
@testable import SwoopKit

// Measurement tests. Everything is synthetic and in process: fake transports,
// an in-process URLProtocol and a manual clock. No network, no keychain.

/// A transport that reports to the request's own observer, as URLSession would.
final class InstrumentedTransport: ProviderHTTPTransport {
    typealias Handler = @Sendable (URLRequest, ProviderTransferObserver?) async throws(ProviderFailure) -> ProviderHTTPResponse

    private let handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }

    func send(_ request: URLRequest) async throws(ProviderFailure) -> ProviderHTTPResponse {
        try await handler(request, nil)
    }

    func send(_ request: URLRequest, observer: ProviderTransferObserver?) async throws(ProviderFailure) -> ProviderHTTPResponse {
        try await handler(request, observer)
    }
}

enum MeasurementFixtures {
    static let target = "session-1/window-9"

    static func adapter(_ transport: any ProviderHTTPTransport) -> OpenAIResponsesAdapter {
        let store = InMemorySecretStore()
        let connection = ConnectionID()
        try? store.write(Data("sk-synthetic-0000000000000000".utf8), for: .apiKey(connection))
        return OpenAIResponsesAdapter(transport: transport, tokens: APIKeyTokenSource(store: store, connection: connection))
    }

    /// A coordinator with verified capabilities and consent for `target`.
    static func coordinator(clock: ManualProviderClock, resolverDelay: Duration = .zero,
                            adapter: any ProviderAdapter) async throws -> ProviderCoordinator {
        let connection = ProviderConnection(kind: .openAIAPIKey, label: "Measured")
        let verified = CapabilityVerification.verified(on: Date(timeIntervalSince1970: 0))
        let selection = ModelSelection(connectionID: connection.id, modelID: ModelID("model-a")!,
                                       capabilities: ModelCapabilities(structuredProposals: verified, imageInput: verified))
        let coordinator = ProviderCoordinator(clock: clock) { _ in
            if resolverDelay > .zero { clock.advance(by: resolverDelay) }
            return adapter
        }
        await coordinator.select(connection, selection)
        try await coordinator.grantConsent(targetToken: target, allowsImages: false)
        return coordinator
    }

    static func completed(text: String, usage: Any?) -> ProviderHTTPResponse {
        var events = HTTPFixtures.completedEvents(text: text)
        var completed = events[events.count - 1]
        var response = completed["response"] as! [String: Any]
        if let usage { response["usage"] = usage }
        completed["response"] = response
        events[events.count - 1] = completed
        return HTTPFixtures.sse(events)
    }

    static var usage: [String: Any] { [
        "input_tokens": 1_234, "output_tokens": 56, "total_tokens": 1_290,
        "input_tokens_details": ["cached_tokens": 1_024], "output_tokens_details": ["reasoning_tokens": 16],
    ] }
}

@Suite("Reported token usage is carried as reported, never derived")
struct TokenUsageTests {
    @Test("Every count is read as a non-negative JSON integer; nothing is computed")
    func parsing() {
        #expect(ProviderTokenUsage(responsesUsage: MeasurementFixtures.usage) == ProviderTokenUsage(
            inputTokens: 1_234, outputTokens: 56, totalTokens: 1_290, cachedInputTokens: 1_024, reasoningOutputTokens: 16))
        // A missing total is not filled in from input and output.
        #expect(ProviderTokenUsage(responsesUsage: ["input_tokens": 10, "output_tokens": 2])
            == ProviderTokenUsage(inputTokens: 10, outputTokens: 2))
        // Booleans, fractions, negatives, strings and huge values are not counts.
        let malformed: [String: Any] = [
            "input_tokens": true, "output_tokens": 1.5, "total_tokens": -3,
            "input_tokens_details": ["cached_tokens": "7"], "output_tokens_details": ["reasoning_tokens": UInt64.max],
        ]
        #expect(ProviderTokenUsage(responsesUsage: malformed) == nil)
        #expect(ProviderTokenUsage(responsesUsage: ["output_tokens": 12, "input_tokens": "x"])
            == ProviderTokenUsage(outputTokens: 12))
        #expect(ProviderTokenUsage(responsesUsage: nil) == nil)
        #expect(ProviderTokenUsage(responsesUsage: NSNull()) == nil)
        #expect(ProviderTokenUsage(responsesUsage: [String: Any]()) == nil)
        #expect(ProviderTokenUsage(responsesUsage: [1, 2]) == nil)
    }

    private func read(_ response: ProviderHTTPResponse, observer: ProviderTransferObserver)
        async -> Result<String, ProviderFailure> {
        do throws(ProviderFailure) {
            return .success(try await ResponsesStreamReader.proposalText(from: response, observer: observer))
        } catch {
            return .failure(error)
        }
    }

    @Test("The stream reader reports usage from completed, failed and incomplete responses")
    func streamReports() async {
        let text = ProposalFixtures.focusSearch
        let completed = ProviderTransferObserver(clock: ManualProviderClock())
        #expect(await read(MeasurementFixtures.completed(text: text, usage: MeasurementFixtures.usage),
                           observer: completed) == .success(text))
        #expect(completed.marks.usage?.inputTokens == 1_234)

        // Usage on a failed or incomplete answer is carried with the failure.
        let failed = ProviderTransferObserver(clock: ManualProviderClock())
        let failedEvent: [String: Any] = ["type": "response.failed", "response": [
            "status": "failed", "error": ["code": "insufficient_quota"], "usage": ["input_tokens": 9]] as [String: Any]]
        #expect(await read(HTTPFixtures.sse([failedEvent]), observer: failed).failure == .quotaExceeded)
        #expect(failed.marks.usage == ProviderTokenUsage(inputTokens: 9))

        let incomplete = ProviderTransferObserver(clock: ManualProviderClock())
        let incompleteEvent: [String: Any] = ["type": "response.incomplete", "response": [
            "status": "incomplete", "usage": ["input_tokens": 9, "output_tokens": 4]] as [String: Any]]
        #expect(await read(HTTPFixtures.sse([incompleteEvent]), observer: incomplete).failure == .invalidResponse(.incomplete))
        #expect(incomplete.marks.usage == ProviderTokenUsage(inputTokens: 9, outputTokens: 4))

        // A completed answer whose output is rejected still reports what it used.
        let refused = ProviderTransferObserver(clock: ManualProviderClock())
        let refusal = HTTPFixtures.sse([["type": "response.completed", "response": [
            "status": "completed", "usage": ["output_tokens": 3],
            "output": [["type": "message", "role": "assistant", "content": [["type": "refusal", "refusal": "no"]]]],
        ] as [String: Any]]])
        #expect(await read(refusal, observer: refused).failure == .refusal)
        #expect(refused.marks.usage == ProviderTokenUsage(outputTokens: 3))

        // Missing or malformed usage never fails a valid proposal.
        let absent = ProviderTransferObserver(clock: ManualProviderClock())
        #expect(await read(MeasurementFixtures.completed(text: text, usage: nil), observer: absent) == .success(text))
        #expect(absent.marks.usage == nil)
        let malformed = ProviderTransferObserver(clock: ManualProviderClock())
        #expect(await read(MeasurementFixtures.completed(text: text, usage: "lots"), observer: malformed) == .success(text))
        #expect(malformed.marks.usage == nil)
    }
}

@Suite("Transfer observer")
struct TransferObserverTests {
    @Test("Marks are first-wins, the body counts as sent only when complete, and sealing freezes them")
    func marks() {
        let clock = ManualProviderClock()
        let observer = ProviderTransferObserver(clock: clock)
        let origin = clock.now()
        observer.markRequestStarted()
        clock.advance(by: .milliseconds(10))
        observer.markRequestStarted()
        observer.markBodySent(totalBytes: 400, expectedBytes: 1_000)
        #expect(observer.marks.bodySent == nil)
        #expect(observer.marks.sentBodyBytes == 400)
        clock.advance(by: .milliseconds(10))
        observer.markBodySent(totalBytes: 1_000, expectedBytes: 1_000)
        clock.advance(by: .milliseconds(10))
        observer.markBodySent(totalBytes: 1_000, expectedBytes: 1_000)
        observer.markResponseStarted()
        observer.report(usage: ProviderTokenUsage(inputTokens: 1))
        observer.report(usage: ProviderTokenUsage(inputTokens: 2))

        let sealed = observer.seal()
        #expect(sealed.requestStarted == origin)
        #expect(sealed.bodySent == origin + 20_000_000)
        #expect(sealed.responseStarted == origin + 30_000_000)
        #expect(sealed.sentBodyBytes == 1_000)
        #expect(sealed.usage == ProviderTokenUsage(inputTokens: 1))

        // Nothing reported after sealing changes the marks.
        clock.advance(by: .seconds(1))
        observer.markBodySent(totalBytes: 9_999, expectedBytes: 9_999)
        observer.markResponseStarted()
        observer.report(usage: ProviderTokenUsage(outputTokens: 7))
        #expect(observer.marks == sealed)
    }

    @Test("An unknown expected length falls back to the known body length; without either the body is never complete")
    func unknownLength() {
        let observer = ProviderTransferObserver(clock: ManualProviderClock())
        observer.markBodySent(totalBytes: 64, expectedBytes: -1, knownBodyBytes: 64)
        #expect(observer.marks.bodySent != nil)
        let unknown = ProviderTransferObserver(clock: ManualProviderClock())
        unknown.markBodySent(totalBytes: 64, expectedBytes: -1)
        #expect(unknown.marks.bodySent == nil && unknown.marks.sentBodyBytes == 64)
        unknown.markBodySent(totalBytes: -5, expectedBytes: 0)
        #expect(unknown.marks.sentBodyBytes == 64)
    }

    @Test("Timing uses only ordered marks measured from the request start")
    func timingFromMarks() {
        var marks = ProviderTransferMarks()
        marks.bodySent = 50
        marks.responseStarted = 80
        var timing = ProviderTiming()
        timing.apply(marks)
        #expect(timing.upload == nil && timing.firstResponse == nil)
        marks.requestStarted = 60
        timing.apply(marks)
        #expect(timing.upload == nil)
        #expect(timing.firstResponse == 20)
    }
}

@Suite("Coordinator measurements")
struct CoordinatorMeasurementTests {
    @Test("Upload, first response, response, validated proposal and total are measured separately; usage apart from bytes")
    func measuredSubmission() async throws {
        let clock = ManualProviderClock()
        let transport = InstrumentedTransport { request, observer throws(ProviderFailure) in
            observer?.markRequestStarted()
            let size = Int64(request.httpBody?.count ?? 0)
            clock.advance(by: .milliseconds(15))
            observer?.markBodySent(totalBytes: size / 2, expectedBytes: size)
            clock.advance(by: .milliseconds(25))
            observer?.markBodySent(totalBytes: size, expectedBytes: size)
            clock.advance(by: .milliseconds(160))
            observer?.markResponseStarted()
            clock.advance(by: .milliseconds(300))
            return MeasurementFixtures.completed(text: ProposalFixtures.focusSearch, usage: MeasurementFixtures.usage)
        }
        let coordinator = try await MeasurementFixtures.coordinator(
            clock: clock, resolverDelay: .milliseconds(5), adapter: MeasurementFixtures.adapter(transport))
        let prepared = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: MeasurementFixtures.target)
        let outcome = await coordinator.submit(prepared)

        #expect(try outcome.result.get().action == .focus(elementID: "e1"))
        let timing = outcome.timing
        #expect(timing.upload == 40_000_000)
        #expect(timing.firstResponse == 200_000_000)
        #expect(timing.response == 500_000_000)
        #expect(timing.validation == 0)
        #expect(timing.validatedProposal == 500_000_000)
        #expect(timing.total == 505_000_000)
        #expect(timing.bodyBytes == prepared.body.count)
        #expect(timing.sentBodyBytes == prepared.body.count)
        #expect(outcome.usage == ProviderTokenUsage(inputTokens: 1_234, outputTokens: 56, totalTokens: 1_290,
                                                    cachedInputTokens: 1_024, reasoningOutputTokens: 16))
    }

    @Test("Values a transport does not report stay nil; nothing is estimated")
    func unobservedValuesStayNil() async throws {
        let clock = ManualProviderClock()
        // The scripted provider and a transport without observer support report nothing.
        let scripted = ScriptedProvider(steps: [.respond(ProposalFixtures.focusSearch, after: .milliseconds(30))], clock: clock)
        let scriptedCoordinator = try await MeasurementFixtures.coordinator(clock: clock, adapter: scripted)
        let submission = Task {
            await scriptedCoordinator.submit(try! await scriptedCoordinator.prepare(
                ProposalFixtures.draft(), targetToken: MeasurementFixtures.target))
        }
        #expect(await eventually { clock.sleeperCount >= 2 })
        clock.advance(by: .milliseconds(30))
        let outcome = await submission.value
        #expect(outcome.result.failure == nil)
        #expect(outcome.timing.response == 30_000_000 && outcome.timing.validatedProposal == 30_000_000)
        #expect(outcome.timing.upload == nil && outcome.timing.firstResponse == nil && outcome.timing.sentBodyBytes == nil)
        #expect(outcome.usage == nil)

        let plain = ScriptedTransport { _ throws(ProviderFailure) in
            MeasurementFixtures.completed(text: ProposalFixtures.focusSearch, usage: nil)
        }
        let plainCoordinator = try await MeasurementFixtures.coordinator(clock: clock, adapter: MeasurementFixtures.adapter(plain))
        let plainOutcome = await plainCoordinator.submit(
            try await plainCoordinator.prepare(ProposalFixtures.draft(), targetToken: MeasurementFixtures.target))
        #expect(plainOutcome.result.failure == nil)
        #expect(plainOutcome.timing.upload == nil && plainOutcome.timing.firstResponse == nil)
        #expect(plainOutcome.timing.sentBodyBytes == nil && plainOutcome.usage == nil)
        #expect(plainOutcome.timing.bodyBytes != nil && plainOutcome.timing.total != nil)
    }

    @Test("Failures keep transfer timings and reported usage but have no validated proposal")
    func failures() async throws {
        let clock = ManualProviderClock()
        let answers = OSAllocatedUnfairLock(initialState: 0)
        let transport = InstrumentedTransport { request, observer throws(ProviderFailure) in
            observer?.markRequestStarted()
            clock.advance(by: .milliseconds(20))
            let size = Int64(request.httpBody?.count ?? 0)
            observer?.markBodySent(totalBytes: size, expectedBytes: size)
            clock.advance(by: .milliseconds(20))
            observer?.markResponseStarted()
            if answers.withLock({ $0 += 1; return $0 }) == 1 {
                return HTTPFixtures.json(["error": ["code": "rate_limit_exceeded"]], status: 429)
            }
            return HTTPFixtures.sse([["type": "response.failed", "response": [
                "status": "failed", "error": ["code": "insufficient_quota"],
                "usage": ["input_tokens": 700, "output_tokens": 0]] as [String: Any]]])
        }
        let coordinator = try await MeasurementFixtures.coordinator(clock: clock, adapter: MeasurementFixtures.adapter(transport))

        let limited = await coordinator.submit(try await coordinator.prepare(ProposalFixtures.draft(),
                                                                             targetToken: MeasurementFixtures.target))
        #expect(limited.result.failure == .rateLimited)
        #expect(limited.timing.upload == 20_000_000 && limited.timing.firstResponse == 40_000_000)
        #expect(limited.timing.validatedProposal == nil && limited.timing.validation == nil)
        #expect(limited.timing.total == 40_000_000)
        #expect(limited.usage == nil)

        let quota = await coordinator.submit(try await coordinator.prepare(ProposalFixtures.draft(),
                                                                           targetToken: MeasurementFixtures.target))
        #expect(quota.result.failure == .quotaExceeded)
        #expect(quota.timing.validatedProposal == nil)
        #expect(quota.usage == ProviderTokenUsage(inputTokens: 700, outputTokens: 0))
    }

    @Test("Interleaved requests: a late, cancelled transfer never changes the next request's measurements")
    func interleavedIsolation() async throws {
        let clock = ManualProviderClock()
        let lateGate = ProviderTestGate()
        let lateDone = ProviderTestGate()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let transport = InstrumentedTransport { request, observer throws(ProviderFailure) in
            let call = calls.withLock { $0 += 1; return $0 }
            let size = Int64(request.httpBody?.count ?? 0)
            observer?.markRequestStarted()
            if call == 1 {
                // Part of the body leaves, then the transfer stalls. It ignores
                // cancellation and later reports to its own observer.
                clock.advance(by: .milliseconds(50))
                observer?.markBodySent(totalBytes: 3, expectedBytes: size)
                await lateGate.wait()
                clock.advance(by: .milliseconds(900))
                observer?.markBodySent(totalBytes: size, expectedBytes: size)
                observer?.markResponseStarted()
                observer?.report(usage: ProviderTokenUsage(inputTokens: 99_999))
                lateDone.open()
                return MeasurementFixtures.completed(text: ProposalFixtures.focusSearch, usage: ["input_tokens": 99_999])
            }
            clock.advance(by: .milliseconds(7))
            observer?.markBodySent(totalBytes: size, expectedBytes: size)
            clock.advance(by: .milliseconds(11))
            observer?.markResponseStarted()
            return MeasurementFixtures.completed(text: ProposalFixtures.focusSearch, usage: ["input_tokens": 42])
        }
        let coordinator = try await MeasurementFixtures.coordinator(clock: clock, adapter: MeasurementFixtures.adapter(transport))

        let first = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: MeasurementFixtures.target)
        let firstSubmission = Task { await coordinator.submit(first) }
        #expect(await eventually { lateGate.arrivals == 1 })
        await coordinator.cancelActiveWork()
        let cancelled = await firstSubmission.value
        #expect(cancelled.result.failure == .superseded || cancelled.result.failure == .cancelled)

        // The second request starts while the first transfer is still running.
        let second = try await coordinator.prepare(ProposalFixtures.draft(), targetToken: MeasurementFixtures.target)
        let secondSubmission = Task { await coordinator.submit(second) }
        let outcome = await secondSubmission.value
        lateGate.open()
        await lateDone.wait()
        #expect(!lateGate.expired && !lateDone.expired)

        #expect(outcome.result.failure == nil)
        #expect(outcome.timing.upload == 7_000_000)
        #expect(outcome.timing.firstResponse == 18_000_000)
        #expect(outcome.timing.sentBodyBytes == second.body.count)
        #expect(outcome.usage == ProviderTokenUsage(inputTokens: 42))
        // The cancelled result keeps what was reported before it returned and
        // was sealed then: the late reports are not in it.
        #expect(cancelled.timing.sentBodyBytes == 3)
        #expect(cancelled.timing.upload == nil && cancelled.timing.firstResponse == nil)
        #expect(cancelled.usage == nil)
        #expect(cancelled.timing.total != nil && cancelled.timing.validatedProposal == nil)
    }
}

// MARK: - URLSession instrumentation

/// Serves routes from memory, optionally held until a gate opens or answered
/// with a redirect. Records every URL it was asked to load.
final class MeasurementURLProtocol: URLProtocol, @unchecked Sendable {
    struct Route: Sendable {
        var status = 200
        var contentType = "text/event-stream"
        var body = Data()
        var gate: DispatchSemaphore?
        var redirect: URL?
    }

    private static let state = OSAllocatedUnfairLock(initialState: (routes: [String: Route](), started: [String]()))

    static func reset(_ routes: [String: Route]) { state.withLock { $0 = (routes, []) } }
    static var started: [String] { state.withLock { $0.started } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let route = Self.state.withLock { state -> Route? in
            state.started.append(url.absoluteString)
            return state.routes[url.absoluteString]
        }
        guard let route else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        if let redirect = route.redirect {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": redirect.absoluteString, "Content-Length": "0"])!
            var next = request
            next.url = redirect
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        DispatchQueue.global().async { [self] in
            if let gate = route.gate { _ = gate.wait(timeout: .now() + 5) }
            let response = HTTPURLResponse(url: url, statusCode: route.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": route.contentType])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: route.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

@Suite("URLSession transport instrumentation", .serialized)
struct URLSessionInstrumentationTests {
    private static let urlA = URL(string: "https://api.openai.com/v1/responses?a")!
    private static let urlB = URL(string: "https://api.openai.com/v1/responses?b")!

    private func post(_ url: URL, bytes: Int) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: UInt8(ascii: "x"), count: bytes)
        return request
    }

    @Test("Concurrent requests on one transport report only to their own observers")
    func concurrentRequestsAreIsolated() async throws {
        let gate = DispatchSemaphore(value: 0)
        MeasurementURLProtocol.reset([
            Self.urlA.absoluteString: .init(body: Data("data: {}\n\n".utf8)),
            Self.urlB.absoluteString: .init(body: Data("data: {}\n\n".utf8), gate: gate),
        ])
        let transport = URLSessionProviderTransport(timeout: 30, limits: .init(),
                                                    protocolClasses: [MeasurementURLProtocol.self])
        let observerA = ProviderTransferObserver()
        let observerB = ProviderTransferObserver()
        let requestB = post(Self.urlB, bytes: 2_048)
        let held = Task { try await transport.send(requestB, observer: observerB) }
        #expect(await eventually { MeasurementURLProtocol.started.contains(Self.urlB.absoluteString) })
        #expect(observerB.marks.requestStarted != nil)

        let responseA = try await transport.send(post(Self.urlA, bytes: 512), observer: observerA)
        #expect(responseA.status == 200)
        let marksA = observerA.marks
        #expect(marksA.requestStarted != nil && marksA.responseStarted != nil)
        #expect(marksA.responseStarted! >= marksA.requestStarted!)
        // B is still held: A's response did not mark it.
        #expect(observerB.marks.responseStarted == nil)
        // Upload progress, where URLSession reports it, is the request's own body.
        #expect(marksA.sentBodyBytes == nil || marksA.sentBodyBytes == 512)

        gate.signal()
        let responseB = try await held.value
        #expect(responseB.status == 200)
        #expect(observerB.marks.responseStarted != nil)
        #expect(observerB.marks.sentBodyBytes == nil || observerB.marks.sentBodyBytes == 2_048)
        #expect(observerA.marks == marksA)
        _ = try await responseA.collect(limit: 1_024)
        _ = try await responseB.collect(limit: 1_024)
    }

    @Test("The per-request delegate reports only complete uploads and refuses redirects")
    func taskDelegate() async {
        let clock = ManualProviderClock()
        let observer = ProviderTransferObserver(clock: clock)
        let delegate = TransferTaskDelegate(observer: observer, knownBodyBytes: 300)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // Never resumed: nothing is loaded.
        let task = session.dataTask(with: post(Self.urlA, bytes: 300))
        delegate.urlSession(session, task: task, didSendBodyData: 100, totalBytesSent: 100, totalBytesExpectedToSend: 300)
        #expect(observer.marks.bodySent == nil && observer.marks.sentBodyBytes == 100)
        clock.advance(by: .milliseconds(3))
        delegate.urlSession(session, task: task, didSendBodyData: 200, totalBytesSent: 300, totalBytesExpectedToSend: 300)
        #expect(observer.marks.bodySent == clock.now() && observer.marks.sentBodyBytes == 300)

        let redirect = HTTPURLResponse(url: Self.urlA, statusCode: 302, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": "https://example.invalid/"])!
        let followed = await delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirect,
                                                 newRequest: URLRequest(url: URL(string: "https://example.invalid/")!))
        #expect(followed == nil)
        task.cancel()
    }

    @Test("An instrumented request never follows a redirect")
    func instrumentedRedirectRefused() async {
        let elsewhere = URL(string: "https://example.invalid/collect")!
        MeasurementURLProtocol.reset([
            Self.urlA.absoluteString: .init(redirect: elsewhere),
            elsewhere.absoluteString: .init(body: Data("captured".utf8)),
        ])
        let transport = URLSessionProviderTransport(timeout: 30, limits: .init(),
                                                    protocolClasses: [MeasurementURLProtocol.self])
        var request = post(Self.urlA, bytes: 16)
        request.setValue("Bearer sk-synthetic", forHTTPHeaderField: "Authorization")
        let observer = ProviderTransferObserver()
        do {
            let response = try await transport.send(request, observer: observer)
            #expect(response.status == 302)
        } catch {
            // Refusing the redirect may also end the task with an error; either way nothing follows it.
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(MeasurementURLProtocol.started == [Self.urlA.absoluteString])
    }
}
