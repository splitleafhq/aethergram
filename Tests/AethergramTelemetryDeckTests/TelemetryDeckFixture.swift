import AethergramCore
@testable import AethergramTelemetryDeck
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing

/// Shared construction for the wire-contract suites.
///
/// Every fixture is fixed rather than derived: the point of these tests is that
/// a byte the vendor's ingest reads cannot move without a failure, so a value
/// computed the same way the adapter computes it would prove nothing.
enum TelemetryDeckFixture {
    /// 2023-11-14T22:13:20 UTC. Chosen for a whole-second value so the encoded
    /// string is exact under a formatter with no fractional-seconds field.
    static let instant = Date(timeIntervalSince1970: 1_700_000_000)

    /// What `instant` must look like on the wire: the form of the vendor's own
    /// example, `2026-09-24T10:15:00+00:00`.
    static let instantOnTheWire = "2023-11-14T22:13:20+00:00"

    static func configuration(
        appID: String = "test-app-id",
        salt: String = "",
        namespace: String = "com.example",
        baseURL: URL = TelemetryDeckConfiguration.defaultBaseURL,
        isTestMode: Bool = false
    ) -> TelemetryDeckConfiguration {
        TelemetryDeckConfiguration(
            appID: appID,
            salt: salt,
            namespace: namespace,
            baseURL: baseURL,
            isTestMode: isTestMode
        )
    }

    static func transport(
        configuration: TelemetryDeckConfiguration = TelemetryDeckFixture.configuration(),
        session: URLSession = .shared
    ) -> TelemetryDeckTransport {
        TelemetryDeckTransport(
            configuration: configuration,
            logSubsystem: "com.example.app.tests",
            session: session
        )
    }

    static func signal(
        name: String = "Example.Alpha.started",
        parameters: [String: String] = [:],
        floatValue: Double? = nil,
        sessionID: String = "test-session",
        recordedAt: Date = TelemetryDeckFixture.instant
    ) -> Signal {
        Signal(
            name: name,
            parameters: parameters,
            floatValue: floatValue,
            sessionID: sessionID,
            recordedAt: recordedAt
        )
    }

    static func batch(
        signals: [Signal] = [TelemetryDeckFixture.signal()],
        clientUser: String = "abc"
    ) -> SignalBatch {
        SignalBatch(signals: signals, clientUser: clientUser)
    }

    static func url(_ string: String) throws -> URL {
        try #require(URL(string: string))
    }

    /// The encoded body as the server would parse it. Asserting against the
    /// Swift struct would pass even if `CodingKeys` renamed every field.
    static func elements(
        for batch: SignalBatch = TelemetryDeckFixture.batch(),
        configuration: TelemetryDeckConfiguration = TelemetryDeckFixture.configuration()
    ) throws -> [[String: Any]] {
        let data = try body(for: batch, configuration: configuration)
        let json = try JSONSerialization.jsonObject(with: data)
        return try #require(json as? [[String: Any]], "v3 ingest takes a JSON array of events")
    }

    static func element(
        for signal: Signal,
        configuration: TelemetryDeckConfiguration = TelemetryDeckFixture.configuration()
    ) throws -> [String: Any] {
        let elements = try elements(for: batch(signals: [signal]), configuration: configuration)
        return try #require(elements.first)
    }

    static func request(
        for batch: SignalBatch = TelemetryDeckFixture.batch(),
        configuration: TelemetryDeckConfiguration = TelemetryDeckFixture.configuration()
    ) throws -> URLRequest {
        let transport = transport(configuration: configuration)
        return try transport.makeRequest(for: transport.encodedEvents(for: batch))
    }

    static func body(
        for batch: SignalBatch = TelemetryDeckFixture.batch(),
        configuration: TelemetryDeckConfiguration = TelemetryDeckFixture.configuration()
    ) throws -> Data {
        try #require(request(for: batch, configuration: configuration).httpBody)
    }

    static func bodyText(
        for batch: SignalBatch = TelemetryDeckFixture.batch(),
        configuration: TelemetryDeckConfiguration = TelemetryDeckFixture.configuration()
    ) throws -> String {
        let data = try body(for: batch, configuration: configuration)
        return try #require(String(data: data, encoding: .utf8))
    }

    static func string(_ value: Any?, _ field: String) throws -> String {
        try #require(value as? String, "\(field) must be a JSON string")
    }
}
