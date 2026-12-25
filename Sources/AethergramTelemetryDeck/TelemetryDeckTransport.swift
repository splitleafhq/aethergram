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

/// `SignalTransport` over TelemetryDeck's documented v2 ingest API.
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
        let request: URLRequest
        do {
            request = try makeRequest(for: batch)
        } catch {
            // Defensive: `Signal` admits no value the encoder refuses, so this
            // is unreachable today, and a batch that ever is unencodable will
            // not become encodable on a retry.
            return .permanent(reason: "encode-failed")
        }
        // Which partition this build posts to, on every batch and in every
        // configuration. Carries no payload, so it is safe in a shipping build,
        // and it is the only channel that can show a Release build sending
        // `isTestMode` false.
        logger.info(
            "post count=\(batch.signals.count) testMode=\(configuration.isTestMode, privacy: .public)"
        )
        do {
            let (_, response) = try await session.data(for: request, delegate: BodyKeepingRedirects())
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

    /// Status handling mirrors the SDK's own table so the swap does not change
    /// which failures cost signals. The vendor's ingest API documents no status
    /// contract; 400, 401, 403, 404, 413, 422, 501, and 505 drop the batch
    /// because the SDK's own `disposition()` treats them as permanent —
    /// everything else, including 429, other 5xx, and no response, stays
    /// queued for the core's backoff.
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

    func makeRequest(for batch: SignalBatch) throws -> URLRequest {
        var request = URLRequest(url: configuration.ingestURL)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.encoder.encode(bodies(for: batch))
        return request
    }

    func bodies(for batch: SignalBatch) -> [TelemetryDeckSignalBody] {
        // Hashed on the client, then hashed and salted again server-side. The
        // salt stays the SDK's default so an install keeps the same user hash
        // across the transport swap.
        let clientUser = Self.sha256(batch.clientUser + configuration.salt)
        return batch.signals.map { signal in
            TelemetryDeckSignalBody(
                receivedAt: signal.recordedAt,
                appID: configuration.appID,
                clientUser: clientUser,
                sessionID: signal.sessionID,
                type: TelemetryDeckWireNames.signalName(for: signal.name),
                floatValue: signal.floatValue,
                payload: TelemetryDeckWireNames.payload(from: signal.parameters),
                isTestMode: configuration.isTestMode ? "true" : "false"
            )
        }
    }

    // MARK: Private

    /// The vendor's ingest parses this exact format; ISO8601 with fractional
    /// seconds is rejected, so the formatter is pinned rather than defaulted.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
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

/// One element of the v2 ingest array. Field names are the vendor's, spelled
/// exactly, because they are the wire contract.
///
/// The encoding is synthesised, as the vendor's own body's is: the property
/// names are the wire names, and a nil `floatValue` leaves its key out.
struct TelemetryDeckSignalBody: Encodable {
    let receivedAt: Date
    let appID: String
    let clientUser: String
    let sessionID: String
    let type: String
    let floatValue: Double?
    let payload: [String: String]
    let isTestMode: String
}
