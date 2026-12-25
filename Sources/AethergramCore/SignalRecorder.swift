import Foundation
#if canImport(os)
    import os
#endif

/// The package's one entry point: consent gate, durable queue, batching,
/// backoff, and the retention counters, over a transport it knows nothing
/// about.
///
/// **Consent is the invariant, not a filter.** Until `updateConsent(.granted)`
/// lands, `record` enqueues nothing, writes nothing, resolves no identifier,
/// advances no counter, and reaches no transport; a later decline purges the
/// queue and the counters rather than merely stopping new writes. Every one of
/// those clauses is asserted in `ConsentEnforcementTests`, because a
/// transport-only assertion cannot tell "dropped before enqueue" from
/// "enqueued but not yet sent", and only the first is what consent requires.
///
/// **Recording is synchronous and never throws.** Consumers emit from view
/// code and lifecycle hooks; a call that could suspend would change every call
/// site and a call that could fail would put error handling on paths that have
/// nothing useful to do with the error. Queue persistence and transmission
/// are deferred off the caller; a retention checkpoint is saved on the
/// caller's thread, under the recorder's lock.
public final class SignalRecorder: Sendable {
    // MARK: Lifecycle

    /// Every host seam but the transport and the queue's writes is called
    /// with the recorder's lock held. That lock is not recursive: a seam that
    /// calls back into the recorder terminates the process at the entry point
    /// it called.
    ///
    /// - Parameters:
    ///   - configuration: Batching, delivery, and logging policy, read for the
    ///     life of the recorder.
    ///   - transport: Where batches go. Called from the recorder's own drain
    ///     task at utility priority and never under its lock, so a send may
    ///     suspend for as long as the network takes.
    ///   - queueStorage: The durable queue. `load()` is called under the lock,
    ///     until one returns; `persist` and `purge` run on the recorder's
    ///     serial writer queue. None may call back into the recorder.
    ///   - retentionStore: Where the session counters live. Every call is made
    ///     under the lock, and none may call back into the recorder.
    ///   - clientUserProvider: Resolves the consumer's analytics identifier.
    ///     Called only on a transmit that consent already permits, so an
    ///     implementation that mints and persists an identifier on first read
    ///     cannot plant one before the answer. Called under the lock on the
    ///     drain's thread rather than any caller's: it must be cheap,
    ///     must not hop to the main actor — `MainActor.assumeIsolated` traps
    ///     there, and `DispatchQueue.main.sync` deadlocks against a record the
    ///     main thread is making — and must not call back into the recorder.
    ///   - environmentProvider: The authored default payload. Called at most
    ///     once per grant, on the first permitted record, for the same reason.
    ///     It cannot drop the package's identity: the recorder stamps
    ///     `sdk.name`, `sdk.version`, and `sdk.nameAndVersion` itself.
    ///     Called under the lock on whichever thread made that record, with
    ///     the same constraints as `clientUserProvider`.
    ///   - calendar: The calendar day-keyed counters and the hour-of-day field
    ///     are computed in. The default follows the device when its time zone
    ///     or calendar changes; any other stays as it was given.
    ///   - now: The clock stamped on every signal and session boundary. A
    ///     retry deadline does not read it: that is measured on a monotonic
    ///     clock, so a wall-clock change cannot move it.
    public init(
        configuration: AethergramConfiguration,
        transport: any SignalTransport,
        queueStorage: any SignalQueueStorage,
        retentionStore: any RetentionStore,
        clientUserProvider: @escaping @Sendable () -> String?,
        environmentProvider: @escaping @Sendable () -> [String: String] = { EnvironmentSnapshot.current().parameters },
        calendar: Calendar = .autoupdatingCurrent,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.transport = transport
        self.queueStorage = queueStorage
        writer = QueueWriter(storage: queueStorage, label: "\(configuration.logSubsystem).aethergram-queue-writer")
        self.retentionStore = retentionStore
        self.clientUserProvider = clientUserProvider
        self.environmentProvider = environmentProvider
        self.calendar = calendar
        self.now = now
        logger = Logger(subsystem: configuration.logSubsystem, category: "aethergram")
    }

    // MARK: Public

    /// Adopts the consumer's consent answer. Granting opens the gate;
    /// anything other than granted closes it *and* erases what was collected
    /// under it — the queue file, the retention counters, and the pending
    /// batch — because a toggle that leaves yesterday's signals on disk to be
    /// sent later is not an off switch.
    ///
    /// A grant also restores the queue a killed process left, reading the
    /// store under the lock on the calling thread, and schedules its delivery,
    /// since nothing else may record before the host is suspended again.
    ///
    /// A non-granted answer blocks the caller until the erase reaches the
    /// queue store. A send already handed to the transport is cancelled, not
    /// recalled: a transport that honours cancellation stops it.
    public func updateConsent(_ state: ConsentState) {
        requireNoReentry()
        guard state.permitsCollection else {
            erase { $0.consent = state }
            logger.info("consent withheld state=\(state.rawValue, privacy: .public) queue purged")
            return
        }
        let queued: Int = lock.withLock { current in
            current.consent = state
            // A grant during a closing reset takes effect at its reopen.
            guard current.gateOpen else { return 0 }
            Self.openSessionIfNeeded(&current)
            restoreQueueIfNeeded(&current)
            return current.pending.count
        }
        logger.info("consent granted")
        // A queue a killed process left has nobody else coming for it: the
        // host may record nothing before it is suspended again.
        if queued > 0 {
            startDrain(after: configuration.deliveryDelay(queued: queued))
        }
    }

    /// Records a consumer signal. The configured prefix is applied here.
    ///
    /// Two sets of names are taken. A signal whose name, prefix included, is a
    /// `PresetSignal` raw value is that preset to an adapter, which may send it
    /// as its vendor's own event. A parameter under a `PayloadKey` name
    /// replaces the package's value for that field, and an adapter treats it as
    /// that field. An adapter can take further names for its vendor's own
    /// fields, and change the characters its vendor refuses in a name.
    public func record(_ name: String, parameters: [String: String] = [:], floatValue: Double? = nil) {
        requireNoReentry()
        enqueue(name: configuration.signalPrefix + name, parameters: parameters, floatValue: floatValue)
    }

    /// Records the purchase preset. Unprefixed: the name is the package's, and
    /// each adapter maps it onto its vendor's own purchase event.
    public func recordPurchaseCompleted(_ details: PurchaseDetails, parameters: [String: String] = [:]) {
        requireNoReentry()
        enqueue(
            name: PresetSignal.purchaseCompleted.rawValue,
            parameters: details.parameters.merging(parameters) { $1 },
            floatValue: details.price
        )
    }

    /// Records the error preset. `id` is the consumer's vocabulary; the package
    /// only carries it.
    ///
    /// `id` is assigned last, so it wins a collision with `parameters`. That is
    /// not the caller-wins rule the recorder applies to package defaults: this key
    /// carries the signal's identity and arrives through its own argument, so a
    /// stray dictionary entry under the same name is a mistake rather than a
    /// more specific value.
    public func recordError(id: String, parameters: [String: String] = [:]) {
        requireNoReentry()
        var combined = parameters
        combined[PayloadKey.errorID] = id
        enqueue(name: PresetSignal.errorOccurred.rawValue, parameters: combined, floatValue: nil)
    }

    /// Records the new-install preset. Unprefixed, like the other presets.
    ///
    /// Call it when `beginSession()` returns true. The recorder never records
    /// it on its own, so it takes the host's emit path, and whatever the host
    /// decides there, as every other signal does. The acquisition date the
    /// vendor's SDK attaches to it already rides every signal once a session
    /// is counted.
    public func recordNewInstallDetected(parameters: [String: String] = [:]) {
        requireNoReentry()
        enqueue(name: PresetSignal.newInstallDetected.rawValue, parameters: parameters, floatValue: nil)
    }

    /// Opens a session for the counters. A session boundary is host-specific —
    /// a short-lived extension process has no app foreground to key off — so
    /// the host calls it and the package counts.
    ///
    /// The session stays open until `endSession()`. Without that call every
    /// later activation in the process goes on with it, whatever the day, and
    /// counts neither a session nor a day.
    ///
    /// - Returns: Whether this call created the retention record: the session
    ///   it opened is the first counted since install, or since the last erase,
    ///   and the host records `recordNewInstallDetected` on it. False on every
    ///   later session, on a call while the session this recorder opened is
    ///   still open, and whenever collection is not permitted. The session
    ///   `resetClosingCollection(during:)` reopens is counted by that reopen,
    ///   so no later call reports it. A `RetentionStore` whose `load()` returns
    ///   nil, including for a record it could not decode, reads as no record,
    ///   and the next session reports true. Each recorder loads the record
    ///   once, so two live processes over one store that both load it before
    ///   either saves can each report true, and each then saves over the
    ///   other's record.
    @discardableResult
    public func beginSession() -> Bool {
        requireNoReentry()
        return lock.withLock { current in
            guard current.gateOpen else { return false }
            return openCountedSession(&current)
        }
    }

    /// Closes the session opened by `beginSession()` and folds its duration
    /// into the averages. Call it on every deactivation: a process that is
    /// suspended and resumed counts its next session only if this one ended.
    ///
    /// Only a session this instance opened. One inherited from another
    /// process is left for the next `beginSession()` to close against its own
    /// checkpoint: the store may be shared with a process still running that
    /// session, and closing it against this clock counts time nobody spent.
    public func endSession() {
        requireNoReentry()
        lock.withLock { current in
            guard current.gateOpen, current.ownsOpenSession,
                  let existing = current.retention else { return }
            current.openedSessionAt = nil
            let record = RetentionCounters.recordingSessionEnd(in: existing, at: now())
            current.retention = record
            retentionStore.save(record)
        }
    }

    /// Best-effort send now. Called on the consumer's deactivation hook, where
    /// the process may not survive long enough to finish — which is why the
    /// queue is durable rather than why this call blocks.
    ///
    /// Blocks the caller until every queue write submitted before the call
    /// has reached the store, after asking once more for a queue that could
    /// not be read. A write submitted after the call, from any
    /// thread, is not promised by the return, and lengthens the wait by at
    /// most one store call. It does not wait for the send.
    public func flush() {
        requireNoReentry()
        // The consumer calls this on its way out of an active cycle, which is
        // the one moment a not-yet-written queue would be lost rather than
        // merely late. So a queue that could not be read is asked for here,
        // where a retry owed would put off the drain that asks otherwise.
        lock.withLock { if $0.gateOpen { restoreQueueIfNeeded(&$0) } }
        writer.waitForPendingWrites()
        startDrain(after: 0)
    }

    /// `flush()` for a caller that can wait for the send: starts one delivery
    /// pass now and waits for that pass to finish, then for every queue write
    /// submitted by then, the pass's own removal included, to reach the store.
    ///
    /// A pass already sending is the one it waits for. It promises that
    /// pass's completion, not delivery of everything queued: a pass ends
    /// when the queue empties or a send fails.
    ///
    /// It starts no pass, and waits only for the writes, when a retry is
    /// already owed, which it never hurries: a flush comes on the host's
    /// cadence, and one that could hurry a retry would collapse the backoff;
    /// when consent is not granted; and while collection is closed for
    /// `resetClosingCollection(during:)`. An erase while it waits — a
    /// decline or a reset — cancels the pass, and a transport that honours
    /// cancellation ends the send, so the wait ends with it.
    ///
    /// Cancelling the calling task returns it promptly from either wait, and
    /// forfeits the promise that the writes have landed. The pass and the
    /// writes carry on. It still takes the recorder's lock first, so a
    /// restore or an identifier resolution holding that lock delays even a
    /// cancelled call.
    ///
    /// Named apart from `flush()` because an async overload of one name wins
    /// in every async context, which would turn each existing unawaited call
    /// there into a compile error.
    public func flushAndWait() async {
        requireNoReentry()
        let (pass, preempted): (Task<Void, Never>?, Task<Void, Never>?) = lock.withLock { current in
            guard current.gateOpen else { return (nil, nil) }
            restoreQueueIfNeeded(&current)
            guard Self.secondsOwed(current.retryNotBefore) == 0 else { return (nil, nil) }
            let preempted = scheduleDrain(&current, after: 0)
            return (current.drain?.task, preempted)
        }
        preempted?.cancel()
        // Unstructured, so a cancelled caller need not wait for it to end. The
        // stream ends its iteration on the finish or on the caller's own
        // cancellation, whichever comes first.
        let (finished, continuation) = AsyncStream.makeStream(of: Void.self)
        Task { [writer] in
            await pass?.value
            await writer.awaitPendingWrites()
            continuation.finish()
        }
        for await _ in finished {}
    }

    /// Erases everything the package persists. Wire it into the host's
    /// data-reset path: this is what makes the retention counters clearable,
    /// which the SDK this replaces offered no way to do.
    ///
    /// Blocks the caller until the erase reaches the queue store, and leaves
    /// consent as it was.
    public func reset() {
        requireNoReentry()
        erase()
        logger.info("reset ok")
    }

    /// `reset()` with collection closed for the length of `body`, for a host
    /// whose data reset also replaces what `clientUserProvider` returns.
    ///
    /// Erases what `reset()` erases and waits for the erase to reach the
    /// queue store, then runs `body` on the calling thread, outside the
    /// recorder's lock, with the gate shut. Until it returns, `record`,
    /// `beginSession()`, and `endSession()` are dropped, no identifier is
    /// resolved, and nothing is sent, as before a grant. A send already
    /// handed to the transport is cancelled and its verdict discarded, as
    /// for `reset()`.
    ///
    /// Collection reopens when `body` returns or throws; an error it throws
    /// reaches the caller after the reopen. Calls nest, and may overlap from
    /// several threads: collection reopens only when the last of them
    /// returns, in whatever order they finish. If consent permits then, the
    /// reopen opens a counted session, as `beginSession()` does, where
    /// `reset()` only mints an uncounted session identifier.
    ///
    /// During `body`:
    /// - a decline erases as usual, and stands after the reopen;
    /// - a grant takes effect at the reopen, not before;
    /// - `flush()` still waits for the queue writes and starts no drain;
    /// - `flushAndWait()` starts no pass and waits only for the queue writes;
    /// - `reset()` erases and leaves collection closed.
    ///
    /// - Parameter body: The host's own reset work, typically replacing the
    ///   identifier `clientUserProvider` returns.
    /// - Throws: What `body` throws, once collection has reopened.
    public func resetClosingCollection(during body: () throws -> Void) rethrows {
        requireNoReentry()
        erase { $0.closedForReset += 1 }
        logger.info("reset ok collection=closed")
        defer {
            let reopened: Bool = lock.withLock { current in
                current.closedForReset -= 1
                // In the same section as the last decrement, so no record
                // lands between the reopen and its session.
                guard current.gateOpen else { return false }
                openCountedSession(&current)
                return true
            }
            if reopened { logger.info("collection reopened") }
        }
        try body()
    }

    // MARK: Internal

    /// Every mutation of the durable queue goes through here, never through
    /// `queueStorage` directly; `load()` is the one read and stays direct.
    /// Its barrier waits for the writes submitted before the wait began, and
    /// a later write lengthens it by at most one store call.
    ///
    /// Internal rather than private so a test can wait on the same writes
    /// `flush()` waits on. Both the property and `waitForPendingWrites()` have
    /// production callers, so this widens visibility without adding surface
    /// that exists only for tests.
    let writer: QueueWriter

    /// How many drains this recorder has ever scheduled. A count rather than
    /// the slot, because a slot read after the fact cannot tell a drain that
    /// was never scheduled from one that ran, found nothing, and gave it back.
    var drainsScheduled: Int {
        lock.withLock { $0.lastDrainID }
    }

    /// Seconds until the retry the last failure owes, and zero when none is.
    var secondsUntilRetry: TimeInterval {
        lock.withLock { Self.secondsOwed($0.retryNotBefore) }
    }

    /// Sends queued signals until the queue empties, a send fails, or the
    /// drain loses the slot, then gives the slot back. Internal rather than
    /// private so a test can stand in for a scheduled drain that arrives late.
    ///
    /// - Parameter slot: The id the drain was scheduled under.
    func drain(slot: Int) async {
        while await sendNextBatch(slot: slot) {}
        releaseDrainSlot(slot)
    }

    // MARK: Private

    /// The one drain that may send, under the id it was scheduled with.
    ///
    /// Holding the slot is the whole of a drain's authority: it claims, sends,
    /// and applies a verdict only while its id is the one in the slot. An erase
    /// empties the slot in the section that drops the queue, so a drain whose
    /// cancelled send has not yet unwound can touch nothing that came after.
    private struct Drain {
        let id: Int
        let task: Task<Void, Never>
        /// False while it sleeps out its delay, when a hurried drain may take
        /// its place. Cancelling a running one would not stop it, so a second
        /// would send the same batch again and walk through the backoff.
        var isRunning: Bool
    }

    private struct State {
        var consent: ConsentState = .neverAsked
        var pending: [Signal] = []
        var environment: [String: String]?
        var retention: RetentionRecord?
        var retentionLoaded = false
        /// Whether the queue on disk has been read or erased. Until then
        /// `pending` is not the whole queue, and nothing is written over it.
        var queueRestored = false
        var restoreFailing = false
        var drain: Drain?
        /// The last id handed to a drain. Monotonic, so an id a task holds is
        /// never the one a later task was given.
        var lastDrainID = 0
        /// Where in `pending` the batch the drain handed to the transport is.
        /// Positions, because two signals recorded alike are equal: removing
        /// what was sent by value could take the signal that replaced it. An
        /// overflow during the send moves it down, and a restore moves it up.
        var inFlight = 0 ..< 0
        var consecutiveFailures = 0
        /// When the next attempt is owed, after a failure. Tracked apart from
        /// the coalescing delay because the two answer different questions: a
        /// delay says how long a batch may wait for company, and this says how
        /// long the endpoint gets before it is asked again. A zero-delay
        /// request may collapse the first and never the second.
        ///
        /// Continuous rather than the injected clock: it is compared against
        /// the sleep a drain actually serves, which is `Task.sleep`'s, and a
        /// wall clock that jumps would move a deadline that did not.
        var retryNotBefore: ContinuousClock.Instant?
        var sessionID = ""
        /// The start this instance stamped on the session it opened, so a
        /// repeat `beginSession()` before `endSession()` can be told apart
        /// from one that inherits a dead process's open session.
        var openedSessionAt: Date?

        /// How many `resetClosingCollection(during:)` callbacks are running.
        /// The gate is shut while any is, whatever consent says.
        var closedForReset = 0
        /// Signals dropped since the queue last had room, and zero while it
        /// has room. What logs the overflow once on the way in and once on
        /// the way out, rather than on every record in between.
        var droppedInOverflow = 0

        /// Whether anything may be collected, queued, or sent now.
        var gateOpen: Bool {
            consent.permitsCollection && closedForReset == 0
        }

        /// Whether the open session is the one this instance stamped, rather
        /// than one left by a dead process or a live one sharing the store.
        var ownsOpenSession: Bool {
            guard let openedSessionAt else { return false }
            return retention?.openSessionStartedAt == openedSessionAt
        }

        /// Whether the drain scheduled as `slot` may still claim, send, and
        /// apply what came of it.
        func drainHolds(_ slot: Int) -> Bool {
            gateOpen && drain?.id == slot
        }

        /// Drops the oldest signals past `limit`, and returns how many.
        mutating func evictOldest(past limit: Int) -> Int {
            let overflow = pending.count - limit
            guard overflow > 0 else { return 0 }
            pending.removeFirst(overflow)
            inFlight = max(0, inFlight.lowerBound - overflow) ..< max(0, inFlight.upperBound - overflow)
            return overflow
        }

        /// Drops everything collected under a grant, and returns the drain it
        /// took the slot from. Starting over from an empty state, rather than
        /// clearing field by field, erases a field added later by default; the
        /// ones carried across are the ones an erase must not move.
        ///
        /// `queueRestored` is left true rather than cleared: after the purge
        /// that follows, nothing on disk is ours, and re-reading would let a
        /// later grant resurrect declined-era signals from a file whose
        /// deletion failed, which a decline is supposed to have ended.
        mutating func eraseCollected() -> Task<Void, Never>? {
            let detached = drain?.task
            var erased = State()
            erased.consent = consent
            erased.closedForReset = closedForReset
            erased.lastDrainID = lastDrainID
            erased.queueRestored = true
            self = erased
            return detached
        }
    }

    private let configuration: AethergramConfiguration
    private let transport: any SignalTransport
    private let queueStorage: any SignalQueueStorage
    private let retentionStore: any RetentionStore
    private let clientUserProvider: @Sendable () -> String?
    private let environmentProvider: @Sendable () -> [String: String]
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let logger: Logger

    /// The device's calendar as it stands, where that is the one asked for. An
    /// autoupdating one can move between two reads, so a signal computes all
    /// its fields from one of these: its hour and its day name the same clock.
    private var calendarNow: Calendar {
        calendar == .autoupdatingCurrent ? .current : calendar
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    /// The first line of every public entry point. A host seam called under
    /// the lock that calls back in would otherwise die inside the lock's own
    /// recursion check, frames away from the call that caused it; this names
    /// the entry point instead.
    private func requireNoReentry() {
        lock.precondition(.notOwner)
    }

    /// Mints a session identifier where consent permits and none is open. It
    /// only ever fills an empty slot: a session an erase dropped must not come
    /// back, and one already open must not be replaced under its own signals.
    private static func openSessionIfNeeded(_ state: inout State) {
        guard state.gateOpen, state.sessionID.isEmpty else { return }
        state.sessionID = UUID().uuidString
    }

    /// Opens and counts a session, unless this instance's own is open. Call
    /// from inside the lock, with the gate open. Returns whether it created
    /// the retention record, which it answers only after loading the stored
    /// one, since a record made before this session has already read it.
    @discardableResult
    private func openCountedSession(_ current: inout State) -> Bool {
        let started = now()
        let calendar = calendarNow
        loadRetentionIfNeeded(&current, at: started, calendar: calendar)
        // A session this instance already opened stays open. Two calls land
        // in one activation whenever consent is adopted from another device
        // — the host grants on that arrival, before the cycle's own session
        // emit — and without this the second call would close the first at
        // a near-zero duration and count the cycle twice.
        //
        // The comparison is against our own stamp, not merely against a
        // non-nil `openSessionStartedAt`: a session left open by a process
        // that died is also open, and closing that one is the entire point
        // of the inference path.
        if current.ownsOpenSession { return false }
        let createsRecord = current.retention == nil
        current.openedSessionAt = started
        current.sessionID = UUID().uuidString
        let record = RetentionCounters.recordingSessionStart(
            in: current.retention,
            at: started,
            calendar: calendar
        )
        current.retention = record
        retentionStore.save(record)
        return createsRecord
    }

    /// The one place a signal becomes queued state. Everything the invariant
    /// forbids before consent — the payload read, the identifier, the disk
    /// write — sits behind the guard on the first line.
    private func enqueue(name: String, parameters: [String: String], floatValue: Double?) {
        let enqueued: (queued: Int, overflowBegan: Bool)? = lock.withLock { current in
            guard current.gateOpen else { return nil }
            restoreQueueIfNeeded(&current)
            let recordedAt = now()
            let calendar = calendarNow
            loadRetentionIfNeeded(&current, at: recordedAt, calendar: calendar)

            if current.environment == nil { current.environment = environmentProvider() }
            var merged = current.environment ?? [:]
            // The identity is stamped here rather than left to the provider,
            // because a host that overrides the environment would otherwise
            // drop the three fields every signal is promised to carry.
            merged.merge(Aethergram.parameters) { $1 }
            merged.merge(EnvironmentSnapshot.calendarParameters(at: recordedAt, calendar: calendar)) { $1 }
            merged.merge(
                RetentionCounters.parameters(from: current.retention, at: recordedAt, calendar: calendar)
            ) { $1 }
            // Consumer parameters win: the package's defaults are context, and
            // a caller that names the same key means the more specific thing.
            merged.merge(parameters) { $1 }
            // Only our own session's checkpoint moves. An inherited one closes
            // against the activity its own process last recorded, and moving
            // that to now would count the gap since the kill as use.
            if current.ownsOpenSession, let retention = current.retention {
                let touched = RetentionCounters.touching(retention, at: recordedAt)
                current.retention = touched.record
                // Saved under the lock that produced it: a record computed here
                // and saved after the release can land behind a concurrent
                // `clear()` and restore counters an erase dropped.
                if touched.shouldPersist { retentionStore.save(touched.record) }
            }
            // Stamped at record time rather than at send: a signal restored
            // after a kill would otherwise leave under a session that opened
            // after it happened. Never empty while the gate is open — a grant
            // and a reset both mint one.
            current.pending.append(
                Signal(
                    name: name,
                    parameters: merged,
                    floatValue: floatValue,
                    sessionID: current.sessionID,
                    recordedAt: recordedAt
                )
            )
            let overflow = current.evictOldest(past: configuration.queueLimit)
            let overflowBegan = overflow > 0 && current.droppedInOverflow == 0
            current.droppedInOverflow += overflow
            // The encode and the atomic write happen on the writer's serial
            // queue, off this thread. Not every O(queue) cost goes with them:
            // the snapshot shares this array's storage, so the next append or
            // eviction while the writer still holds it copies the whole queue
            // here, under the lock.
            persistQueue(current)
            return (current.pending.count, overflowBegan)
        }
        guard let enqueued else {
            logger.debug("record skip consent-withheld")
            return
        }
        // Once on the way in, not per record: a queue stays full for as long
        // as the device is offline, and every emit in that stretch would
        // otherwise persist an error line.
        if enqueued.overflowBegan {
            logger.error("queue overflow began limit=\(self.configuration.queueLimit) dropping=oldest")
        }
        logger.debug("record ok name=\(name, privacy: .public) queued=\(enqueued.queued)")
        // A full batch goes now; anything less coalesces, so a burst of signals
        // costs one POST rather than one each. Without this the only drain was
        // the consumer's resign-time flush, and an app extension is suspended
        // moments after resigning — so nothing ever actually left the device.
        startDrain(after: configuration.deliveryDelay(queued: enqueued.queued))
    }

    /// One transmission attempt. Returns whether another batch should follow
    /// immediately, so `drain` stays a loop over a single decision.
    private func sendNextBatch(slot: Int) async -> Bool {
        guard let batch = nextBatch(slot: slot) else { return false }
        // Last gate before the bytes leave. It narrows the window rather than
        // closing it: nothing in here can recall a request already handed to
        // the transport, so what it buys is that the answer is re-read at the
        // instant of handoff. A decline after that purges the queue behind it,
        // and nothing further follows.
        guard lock.withLock({ $0.drainHolds(slot) }) else { return false }
        let outcome = await transport.send(batch)
        return apply(outcome, count: batch.signals.count, slot: slot)
    }

    /// Claims the front of the queue for the drain holding `slot`.
    ///
    /// The identifier is resolved in here rather than by the caller: outside
    /// the lock, a decline landing between the consent check and the read would
    /// let the host mint one while the answer is withheld.
    private func nextBatch(slot: Int) -> SignalBatch? {
        lock.withLock { current -> SignalBatch? in
            guard current.drainHolds(slot) else { return nil }
            current.drain?.isRunning = true
            restoreQueueIfNeeded(&current)
            guard !current.pending.isEmpty else {
                // Freed in the section that found nothing left, so a record or
                // a `flushAndWait()` that lands next gets a drain of its own
                // rather than one that has already decided to stop.
                current.drain = nil
                return nil
            }
            guard let clientUser = clientUserProvider() else {
                // Counted as a failure so the capped backoff damps the retry:
                // a host that never resolves an identifier would otherwise be
                // woken at the steady interval for the life of the process.
                // Owed like any other failure, or a flush would ask the host
                // for an identifier it has already said it does not have, as
                // often as the consumer flushes.
                oweRetry(&current)
                logger.error("drain halt reason=no-client-user")
                return nil
            }
            let signals = Array(current.pending.prefix(configuration.batchSize))
            current.inFlight = 0 ..< signals.count
            return SignalBatch(signals: signals, clientUser: clientUser)
        }
    }

    /// Applies a transport verdict to the queue. Delivered and permanently
    /// rejected batches both leave it: a batch the server will keep refusing is
    /// not worth a retry slot forever.
    private func apply(_ outcome: TransportOutcome, count: Int, slot: Int) -> Bool {
        let overflowDropped: Int? = lock.withLock { current in
            // A verdict on a batch an erase has since dropped applies to
            // nothing: its removal would take the front off a queue recorded
            // after the erase.
            guard current.drainHolds(slot) else { return nil }
            switch outcome {
            case .delivered, .permanent:
                current.pending.removeSubrange(current.inFlight)
                current.inFlight = 0 ..< 0
                current.consecutiveFailures = 0
                current.retryNotBefore = nil
                persistQueue(current)
                guard current.pending.count < configuration.queueLimit else { return 0 }
                defer { current.droppedInOverflow = 0 }
                return current.droppedInOverflow
            case .retryable:
                current.inFlight = 0 ..< 0
                oweRetry(&current)
                return 0
            }
        }
        guard let overflowDropped else {
            logger.info("send outcome discarded count=\(count) reason=erased")
            return false
        }
        if overflowDropped > 0 {
            logger.info("queue overflow ended dropped=\(overflowDropped)")
        }
        // Whether anything is left is the next claim's to find, because it
        // frees the slot on the answer.
        switch outcome {
        case .delivered:
            logger.info("send ok count=\(count)")
            return true
        case let .permanent(reason):
            logger.error("send dropped count=\(count) reason=\(reason, privacy: .public)")
            return true
        case let .retryable(reason):
            logger.info("send retry count=\(count) reason=\(reason, privacy: .public)")
            return false
        }
    }

    /// Makes `change`, drops everything collected under the grant, in memory
    /// and on disk, and returns once the delete has landed.
    ///
    /// The change, the drop, and the submitted purge share one lock section. A
    /// `record` landing between them — a reset keeps consent granted, so
    /// nothing stops one — would persist its queue and save its counters, and
    /// this older purge and clear would then delete them. Submitting the purge
    /// here orders it first: the writer keeps it pending under any snapshot
    /// submitted after it. Emptying the slot in the same section lets that
    /// record schedule a drain of its own.
    ///
    /// The cancel stays outside, because it would run a cancellation handler
    /// on this thread with the lock held. So does the wait, which is what
    /// keeps a recorder torn down in the same breath as a decline from
    /// leaving the file behind.
    private func erase(_ change: @Sendable (inout State) -> Void = { _ in }) {
        let detached: Task<Void, Never>? = lock.withLock { current in
            change(&current)
            let detached = current.eraseCollected()
            writer.purge()
            retentionStore.clear()
            // A reset leaves consent alone, so the gate may still be open and
            // the next batch needs a session of its own.
            Self.openSessionIfNeeded(&current)
            return detached
        }
        detached?.cancel()
        writer.waitForPendingWrites()
    }

    /// Reads the durable queue back, once: an erase leaves it read, so a
    /// regrant cannot restore what the erase was told to drop. A load that
    /// throws is asked again at the next grant, record, claim, or flush.
    /// Signals persisted by a process the OS killed go ahead of everything
    /// this process has recorded, a batch in flight included, so what an
    /// overflow drops is the oldest there is.
    private func restoreQueueIfNeeded(_ state: inout State) {
        guard !state.queueRestored else { return }
        let restored: [Signal]
        do {
            restored = try queueStorage.load()
        } catch {
            // Once per stretch rather than on every record in it.
            if !state.restoreFailing {
                logger.error("queue read fail \(error.localizedDescription, privacy: .public)")
            }
            state.restoreFailing = true
            return
        }
        state.queueRestored = true
        let recordedBefore = !state.pending.isEmpty
        state.pending.insert(contentsOf: restored, at: 0)
        state.inFlight = state.inFlight.lowerBound + restored.count ..< state.inFlight.upperBound + restored.count
        // Oldest-first, matching enqueue's eviction: a queue file written under
        // a higher limit must not transmit past the cap now in force.
        let overflow = state.evictOldest(past: configuration.queueLimit)
        if overflow > 0 { logger.error("restore overflow dropped=\(overflow)") }
        if overflow > 0 || recordedBefore { persistQueue(state) }
    }

    /// Submits the whole queue to the writer, unless there is one on disk this
    /// recorder has not read, which the write would replace.
    ///
    /// Call from inside the lock section that changed the queue. That makes
    /// writes land in the order the changes did: a snapshot submitted after
    /// the release could land behind a newer one and drop its signals.
    private func persistQueue(_ state: State) {
        guard state.queueRestored else { return }
        writer.persist(state.pending)
    }

    /// Day strings are converted here, once per load, rather than on every
    /// signal: a record from before 0.3.2 holds the device's own numbering,
    /// and reading it back costs calendar work per day. The converted record
    /// is what the next save persists.
    private func loadRetentionIfNeeded(_ state: inout State, at date: Date, calendar: Calendar) {
        guard !state.retentionLoaded else { return }
        state.retentionLoaded = true
        state.retention = retentionStore.load().map {
            RetentionCounters.convertingDaysToGregorian(in: $0, at: date, calendar: calendar)
        }
    }

    /// Starts the one owned drain, or lets an existing one stand.
    ///
    /// A zero delay means "send now" and is the only thing that hurries a drain
    /// still waiting out its interval; the waiting task is cancelled and
    /// replaced. A running drain always stands, because delivery is already
    /// happening and a second task would duplicate the batch.
    ///
    /// What a zero delay cannot do is skip a retry the last failure owes. A
    /// flush and a full batch both ask for one, and both happen on the
    /// consumer's cadence rather than the endpoint's, so a backoff any of them
    /// could collapse would only damp a queue nobody was recording into.
    ///
    /// The cancel reaches only a waiting task, which has claimed no batch, so
    /// it loses nothing. A send in flight is cancelled only by an erase.
    private func startDrain(after delay: TimeInterval) {
        lock.withLock { scheduleDrain(&$0, after: delay) }?.cancel()
    }

    /// `startDrain`'s decision, for a caller already inside the lock. Returns
    /// the waiting task it pre-empted, to be cancelled outside the lock.
    ///
    /// The task is utility, matching the writer queue, rather than inherited:
    /// most records come from the main actor, and a drain at its priority would
    /// put the encode and the request in contention with the host's UI.
    private func scheduleDrain(_ current: inout State, after delay: TimeInterval) -> Task<Void, Never>? {
        guard current.gateOpen else { return nil }
        let due = max(delay, Self.secondsOwed(current.retryNotBefore))
        let waiting = current.drain
        if let waiting, waiting.isRunning || due > 0 { return nil }
        current.lastDrainID += 1
        let id = current.lastDrainID
        let task = Task(priority: .utility) { [weak self] in
            // Cancelled in its sleep, it has lost the slot already.
            if due > 0, await (try? Task.sleep(for: .seconds(due))) == nil { return }
            await self?.drain(slot: id)
        }
        current.drain = Drain(id: id, task: task, isRunning: due == 0)
        return waiting?.task
    }

    /// Records what the next attempt owes the endpoint after a failure: a
    /// jittered draw, so installs that failed together do not retry together.
    /// Call from inside the lock.
    private func oweRetry(_ state: inout State) {
        state.consecutiveFailures += 1
        var generator = SystemRandomNumberGenerator()
        let interval = configuration.backoffInterval(
            consecutiveFailures: state.consecutiveFailures,
            using: &generator
        )
        state.retryNotBefore = ContinuousClock.now.advanced(by: .seconds(interval))
    }

    /// Seconds still owed, and zero once the deadline is served or was never
    /// set — so the caller can take the later of it and its own delay.
    private static func secondsOwed(_ deadline: ContinuousClock.Instant?) -> TimeInterval {
        guard let deadline else { return 0 }
        return max(0, ContinuousClock.now.duration(to: deadline) / .seconds(1))
    }

    /// Gives back the slot of a drain that stopped on a failure, and schedules
    /// the retry in the same lock section. One that emptied the queue gave its
    /// slot back at the claim that found nothing.
    ///
    /// Both halves have to happen here. A record that landed while this drain
    /// was running found the slot taken and scheduled nothing, so what is
    /// queued has nobody else coming for it. And only the drain that holds the
    /// slot may free it — a cancelled or superseded one would evict the drain
    /// that replaced it.
    private func releaseDrainSlot(_ slot: Int) {
        lock.withLock { current in
            guard current.drainHolds(slot) else { return }
            current.drain = nil
            // The steady interval, or the later retry the failure owes.
            _ = scheduleDrain(&current, after: configuration.transmitInterval)
        }
    }
}
