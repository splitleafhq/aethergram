import AethergramCore
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(os)
    import os
#endif

#if canImport(CryptoKit)
    internal import CryptoKit
#else
    internal import Crypto
#endif

/// `SignalTransport` over TelemetryDeck's documented v3 ingest API.
///
/// The whole vendor surface, and nothing else: it does not decide when to
/// send, what to retry, or whether consent exists, and it persists nothing.
/// Deleting this file leaves `AethergramCore` compiling, which is the test of
/// whether the boundary is real.
public struct TelemetryDeckTransport: SignalTransport {
    // MARK: Lifecycle

    /// - Parameter logSubsystem: The host's logging subsystem. Outcomes are the
    ///   core's to log; what this logs is the one fact only the adapter knows —
    ///   which ingest partition a build is posting to.
    /// - Parameter session: Any session but a background one. Sends are async
    ///   data tasks, which a background session refuses by raising an
    ///   exception that aborts the host. A send over one fails a precondition
    ///   first, at the same moment, with a message that names the session.
    ///   Construction does not check it, so a host that never sends keeps
    ///   running. Defaults to one ephemeral session, built once, with no
    ///   cookie store, credential store, or URL cache, so nothing the host's
    ///   `URLSession.shared` holds reaches the ingest. A host that passes its
    ///   own takes on whatever that one carries.
    public init(
        configuration: TelemetryDeckConfiguration,
        logSubsystem: String,
        session: URLSession = TelemetryDeckTransport.defaultSession
    ) {
        self.configuration = configuration
        self.session = session
        logger = Logger(subsystem: logSubsystem, category: "aethergram-telemetrydeck")
    }

    // MARK: Public

    /// Posts the batch as one request and maps the reply:
    ///
    /// | Reply | Outcome |
    /// |---|---|
    /// | 2xx | `delivered` |
    /// | 400, 401, 403, 404, 413, 422, 501, 505 | `permanent` |
    /// | Any other status, including 429 and other 5xx | `retryable` |
    /// | A response that is not HTTP | `retryable` |
    /// | A thrown error, cancellation included | `retryable` |
    /// | A batch that cannot be encoded | `permanent` |
    ///
    /// The vendor refuses a whole batch over one event of more than 1,000,000
    /// bytes, so such an event is never sent and the rest of the batch is. A
    /// batch of nothing else is `permanent`, without a request.
    ///
    /// A redirect is followed only as a POST, which is what a 307 or 308 asks
    /// for, and the target's reply is then the one mapped. A 301, 302, or 303
    /// becomes a GET with no body, so it is not followed and is itself the
    /// reply. A delegate on the host's own session still decides first.
    ///
    /// Cancellation reaches the request through `URLSession`, so an erase
    /// that cancels the drain stops a send still in flight.
    ///
    /// - Precondition: `session` has no background identifier.
    public func send(_ batch: SignalBatch) async -> TransportOutcome {
        // The data task below would abort the host anyway; this names why.
        precondition(
            session.configuration.identifier == nil,
            "TelemetryDeckTransport cannot send over a background URLSession"
        )
        let events: [Data]
        do {
            events = try encodedEvents(for: batch)
        } catch {
            // Defensive: `Signal` admits no value the encoder refuses, so this
            // is unreachable today, and a batch that ever is unencodable will
            // not become encodable on a retry.
            return .permanent(reason: "encode-failed")
        }
        let oversize = batch.signals.count - events.count
        if oversize > 0 {
            logger.error("skip count=\(oversize) reason=event-too-large")
            if events.isEmpty { return .permanent(reason: "event-too-large") }
        }
        // Which partition this build posts to, on every batch and in every
        // configuration. Carries no payload, so it is safe in a shipping build,
        // and it is the only channel that can show a Release build sending
        // `isTestMode` false.
        logger.info(
            "post count=\(events.count) testMode=\(configuration.isTestMode, privacy: .public)"
        )
        do {
            let (_, response) = try await session.data(
                for: makeRequest(for: events),
                delegate: BodyKeepingRedirects()
            )
            return Self.outcome(for: response)
        } catch let error as URLError {
            return .retryable(reason: "urlerror-\(error.code.rawValue)")
        } catch {
            return .retryable(reason: "transport-error")
        }
    }

    // MARK: Internal

    /// An ephemeral session with no cookie store, credential store, or URL
    /// cache, built once and shared by every transport that takes the default.
    ///
    /// `URLSession.shared`, the 0.3.x default, uses the process's shared
    /// `URLCache`, `HTTPCookieStorage`, `URLCredentialStorage`, and
    /// `registerClass(_:)` protocol list, so a host cookie could ride along to
    /// the ingest and an ingest reply land in the host's cache. Not public: a
    /// host holding it could invalidate it under every other transport.
    @usableFromInline static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// The vendor documents three answers: 200 means every event was accepted,
    /// 422 that nothing was stored, and 503 that the same batch is welcome
    /// later. For the rest, 400, 401, 403, 404, 413, 501, and 505 drop the
    /// batch because the vendor's SDK does at 3.0.2; everything else,
    /// including 429, other 5xx, and no response, stays queued for the core's
    /// backoff.
    static func outcome(for response: URLResponse) -> TransportOutcome {
        guard let http = response as? HTTPURLResponse else { return .retryable(reason: "non-http-response") }
        if (200 ... 299).contains(http.statusCode) { return .delivered }
        switch http.statusCode {
        case 400, 401, 403, 404, 413, 422, 501, 505:
            return .permanent(reason: "http-\(http.statusCode)")
        default:
            return .retryable(reason: "http-\(http.statusCode)")
        }
    }

    func makeRequest(for events: [Data]) -> URLRequest {
        var request = URLRequest(url: configuration.ingestURL)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("[".utf8) + Data(events.joined(separator: Data(",".utf8))) + Data("]".utf8)
        return request
    }

    /// Each signal as the vendor's JSON object, without those over its size.
    /// Encoded one by one, because the limit is per event.
    func encodedEvents(for batch: SignalBatch) throws -> [Data] {
        // Hashed on the client as the vendor's SDK hashes it, then salted and
        // hashed again on the server.
        let clientUser = Self.sha256(batch.clientUser + configuration.salt)
        return try batch.signals.map { signal in
            // v3 takes an event without a type, and does not say it takes an
            // empty one.
            let name = TelemetryDeckWireNames.signalName(for: signal.name)
            return try Self.encoder.encode(TelemetryDeckEvent(
                receivedAt: signal.recordedAt,
                appID: configuration.appID,
                clientUser: clientUser,
                sessionID: signal.sessionID,
                type: name.isEmpty ? nil : name,
                floatValue: signal.floatValue,
                isTestMode: configuration.isTestMode ? "true" : "false",
                parameters: TelemetryDeckWireNames.payload(from: signal.parameters)
            ))
        }.filter { $0.count <= Self.maximumEventSize }
    }

    // MARK: Private

    /// "Each event may be at most 1,000,000 bytes when serialized as JSON."
    private static let maximumEventSize = 1_000_000

    /// The form of the vendor's own example, `2026-09-24T10:15:00+00:00`.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        encoder.dateEncodingStrategy = .formatted(formatter)
        return encoder
    }()

    private let configuration: TelemetryDeckConfiguration
    /// Internal rather than private so a test can see which one the default is.
    let session: URLSession
    private let logger: Logger

    private static func sha256(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Follows no redirect that leaves the batch behind.
///
/// Given to the one task rather than to a session, because the session may be
/// the host's and its delegate cannot be replaced. The task still asks that
/// delegate about everything not answered here.
private final class BodyKeepingRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let follow: @Sendable (URLRequest?) -> Void = { next in
            completionHandler(next?.httpMethod == "POST" ? next : nil)
        }
        // Answering here keeps the question from the host's delegate, which may
        // refuse a redirect this would follow, or post the batch again itself.
        guard let host = session.delegate as? any URLSessionTaskDelegate else { return follow(request) }
        #if canImport(ObjectiveC)
            let asked: Void? = host.urlSession?(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: request,
                completionHandler: follow
            )
            if asked == nil { follow(request) }
        #else
            host.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: request,
                completionHandler: follow
            )
        #endif
    }
}

/// One element of the v3 ingest array: the vendor's fields, spelled exactly as
/// it spells them, with the parameters beside them.
struct TelemetryDeckEvent: Encodable {
    // MARK: Internal

    let receivedAt: Date
    let appID: String
    let clientUser: String
    let sessionID: String
    let type: String?
    let floatValue: Double?
    let isTestMode: String
    let parameters: [String: String]

    func encode(to encoder: any Encoder) throws {
        // A parameter named like a field is left out, also where the field is
        // absent: a string under `floatValue` is not the number v3 takes.
        try parameters.filter { Field(rawValue: $0.key) == nil }.encode(to: encoder)
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(receivedAt, forKey: .receivedAt)
        try fields.encode(appID, forKey: .appID)
        try fields.encode(clientUser, forKey: .clientUser)
        try fields.encode(sessionID, forKey: .sessionID)
        try fields.encodeIfPresent(type, forKey: .type)
        try fields.encodeIfPresent(floatValue, forKey: .floatValue)
        try fields.encode(isTestMode, forKey: .isTestMode)
    }

    // MARK: Private

    private enum Field: String, CodingKey {
        case receivedAt, appID, clientUser, sessionID, type, floatValue, isTestMode
    }
}
