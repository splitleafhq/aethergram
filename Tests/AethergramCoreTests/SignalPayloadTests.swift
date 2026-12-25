@testable import AethergramCore
import Foundation
import AethergramTestSupport
import Testing

/// What actually rides on a signal: the authored default payload, the
/// clock-derived fields, the retention counters, and the consumer's own
/// parameters on top of all three.
@Suite("Signal payload", .tempDirectory, .tags(.wireFormat))
struct SignalPayloadTests {
    /// A named case rather than a tuple: booleans and a path in positional form
    /// is exactly the shape that gets silently transposed on edit.
    struct NonShippingBuild {
        static let all: [NonShippingBuild] = [
            NonShippingBuild(isDebug: true, isSimulator: false, receipt: "/x/receipt"),
            NonShippingBuild(isDebug: false, isSimulator: true, receipt: "/x/receipt"),
            NonShippingBuild(isDebug: false, isSimulator: true, receipt: "/x/sandboxReceipt")
        ]

        let isDebug: Bool
        let isSimulator: Bool
        let receipt: String
    }

    /// Stands in for `Bundle.appStoreReceiptURL`, which cannot be pointed at a
    /// device layout from a macOS host. Distinct per bundle, so an assertion
    /// can tell whose receipt was read.
    static func fakeReceipt(_ bundle: URL) -> URL? {
        bundle.appending(path: "StoreKit").appending(path: "receipt")
    }

    /// 2026-01-03 15:00 UTC is a Saturday, so the weekend flag has a value the
    /// assertion can name rather than merely echo.
    @Test("A signal carries the environment, the calendar fields, and the counters")
    func recordedSignalCarriesEveryDefaultLayer() async throws {
        let directory = try #require(TestTempDirectory.url)
        let saturday = try testDate(year: 2026, month: 1, day: 3, hour: 15)
        let seed = RetentionRecord(
            firstSessionDay: "2026-01-01",
            totalSessionsCount: 4,
            // Four opened, four finished: the average divides by the finished
            // ones, so a seed without this reads as the no-data sentinel.
            completedSessionsCount: 4,
            distinctDaysUsed: ["2026-01-01", "2026-01-03"],
            totalSessionSeconds: 80,
            previousSessionSeconds: 12
        )
        let fixture = makeFixture(
            directory: directory,
            retention: SpyRetentionStore(seed: seed),
            environment: ["env.key": "env-value", PayloadKey.appVersion: "1.2.3"],
            now: fixedClock(at: saturday)
        )

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("alpha")
        await fixture.recorder.flushAndWait()

        let signal = try #require(fixture.transport.sentSignals.first)
        #expect(signal.recordedAt == saturday)
        #expect(signal.parameters["env.key"] == "env-value")
        #expect(signal.parameters[PayloadKey.calendarHourOfDay] == "15")
        #expect(signal.parameters[PayloadKey.calendarDayOfWeek] == "6")
        #expect(signal.parameters[PayloadKey.calendarIsWeekend] == "true")
        #expect(signal.parameters[PayloadKey.acquisitionFirstSessionDate] == "2026-01-01")
        #expect(signal.parameters[PayloadKey.retentionTotalSessionsCount] == "4")
        #expect(signal.parameters[PayloadKey.retentionDistinctDaysUsed] == "2")
        #expect(signal.parameters[PayloadKey.retentionDistinctDaysUsedLastMonth] == "2")
        #expect(signal.parameters[PayloadKey.retentionAverageSessionSeconds] == "20")
        #expect(signal.parameters[PayloadKey.retentionPreviousSessionSeconds] == "12")
        // The environment is read once per process, not once per signal.
        #expect(fixture.environmentCalls.count == 1)
    }

    /// The package's defaults are context; a caller that names the same key
    /// means the more specific thing, so the caller wins.
    @Test("A caller parameter beats the package default on the same key")
    func callerParametersWinOverPackageDefaults() async throws {
        let directory = try #require(TestTempDirectory.url)
        let saturday = try testDate(year: 2026, month: 1, day: 3, hour: 15)
        let seed = RetentionRecord(firstSessionDay: "2026-01-01", totalSessionsCount: 1)
        let fixture = makeFixture(
            directory: directory,
            retention: SpyRetentionStore(seed: seed),
            environment: [PayloadKey.appVersion: "package-default"],
            now: fixedClock(at: saturday)
        )

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record(
            "alpha",
            parameters: [
                PayloadKey.appVersion: "caller-wins",
                PayloadKey.calendarHourOfDay: "99",
                PayloadKey.retentionTotalSessionsCount: "999",
                PayloadKey.sdkName: "caller-wins"
            ]
        )
        await fixture.recorder.flushAndWait()

        let signal = try #require(fixture.transport.sentSignals.first)
        #expect(signal.parameters[PayloadKey.appVersion] == "caller-wins")
        #expect(signal.parameters[PayloadKey.calendarHourOfDay] == "99")
        #expect(signal.parameters[PayloadKey.retentionTotalSessionsCount] == "999")
        // The identity is a package default like any other: stamped so an
        // environment override cannot drop it, not so a caller cannot name it.
        #expect(signal.parameters[PayloadKey.sdkName] == "caller-wins")
    }

    /// `sdk.name`, `sdk.version` and `sdk.nameAndVersion` are promised on every
    /// signal, and the authored payload is the host's to replace. A host that
    /// overrides it drops nothing, because the package stamps its own identity
    /// rather than reading it back out of the environment.
    ///
    /// Both arms are known-bad input: the empty one proves the fields are not
    /// merely inherited, the contradicting one proves the stamp is applied over
    /// the environment rather than under it.
    @Test(
        "An environment override cannot drop the package identity",
        arguments: [
            [:],
            [
                PayloadKey.sdkName: "not-us",
                PayloadKey.sdkVersion: "0.0.0",
                PayloadKey.sdkNameAndVersion: "not-us 0.0.0"
            ]
        ] as [[String: String]]
    )
    func environmentOverrideCannotDropThePackageIdentity(environment: [String: String]) async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 1, day: 5)
        let fixture = makeFixture(
            directory: directory,
            environment: environment,
            now: steppingClock(from: start)
        )

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("alpha")
        await fixture.recorder.flushAndWait()

        let signal = try #require(fixture.transport.sentSignals.first)
        #expect(signal.parameters[PayloadKey.sdkName] == "Aethergram")
        #expect(signal.parameters[PayloadKey.sdkVersion] == Aethergram.version)
        #expect(signal.parameters[PayloadKey.sdkNameAndVersion] == Aethergram.nameAndVersion)
    }

    @Test("A weekday signal reports its local hour and weekday, and clears the weekend flag")
    func weekdaySignalReportsLocalHour() async throws {
        let directory = try #require(TestTempDirectory.url)
        let monday = try testDate(year: 2026, month: 1, day: 5, hour: 9)
        let fixture = makeFixture(directory: directory, now: fixedClock(at: monday))

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("alpha")
        await fixture.recorder.flushAndWait()

        let signal = try #require(fixture.transport.sentSignals.first)
        #expect(signal.parameters[PayloadKey.calendarHourOfDay] == "9")
        #expect(signal.parameters[PayloadKey.calendarDayOfWeek] == "1")
        #expect(signal.parameters[PayloadKey.calendarIsWeekend] == "false")
    }

    /// A device calendar whose locale keeps a Friday-Saturday weekend.
    static let fridaySaturdayWeekend: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_IL")
        calendar.timeZone = TimeZone(identifier: "Asia/Jerusalem") ?? .gmt
        return calendar
    }()

    /// The vendor numbers the day of week as ISO 8601 does and defines
    /// `isWeekend` as Saturday or Sunday. The locale's own weekend is a
    /// different answer wherever it is not those two days: under a
    /// Friday-Saturday weekend, a Friday would report weekend and a Sunday a
    /// weekday.
    @Test(
        "The day of week is ISO numbered, and the weekend is Saturday and Sunday whatever the locale's is",
        arguments: [
            (2, "5", "false"),
            (3, "6", "true"),
            (4, "7", "true"),
            (5, "1", "false")
        ]
    )
    func weekdayIsISONumberedAndTheWeekendIsSaturdayAndSunday(
        dayOfJanuary: Int,
        dayOfWeek: String,
        isWeekend: String
    ) throws {
        let calendar = Self.fridaySaturdayWeekend
        func noon(_ day: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: day, hour: 12)))
        }
        // Friday 2026-01-02 and Sunday 2026-01-04 are where the two answers
        // part. Without the locale's weekend in place this proves nothing.
        try #require(calendar.firstWeekday == 1)
        try #require(calendar.isDateInWeekend(noon(2)))
        try #require(!calendar.isDateInWeekend(noon(4)))

        let parameters = try EnvironmentSnapshot.calendarParameters(at: noon(dayOfJanuary), calendar: calendar)

        #expect(parameters[PayloadKey.calendarDayOfWeek] == dayOfWeek)
        #expect(parameters[PayloadKey.calendarIsWeekend] == isWeekend)

        // The week above starts on Sunday. The number must not move with a
        // locale whose week starts on Monday either.
        var mondayFirst = calendar
        mondayFirst.locale = Locale(identifier: "de_DE")
        mondayFirst.firstWeekday = 2
        let fromMondayFirst = try EnvironmentSnapshot.calendarParameters(at: noon(dayOfJanuary), calendar: mondayFirst)
        #expect(fromMondayFirst[PayloadKey.calendarDayOfWeek] == dayOfWeek)
        #expect(fromMondayFirst[PayloadKey.calendarIsWeekend] == isWeekend)
    }

    /// The prefix lets one dashboard hold several surfaces. Presets bypass it:
    /// their names are the package's, and a prefixed preset would not join with
    /// anything an adapter maps.
    @Test("The prefix applies to consumer signals and never to presets")
    func signalPrefixSkipsPresetSignals() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 1, day: 5)
        let fixture = makeFixture(
            directory: directory,
            configuration: testConfiguration(signalPrefix: "prefix."),
            now: steppingClock(from: start)
        )

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("thing.happened")
        fixture.recorder.recordPurchaseCompleted(
            PurchaseDetails(
                productID: "p1",
                countryCode: "US",
                currencyCode: "USD",
                isSubscription: true,
                price: 4.99
            )
        )
        fixture.recorder.recordError(id: "decode.failure")
        fixture.recorder.recordNewInstallDetected()
        await fixture.recorder.flushAndWait()

        #expect(fixture.transport.sentSignalNames == [
            "prefix.thing.happened",
            PresetSignal.purchaseCompleted.rawValue,
            PresetSignal.errorOccurred.rawValue,
            PresetSignal.newInstallDetected.rawValue
        ])
    }

    @Test("The error preset carries the consumer's id under the canonical key")
    func errorPresetCarriesTheIdentifier() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 1, day: 5)
        let fixture = makeFixture(directory: directory, now: steppingClock(from: start))

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.recordError(id: "decode.failure", parameters: ["stage": "restore"])
        await fixture.recorder.flushAndWait()

        let signal = try #require(fixture.transport.sentSignals.first)
        #expect(signal.parameters[PayloadKey.errorID] == "decode.failure")
        #expect(signal.parameters["stage"] == "restore")
        #expect(signal.floatValue == nil)
    }

    @Test("PurchaseDetails emits its three required fields, plus currency when present")
    func purchaseDetailsParameterShape() {
        let subscription = PurchaseDetails(
            productID: "p1",
            countryCode: "US",
            currencyCode: "USD",
            isSubscription: true,
            price: 4.99
        )
        #expect(subscription.parameters == [
            PayloadKey.purchaseType: "subscription",
            PayloadKey.purchaseCountryCode: "US",
            PayloadKey.purchaseProductID: "p1",
            PayloadKey.purchaseCurrencyCode: "USD"
        ])

        let oneTime = PurchaseDetails(
            productID: "p2",
            countryCode: "JP",
            currencyCode: nil,
            isSubscription: false,
            price: nil
        )
        #expect(oneTime.parameters == [
            PayloadKey.purchaseType: "one-time-purchase",
            PayloadKey.purchaseCountryCode: "JP",
            PayloadKey.purchaseProductID: "p2"
        ])
    }

    /// 1200 JPY leaves as 1200, not as a dollar figure. The SDK this package
    /// replaces carried a hardcoded rate table that silently under-reports, and
    /// the native amount plus its currency code is what replaces it.
    @Test("A purchase price rides floatValue unconverted")
    func purchasePriceRidesFloatValueWithoutConversion() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 1, day: 5)
        let fixture = makeFixture(directory: directory, now: steppingClock(from: start))

        fixture.recorder.updateConsent(.granted)
        fixture.recorder.recordPurchaseCompleted(
            PurchaseDetails(
                productID: "p1",
                countryCode: "JP",
                currencyCode: "JPY",
                isSubscription: false,
                price: 1200
            )
        )
        await fixture.recorder.flushAndWait()

        let signal = try #require(fixture.transport.sentSignals.first)
        #expect(signal.floatValue == 1200)
        #expect(signal.parameters[PayloadKey.purchaseCurrencyCode] == "JPY")
        #expect(signal.parameters[PayloadKey.purchaseCountryCode] == "JP")
    }

    /// Regression, caught by the first sim walk of this transport rather than
    /// by any static check: a simulator names its receipt `receipt`, so reading
    /// the name alone reported every simulator run as an App Store install.
    /// `runContext.channel` exists to separate real usage from ours, so that
    /// answer put a developer's own device inside every App Store filter.
    @Test(
        "Debug and simulator builds claim neither distribution channel",
        arguments: NonShippingBuild.all
    )
    func developmentBuildsClaimNoChannel(build: NonShippingBuild) {
        let channel = EnvironmentSnapshot.buildChannel(
            isDebug: build.isDebug,
            isSimulator: build.isSimulator,
            receipts: [URL(filePath: build.receipt)]
        )
        #expect(channel == .dev)
    }

    /// An installed build can be told where its receipt is while no file is
    /// there, so requiring the file reported TestFlight installs of an
    /// extension as `dev`. None of these paths exists. An unrecognised name
    /// stays `dev`, because a wrong `store` pollutes live figures for good,
    /// and two receipts are an extension's, its own and its containing app's.
    @Test("A shipping build's channel is the receipt's name, whether or not the file exists", arguments: [
        (["/absent/StoreKit/sandboxReceipt"], RunContextChannel.beta),
        (["/absent/StoreKit/receipt"], .store),
        ([], .dev),
        (["/absent/StoreKit/sandboxReceipt.old"], .dev),
        (["/absent/StoreKit/receipt.old"], .dev),
        (["/absent/sandboxReceipt/unknown"], .dev),
        (["/absent/StoreKit/receipt", "/absent/StoreKit/sandboxReceipt"], .beta),
        (["/absent/StoreKit/sandboxReceipt", "/absent/StoreKit/receipt"], .beta)
    ])
    func shippingBuildChannelComesFromTheReceiptName(paths: [String], expected: RunContextChannel) {
        let channel = EnvironmentSnapshot.buildChannel(
            isDebug: false,
            isSimulator: false,
            receipts: paths.map { URL(filePath: $0) }
        )
        #expect(channel == expected)
    }

    /// Either bundle may be the only one that names the receipt, so both are
    /// asked.
    /// ExtensionKit embeds under `Extensions/` rather than `PlugIns/`, so only
    /// the grandparent is checked.
    @Test("An app extension reads its containing app's receipt and its own", arguments: ["PlugIns", "Extensions"])
    func appExtensionReadsBothReceipts(embeddedIn directory: String) {
        let app = URL(filePath: "/private/var/containers/Bundle/Application/ABC/Host.app")
        let extensionBundle = app.appending(path: directory).appending(path: "Widget.appex")

        let resolved = EnvironmentSnapshot.receiptURLs(forBundleAt: extensionBundle, receiptURL: Self.fakeReceipt)

        #expect(resolved == [app, extensionBundle].compactMap(Self.fakeReceipt))
    }

    @Test("An app bundle and an unrecognised layout both read their own receipt", arguments: [
        "/private/var/containers/Bundle/Application/ABC/Host.app",
        "/Widget.appex",
        "/private/var/containers/Loose/PlugIns/Widget.appex",
        "/private/var/containers/Bundle/Application/ABC/Host.app/Widget.appex"
    ])
    func unrecognisedLayoutsReadTheirOwnReceipt(path: String) {
        let bundle = URL(filePath: path)

        let resolved = EnvironmentSnapshot.receiptURLs(forBundleAt: bundle, receiptURL: Self.fakeReceipt)

        #expect(resolved == [bundle].compactMap(Self.fakeReceipt))
    }

    @Test("An extension whose containing app yields no receipt keeps its own")
    func extensionFallsBackWhenContainingAppHasNoReceipt() {
        let app = URL(filePath: "/private/var/containers/Bundle/Application/ABC/Host.app")
        let extensionBundle = app.appending(path: "PlugIns").appending(path: "Widget.appex")

        let resolved = EnvironmentSnapshot.receiptURLs(forBundleAt: extensionBundle) { url in
            url == extensionBundle ? Self.fakeReceipt(url) : nil
        }

        #expect(resolved == [extensionBundle].compactMap(Self.fakeReceipt))
    }

    /// Asserts the key *set*, not a sample of it, so a field the audit dropped
    /// cannot quietly reappear without failing here.
    ///
    /// The package's identity is not among them: it is stamped per signal by
    /// the recorder, so that a host replacing this payload cannot drop it.
    @Test("The environment snapshot emits exactly its declared keys")
    func environmentSnapshotEmitsExactlyItsDeclaredKeys() {
        let snapshot = EnvironmentSnapshot(
            appVersion: "1.2",
            appBuild: "34",
            modelName: "iPhone17,1",
            platform: "iOS",
            systemMajorVersion: 26,
            systemMinorVersion: 1,
            systemPatchVersion: 2,
            channel: .store,
            region: "US",
            preferredLanguage: "de",
            appLanguage: "en"
        )

        let expected: Set<String> = [
            PayloadKey.appVersion,
            PayloadKey.appBuild,
            PayloadKey.appVersionAndBuild,
            PayloadKey.deviceModelName,
            PayloadKey.devicePlatform,
            PayloadKey.deviceSystemVersion,
            PayloadKey.deviceSystemMajorMinorVersion,
            PayloadKey.deviceSystemMajorVersion,
            PayloadKey.runContextChannel,
            PayloadKey.runContextLanguage,
            PayloadKey.userPreferenceRegion,
            PayloadKey.userPreferenceLanguage
        ]
        #expect(Set(snapshot.parameters.keys) == expected)
        #expect(snapshot.parameters.count == expected.count)
        #expect(snapshot.parameters[PayloadKey.appVersionAndBuild] == "1.2 (build 34)")
        #expect(snapshot.parameters[PayloadKey.runContextChannel] == "store")
        // One stored version, three bare granularities derived from it.
        #expect(snapshot.parameters[PayloadKey.deviceSystemVersion] == "26.1.2")
        #expect(snapshot.parameters[PayloadKey.deviceSystemMajorMinorVersion] == "26.1")
        #expect(snapshot.parameters[PayloadKey.deviceSystemMajorVersion] == "26")
        #expect(snapshot.parameters[PayloadKey.userPreferenceLanguage] == "de")
        #expect(snapshot.parameters[PayloadKey.runContextLanguage] == "en")
    }

    // Not on Linux, which has no Mac to name.
    #if os(macOS)
        /// `uname` names the processor on a Mac, so every one of them reported
        /// `arm64` or `x86_64` as its model.
        @Test("A Mac reports its model, not its processor")
        func macReportsItsModel() {
            let model = EnvironmentSnapshot.current().modelName
            #expect(model.contains("Mac"), "\(model) names no Mac")
        }
    #endif

    /// The vendor defines the user's language as the one they most prefer on
    /// the device, which the app may not be localized in, and the run
    /// context's as the one the app runs in. Read from the locale alone, both
    /// are the app's, so a device set to German reads as English in an app
    /// with no German localization.
    @Test(
        "The user's language is the device's first preference, not the app's",
        arguments: [
            (["de-DE", "en-US"], "de"),
            (["zh-Hans-CN"], "zh"),
            (["pt_BR"], "pt"),
            ([], "")
        ] as [([String], String)]
    )
    func userLanguageIsTheDevicePreference(preferredLanguages: [String], expected: String) {
        let snapshot = EnvironmentSnapshot.current(
            locale: Locale(identifier: "en_IL"),
            preferredLanguages: preferredLanguages
        )

        #expect(snapshot.parameters[PayloadKey.userPreferenceLanguage] == expected)
        #expect(snapshot.parameters[PayloadKey.runContextLanguage] == "en")
    }

    /// A process can outlive a flight. Both instants are the same one, just
    /// after midnight on Monday in New York and still Sunday in Los Angeles.
    /// The process's default zone stands in for the device's: a change to
    /// either replaces the calendar `Calendar.current` answers with. No other
    /// test may read that calendar, which this moves for the whole process.
    @Test("A recorder given no calendar follows a change of time zone")
    func defaultCalendarFollowsTheTimeZone() async throws {
        let directory = try #require(TestTempDirectory.url)
        let transport = SpyTransport()
        let retention = SpyRetentionStore()
        let instant = try testDate(year: 2026, month: 12, day: 21, hour: 5)
        let recorder = SignalRecorder(
            configuration: testConfiguration(transmitInterval: 3600),
            transport: transport,
            queueStorage: RecordingQueueStorage(directory: directory),
            retentionStore: retention,
            clientUserProvider: { "client-user" },
            environmentProvider: { [:] },
            now: fixedClock(at: instant)
        )
        recorder.updateConsent(.granted)

        do {
            // Put back before the wait, so the change lasts for one synchronous stretch.
            let original = NSTimeZone.default
            defer { NSTimeZone.default = original }
            for zone in ["America/New_York", "America/Los_Angeles", "America/New_York"] {
                NSTimeZone.default = try #require(TimeZone(identifier: zone))
                recorder.beginSession()
                recorder.record("alpha")
                recorder.endSession()
            }
        }
        await recorder.flushAndWait()

        let sent = transport.sentSignals.map(\.parameters)
        #expect(sent.map { $0[PayloadKey.calendarHourOfDay] } == ["0", "21", "0"])
        #expect(sent.map { $0[PayloadKey.calendarDayOfWeek] } == ["1", "7", "1"])
        #expect(sent.map { $0[PayloadKey.calendarIsWeekend] } == ["false", "true", "false"])
        #expect(retention.saved.last?.firstSessionDay == "2026-12-21")
        #expect(retention.saved.last?.distinctDaysUsed == ["2026-12-21", "2026-12-20"])
    }

    @Test("Calendar parameters are the only clock-derived fields")
    func calendarParametersCoverHourDayAndWeekendOnly() throws {
        let saturday = try testDate(year: 2026, month: 1, day: 3, hour: 15)
        let parameters = EnvironmentSnapshot.calendarParameters(at: saturday, calendar: testCalendar)

        #expect(parameters == [
            PayloadKey.calendarHourOfDay: "15",
            PayloadKey.calendarDayOfWeek: "6",
            PayloadKey.calendarIsWeekend: "true"
        ])
    }
}
