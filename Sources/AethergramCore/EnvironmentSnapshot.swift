import Foundation

/// Which distribution channel a run came down.
///
/// `EnvironmentSnapshot.current()` reads it from the receipt's name, not from
/// whether that file exists: `sandboxReceipt` is `beta`, `receipt` is `store`,
/// and no name or any other is `dev`. A debug build, a simulator run, and a
/// macOS run are `dev` whatever the name. For an app extension it reads both
/// the containing app's bundle and the extension's own, and `sandboxReceipt`
/// on either is `beta`.
public enum RunContextChannel: String, Sendable {
    case dev
    case beta
    case store

    init(isTestFlight: Bool, isAppStore: Bool) {
        self = isTestFlight ? .beta : (isAppStore ? .store : .dev)
    }
}

/// The authored default payload: what the package attaches to every signal
/// beyond what the consumer passed.
///
/// Authored, not inherited. Every field but `runContext.channel` is one the
/// vendor documents; `PayloadKey` says what the vendor's SDK sends that this
/// leaves out, and why. The recorder reads the default payload once per grant,
/// on the first permitted record, and an erase drops that copy; none of these
/// values change inside a process. The clock-derived fields are computed per
/// signal instead.
public struct EnvironmentSnapshot: Equatable, Sendable {
    // MARK: Lifecycle

    public init(
        appVersion: String,
        appBuild: String,
        modelName: String,
        platform: String,
        systemMajorVersion: Int,
        systemMinorVersion: Int,
        systemPatchVersion: Int,
        channel: RunContextChannel,
        region: String,
        preferredLanguage: String,
        appLanguage: String
    ) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.modelName = modelName
        self.platform = platform
        self.systemMajorVersion = systemMajorVersion
        self.systemMinorVersion = systemMinorVersion
        self.systemPatchVersion = systemPatchVersion
        self.channel = channel
        self.region = region
        self.preferredLanguage = preferredLanguage
        self.appLanguage = appLanguage
    }

    // MARK: Public

    /// `CFBundleShortVersionString`, or empty when the bundle has none.
    public let appVersion: String
    /// `CFBundleVersion`, or empty when the bundle has none.
    public let appBuild: String
    /// The machine identifier `uname` reports; on a simulator, the model the
    /// simulator advertises.
    public let modelName: String
    /// The OS family the package was compiled for, such as `iOS`.
    public let platform: String
    /// The OS version's major component. The version is held once, as its
    /// three components, and `parameters` derives all three version strings
    /// from them, so no two can disagree.
    public let systemMajorVersion: Int
    /// The OS version's minor component.
    public let systemMinorVersion: Int
    /// The OS version's patch component.
    public let systemPatchVersion: Int
    /// The distribution channel this run came down.
    public let channel: RunContextChannel
    /// The locale's region identifier, or empty when it has none.
    public let region: String
    /// The language the user most prefers on the device: the language subtag
    /// of the first `Locale.preferredLanguages` entry, or empty when there is
    /// none, where the vendor's SDK sends `zz`. It may be one the app is not
    /// localized in.
    public let preferredLanguage: String
    /// The language the app runs in: the locale's language code, or empty when
    /// it has none, where the vendor's SDK falls back to the locale
    /// identifier's first component.
    public let appLanguage: String

    /// The snapshot as payload parameters under canonical keys.
    ///
    /// The package's own identity is not among them: it is stamped by the
    /// recorder, so that an override of this payload cannot drop it.
    public var parameters: [String: String] {
        [
            PayloadKey.appVersion: appVersion,
            PayloadKey.appBuild: appBuild,
            PayloadKey.appVersionAndBuild: "\(appVersion) (build \(appBuild))",
            PayloadKey.deviceModelName: modelName,
            PayloadKey.devicePlatform: platform,
            PayloadKey.deviceSystemVersion: "\(systemMajorVersion).\(systemMinorVersion).\(systemPatchVersion)",
            PayloadKey.deviceSystemMajorMinorVersion: "\(systemMajorVersion).\(systemMinorVersion)",
            PayloadKey.deviceSystemMajorVersion: "\(systemMajorVersion)",
            PayloadKey.runContextChannel: channel.rawValue,
            PayloadKey.runContextLanguage: appLanguage,
            PayloadKey.userPreferenceRegion: region,
            PayloadKey.userPreferenceLanguage: preferredLanguage
        ]
    }

    /// Reads the running process. Every parameter defaults to the running
    /// process's own, and exists so the snapshot is constructible in a test
    /// without the test's own bundle leaking in as an expectation.
    ///
    /// - Parameters:
    ///   - bundle: Supplies the version, the build, and, outside macOS, the
    ///     receipt the channel is read from.
    ///   - locale: Supplies the region and the language the app runs in.
    ///   - processInfo: Supplies the OS version, and the simulator's model
    ///     identifier, whose presence marks a simulator run.
    ///   - fileManager: Unused, since the channel does not depend on whether the
    ///     receipt file exists. Kept so the public signature does not change.
    ///   - preferredLanguages: The user's languages, most preferred first,
    ///     which the preferred language is read from.
    public static func current(
        bundle: Bundle = .main,
        locale: Locale = .current,
        processInfo: ProcessInfo = .processInfo,
        fileManager: FileManager = .default,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> EnvironmentSnapshot {
        let version = processInfo.operatingSystemVersion
        // One read, two answers: the presence of the identifier is what makes
        // this a simulator, and its value is the model to report.
        let simulatorModel = processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
        let isSimulator = simulatorModel != nil
        let distribution = buildChannel(
            isDebug: isDebugBuild,
            isSimulator: isSimulator,
            isMacOS: isMacOSPlatform,
            receipts: receiptURLs(in: bundle)
        )
        return EnvironmentSnapshot(
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            appBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            modelName: simulatorModel ?? hardwareModelName(),
            platform: platformName,
            systemMajorVersion: version.majorVersion,
            systemMinorVersion: version.minorVersion,
            systemPatchVersion: version.patchVersion,
            channel: RunContextChannel(isTestFlight: distribution.isTestFlight, isAppStore: distribution.isAppStore),
            region: locale.region?.identifier ?? "",
            // The subtag before the first `-` or `_`, split as the vendor's SDK splits it.
            preferredLanguage: preferredLanguages.first.map { String($0.prefix { $0 != "-" && $0 != "_" }) } ?? "",
            appLanguage: locale.language.languageCode?.identifier ?? ""
        )
    }

    /// Clock-derived fields, computed per signal rather than cached: an
    /// extension process can outlive an hour boundary, and a day boundary.
    ///
    /// The day of week is the Gregorian day on `calendar`'s time zone, numbered
    /// as ISO 8601 numbers it, and the weekend is derived from it: Saturday and
    /// Sunday, as the vendor defines it, rather than `isDateInWeekend`, which
    /// follows the locale's weekend.
    public static func calendarParameters(at date: Date, calendar: Calendar) -> [String: String] {
        let hour = calendar.component(.hour, from: date)
        // Gregorian numbers Sunday 1 through Saturday 7; ISO 8601 numbers
        // Monday 1 through Sunday 7.
        let weekday = RetentionCounters.dayCalendar(matching: calendar).component(.weekday, from: date)
        let dayOfWeek = weekday == 1 ? 7 : weekday - 1
        return [
            PayloadKey.calendarHourOfDay: "\(hour)",
            PayloadKey.calendarDayOfWeek: "\(dayOfWeek)",
            PayloadKey.calendarIsWeekend: "\(dayOfWeek >= 6)"
        ]
    }

    // MARK: Internal

    /// Which distribution channel this build came down. Pure, because
    /// `runContext.channel` exists to separate real usage from ours, and a
    /// wrong answer here quietly lets a developer's own simulator into an App
    /// Store filter.
    ///
    /// The answer is each receipt's name, its last path component compared
    /// exactly: `sandboxReceipt` on any of them is TestFlight, otherwise
    /// `receipt` is App Store, and any other name or none is neither. Whether a
    /// file exists there is not asked, since an installed TestFlight build of
    /// an extension can name a receipt that is not on disk. A development-signed
    /// install can name `sandboxReceipt` too, so it is not told apart from
    /// TestFlight.
    ///
    /// Debug, simulator and macOS short-circuit both answers: a simulator names
    /// its receipt `receipt`, so reading the name there reports every simulator
    /// run as App Store.
    /// `AppTransaction.shared.environment` does not replace this. Apple
    /// documents that both development-signed builds run from Xcode and
    /// TestFlight installs use the sandbox environment, so `.sandbox` cannot
    /// tell `dev` from `beta`. `shared` is also async, throws when the user is
    /// not authenticated with the App Store, and may need the network.
    static func buildChannel(
        isDebug: Bool,
        isSimulator: Bool,
        isMacOS: Bool,
        receipts: [URL]
    ) -> (isTestFlight: Bool, isAppStore: Bool) {
        guard !isDebug, !isSimulator, !isMacOS else { return (false, false) }
        let names = receipts.map(\.lastPathComponent)
        let isTestFlight = names.contains("sandboxReceipt")
        return (isTestFlight, !isTestFlight && names.contains("receipt"))
    }

    /// Where the receipts for the bundle at `bundleURL` live, asking
    /// `receiptURL` for each bundle's own answer. Pure over URLs so the
    /// resolution is testable on a host that never reads a receipt.
    ///
    /// An `.appex` two directories under an `.app` — `PlugIns/`, or
    /// `Extensions/` for ExtensionKit — asks both the containing app's bundle
    /// and its own, because either may be the only one that answers. Any other
    /// layout asks the bundle alone.
    static func receiptURLs(forBundleAt bundleURL: URL, receiptURL: (URL) -> URL?) -> [URL] {
        let containingApp = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let isEmbedded = bundleURL.pathExtension == "appex" && containingApp.pathExtension == "app"
        return (isEmbedded ? [containingApp, bundleURL] : [bundleURL]).compactMap(receiptURL)
    }

    // MARK: Private

    private static var isDebugBuild: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }

    private static var platformName: String {
        #if os(iOS)
            "iOS"
        #elseif os(macOS)
            "macOS"
        #elseif os(watchOS)
            "watchOS"
        #elseif os(tvOS)
            "tvOS"
        #elseif os(visionOS)
            "visionOS"
        #else
            "unknown"
        #endif
    }

    /// macOS is a test host for this package rather than a shipping platform,
    /// so neither distribution channel claims it.
    private static var isMacOSPlatform: Bool {
        #if os(macOS)
            true
        #else
            false
        #endif
    }

    /// The receipt locations for `bundle`: its `appStoreReceiptURL` and, for an
    /// app extension, the containing app bundle's.
    ///
    /// Not read on macOS: `appStoreReceiptURL` is deprecated there in favour of
    /// an async StoreKit call a synchronous snapshot cannot make, and
    /// `buildChannel` answers false for that platform anyway.
    private static func receiptURLs(in bundle: Bundle) -> [URL] {
        #if os(macOS)
            []
        #else
            receiptURLs(forBundleAt: bundle.bundleURL) { url in
                url == bundle.bundleURL ? bundle.appStoreReceiptURL : Bundle(url: url)?.appStoreReceiptURL
            }
        #endif
    }

    /// The machine's own hardware identifier. A simulator run reports what the
    /// simulator advertises instead, because `uname` here would describe the
    /// host Mac.
    private static func hardwareModelName() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { buffer in
            String(bytes: buffer.prefix { $0 != 0 }, encoding: .utf8) ?? ""
        }
    }
}
