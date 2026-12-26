@testable import AethergramTelemetryDeck
import Foundation
import AethergramTestSupport
import Testing

/// The URL the batch is posted to, spelled out: the vendor documents
/// `POST https://nom.telemetrydeck.com/v3/{namespace}/`.
///
/// A drift here does not fail loudly at runtime — it 404s, which the adapter
/// treats as permanent and drops.
@Suite("TelemetryDeck endpoint", .tags(.wireFormat))
struct TelemetryDeckEndpointTests {
    /// Root and path-prefixed bases, each with no, one, and two trailing
    /// slashes. This is the regression guard for the separator itself, which
    /// doubled under Foundation 6.2 and not under 6.3.
    @Test("Every base shape resolves to one exact ingest URL", arguments: [
        ("https://ingest.example.test", "https://ingest.example.test/v3/ns/"),
        ("https://ingest.example.test/", "https://ingest.example.test/v3/ns/"),
        ("https://ingest.example.test//", "https://ingest.example.test/v3/ns/"),
        ("https://ingest.example.test/api", "https://ingest.example.test/api/v3/ns/"),
        ("https://ingest.example.test/api/", "https://ingest.example.test/api/v3/ns/"),
        ("https://ingest.example.test/api//", "https://ingest.example.test/api/v3/ns/")
    ])
    func endpointMatrix(base: String, expected: String) throws {
        let configuration = try TelemetryDeckFixture.configuration(
            namespace: "ns",
            baseURL: TelemetryDeckFixture.url(base)
        )

        #expect(configuration.ingestURL.absoluteString == expected)
    }

    /// An already-encoded base segment is data, not structure: decoding and
    /// re-encoding it would silently repoint the ingest URL at `/tenant/west/`.
    @Test("An encoded base path segment survives verbatim")
    func endpointPreservesEncodedBaseSegment() throws {
        let configuration = try TelemetryDeckFixture.configuration(
            namespace: "ns",
            baseURL: TelemetryDeckFixture.url("https://ingest.example.test/tenant%2Fwest/")
        )

        #expect(configuration.ingestURL.absoluteString == "https://ingest.example.test/tenant%2Fwest/v3/ns/")
    }

    /// v3 answers a namespace it does not take with a 422, and a 422 drops every
    /// batch the host will ever send. `w` is the vendor's web endpoint.
    @Test("A namespace v3 does not take traps at construction", arguments: [
        "",
        "com example",
        "com/example",
        "com.ex\u{E4}mple",
        "w"
    ])
    func namespaceV3DoesNotTakeTraps(namespace: String) async throws {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            [namespace = namespace as String] in
            _ = TelemetryDeckFixture.configuration(namespace: namespace)
        }
        let standardError = try #require(result).standardErrorContent
        #expect(String(decoding: standardError, as: UTF8.self).contains("TelemetryDeckConfiguration.namespace"))
    }

    /// The default host, and a namespace with every kind of character v3 takes.
    @Test("The request is a JSON POST to the vendor's v3 address")
    func requestAddressMethodAndContentType() throws {
        let configuration = TelemetryDeckFixture.configuration(namespace: "Com.example_app-2")
        let request = try TelemetryDeckFixture.request(configuration: configuration)

        #expect(request.url?.absoluteString == "https://nom.telemetrydeck.com/v3/Com.example_app-2/")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }
}
