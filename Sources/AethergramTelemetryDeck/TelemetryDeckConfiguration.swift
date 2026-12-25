import AethergramCore
import Foundation

/// Everything vendor-specific about a TelemetryDeck destination.
///
/// It lives here rather than on `AethergramConfiguration` because none of it
/// means anything to a second backend: the core decides when to send, this
/// decides where.
public struct TelemetryDeckConfiguration: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - appID: The dashboard's app identifier. A public value that ships in
    ///     every binary by vendor convention, comparable to a tracking id.
    ///   - salt: Mixed into the client identifier before hashing. Defaults to
    ///     empty, which is the SDK's own default — changing it re-buckets every
    ///     existing user, so it stays empty for continuity, not by oversight.
    ///   - namespace: The organization's namespace, from the vendor's
    ///     dashboard. It is part of the address, and v3 has none without it.
    ///   - baseURL: The ingest host. Defaults to `defaultBaseURL`; the path
    ///     is built onto it by `ingestURL`.
    ///   - isTestMode: No default. A silent DEBUG-only default is exactly the
    ///     defect this replaced (Release simulator and TestFlight builds posted
    ///     to the live partition); every caller derives this explicitly, from
    ///     `testPartition(for:)`.
    ///
    /// - Precondition: `baseURL`'s scheme is `https`, in any case. Anything
    ///   else traps here, at construction: an `http` base would post every
    ///   signal, the hashed user included, in cleartext.
    /// - Precondition: `namespace` is one or more ASCII letters, digits, `.`,
    ///   `_`, or `-`, and is not `w`, which the vendor keeps for websites.
    ///   Anything else traps here: v3 refuses every batch sent to it, and a
    ///   refused batch is dropped.
    public init(
        appID: String,
        salt: String = "",
        namespace: String,
        baseURL: URL = TelemetryDeckConfiguration.defaultBaseURL,
        isTestMode: Bool
    ) {
        precondition(
            baseURL.scheme?.lowercased() == "https",
            "TelemetryDeckConfiguration.baseURL must use https"
        )
        precondition(
            !namespace.isEmpty && TelemetryDeckWireNames.isAllowed(namespace) && namespace != "w",
            "TelemetryDeckConfiguration.namespace must be the dashboard's: letters, digits, '.', '_', '-', and not 'w'"
        )
        self.appID = appID
        self.salt = salt
        self.namespace = namespace
        self.baseURL = baseURL
        self.isTestMode = isTestMode
    }

    // MARK: Public

    /// The vendor's documented ingest host.
    public static let defaultBaseURL: URL = {
        guard let url = URL(string: "https://nom.telemetrydeck.com") else {
            preconditionFailure("TelemetryDeck ingest host is a compile-time literal and must parse")
        }
        return url
    }()

    /// The dashboard's app identifier, sent on every signal.
    public let appID: String
    /// Appended to the client identifier before it is hashed.
    public let salt: String
    /// The organization's namespace, the last component of `ingestURL`.
    public let namespace: String
    /// The ingest host `ingestURL` is built on.
    public let baseURL: URL
    /// Whether signals go to the vendor's test partition. Sent on every
    /// signal.
    public let isTestMode: Bool

    /// `v3/{namespace}/` on `baseURL`, the vendor's documented address.
    ///
    /// The path is assembled explicitly rather than through `appending(path:)`
    /// because Foundation 6.2 and 6.3 disagree on that call's separator
    /// handling: with a base URL already ending in a slash, one doubles the
    /// separator and the other does not. Writing each separator exactly once
    /// here makes the URL identical on every Foundation. Every trailing slash
    /// is stripped rather than one, so a base ending in `//` cannot leave a
    /// doubled separator behind. Work happens on the *encoded* path so an
    /// encoded base segment survives verbatim; the namespace holds nothing
    /// that needs encoding.
    ///
    /// A base URL carrying a query or fragment is outside this configuration's
    /// contract; both ride through onto the ingest URL untouched.
    public var ingestURL: URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            preconditionFailure("An absolute base URL must decompose into URLComponents")
        }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.percentEncodedPath = path + "/v3/\(namespace)/"
        guard let url = components.url else {
            preconditionFailure("Appending an encoded path to absolute components must recompose")
        }
        return url
    }

    /// Maps a vendor-neutral `EnvironmentSnapshot` to this vendor's Test Mode
    /// flag: only an App Store install may land in live figures, because that
    /// is the only channel `EnvironmentSnapshot` reports as real usage rather
    /// than a developer, CI, or beta run.
    ///
    /// The vendor's own SDK derived the same flag from `DEBUG` alone, which is
    /// what let a Release build on the simulator, a Release run on a developer
    /// device, and every TestFlight install post to the live partition and
    /// burn quota. `.store` is the one case `EnvironmentSnapshot.channel`
    /// reaches only after ruling out debug, simulator, macOS, and TestFlight,
    /// so anything else already covers every one of those cases.
    public static func testPartition(for snapshot: EnvironmentSnapshot) -> Bool {
        snapshot.channel != .store
    }
}
