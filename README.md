# Aethergram

Aethergram sends analytics from a Swift app to a server, and only after the user has agreed.

Until the app says so, `record` saves nothing, counts nothing, reads no identifier, and sends
nothing. If the user later says no and the app passes that on, what was collected is deleted: the
queue file, the counters, and what was waiting to be sent. `ConsentEnforcementTests` checks this.

Unsent signals are kept in a file, so a restart doesn't lose what is already written there.
Aethergram works in any iOS, macOS, or watchOS app and needs no other package: it talks to the server
over `URLSession`.

## Modules

| Module | What it holds |
|---|---|
| `AethergramCore` | The signal type, the durable queue, batching, backoff, consent state and enforcement, retention counters, and the `SignalTransport` protocol. Knows no vendor. |
| `AethergramTelemetryDeck` | One conformance to `SignalTransport`: the v3 ingest body, the endpoint, and the canonical-to-vendor wire-name table. The only module that knows a vendor exists. |
| `Aethergram` | The umbrella, and the only product. `@_exported` re-exports of the two above. |

Deleting the adapter leaves the core compiling. That is the test of whether the boundary is real,
and it is also what a second adapter costs: conform `SignalTransport`, change nothing else.

## Install

```swift
.package(url: "https://github.com/splitleafhq/aethergram", from: "4.0.0")
```

```swift
.target(name: "YourApp", dependencies: [.product(name: "Aethergram", package: "aethergram")])
```

Depend on a release tag, never on `main`. `from:` takes every release below the next major; pin
`exact:` instead to take each one on your own schedule.

## Using it

Every host-specific decision is a protocol or a closure you supply, because a package cannot know
which container your app may write to, how it mints an identifier, or where it stores an answer.

```swift
import Aethergram

let recorder = SignalRecorder(
    configuration: AethergramConfiguration(
        signalPrefix: "Example.",
        logSubsystem: "com.example.app"
    ),
    transport: TelemetryDeckTransport(
        configuration: TelemetryDeckConfiguration(
            appID: "<your dashboard app id>",
            namespace: "<your dashboard namespace>",
            isTestMode: TelemetryDeckConfiguration.testPartition(for: .current())
        ),
        logSubsystem: "com.example.app"
    ),
    // Where the queue lives is yours: an extension writes to its own container,
    // an app may want somewhere else.
    queueStorage: FileSignalQueueStorage(
        directory: myApplicationSupportDirectory,
        logSubsystem: "com.example.app"
    ),
    // Where the retention counters live is yours too, and they must be
    // reachable by whatever your data-reset path clears.
    retentionStore: MyRetentionStore(),
    // Called only on a transmit consent already permits, so an implementation
    // that mints on first read cannot plant an identifier before the answer.
    // Runs on the drain's thread under the recorder's lock: read thread-safe
    // storage, never hop to the main actor, never call back into the recorder.
    clientUserProvider: { myAnalyticsIdentifier }
)

recorder.updateConsent(storedAnswer)   // on every activation, before anything records

// A session boundary is host-specific. The session that creates the retention
// record, after an install, a reset(), or a decline and regrant, answers
// true: report it as a new install.
if recorder.beginSession() {
    recorder.recordNewInstallDetected()
}
recorder.record("Session.started", parameters: ["surface": "home"])

// On the way out, every time: end the session, or the next activation in this
// process goes on with it and counts neither a new session nor a new day.
recorder.endSession()

// Then queued signals to disk now, and a send. Run the await inside the
// platform's expiring-time API and cancel it when the time runs out;
// docs/ADOPTING.md has the pattern for an app and for an app extension.
recorder.flush()
await recorder.flushAndWait()

// A data reset that also replaces the identifier: nothing is recorded or
// sent until the closure returns, and the counted session reopens after it.
recorder.resetClosingCollection { rotateMyAnalyticsIdentifier() }
```

TelemetryDeck's dashboard shows both values. The namespace is your organization's, and
[ADOPTING.md](docs/ADOPTING.md) says where to set one if there is none. An empty one, `w`, or one with
anything but ASCII letters, digits, `.`, `_`, and `-` traps at construction, because the server refuses
every batch sent to it.

Signal names are yours. The package prefixes them with `signalPrefix` and otherwise does not
interpret them, because names are your domain vocabulary. The server takes the same characters in a
name as in a namespace, so the adapter sends any other as `_`.

A few are taken. With the prefix applied, `purchase.completed`, `error.occurred`, and
`acquisition.newInstallDetected` are the package's own events, and a parameter under one of the names
in `PayloadKey` replaces the package's value for that field. A parameter named like one of
TelemetryDeck's own fields, such as `type`, is not sent. [ADOPTING.md](docs/ADOPTING.md) lists them all
and says what happens to each.

## What it does with a signal

A recorded signal is appended to an in-memory queue and handed to a durable writer: a signal the
writer has reached disk with survives a process the OS kills without warning. The write happens on
the writer's own queue, off the call that recorded it, so `flush()` waits for the writer to catch
up on the way out — which is why the host calls it from its own deactivation path. Delivery is
coalesced: a full batch goes without waiting for company, and anything less waits
`transmitInterval`. A retryable failure keeps the batch queued and backs off exponentially,
capped at `maxBackoffInterval` but never below `transmitInterval`, and retries at a random point
between half that ceiling and the ceiling, so installs that failed together do not retry together.
A full batch, a `flush()`, or a `flushAndWait()` still waits out a backoff owed. A permanent rejection drops the batch rather than
retrying against an endpoint that will keep refusing. Past `queueLimit` the oldest signals are
dropped, because the recent ones describe the version someone is actually running.

Delivery is best effort and can repeat. A process killed after the server took a batch, and before
the batch's removal reached disk, leaves it queued, and the next process sends it again. A signal can
also never arrive: the server can reject it for good, it can be over the size the server takes, it can
be the oldest past `queueLimit`, and the process can be killed before the signal reaches disk or the
server.

Recording is synchronous and never throws. Queue persistence and transmission are deferred off the
caller.

## Adopting it

The migration from a vendor SDK is in [ADOPTING.md](docs/ADOPTING.md).

## Contributing

The workflow is in [CONTRIBUTING.md](docs/CONTRIBUTING.md), and the conventions the code holds itself to
are in [AGENTS.md](AGENTS.md).

## Stability

What a version number promises is in [STABILITY.md](docs/STABILITY.md), and what each release changed
is in [CHANGELOG.md](docs/CHANGELOG.md).

## Security

How to report a vulnerability, and what the consent gate does and does not cover, is in
[SECURITY.md](docs/SECURITY.md).

## License

MIT. See [LICENSE](LICENSE).
