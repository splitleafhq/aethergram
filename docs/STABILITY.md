# Stability contract

What a host may rely on across releases, and what may still change without notice. Anything not
listed here is an implementation detail.

## What is API

The `public` surface of the `Aethergram` product, reached through the umbrella import:

- `SignalRecorder`: its initializer's parameter list, `updateConsent`, `record`,
  `recordPurchaseCompleted`, `recordError`, `recordNewInstallDetected`, `beginSession` and the
  answer it returns, `endSession`, `flush`, `flushAndWait`, `reset`, and
  `resetClosingCollection(during:)`.
- `AethergramConfiguration`: its stored properties, its initializer's defaults, and the two pure
  policy functions `deliveryDelay(queued:)` and `backoffInterval(consecutiveFailures:)`. The
  initializer traps on a `batchSize` or `queueLimit` that is not positive and on a
  `transmitInterval` or `maxBackoffInterval` that is not finite and positive, so a bad value fails
  at launch rather than at the first signal. It clamps both intervals, which then read back
  clamped, to a ceiling far past any real schedule and below the size at which a sleep over it
  traps, and does not cap `queueLimit`.
- `ConsentState`, its raw values, and its `permitsCollection` verdict. The raw values are API
  because a host persists them.
- The host seams: `SignalQueueStorage`, `RetentionStore`, and `SignalTransport`, along with
  `SignalBatch`, `TransportOutcome`, `RetentionRecord`, and `PurchaseDetails`, including
  `PurchaseDetails.init(transaction:)` where StoreKit is available. A type conforming to one of
  these today keeps compiling across a minor release. `SignalTransport.send` is spelled
  `nonisolated(nonsending)` in the protocol, so the requirement means the same whatever
  upcoming-feature flags a module is built with, and a plain `async` method still witnesses it.
- `Signal`, its stored properties and its initializer: a custom `SignalQueueStorage` constructs
  one on `load()`, and a custom `SignalTransport` reads one out of every `SignalBatch`. Its
  `Codable` form is not: see below.
- `FileSignalQueueStorage` as a supplied conformance, including its default filename.
- `PayloadKey`'s constants and `PresetSignal`'s raw values, because a dashboard is built on those
  strings and renaming one is a data outage.
- `EnvironmentSnapshot`: its initializer, its stored properties, `current()` and the parameters it
  produces, and `calendarParameters(at:calendar:)`.
- `RunContextChannel`'s cases and raw values, which `EnvironmentSnapshot.channel` carries.
- `TelemetryDeckConfiguration`, including `defaultBaseURL` and `ingestURL`, `TelemetryDeckTransport`,
  and `TelemetryDeckConfiguration.testPartition(for:)`. `TelemetryDeckConfiguration` traps at
  construction on a `baseURL` whose scheme is not `https`, and on a `namespace` that is empty, is `w`,
  or has anything but ASCII letters, digits, `.`, `_`, and `-`. `TelemetryDeckTransport` sends over an
  ephemeral session with no cookie, credential, or cache store unless it is given one, and traps at
  the first send over a background `URLSession`.

A new case in a public enum — `PresetSignal`, `RunContextChannel`, `TransportOutcome`,
`ConsentState` — is a minor addition. A host that switches over one of them must carry a `default`
branch; an exhaustive switch without one stops compiling when a case arrives.

## What is not

- Anything `internal`, including the package's own identity constants and the wire-name table's
  storage. The names it maps to are a vendor's contract, not this package's.
- Log messages, their categories, and their format. Do not parse them.
- `Signal`'s `Codable` form. A custom `SignalQueueStorage` that stores signals encoded must treat
  a decode failure as an empty queue, as `FileSignalQueueStorage` does, because a release may
  change the form.
- The on-disk shape of the queue file, and anything else the store writes beside it.
  `FileSignalQueueStorage` is written and read by this package alone; an old file that fails to
  decode against the current `Signal` shape is purged and the process keeps recording, which is the
  documented behaviour rather than a migration. A shape change does not always trigger that — it
  depends on what moved — but a required field does: 0.3.0's `sessionID` is not optional, so a
  0.2.x file throws against it and is purged.

  A file that cannot be *read* is the opposite answer, because a read fails for reasons the queue
  is not responsible for — a protected file while the device is locked, a container briefly out of
  reach. `load()` throws, the recorder leaves the file where it is, and every grant, record, flush,
  and send asks again. Until a load returns, what is recorded transmits from memory and loses only
  its durability against a kill. Then what the file held goes ahead of everything recorded since,
  the oldest dropped past `queueLimit`, and is sent like the rest. A purge that can neither delete
  nor overwrite the file leaves an empty marker file beside it where it can, which every later read
  takes as "restore nothing" until the delete lands. Both the marker's name and its existence are
  implementation detail.
- The on-disk shape of the retention record beyond what `RetentionRecord`'s `Codable`
  conformance promises. Decoding follows that conformance wherever the host's `RetentionStore`
  persists the bytes — the protocol itself specifies no decoding, the storage is the host's.
  `firstSessionDay` is required, every other key decodes to a default when absent, so a host
  upgrading across a release keeps an install's acquisition date and day history. A record with no
  `firstSessionDay` fails to decode. The decoding is the host's `RetentionStore`'s, whose `load()`
  cannot throw: the package never sees the failure, so the store must return nil for it, and the
  recorder then starts a new record rather than recovering the old one.
- The precise timing of a transmission. `deliveryDelay` and `backoffInterval` are the contract:
  a retry after a failure is owed at a random draw no later than `backoffInterval` and no earlier
  than the larger of `transmitInterval` and half of it. When the task actually runs is the
  scheduler's business.
- Which exact `TransportOutcome` a given HTTP status maps to, beyond the retryable-versus-permanent
  distinction. A status moving between those two is a behaviour change and gets release notes.

## The stamped version

`sdk.name`, `sdk.version`, and `sdk.nameAndVersion` are stamped on every signal. That version is
the package's release version: the one a host depends on, the one a tag carries, and the one at
the top of [CHANGELOG.md](CHANGELOG.md). The package has one version, and
`Scripts/check-version-stamp.sh` refuses a tree where the stamp and that heading differ.

From 2.1.0 on, every release moves the stamp, one that changes only behaviour included. A reader
grouping on `sdk.version` sees a value per release rather than per payload shape, and the
changelog is where to learn which releases share a shape. 2.1.0 itself stamps what 0.5.0
stamped, and nothing a signal carries differs between those two.

Before 2.1.0 the stamp was a separate payload version, which moved only when the set of fields
the package attaches changed, or the form one of them took. What each release stamped:

| Releases | Stamped |
|---|---|
| 0.1.0, 0.1.1 | 1.0.0 |
| 0.2.0 | 1.1.0 (in error; the 2.0.0 shape) |
| 0.2.1 through 0.4.2 | 2.0.0 |
| 0.5.0 | 2.1.0 |

Host builds were already sending 2.1.0 when the two numbers became one, and a version a reader
has seen cannot go backward, so the package's numbering resumes at 2.1.0. No 1.x release exists.

## How versions move

Semantic versioning, against the API list above.

- Patch: a fix with no API change, a corrected payload value that keeps its key and its form
  included.
- Minor: additions — a new preset, a new payload key, a new parameter with a default. Existing
  conformances keep compiling.
- Major: a removal or a signature change in the API list, a change to a `PayloadKey` or
  `PresetSignal` string, or a payload field the package stops attaching or sends in a new form,
  since a reader keyed on that field is who it breaks.

The position a release occupies is what a range depends on. `from:` is `upToNextMajor`, so a host
on `from: "2.1.0"` resolves into every 2.x release and stops below 3.0.0. A release that makes a
major change cannot be reached that way, which is why the position is a promise rather than a
label. The install snippets in README.md and ADOPTING.md use `from:` for that reason, and a host
that wants each release on its own schedule pins `exact:` instead.

Depend on a release tag. `main` is a moving target. What each release changed is in
[CHANGELOG.md](CHANGELOG.md).

## Platforms and toolchain

iOS 18, macOS 15, and watchOS 11, Swift tools 6.3, language mode 6. Raising a platform floor or
the tools version is a major release, because a host that cannot build it cannot use it. watchOS is
built at its floor by the checks, not tested: the suite runs on macOS and Linux. Linux only runs this
package's tests and is not a supported platform. macOS is a build
and test host, not a shipping channel: `EnvironmentSnapshot` reports every macOS run as `dev`, so
`TelemetryDeckConfiguration.testPartition(for:)` puts every macOS install in the test partition,
and a macOS host that ships must supply `isTestMode` itself. A Mac Catalyst build is told apart by
its signature: `store` from the App Store, `beta` from TestFlight, `dev` otherwise. The checks do not
build it.

## Privacy manifest

The TelemetryDeck adapter's resource bundle, `Aethergram_AethergramTelemetryDeck.bundle`, carries a
`PrivacyInfo.xcprivacy` declaring the data types TelemetryDeck's SDK declares at 2.14.1, Product
Interaction and Device ID, not linked to the user, not used for tracking, and collected for
analytics, with no tracking, no tracking domains, and no required-reason APIs. The core ships no
manifest, because it never transmits. A host that records purchases or errors declares those types
in its own manifest, and its App Store answers cover everything the app sends.

## Dependencies

None, and that is a contract rather than a current state. A release that added one would not be a
release of this package. The package's own tests on Linux use Apple's swift-crypto, which the
manifest adds for that run alone, so no host resolves it.
