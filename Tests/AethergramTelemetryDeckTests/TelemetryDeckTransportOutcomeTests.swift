import AethergramCore
@testable import AethergramTelemetryDeck
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import AethergramTestSupport
import Testing

/// What a response costs the queue.
///
/// The vendor's v3 page names 200, 422, and 503. The rest of the list mirrors
/// its SDK's `disposition` at 3.0.2: drop for 400, 401, 403, 404, 413, 422, 501
/// and 505, retry for everything else including a missing response. Widening
/// the permanent set silently drops signals a retry would have delivered.
@Suite("TelemetryDeck transport outcome", .tags(.wireFormat))
struct TelemetryDeckTransportOutcomeTests {
    // MARK: Internal

    @Test("A 2xx delivers", arguments: [200, 201, 202, 204, 299])
    func successCodesDeliver(code: Int) throws {
        #expect(try TelemetryDeckTransport.outcome(for: Self.response(code)) == .delivered)
    }

    /// The SDK drops these by name: Bad Request (400), Unauthorized (401),
    /// Forbidden (403), Not Found (404), Payload Too Large (413),
    /// Unprocessable Entity (422), Not Implemented (501), HTTP Version Not
    /// Supported (505).
    @Test("A rejection the server will repeat is permanent", arguments: [400, 401, 403, 404, 413, 422, 501, 505])
    func permanentCodesDrop(code: Int) throws {
        #expect(try TelemetryDeckTransport.outcome(for: Self.response(code)) == .permanent(reason: "http-\(code)"))
    }

    @Test("Throttling and server faults stay queued", arguments: [408, 429, 500, 502, 503, 504])
    func retryableCodesRequeue(code: Int) throws {
        #expect(try TelemetryDeckTransport.outcome(for: Self.response(code)) == .retryable(reason: "http-\(code)"))
    }

    /// The SDK's `disposition()` guards `as? HTTPURLResponse` and returns
    /// `.retry`. A response with no status carries no evidence the batch was
    /// rejected, so dropping it would lose signals on a proxy quirk.
    @Test("A non-HTTP response is retryable")
    func nonHTTPResponseIsRetryable() throws {
        let response = try URLResponse(
            url: TelemetryDeckFixture.url("https://nom.telemetrydeck.com/v3/com.example/"),
            mimeType: nil,
            expectedContentLength: 0,
            textEncodingName: nil
        )

        #expect(TelemetryDeckTransport.outcome(for: response) == .retryable(reason: "non-http-response"))
    }

    /// One name v3 does not take has it refuse the whole batch, and a refused
    /// batch is dropped. The file is 3.0.1's own, and v2 took every name in it.
    @Test("A queue 3.0.1 wrote, with names only v2 took, is delivered", .tempDirectory)
    func queueWrittenBy301IsDelivered() async throws {
        let directory = try #require(TestTempDirectory.url)
        let file = """
        [{"recordedAt":721692800,"sessionID":"session-a","name":"Example.Cart opened","floatValue":4.5,\
        "parameters":{"app.version":"1.2.3","item count":"3"}},\
        {"recordedAt":721692800.25,"sessionID":"session-a","name":"Example.Beta.sent","parameters":{}}]
        """
        try Data(file.utf8).write(to: directory.appending(path: "aethergram-signal-queue.json"))
        let signals = try FileSignalQueueStorage(directory: directory, logSubsystem: "com.example.app.tests").load()
        try #require(signals.count == 2)

        let outcome = await Self.sendToIngest(signals)

        #expect(outcome == .delivered)
    }

    /// "Each event may be at most 1,000,000 bytes when serialized as JSON. A
    /// larger event rejects the whole batch." The sizes are the two sides of it.
    @Test("An event over the vendor's size is left out and its neighbour delivered", arguments: [
        (1_000_000, ["Example.Large.sent", "Example.Beta.sent"]),
        (1_000_001, ["Example.Beta.sent"])
    ])
    func eventOverTheSizeIsLeftOutAlone(size: Int, delivered: [String]) async throws {
        let batch = try [Self.signal(ofSize: size), TelemetryDeckFixture.signal(name: "Example.Beta.sent")]

        #expect(await Self.sendToIngest(batch) == .delivered)
        let elements = try TelemetryDeckFixture.elements(for: TelemetryDeckFixture.batch(signals: batch))
        #expect(try elements.map { try TelemetryDeckFixture.string($0["type"], "type") } == delivered)
    }

    /// v3 answers an empty array with a 200, which would count the signal as
    /// delivered.
    @Test("A batch with nothing left to send is dropped, not delivered")
    func batchOfOversizeEventsIsNotDelivered() async throws {
        let outcome = try await Self.sendToIngest([Self.signal(ofSize: 1_000_001)])

        #expect(outcome == .permanent(reason: "event-too-large"))
    }

    // Linux's Foundation cannot redirect from a stubbed protocol.
    #if !os(Linux)
        /// `URLSession` follows a 302 as a GET with no body, and the target's
        /// 200 was read as the batch's: the queue dropped signals nobody
        /// received. A 307 takes the body along, so its target's answer counts,
        /// unless the host's own session refuses to follow it.
        @Test("A redirect delivers only where the body goes with it", arguments: [
            (302, false, TransportOutcome.retryable(reason: "http-302")),
            (307, false, .delivered),
            (307, true, .retryable(reason: "http-307"))
        ])
        func redirectDeliversOnlyWithTheBody(code: Int, hostRefuses: Bool, expected: TransportOutcome) async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RedirectingURLProtocol.self]
            let session = URLSession(
                configuration: configuration,
                delegate: hostRefuses ? RedirectRefusingDelegate() : nil,
                delegateQueue: nil
            )
            let base = try TelemetryDeckFixture.url("https://ingest.example.test/\(code)")
            let transport = TelemetryDeckFixture.transport(
                configuration: TelemetryDeckFixture.configuration(baseURL: base),
                session: session
            )

            #expect(await transport.send(TelemetryDeckFixture.batch()) == expected)
        }
    #endif

    // MARK: Private

    private static func sendToIngest(_ signals: [Signal]) async -> TransportOutcome {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IngestStandIn.self]
        let transport = TelemetryDeckFixture.transport(session: URLSession(configuration: configuration))
        return await transport.send(TelemetryDeckFixture.batch(signals: signals))
    }

    /// A signal whose event is exactly `size` bytes: the event with an empty
    /// note, and the rest of the size in the note.
    private static func signal(ofSize size: Int) throws -> Signal {
        func signal(note: String) -> Signal {
            TelemetryDeckFixture.signal(name: "Example.Large.sent", parameters: ["note": note])
        }
        let array = try TelemetryDeckFixture.body(for: TelemetryDeckFixture.batch(signals: [signal(note: "")]))
        return signal(note: String(repeating: "x", count: size - (array.count - "[]".utf8.count)))
    }

    private static func response(_ code: Int) throws -> HTTPURLResponse {
        try #require(try HTTPURLResponse(
            url: TelemetryDeckFixture.url("https://nom.telemetrydeck.com/v3/com.example/"),
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
    }
}

/// Answers as the vendor's v3 page says its server does (TelemetryDeck/docs at
/// da79076e, `docs/ingest/v3.md`, "Responses"): a 200 with the number of events,
/// or a 422 for the whole batch where the address or one event breaks a rule.
private final class IngestStandIn: URLProtocol {
    // MARK: Internal

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let events = Self.acceptedEvents(in: request)
        guard
            let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: events == nil ? 422 : 200, httpVersion: "HTTP/1.1", headerFields: nil
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((events.map { "\($0)" } ?? "invalid event").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    // MARK: Private

    /// How many events the body holds, or nil where v3 would refuse it.
    private static func acceptedEvents(in request: URLRequest) -> Int? {
        guard
            let path = request.url?.path(percentEncoded: true),
            path.wholeMatch(of: /\/v3\/[A-Za-z0-9._-]+\/?/) != nil,
            let events = try? JSONSerialization.jsonObject(with: body(of: request)) as? [[String: Any]],
            events.allSatisfy(isValid)
        else { return nil }
        return events.count
    }

    private static func isValid(_ event: [String: Any]) -> Bool {
        guard
            event["appID"] is String,
            event["clientUser"] is String,
            let receivedAt = event["receivedAt"] as? String,
            receivedAt.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)/) != nil,
            let json = try? JSONSerialization.data(withJSONObject: event, options: .withoutEscapingSlashes),
            json.count <= 1_000_000
        else { return false }
        let names = Array(event.keys) + [event["type"] as? String ?? "none"]
        return names.allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil }
    }

    /// `URLSession` hands a protocol the body as a stream on Apple systems.
    private static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            body.append(contentsOf: buffer[..<count])
        }
        return body
    }
}

#if !os(Linux)
    /// Redirects a POST with the status its path starts with, turning it into the
    /// request `URLSession` makes of it, and answers whatever arrives with a 200.
    private final class RedirectingURLProtocol: URLProtocol {
        override static func canInit(with _: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let url = request.url else { return }
            let code = url.pathComponents.dropFirst().first.flatMap { Int($0) }
            guard let response = HTTPURLResponse(
                url: url, statusCode: code ?? 200, httpVersion: "HTTP/1.1", headerFields: nil
            ) else { return }
            if let code {
                var next = URLRequest(url: URL(string: "/", relativeTo: url) ?? url)
                next.httpMethod = code == 302 ? "GET" : request.httpMethod
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            }
            // What is left to read where nothing follows the redirect.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    /// A host that lets no redirect take its request anywhere else.
    private final class RedirectRefusingDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _: URLSession,
            task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
#endif
