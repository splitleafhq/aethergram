# Adopting Aethergram

Instructions for an agent adding this package to an app that already sends analytics through a
vendor SDK. Work through the phases in order and stop at the end of each one.

## Before you start

Read `README.md` and `AGENTS.md` in this repository, and then read the app's existing analytics
layer: where signals are emitted from, where the consent answer is stored, where the analytics
identifier is minted, and what a data reset currently clears.

Do not invent signal names. Names are the app's vocabulary and this migration changes the
transport, not the dictionary. A dashboard built against the old names must keep working, which is
why the adapter carries a canonical-to-vendor wire-name table rather than renaming anything.

## Phase 1: add the package, emit nothing

```swift
.package(url: "https://github.com/splitleafhq/aethergram", from: "4.0.0")
```

Depend on a release tag, never on `main`. `from:` takes every release below the next major; pin
`exact:` instead to take each one on your own schedule. Add the `Aethergram` product to the target
that owns analytics, usually the extension or app that actually emits. What has to hold is one
recorder per process and one queue store per file, because the queue directory and the logging
subsystem belong to a process. A shared framework that constructs the recorder with a directory
and a subsystem the linking process hands it meets both.

Build. Nothing is wired yet, so nothing should change.

## Phase 2: conform the host protocols

Four decisions are yours, and each arrives through a seam rather than a constant, because a package
cannot know which container your app is allowed to write to.

**Where the queue lives.** `FileSignalQueueStorage(directory:logSubsystem:)` writes an atomic file.
Give it a directory the process can write to and that the OS will not clear underneath you, and
choose by who can erase it:

| Directory | Who can erase the queue | What that costs |
|---|---|---|
| The process's own container, such as an extension's Application Support | Only that process | A decline or reset made in another process has to be carried to it (Phase 4) |
| An app group container | Any process in the group can reach the file | Two live stores over one file are unsupported, so the processes still coordinate the same way |

The file is kept out of device backups, because a restore would bring back signals already sent or
erased. A store of your own has to see to that itself.

Conform `SignalQueueStorage` yourself only if a file is wrong for you. `Signal`'s `Codable` form is
not API, so a conformance that stores signals encoded must treat a decode failure as an empty
queue, as `FileSignalQueueStorage` does. Throw from `load()` only for a queue that may be there and
cannot be read now: the recorder leaves it alone and asks again. A conformance that wraps another
passes that failure on. Returning an empty queue for it has the next write replace what could not be
read.

**Where the retention counters live.** Conform `RetentionStore` over storage your existing data-reset
path already clears. This is the point of the protocol: counters kept somewhere a reset cannot
reach mean a user who erased their data kept a retention history. Unlike the queue they belong in a
device backup, because they count over the life of the install.

**How the identifier is minted.** `clientUserProvider` is a closure returning your analytics
identifier, unhashed. It is called only on a transmit that consent already permits, so an
implementation that mints and persists on first read still cannot plant an identifier before the
user answers. Keep it that way: do not pre-warm it. Returning nil sends nothing and backs the
drain off as if the send had failed.

**What the default payload says.** `environmentProvider` defaults to
`EnvironmentSnapshot.current().parameters`, which reports OS, locale, and build channel. An
override replaces the whole environment, not adds to it: start from
`EnvironmentSnapshot.current().parameters` and merge your own fields in, or you lose OS, locale,
and build channel, keeping only whatever fields you added. `sdk.name`, `sdk.version`, and
`sdk.nameAndVersion` are not part of that default — the recorder stamps them on every signal
itself, independently of `environmentProvider`, so no override, merged or not, can drop them.
`sdk.version` is the package's release version, so from 2.1.0 on it changes each time you take a
new release. The hour, the weekday, and the day counts are the recorder's too, and follow the device
when its time zone changes; pass `calendar:` to hold them to one calendar. A parameter passed to
`record` still wins a key collision over any of this, including `sdk.name`; naming it there is the
caller's decision, not one the package catches.

**Where the seams run.** Every seam but the transport and the queue's writes is called with the
recorder's lock held:

| Seam | Thread | Under the recorder's lock |
|---|---|---|
| `clientUserProvider` | The drain's, a utility-priority task | Yes |
| `environmentProvider` | Whichever thread makes the first permitted record after a grant | Yes |
| `RetentionStore` | Whichever thread calls `record`, `beginSession`, `endSession`, `updateConsent`, `reset`, or `resetClosingCollection` | Yes |
| `SignalQueueStorage.load()` | The thread that makes the recorder's first grant. One that throws is called again by the next grant, record, flush, or send, on that thread. Never after one returns, or after an erase: a decline, `reset()`, or `resetClosingCollection` | Yes |
| `SignalQueueStorage.persist` and `purge` | The recorder's serial writer queue | No; `flush()`, `flushAndWait()`, `reset()`, `resetClosingCollection`, and a decline wait on that queue |
| `SignalTransport.send` | The drain's | No |

So each of them:

- Is cheap, and reads storage that is safe from any thread: `UserDefaults`, the Keychain, or a
  value behind a `Mutex`.
- Never uses `MainActor.assumeIsolated`, which traps off the main thread, and the drain is always
  off it.
- Never uses `DispatchQueue.main.sync`, which deadlocks against a record the main thread is making
  while it waits for the lock.
- Never calls back into the recorder. Under the lock that fails a precondition and terminates the
  process; from `persist` or `purge`, a `flush()`, `reset()`, `resetClosingCollection`, or decline
  waits on the queue it is running on.

`UIDevice` is main-actor isolated, so an identifier read from it is read on the main actor and
stored where the provider can reach it from any thread. Read it in the activation step, after the
answer is adopted and only when it permits collection. `identifierForVendor` can be nil until the
device is first unlocked after a restart, so read it again at every activation rather than once per
process:

```swift
let analyticsIdentifier = Mutex<String?>(nil)   // import Synchronization

// On the main actor, in the activation step:
recorder.updateConsent(answer)
if answer.permitsCollection {
    let identifier = UIDevice.current.identifierForVendor?.uuidString
    analyticsIdentifier.withLock { $0 = identifier }
    recorder.beginSession()
}

// The provider reads the stored copy:
clientUserProvider: { analyticsIdentifier.withLock { $0 } }
```

**What blocks the caller.** A record does not wait for the queue write: the encode and the write
happen on the writer queue. The calls below do wait. A wait on the writer covers every queue write
submitted before the call; a write submitted after it, from any thread, is not promised by the
return, and lengthens the wait by at most one store call.

| Call | Returns once |
|---|---|
| `flush()` | Every queue write submitted before it has been attempted; one the store skips or fails still ends the wait. It does not wait for the send. |
| `flushAndWait()` | One delivery pass has finished, then every queue write submitted by then, the pass's removal included, has been attempted. It suspends rather than blocks. It starts no pass, and waits only for the writes, when a retry is owed, consent is not granted, or collection is closed for a reset. Cancelling the caller returns it promptly, without the promise that the writes were attempted. |
| `updateConsent(.granted)` | On the recorder's first grant, the queue a killed process left has been read and decoded, or could not be read, on the calling thread under the recorder's lock. A full queue at the default `queueLimit` of 1,000 measured about 38 ms on a simulator. |
| `updateConsent` with anything but `.granted` | The erase has reached the queue store and the retention store. |
| `reset()` | The same. |
| `resetClosingCollection(during:)` | The same, then the closure has returned. |

## Phase 3: wire the adapter

```swift
let transport = TelemetryDeckTransport(
    configuration: TelemetryDeckConfiguration(
        appID: "<your dashboard app id>",
        salt: "",                       // changing this re-buckets every existing user
        namespace: "<your dashboard namespace>",
        isTestMode: TelemetryDeckConfiguration.testPartition(for: .current())
    ),
    logSubsystem: "com.example.app"
)
```

`namespace` is your organization's, not the app's, and it is part of the address every batch goes to.
TelemetryDeck's dashboard shows it, and an organization without one sets it at
`https://dashboard.telemetrydeck.com/namespace`. `TelemetryDeckConfiguration` traps at construction on
one the server does not take: an empty one, `w`, or one with anything but ASCII letters, digits, `.`,
`_`, and `-`. It cannot tell a mistyped namespace from yours, so look for the first signals in the
dashboard.

`TelemetryDeckTransport` takes an optional `session:`. The default is an ephemeral session with no
cookie, credential, or cache store, so nothing the host's `URLSession.shared` holds reaches the
ingest; a session you pass brings whatever it carries. Pass only a default or ephemeral
configuration: a background `URLSession` fails a precondition at the first send over it.

`TelemetryDeckConfiguration` also traps on a `baseURL` whose scheme is not `https`. A development server
reached over `http` has to move to `https`.

A redirect is followed only where the batch goes with it, as for a 307 or 308. `URLSession` turns a
301, 302, or 303 into a request without the batch, so the transport refuses it and the batch stays
queued: give `baseURL` the address a proxy redirects to. A delegate on a session you pass is still
asked about each redirect first.

`isTestMode` has no default on purpose. Deriving it from `DEBUG` alone is what sends Release
simulator runs, developer-device builds, and every beta install to the live partition.
`testPartition(for:)` answers from the build channel instead: only an App Store install is real
usage.

Keep `salt` at whatever the SDK you are replacing used. It is mixed into the identifier before
hashing, so a different value silently re-buckets every existing user and the dashboard reads it as
a wave of new installs.

## Phase 4: route consent, then emit

Call `updateConsent` from wherever the answer is decided, on every path that can change it,
including a decline arriving from another device. Granting only opens the gate; anything else
closes it and erases what was collected under it.

**The order every process takes.**

1. Construct one recorder per process, owned process-wide — a static or an app-level object, not a
   view controller that can be created twice. Give each `FileSignalQueueStorage` a file of its
   own; two live stores over one file are unsupported. Each writes over the other's queue, and
   together they can leave part of one, which the next load erases.
2. On every activation, launch included, and before anything records, adopt the stored answer
   with `recorder.updateConsent(storedAnswer)`. A recorder starts at `.neverAsked` in every process
   and reads no answer on its own. A non-granted answer adopted here erases, by design: that is
   how a decline made while this process was not running reaches what it collected.
3. Call `beginSession()` on activation. It returns `true` when its session is the first counted
   since install or since the last erase; on that answer, call `recordNewInstallDetected()` from
   the path every other signal takes, so whatever you apply there covers it too. The recorder
   never records it on its own. Each recorder reads the retention record once, so two live
   processes sharing one `RetentionStore` can each get `true` for the same install, and each then
   saves over the other's record.
4. Record.
5. On every deactivation, call `endSession()`, then `flush()`, then `flushAndWait()` inside the
   platform's expiring-time API, cancelled when the time expires. A session no one ends stays open
   for as long as the process lives: the next `beginSession()` goes on with it, so a process resumed
   the next day counts one session and one day. Only a session whose process was killed is closed
   for you, by the next process.

A session is host-specific: an extension's active cycle is not an app foreground, so the package
counts and you decide when. Two shapes of the same order:

| Host | Activation (steps 2–3) | Deactivation (step 5) |
|---|---|---|
| A Messages extension's `MSMessagesAppViewController` | `willBecomeActive(with:)` | `willResignActive(with:)` or `didResignActive(with:)` |
| A SwiftUI app on iOS or watchOS | `scenePhase` becoming `.active` | `scenePhase` becoming `.background` |

The view controller calls into the process-wide recorder; it does not own one.

Read `scenePhase` in the `App`, where it covers every scene, not in a view. Do nothing on
`.inactive`: Control Center, a system alert, and the app switcher pass through it and back, and
ending the session there counts a new one for each. The `.active` that follows calls `beginSession()`
again, which changes nothing while the session is open. On a Mac a hidden or minimized app may only
be `.inactive`, so choose there what ends a session.

**Deliver on the way out.** `flush()` is synchronous and waits until the queue writes submitted
before it have been attempted. A write the store skips or fails is logged, not retried by the
flush, so a kill after it loses what did not land. `flushAndWait()` then sends, and only runs as
long as the OS grants the process time, so run it inside the API that grants it and cancel it when
that time expires. Cancelling returns it at once without stopping the send; whatever the send has not
delivered when the process is suspended or killed stays queued, and on disk where its write
landed.

An app extension asks with `ProcessInfo.performExpiringActivity`. Its block is called once with
`expired == true` when no time is granted. Otherwise it is called with `false`, and may be called
again with `true`, on another thread, while the `false` call is still running. The activity ends
when the `false` call returns, so that call waits.

```swift
import Aethergram
import Foundation
import os

func flushOnResign(_ recorder: SignalRecorder) {
    recorder.endSession()
    recorder.flush()
    let state = OSAllocatedUnfairLock(initialState: (work: Task<Void, Never>?.none, expired: false))
    ProcessInfo.processInfo.performExpiringActivity(withReason: "Deliver analytics") { expired in
        if expired {
            state.withLock { $0.expired = true; return $0.work }?.cancel()
            return
        }
        let done = DispatchSemaphore(value: 0)
        let started = state.withLock { state -> Bool in
            guard !state.expired else { return false }
            state.work = Task.detached { await recorder.flushAndWait(); done.signal() }
            return true
        }
        if started { done.wait() }
    }
}
```

An app asks with `UIApplication.beginBackgroundTask`. Its expiration handler runs on the main
actor and has to end the task before it returns. The task is ended exactly once, by whichever of
the handler and the flush gets there first, and never when no time was granted.

```swift
import Aethergram
import UIKit

@MainActor func flushOnBackground(_ recorder: SignalRecorder) {
    recorder.endSession()
    recorder.flush()
    let run = BackgroundRun()
    run.id = UIApplication.shared.beginBackgroundTask(withName: "Deliver analytics") {
        run.expired = true
        run.work?.cancel()
        run.end()
    }
    guard run.id != .invalid else { return }
    guard !run.expired else { return run.end() }
    run.work = Task { await recorder.flushAndWait(); run.end() }
}

@MainActor final class BackgroundRun {
    var id = UIBackgroundTaskIdentifier.invalid
    var work: Task<Void, Never>?
    var expired = false

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
```

**Re-read the stored answer at every activation, not only at launch.** A process can be suspended
and resumed across a change made elsewhere, and step 2 is what adopts it.

**A reset or decline made in another process.** A containing app cannot reach a queue in its
extension's own container, and the extension's recorder only learns of an answer it is handed.
Record the change in storage both processes can read, such as an app group's `UserDefaults`, and
have the process that owns the queue adopt it on its next activation, before anything records:

```swift
if sharedDefaults.bool(forKey: "analyticsResetPending") {  // written by the other process
    recorder.updateConsent(.declined)                       // erases this process's queue and counters
    sharedDefaults.removeObject(forKey: "analyticsResetPending")
}
let answer = storedConsentAnswer()                          // a decline made elsewhere lands here
recorder.updateConsent(answer)
if answer.permitsCollection { recorder.beginSession() }
```

**A host with no consent ask.** Hard-coding `updateConsent(.granted)` makes collection on by
default, and that is not consent. The gate is only as honest as the answer fed to it, so a host
that never asks must not describe itself as consent-gated.

Then replace the SDK's emit calls with `record(_:parameters:floatValue:)`, one surface at a time.
`signalPrefix` is prepended to your names so one dashboard can hold several surfaces; presets
bypass it, because their names are the package's.

These names are taken, so give a signal or parameter of your own another one:

| Name | What happens to it |
|---|---|
| A signal that is `purchase.completed`, `error.occurred`, or `acquisition.newInstallDetected` once the prefix is applied | It goes out as the vendor's own event of that kind, without the fields `recordPurchaseCompleted` or `recordError` would have added |
| A parameter under one of the names in `PayloadKey`, such as `purchase.type`, `error.id`, or `device.platform` | It goes out under the vendor's name for that field, in place of the package's value if there is one. An hour under `calendar.hourOfDay` is raised by one, as the vendor counts hours |
| A parameter named `appID`, `clientUser`, `receivedAt`, `type`, `sessionID`, `isTestMode`, or `floatValue` | It is not sent. These are the vendor's own fields, and parameters sit beside them |
| A signal or parameter whose name has anything but ASCII letters, digits, `.`, `_`, and `-` | Each other character goes out as `_`, an emoji as one or more, so `Cart opened` arrives as `Cart_opened`. The vendor refuses a whole batch over one such name |
| Two parameters that end up with the same name that way | One is sent: the one whose name needed no change, or else the first in sorted order |

Using one of the first two is right only where you mean that event or that field.

The vendor also keeps `count`, `__time`, and every name that begins with `TelemetryDeck.` for itself.
The adapter sends those as you wrote them, so leave them alone.

The vendor takes no event over 1,000,000 bytes. A signal that makes a larger one is never sent, and the
rest of its batch is.

Use `recordPurchaseCompleted` and `recordError` where they fit rather than hand-rolling equivalents
— an adapter maps them onto the vendor's own events, and a hand-rolled purchase signal will not
join with anything.

## Phase 5: wire the data reset

`reset()` erases what the package persists: the pending queue, the file behind it, and the
retention counters. Wire it into whatever your app calls a data reset — that is the point of the
`RetentionStore` seam, since counters kept somewhere a reset cannot reach mean a user who erased
their data kept a retention history.

Erasing the file is best effort against a filesystem that can refuse it, and SECURITY.md says what
that leaves. In short: a store that could not delete its file refuses to read it again for as long
as it lives, and a mark beside the file carries that refusal into later processes — but where the
delete, the overwrite and the mark are all refused, the bytes are still there and the refusal ends
with the process. Do not describe your reset to a user as physical deletion of the queue; what it
reliably ends is the collection, the counters, and anything that would have been sent.

**A reset that also replaces the analytics identifier.** `reset()` leaves consent alone, so the
gate is open on either side of it, and a signal recorded a moment later can leave under the
identifier you are rotating away from, which is the linkage the rotation exists to break. Use
`resetClosingCollection(during:)` instead of `reset()`, and rotate inside it:

```swift
recorder.resetClosingCollection {
    rotateMyAnalyticsIdentifier()   // nothing is recorded, resolved, or sent until this returns
}
```

It erases what `reset()` erases and waits for the erase to reach the store, then runs the closure
on the calling thread with collection closed. Until the closure returns, `record`,
`beginSession()`, and `endSession()` are dropped, no identifier is resolved, and nothing is sent;
a decline erases and stands, and a grant takes effect when the closure returns. Collection then
reopens and, if consent permits, opens a counted session, so do not follow it with
`beginSession()`: the session is already open and the call is redundant. It replaces the decline,
rotate, re-grant, `beginSession()` sequence 0.3.x called for.

That reopened session is the first counted after the erase, but the reopen opened it, so no
`beginSession()` reports it. If your dashboard counts a data reset as a new install, call
`recordNewInstallDetected()` once `resetClosingCollection(during:)` returns, from your usual emit
path; a decline that landed during the closure drops it at the gate like any other record.

Consent is never touched, so there is no answer to read back and restore afterwards, and nothing
that could overwrite a decline arriving mid-reset. Your consent lock does not need to span the
erase. Calls may nest or overlap from several threads; collection reopens when the last one
returns.

**After a plain `reset()`, reopen the counted session.** The erase takes the retention record with
it and `reset()` opens no counted session, so until the next `beginSession()` every signal goes out
with no acquisition or retention fields. Call it at the end of a reset that left collection
enabled, as your activation path does. It returns `true`: the reset took the retention record, so
this session creates a new one.

**A request already sent is not recalled.** The erase cancels a request already handed to the
transport, and the supplied adapter stops it through `URLSession`, but whatever the server had
already received stays received. That request carries the batch it claimed before the erase, under
the identifier resolved for it, which is the correct attribution for signals recorded before the
reset; nothing recorded after it can join that batch. If your reset has to complete with no request
outstanding at all, that is a property of your own network stack rather than something the package
promises.

**Serialize your own consent check with your own identifier read.** If an emit path checks the
stored answer and then resolves an identifier that mints on first read, a decline landing between
those two lines leaves an identifier minted under an answer that is now "no". The package's gate
cannot undo that: the identifier is yours, and it was minted by your code before anything reached
the recorder. Hold one lock across the check and the resolve, and take the same lock where the
answer changes.

That lock is yours and the recorder knows nothing about it, so keep it out of the closures you
hand over. `clientUserProvider`, `environmentProvider`, every `RetentionStore` call, and
`SignalQueueStorage.load()` run inside the recorder's own lock, and one of them taking a lock that
a caller holds while calling in is the two orders that deadlock. `SignalQueueStorage.persist` and
`purge` run outside it, on the writer queue that `flush()`, `reset()`, `resetClosingCollection`,
and a decline wait on, so one of them taking your lock deadlocks against a caller that holds it
while making one of those calls.

## Phase 6: delete the SDK

Remove the vendor SDK dependency, its initialization, and every remaining call into it. Two
transports live at once is the drift this replaces, so do not leave it in place "for now".

Search without extension filters. A stale initialization in a lifecycle hook is one nobody notices
until it posts.

What the swap does to the data, so the dashboard's owner hears it before the charts show it:

- **The retention counters restart.** The package does not read the SDK's counters, and the
  `RetentionStore` starts empty, so every existing install's first `beginSession()` after the swap
  creates its record: `acquisition.firstSessionDate` becomes the migration day, and the session and
  day counts restart with that session and day counted, so the first totals sent are 1. A cohort
  chart shows every existing install arriving on that day. That `beginSession()` also returns
  `true`, so a host that records `recordNewInstallDetected()` on its answer counts every existing
  install as new on that day too. One that can tell a migrated install from a fresh one, from
  something it stored itself, skips the preset for the migrated ones.
- **New installs are counted once per retention record.** The SDK sends
  `TelemetryDeck.Acquisition.newInstallDetected` whenever a session starts with no stored session
  behind it, which also happens after 90 days without a session and after sessions that each
  lasted under a second. `beginSession()` answers `true` only when it creates the retention record,
  so a user returning after a long absence is no longer counted as new.
- **Each return from the background is a session.** The SDK starts a new one on iOS and watchOS only
  after more than five minutes in the background (`Sources/TelemetryDeck/TelemetryClient.swift` at
  2.14.1). Here the wiring in Phase 4 ends one at every trip to the background, so session counts
  rise and the average session gets shorter.
- **The OS versions arrive bare.** The Swift SDK sent `iOS 26.5.1`, `iOS 26.5`, and `iOS 26`; this
  package sends `26.5.1`, `26.5`, and `26`, so a chart grouped on one of them splits at the swap.
- **A Mac Catalyst app reports the Mac's model.** The Swift SDK, at its 2.14.1 tag, sent the processor
  there, such as `arm64` (`Sources/TelemetryDeck/Signals/Signal+Helpers.swift`); this package sends
  the model, such as `Mac16,10`, so a chart grouped on it splits at the swap. A macOS app, and an iPad
  app on a Mac, report the same model as before.
- **A late signal keeps its day.** The package sends to the vendor's v3 interface, which stores the date
  as sent. The Swift SDK sends to v2 at its 2.14.1 tag, and v2 moves a date older than 24 hours to
  exactly 24 hours ago and one in the future to now. So signals from an offline weekend move to the days
  they were recorded on, and a device whose clock is wrong is counted on the day its clock says.
- **The hash the device sends carries over only if the input does.** The adapter sends the hex SHA-256 of
  `clientUserProvider`'s string with `salt` appended. The vendor's Swift SDK, at its 2.14.1 tag,
  hashes the same way (`Sources/TelemetryDeck/Helpers/CryptoHashing.swift`), over the signal's
  `customUserID` if the app passed one, then the configuration's `defaultUser` if the app set one,
  and otherwise, on iOS, `UIDevice.current.identifierForVendor?.uuidString`
  (`Sources/TelemetryDeck/Signals/SignalManager.swift`). For an install to keep its hash, return
  that same string, unhashed, and keep `salt` at the SDK's value — empty unless the app set one.
- **The server stored the same user in our one test, but the vendor doesn't promise it.** The server salts
  and hashes that hash again before it stores it, and the vendor's v2 and v3 pages do not say whether both
  use the same salt. On 2026-12-25, one test-mode signal from 2.1.1 to v2 and one from 4.0.0 to v3, for
  one made-up user of one app, were stored under one user hash. If the salts ever differ, every user who
  moves from v2 counts as new once. Compare one install on both before you promise an unbroken count.

Then confirm, on a real run:

1. With consent withheld, the queue file does not exist and no request is made.
2. After granting, signals reach the dashboard under their existing names, but for the characters
   Phase 4 says go out as `_`.
3. After declining, the queue file is gone and the retention record is cleared.
4. A build that is not an App Store install lands in the test partition.

## What stays yours

- Signal names, parameter keys, and the values inside them, apart from the names Phase 4 lists as
  taken. Nothing here looks at what a name or a value says, so a parameter carrying a user's name
  publishes a user's name.
- The consent UI and where the answer is stored. The package reads a verdict; it does not ask.
- The analytics identifier and its disclosure.
- The app's own privacy manifest and the App Store privacy answers. The adapter's bundle,
  `Aethergram_AethergramTelemetryDeck.bundle`, ships a `PrivacyInfo.xcprivacy` declaring the data
  types TelemetryDeck's SDK declares at 2.14.1, Product Interaction and Device ID, each not linked
  to the user, not used for tracking, and collected for analytics, with no tracking, no tracking
  domains, and no required-reason APIs. The core ships no manifest, because it never transmits. By
  the data types Apple's App Privacy Details use:

  | Data type | What in the payload | Declared by |
  |---|---|---|
  | Product Interaction | Every signal: its name, parameters, and timestamps | The adapter |
  | Device ID | `clientUser`, hashed as the vendor's SDK hashes it, as stable as the identifier you return | The adapter |
  | Purchase History | `recordPurchaseCompleted` | Your app, if you call it |
  | Other Diagnostic Data | `recordError` | Your app, if you call it |

  With the default `environmentProvider`, every signal also carries the app version, device model,
  OS version, region, the language the user prefers on the device, and the language the app runs
  in, as every signal from the vendor's SDK does, and its manifest declares no further type for
  them. If you return a user identifier rather than a device one, or use any of this for tracking,
  the app's manifest and answers say so; the package's cannot.
