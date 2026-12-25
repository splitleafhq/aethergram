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
/// The code list mirrors the SDK's `URLResponse.disposition()`: `.drop` for
/// 400, 401, 403, 404, 413, 422, 501 and 505, `.retry` for everything else
/// including a missing response. Widening the permanent set silently drops
/// signals a retry would have delivered.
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
            url: TelemetryDeckFixture.url("https://nom.telemetrydeck.com/v2/"),
            mimeType: nil,
            expectedContentLength: 0,
            textEncodingName: nil
        )

        #expect(TelemetryDeckTransport.outcome(for: response) == .retryable(reason: "non-http-response"))
    }

    /// The one end-to-end case. Everything above asserts on the pieces; this
    /// proves they are wired together, against a stubbed protocol rather than
    /// the vendor's host.
    @Test("A stubbed 200 delivers end to end")
    func sendDeliversAgainstAStubbedSession() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let transport = TelemetryDeckFixture.transport(session: URLSession(configuration: configuration))

        let outcome = await transport.send(TelemetryDeckFixture.batch())

        #expect(outcome == .delivered)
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

    private static func response(_ code: Int) throws -> HTTPURLResponse {
        try #require(try HTTPURLResponse(
            url: TelemetryDeckFixture.url("https://nom.telemetrydeck.com/v2/"),
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
    }
}

/// Answers every request with an empty 200. Stateless on purpose: a stub that
/// records requests would need synchronisation to be `Sendable`, and nothing
/// here needs to inspect what was sent — the body suites do that directly.
private final class StubURLProtocol: URLProtocol {
    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard
            let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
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
                var next = URLRequest(url: url.deletingLastPathComponent().deletingLastPathComponent())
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
