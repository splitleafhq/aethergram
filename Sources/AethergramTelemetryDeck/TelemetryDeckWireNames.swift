import AethergramCore
import Foundation

/// The adapter's whole reason to exist: canonical package names on one side,
/// vendor wire names on the other.
///
/// Keeping the table here is what lets `AethergramCore` stay free of the
/// string `TelemetryDeck` while dashboards built against the vendor's field
/// names keep resolving after the SDK is gone. A chart reading
/// `TelemetryDeck.Retention.totalSessionsCount` does not learn that the
/// counter is now ours.
///
/// Anything absent from a table is the consumer's own, and keeps its name but
/// for the characters v3 refuses.
enum TelemetryDeckWireNames {
    // MARK: Internal

    static func signalName(for name: String) -> String {
        presetSignalNames[name] ?? cleaned(name)
    }

    /// Whether v3 takes every character of a type, a key, or a namespace. The
    /// vendor's page says letters and digits; its SDK, at 3.0.2, reads that as
    /// ASCII ones.
    static func isAllowed(_ name: String) -> Bool {
        name.unicodeScalars.allSatisfy(isAllowed)
    }

    /// Three passes, because one would let dictionary order, which differs per
    /// process, pick the winner where two keys end up as one name. A caller key
    /// already spelled as a wire name beats the package key mapped onto it: the
    /// core's rule is that consumer parameters win, and every unmapped key is
    /// the consumer's. The rest is the vendor's SDK's own answer at 3.0.2: a
    /// key v3 takes as it is beats one that had to be cleaned, the first of two
    /// cleaned ones in sorted order stays, and an empty key is left out.
    static func payload(from parameters: [String: String]) -> [String: String] {
        var mapped: [String: String] = [:]
        mapped.reserveCapacity(parameters.count)
        for (key, value) in parameters {
            guard let wireName = parameterKeys[key] else { continue }
            mapped[wireName] = wireValue(forKey: key, value: value)
            // Dashboards built on the vendor's own isTestFlight flag keep
            // resolving after the collapse to one channel field. Emitted for
            // every channel, not only beta: a chart that groups or filters on
            // `isTestFlight == false` needs dev and store to send the field
            // reading false, not to omit it and read as missing.
            if key == PayloadKey.runContextChannel {
                let isBeta = value == RunContextChannel.beta.rawValue
                mapped[legacyIsTestFlightWireName] = isBeta ? "true" : "false"
            }
        }
        for (key, value) in parameters where parameterKeys[key] == nil && isAllowed(key) {
            mapped[key] = value
        }
        for (key, value) in parameters.sorted(by: { $0.key < $1.key }) where !isAllowed(key) {
            let name = cleaned(key)
            if mapped[name] == nil { mapped[name] = value }
        }
        mapped[""] = nil
        return mapped
    }

    // MARK: Private

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A" ... "Z", "a" ... "z", "0" ... "9", ".", "_", "-":
            true
        default:
            false
        }
    }

    /// v3 refuses the whole batch over a character it does not take, where v2
    /// replaced the ones in a key with `_` on the server.
    private static func cleaned(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { isAllowed($0) ? $0 : "_" }))
    }

    /// The vendor's pre-`channel` flag, kept alongside `runContext.channel`
    /// for dashboards built before the collapse. Remove once those move to
    /// `channel`; nothing in this package reads it back.
    private static let legacyIsTestFlightWireName = "TelemetryDeck.RunContext.isTestFlight"

    /// Each vendor-namespaced name bypasses the SDK's signal prefix, which is
    /// why the core leaves preset names unprefixed.
    private static let presetSignalNames: [String: String] = [
        PresetSignal.purchaseCompleted.rawValue: "TelemetryDeck.Purchase.completed",
        PresetSignal.errorOccurred.rawValue: "TelemetryDeck.Error.occurred",
        PresetSignal.newInstallDetected.rawValue: "TelemetryDeck.Acquisition.newInstallDetected"
    ]

    private static let parameterKeys: [String: String] = [
        PayloadKey.appVersion: "TelemetryDeck.AppInfo.version",
        PayloadKey.appBuild: "TelemetryDeck.AppInfo.buildNumber",
        PayloadKey.appVersionAndBuild: "TelemetryDeck.AppInfo.versionAndBuildNumber",

        // The vendor's own SDK filled this family with "SwiftSDK"; ours fills
        // it with "Aethergram", so one dashboard breaks down by transport.
        // `SDK.buildType` is not part of the family and is not sent.
        PayloadKey.sdkName: "TelemetryDeck.SDK.name",
        PayloadKey.sdkVersion: "TelemetryDeck.SDK.version",
        PayloadKey.sdkNameAndVersion: "TelemetryDeck.SDK.nameAndVersion",

        PayloadKey.deviceModelName: "TelemetryDeck.Device.modelName",
        PayloadKey.devicePlatform: "TelemetryDeck.Device.platform",
        PayloadKey.deviceSystemVersion: "TelemetryDeck.Device.systemVersion",
        PayloadKey.deviceSystemMajorMinorVersion: "TelemetryDeck.Device.systemMajorMinorVersion",
        PayloadKey.deviceSystemMajorVersion: "TelemetryDeck.Device.systemMajorVersion",

        PayloadKey.runContextChannel: "TelemetryDeck.RunContext.channel",
        PayloadKey.runContextLanguage: "TelemetryDeck.RunContext.language",

        PayloadKey.userPreferenceRegion: "TelemetryDeck.UserPreference.region",
        PayloadKey.userPreferenceLanguage: "TelemetryDeck.UserPreference.language",

        // Three of the calendar fields the vendor documents. Only the hour's
        // value differs on the wire; see `wireValue(forKey:value:)`.
        PayloadKey.calendarHourOfDay: "TelemetryDeck.Calendar.hourOfDay",
        PayloadKey.calendarDayOfWeek: "TelemetryDeck.Calendar.dayOfWeek",
        PayloadKey.calendarIsWeekend: "TelemetryDeck.Calendar.isWeekend",

        PayloadKey.acquisitionFirstSessionDate: "TelemetryDeck.Acquisition.firstSessionDate",
        PayloadKey.retentionTotalSessionsCount: "TelemetryDeck.Retention.totalSessionsCount",
        PayloadKey.retentionDistinctDaysUsed: "TelemetryDeck.Retention.distinctDaysUsed",
        PayloadKey.retentionDistinctDaysUsedLastMonth: "TelemetryDeck.Retention.distinctDaysUsedLastMonth",
        PayloadKey.retentionAverageSessionSeconds: "TelemetryDeck.Retention.averageSessionSeconds",
        PayloadKey.retentionPreviousSessionSeconds: "TelemetryDeck.Retention.previousSessionSeconds",

        PayloadKey.purchaseType: "TelemetryDeck.Purchase.type",
        PayloadKey.purchaseCountryCode: "TelemetryDeck.Purchase.countryCode",
        PayloadKey.purchaseCurrencyCode: "TelemetryDeck.Purchase.currencyCode",
        PayloadKey.purchaseProductID: "TelemetryDeck.Purchase.productID",

        PayloadKey.errorID: "TelemetryDeck.Error.id"
    ]

    /// The one field whose value, not just its name, differs on the wire.
    ///
    /// The vendor's SDK sends `hourOfDay` as `component + 1`, so midnight
    /// arrives as 1 and 11pm as 24. That is the vendor's convention and every
    /// chart built on it reads that way; the package keeps the honest 0-23 hour
    /// and the adapter shifts it, which is exactly the seam's job. Sending the
    /// unshifted hour would move every historical bar by one column.
    ///
    /// Only a real hour is shifted. A caller's parameters win the merge, so
    /// this key can carry any integer, and `Int.max + 1` would trap on a
    /// signal already persisted — every relaunch re-sends it and crashes.
    private static func wireValue(forKey key: String, value: String) -> String {
        guard key == PayloadKey.calendarHourOfDay, let hour = Int(value), (0 ... 23).contains(hour) else {
            return value
        }
        return "\(hour + 1)"
    }
}
