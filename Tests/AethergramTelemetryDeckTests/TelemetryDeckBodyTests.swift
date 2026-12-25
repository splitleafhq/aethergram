import AethergramCore
@testable import AethergramTelemetryDeck
import Foundation
import AethergramTestSupport
import Testing

/// The shape of the encoded body, read back the way the server reads it.
///
/// Every assertion here decodes `httpBody` with `JSONSerialization` rather than
/// inspecting `TelemetryDeckEvent`, because a `CodingKeys` change would keep
/// the struct assertions green while renaming every field on the wire.
@Suite("TelemetryDeck body", .tags(.wireFormat))
struct TelemetryDeckBodyTests {
    /// One partition-mapping row: a name for the failure message, the snapshot
    /// under test, and the expected `isTestMode` reading.
    struct PartitionRow {
        let name: String
        let snapshot: EnvironmentSnapshot
        let expectedIsTestMode: Bool
    }

    /// The fields the vendor's v3 page names, spelled here so the test is the
    /// contract rather than a mirror of the adapter's struct.
    static let vendorFields: Set<String> = [
        "receivedAt",
        "appID",
        "clientUser",
        "sessionID",
        "type",
        "floatValue",
        "isTestMode"
    ]

    /// Minimal `EnvironmentSnapshot` construction for the partition-mapping
    /// suite: only `channel` matters to `testPartition(for:)`, so every other
    /// field is a placeholder.
    static func snapshot(channel: RunContextChannel = .dev) -> EnvironmentSnapshot {
        EnvironmentSnapshot(
            appVersion: "1.0",
            appBuild: "1",
            modelName: "iPhone",
            platform: "iOS",
            systemMajorVersion: 18,
            systemMinorVersion: 0,
            systemPatchVersion: 0,
            channel: channel,
            region: "US",
            preferredLanguage: "en",
            appLanguage: "en"
        )
    }

    @Test("The body is a JSON array with one element per signal")
    func bodyIsAnArrayOfSignals() throws {
        let signals = [
            TelemetryDeckFixture.signal(name: "Example.Alpha.started"),
            TelemetryDeckFixture.signal(name: "Example.Alpha.finished"),
            TelemetryDeckFixture.signal(name: "Example.Beta.sent")
        ]

        let elements = try TelemetryDeckFixture.elements(for: TelemetryDeckFixture.batch(signals: signals))

        #expect(elements.count == 3)
        let types = try elements.map { try TelemetryDeckFixture.string($0["type"], "type") }
        #expect(types == ["Example.Alpha.started", "Example.Alpha.finished", "Example.Beta.sent"])
    }

    @Test("An empty batch encodes as an empty array, not null")
    func emptyBatchEncodesAsEmptyArray() throws {
        let elements = try TelemetryDeckFixture.elements(for: TelemetryDeckFixture.batch(signals: []))

        #expect(elements.isEmpty)
        #expect(try TelemetryDeckFixture.bodyText(for: TelemetryDeckFixture.batch(signals: [])) == "[]")
    }

    /// Parameters sit beside the package's fields, so one named like a field
    /// could replace it, or put a string where v3 takes a number. The signal has
    /// no `floatValue`, so its key must stay out however it is offered.
    @Test("A parameter named like one of the package's fields never reaches the event")
    func parametersNeverStandInForTheFields() throws {
        let parameters = Dictionary(uniqueKeysWithValues: Self.vendorFields.map { ($0, "from-caller") })

        let element = try TelemetryDeckFixture.element(for: TelemetryDeckFixture.signal(parameters: parameters))

        #expect(element as? [String: String] == [
            "receivedAt": TelemetryDeckFixture.instantOnTheWire,
            "appID": "test-app-id",
            "clientUser": TelemetryDeckClientUserTests.digestOfABC,
            "sessionID": "test-session",
            "type": "Example.Alpha.started",
            "isTestMode": "false"
        ])
    }

    @Test("The configured app identifier rides every element")
    func appIDRidesEveryElement() throws {
        let batch = TelemetryDeckFixture.batch(
            signals: [TelemetryDeckFixture.signal(), TelemetryDeckFixture.signal(name: "Example.Beta.sent")]
        )
        let configuration = TelemetryDeckFixture.configuration(appID: "app-42")

        let elements = try TelemetryDeckFixture.elements(for: batch, configuration: configuration)

        for element in elements {
            #expect(try TelemetryDeckFixture.string(element["appID"], "appID") == "app-42")
        }
    }

    /// The vendor's own SDK stamps the session at enqueue. One batch spans a
    /// session boundary whenever a restored queue drains after the host opened
    /// a new session, and a field read once per batch cannot encode that: both
    /// elements would carry whichever session the send found.
    @Test("Two signals from different sessions keep their own identifiers in one batch")
    func sessionsInOneBatchAreNotCollapsedToOne() throws {
        let batch = TelemetryDeckFixture.batch(signals: [
            TelemetryDeckFixture.signal(name: "Example.Alpha.started", sessionID: "session-before"),
            TelemetryDeckFixture.signal(name: "Example.Beta.sent", sessionID: "session-after")
        ])

        let elements = try TelemetryDeckFixture.elements(for: batch)

        let sessions = try elements.map { try TelemetryDeckFixture.string($0["sessionID"], "sessionID") }
        #expect(sessions == ["session-before", "session-after"])
    }

    /// v3 stores this as sent and refuses the whole batch where it is not an ISO
    /// 8601 date with a time zone, so the exact string is the assertion.
    @Test("receivedAt is the recording instant, in the vendor's documented form")
    func receivedAtIsPerSignal() throws {
        let earlier = TelemetryDeckFixture.signal(recordedAt: Date(timeIntervalSince1970: 1_000_000_000))
        let later = TelemetryDeckFixture.signal(name: "Example.Beta.sent")

        let elements = try TelemetryDeckFixture.elements(for: TelemetryDeckFixture.batch(signals: [earlier, later]))

        let stamps = try elements.map { try TelemetryDeckFixture.string($0["receivedAt"], "receivedAt") }
        #expect(stamps == ["2001-09-09T01:46:40+00:00", TelemetryDeckFixture.instantOnTheWire])
    }

    /// v3 takes the string `"true"` or `"false"` and adds no default: an event
    /// without one counts as production. The raw bytes are checked as well as
    /// the parsed value.
    @Test("isTestMode is a JSON string", arguments: [true, false])
    func isTestModeIsAString(isTestMode: Bool) throws {
        let configuration = TelemetryDeckFixture.configuration(isTestMode: isTestMode)
        let batch = TelemetryDeckFixture.batch()
        let expected = isTestMode ? "true" : "false"

        let element = try #require(
            try TelemetryDeckFixture.elements(for: batch, configuration: configuration).first
        )
        let text = try TelemetryDeckFixture.bodyText(for: batch, configuration: configuration)

        #expect(try TelemetryDeckFixture.string(element["isTestMode"], "isTestMode") == expected)
        // `TelemetryDeckFixture.string` already rejects a JSON boolean, since
        // `NSNumber as? String` does not bridge; the raw-bytes checks below
        // pin the exact wire form directly rather than relying on that cast.
        #expect(text.contains("\"isTestMode\":\"\(expected)\""))
        #expect(!text.contains("\"isTestMode\":\(expected)"))
    }

    /// The vendor's SDK derived `testMode` from `DEBUG` alone, which let a
    /// Release build on the simulator, a Release run on a developer device,
    /// and every TestFlight install post to the live partition. Only an App
    /// Store install may land in live figures; every other row here reads
    /// test, whatever the vendor's own default would have said.
    @Test(
        "Only an App Store install reads the live partition",
        arguments: [
            PartitionRow(name: "dev channel", snapshot: Self.snapshot(channel: .dev), expectedIsTestMode: true),
            PartitionRow(name: "beta channel", snapshot: Self.snapshot(channel: .beta), expectedIsTestMode: true),
            PartitionRow(name: "store channel", snapshot: Self.snapshot(channel: .store), expectedIsTestMode: false)
        ]
    )
    func partitionMatchesTheDistributionChannel(row: PartitionRow) throws {
        let isTestMode = TelemetryDeckConfiguration.testPartition(for: row.snapshot)
        #expect(
            isTestMode == row.expectedIsTestMode,
            "\(row.name) should read isTestMode == \(row.expectedIsTestMode)"
        )

        let configuration = TelemetryDeckFixture.configuration(isTestMode: isTestMode)
        let element = try #require(
            try TelemetryDeckFixture.elements(for: TelemetryDeckFixture.batch(), configuration: configuration).first
        )
        let expected = row.expectedIsTestMode ? "true" : "false"
        #expect(try TelemetryDeckFixture.string(element["isTestMode"], "isTestMode") == expected)
    }

    @Test("A present floatValue rides as a JSON number")
    func floatValueEncodesAsNumber() throws {
        let element = try TelemetryDeckFixture.element(for: TelemetryDeckFixture.signal(floatValue: 4.99))

        let value = try #require(element["floatValue"] as? Double)
        #expect(value == 4.99)
    }
}
