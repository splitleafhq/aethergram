@testable import AethergramCore
import Foundation
import AethergramTestSupport
import Testing

/// Delivery has to happen while the host is alive.
///
/// The first sim walk of this transport found the queue growing and never
/// emptying: `drain()` had exactly two callers, a resign-time flush and a retry
/// that only fires after a failure that never happened. An app extension has no
/// background execution and is suspended moments after resigning, and a compact
/// collapse delivers no resign event at all, so the one delivery path almost
/// never completed. Ten signals sat queued through two minutes of active use.
///
/// **What this suite does not assert, and why.** How soon a scheduled task runs
/// is nobody's to promise here. These tests share a cooperative thread pool
/// with every suite beside them, and a task created while something saturates
/// it can go unscheduled for as long as that lasts — measured once against
/// CPU-bound fill benchmarks the package no longer contains: the test that
/// asserted a scheduled delivery failed roughly three runs in four inside the
/// full suite while passing twenty for twenty in isolation, with the transport
/// never called rather than called late. So the coverage splits three ways: the
/// delay decision is pinned pool-free by
/// `AethergramConfiguration.deliveryDelay`, the work a drain performs is pinned
/// by awaiting `flushAndWait()`, and the latency of a
/// scheduled task is left to a runtime walk against a live host process.
///
/// **What the scheduling tests do assert.** Whether a scheduled drain
/// actually runs, and roughly how often one wakes, has no other observer:
/// `drainsScheduled` counts tasks created, not tasks the pool has reached, and
/// a task that has not run yet looks exactly like one that never will. A test
/// that expects a scheduled send waits for it to a deadline far longer than
/// the delay the send was scheduled at; the halted drain's test polls to a
/// deadline for its second wake and then bounds the wakes inside a window,
/// because too few and too many are different defects. A pool busy enough to
/// starve one past its deadline would read as a failure, which is the price of
/// asserting this at all.
///
/// The time limit is the outer bound on those polls: a pool starved badly
/// enough never to run the scheduled task must name the test rather than stall
/// the run until a runner is cancelled.
@Suite("Delivery scheduling", .tempDirectory, .serialized, .timeLimit(.minutes(1)), .tags(.lifecycle))
struct DeliverySchedulingTests {
    /// The scheduler sits inside the consent gate. A drain scheduled while the
    /// answer is withheld would resolve the identifier the gate exists to keep
    /// unminted, even if the send itself went nowhere.
    @Test("No drain is scheduled while consent is withheld", arguments: [ConsentState.neverAsked, .declined])
    func withheldConsentSchedulesNothing(state: ConsentState) async throws {
        let directory = try #require(TestTempDirectory.url)
        let fixture = try makeFixture(
            directory: directory,
            now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
        )
        fixture.recorder.updateConsent(state)
        fixture.recorder.record("Game.started")
        // `flush()` asks for a drain at zero delay whatever the interval is, so
        // the schedule this asserts against is the hurried one.
        fixture.recorder.flush()
        await fixture.recorder.flushAndWait()

        // The transport and the providers cannot see a drain that was
        // scheduled and then found the gate shut; this can.
        #expect(fixture.recorder.drainsScheduled == 0)
        #expect(fixture.transport.sendCount == 0)
        #expect(!fixture.clientUserCalls.wasCalled)
        #expect(!fixture.environmentCalls.wasCalled)
    }

    /// What the walk proved by killing the process, asserted here without one:
    /// a signal recorded by a previous life goes out on the next activation,
    /// through the same door the consumer calls on `willBecomeActive`.
    ///
    /// The coalescing interval is long, so the task each recorder schedules is
    /// still asleep and cannot race the drain this test drives itself.
    @Test("A queue left by a dead process drains on the next activation")
    func inheritedQueueDrainsOnActivation() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let dead = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            now: steppingClock(from: start)
        )
        dead.recorder.updateConsent(.granted)
        dead.recorder.record("survivor")
        // The dead process's write is what the next one inherits, so it has
        // to reach disk before that process is abandoned.
        await dead.recorder.writer.awaitPendingWrites()
        #expect(dead.transport.sendCount == 0)
        #expect(dead.storage.signalsOnDisk.count == 1)

        // A new recorder over the same directory is the next process.
        let reborn = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            now: steppingClock(from: start.addingTimeInterval(60))
        )
        reborn.recorder.updateConsent(.granted)
        await reborn.recorder.flushAndWait()

        #expect(reborn.transport.sentSignalNames == ["survivor"])
        #expect(reborn.storage.signalsOnDisk.isEmpty)
    }

    /// A decline landing between the record and the send stops delivery, and
    /// takes the queue with it rather than leaving it for a later grant.
    @Test("A decline mid-cycle stops delivery and erases the batch")
    func declineMidCycleStopsDelivery() async throws {
        let directory = try #require(TestTempDirectory.url)
        let fixture = try makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
        )
        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("Game.started")
        fixture.recorder.updateConsent(.declined)
        await fixture.recorder.flushAndWait()

        #expect(fixture.transport.sendCount == 0)
        #expect(fixture.storage.signalsOnDisk.isEmpty)
    }

    /// A reset detaches and cancels the owned drain, but a drain already past
    /// its promotion runs on. Were it to claim, it would send the queue the
    /// reset left from a cancelled task, whose send fails as retryable: a
    /// backoff owed for an attempt that never reached the network.
    @Test("A drain a reset detached claims nothing from the queue after it")
    func drainDetachedByAResetClaimsNothing() async throws {
        let directory = try #require(TestTempDirectory.url)
        // Answering as a cancelled request does, so a send from the detached
        // task would owe the backoff this asserts was never owed.
        let fixture = try makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            transport: SpyTransport(defaultOutcome: .retryable(reason: "cancelled")),
            now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
        )
        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("pre")
        let detached = fixture.recorder.drainsScheduled
        fixture.recorder.reset()
        fixture.recorder.record("post")

        // The detached drain, arriving at its claim after the reset.
        await fixture.recorder.drain(slot: detached)

        #expect(fixture.transport.sendCount == 0)
        #expect(fixture.recorder.secondsUntilRetry == 0)
    }

    /// A record landing while a drain is running schedules nothing: the slot
    /// says running, and a second task would send the batch already in flight
    /// a second time. The running drain has to take that signal, and when it
    /// ends without having taken it, the release is the last moment anything
    /// can be scheduled for it — otherwise it waits for a record or a flush
    /// the consumer may never make.
    ///
    /// The record lands inside the send of the batch the drain turns out to end
    /// on, which is the latest point a test can reach: between that batch's
    /// verdict and the release there is no seam to hold. Withholding the
    /// identifier from the claim that follows is what makes the miss
    /// deterministic instead of a race — it is exactly the claim the late
    /// signal would have ridden.
    @Test("A signal recorded while a drain is finishing is delivered without another record")
    func signalRecordedDuringADrainIsDeliveredByTheRestart() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let transport = MidSendTransport()
        let claims = Counter()
        let recorder = SignalRecorder(
            configuration: testConfiguration(transmitInterval: 0.05),
            transport: transport,
            queueStorage: RecordingQueueStorage(directory: directory),
            retentionStore: SpyRetentionStore(),
            clientUserProvider: { claims.nextIndex() == 1 ? nil : "client-user" },
            environmentProvider: { ["env.key": "env-value"] },
            calendar: testCalendar,
            now: steppingClock(from: start)
        )
        // Runs inside the first send, so the record lands while the slot
        // holds this drain and can schedule nothing of its own.
        transport.duringFirstSend = { recorder.record("late") }

        recorder.updateConsent(.granted)
        recorder.record("first")
        // Nothing past this line records or flushes, so the only thing that
        // can deliver "late" is a drain the recorder scheduled for itself.
        await waitUntil { transport.sendCount == 2 }
        // A scheduled drain holds the recorder weakly, so across the wait this
        // local is the only thing keeping it alive to be delivered from.
        withExtendedLifetime(recorder) {}

        #expect(transport.sentSignals.map(\.name) == ["first", "late"])
    }

    /// A reset erases under the lock and leaves the drain slot for a cancel
    /// that happens after it, so between the two a record can enqueue under
    /// the new session, find the slot still taken, schedule nothing, and
    /// then have its carrier cancelled out from under it. Nothing further is
    /// coming: the consumer's next record or flush is the only thing that
    /// would schedule another, and an extension that resigns first never makes
    /// one.
    ///
    /// The window is one lock handoff wide, so this races for it rather than
    /// arranging it: the erase's own `clear` releases a spinning thread and
    /// holds the lock 300ns longer, which is long enough for that thread to
    /// be contending on the lock when the section ends and short enough that
    /// it has not yet parked. Both halves matter — at 20µs it parks, the
    /// erase's own thread takes the lock straight back, and the landing rate
    /// falls from one in six to one in a hundred.
    ///
    /// Sixty attempts against that rate. On the unfixed code, five runs of
    /// forty attempts landed it five times out of five, the thinnest of them
    /// once.
    ///
    /// A run that never lands passes for the wrong reason, so the run counts
    /// what it can see and fails below a floor. The handoff leaves no trace on
    /// the fixed code, so what is counted is coarser: an attempt whose racer
    /// had finished its record, and said so, before `reset()` returned. A
    /// landing needs the racer on the lock inside the reset, so a run that
    /// counts few of these landed few; the converse does not hold, which is
    /// why the floor sits far above the landing rate. Six runs of sixty
    /// against the unfixed code counted 58 to 60 and failed 4 to 14; forty is
    /// where the thinnest rate either measurement has seen still expects a
    /// landing.
    @Test("A signal recorded during a reset is not left with nobody coming for it")
    func signalRecordedDuringAResetIsStillDrained() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let landingFloor = 40
        var landings = 0
        for attempt in 0 ..< 60 {
            let retention = SpyRetentionStore()
            let fixture = makeFixture(
                directory: directory.appendingPathComponent("attempt-\(attempt)"),
                configuration: testConfiguration(transmitInterval: 0.05),
                retention: retention,
                now: steppingClock(from: start)
            )
            let recorder = fixture.recorder
            let go = SpinFlag()
            let raced = SpinFlag()
            let recorded = Gate()
            DispatchQueue.global().async {
                // Nothing is recorded off a wait that timed out. That signal
                // would land before the erase rather than after it, and the
                // erase would take it — a correct recorder failing the
                // assertion below for the one reason it is not about.
                if go.waitUntilRaised(within: 5) {
                    recorder.record("late")
                    raced.raise()
                }
                recorded.open()
            }
            retention.duringClear = {
                go.raise()
                spin(nanoseconds: 300)
            }

            recorder.updateConsent(.granted)
            // Takes the drain slot, so the record that lands mid-reset finds
            // it occupied and schedules nothing of its own.
            recorder.record("first")
            recorder.reset()
            // Read before anything else can move it: a racer whose record
            // finished only after the reset returned raced nothing.
            let landedDuringReset = raced.isRaised
            await recorded.wait()
            guard raced.isRaised else { continue }
            if landedDuringReset { landings += 1 }
            // Delivery is the only correct outcome, not one of two. The erase
            // is complete before the racer is released — clearing the
            // counters is the last thing it does — so this signal is always
            // recorded into the queue that replaced the erased one, and
            // nothing may drop it. Asserted against the transport rather than
            // against an empty queue file, because an erase leaves that too.
            await waitUntil(within: 3) { fixture.transport.sentSignalNames.contains("late") }
            withExtendedLifetime(recorder) {}

            #expect(fixture.transport.sentSignalNames.contains("late"))
        }
        if landings < landingFloor {
            Issue.record("raced the reset in \(landings) of 60 attempts, below the floor of \(landingFloor)")
        }
    }

    /// An erase cancels the drain it supersedes, but a cancelled send does not
    /// return the instant it is cancelled, and until it does that drain still
    /// runs. A flush after the erase that found the slot still held would send
    /// nothing, and hands its slot to a restart a whole interval out — an hour
    /// here — so the first signal of the new grant waits on a request whose
    /// verdict the erase has already discarded.
    ///
    /// The other half is that the erased drain never sends again once it
    /// unwinds: freeing the slot early must not buy a second sender.
    @Test(
        "A flush after an erase is not held behind the send the erase cancelled",
        arguments: ConsentEnforcementTests.Erasure.allCases
    )
    func flushAfterAnEraseIsNotHeldBehindTheCancelledSend(erasure: ConsentEnforcementTests.Erasure) async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let transport = HeldFirstSendTransport()
        defer { transport.release() }
        let recorder = SignalRecorder(
            configuration: testConfiguration(transmitInterval: 3600),
            transport: transport,
            queueStorage: RecordingQueueStorage(directory: directory),
            retentionStore: SpyRetentionStore(),
            clientUserProvider: { "client-user" },
            environmentProvider: { ["env.key": "env-value"] },
            calendar: testCalendar,
            now: steppingClock(from: start)
        )

        recorder.updateConsent(.granted)
        recorder.record("first")
        recorder.flush()
        await transport.firstSendHeld.wait()

        erasure.apply(to: recorder)
        recorder.record("second")
        recorder.flush()
        await waitUntil(within: 3) { transport.sentSignalNames.contains("second") }
        #expect(transport.sentSignalNames == ["first", "second"])

        // The erased drain unwinds now, onto a verdict it may not apply and a
        // queue it may not claim from.
        transport.release()
        try await Task.sleep(for: .milliseconds(200))
        withExtendedLifetime(recorder) {}

        #expect(transport.sentSignalNames == ["first", "second"])
    }

    /// Most records come from the main actor, and a task created there
    /// inherits its priority: the batch encode, the hash and the request
    /// would compete with the host's UI for as long as they run. Delivery is
    /// background work, and the writer queue already says so.
    @Test("A drain kicked off from a high-priority caller does not run at that priority")
    func drainDoesNotInheritTheCallersPriority() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let transport = PrioritySpyTransport()
        let recorder = SignalRecorder(
            configuration: testConfiguration(transmitInterval: 3600),
            transport: transport,
            queueStorage: RecordingQueueStorage(directory: directory),
            retentionStore: SpyRetentionStore(),
            clientUserProvider: { "client-user" },
            environmentProvider: { ["env.key": "env-value"] },
            calendar: testCalendar,
            now: steppingClock(from: start)
        )

        recorder.updateConsent(.granted)
        await Task(priority: .high) {
            recorder.record("Game.started")
            recorder.flush()
        }.value
        await transport.firstSend.wait()
        withExtendedLifetime(recorder) {}

        #expect(transport.priorities == [.utility])
    }

    /// A backoff any flush can skip is not a backoff.
    ///
    /// `flush()` asks for a drain at zero delay, and so does a record that
    /// fills the batch. Both happen on the consumer's own cadence — an app
    /// extension flushes once per activation — so a zero-delay request that
    /// preempts the wait after a failure retries a refusing endpoint as often
    /// as the app is used, which is the thing the interval exists to stop.
    ///
    /// The window is the failing half of the decision the test below makes:
    /// 300ms is far inside the two seconds the first failure buys, and far
    /// outside the milliseconds a preempted drain takes to reach the transport.
    @Test("A flush during a backoff does not hurry the retry")
    func flushDuringABackoffDoesNotHurryTheRetry() async throws {
        let directory = try #require(TestTempDirectory.url)
        let fixture = try makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 1),
            transport: SpyTransport(defaultOutcome: .retryable(reason: "offline")),
            now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
        )
        fixture.recorder.updateConsent(.granted)
        fixture.recorder.record("Game.started")
        // The failure is what arms the backoff: one doubling out, the next
        // attempt is owed two seconds from here.
        await fixture.recorder.flushAndWait()
        #expect(fixture.transport.sendCount == 1)

        fixture.recorder.flush()
        try await Task.sleep(for: .milliseconds(300))
        // A scheduled drain holds the recorder weakly, so this local is what
        // keeps one alive to have sent anything across the window.
        withExtendedLifetime(fixture.recorder) {}

        #expect(fixture.transport.sendCount == 1)
    }

    /// The host flushes on its own cadence, so one lands while a batch is out.
    /// A second drain started then would send the same batch again, and the
    /// dashboard would count every signal in it twice.
    @Test("A flush while a batch is sending does not send it again")
    func flushDuringASendDoesNotSendTheBatchAgain() async throws {
        let directory = try #require(TestTempDirectory.url)
        let transport = MidSendTransport()
        let recorder = try SignalRecorder(
            configuration: testConfiguration(),
            transport: transport,
            queueStorage: RecordingQueueStorage(directory: directory),
            retentionStore: SpyRetentionStore(),
            clientUserProvider: { "client-user" },
            environmentProvider: { [:] },
            calendar: testCalendar,
            now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
        )
        transport.duringFirstSend = { recorder.flush() }
        recorder.updateConsent(.granted)
        recorder.record("Game.started")

        await recorder.flushAndWait()
        // Waits out a second drain, had the flush started one.
        await recorder.flushAndWait()

        #expect(transport.sentSignals.map(\.name) == ["Game.started"])
    }

    /// The other half of that decision, so the fix cannot be "hurry nothing":
    /// with no retry owed, a flush still collapses the coalescing wait it
    /// exists to collapse. A record does not: one that restarted the wait
    /// would put delivery off for as long as the host keeps recording.
    @Test("A flush with no retry owed still hurries the coalescing wait")
    func flushWithNoRetryOwedStillHurriesTheWait() async throws {
        let directory = try #require(TestTempDirectory.url)
        let fixture = try makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
        )
        fixture.recorder.updateConsent(.granted)
        // An hour out, so nothing but the flush can deliver these.
        fixture.recorder.record("Game.started")
        fixture.recorder.record("Round.started")
        #expect(fixture.recorder.drainsScheduled == 1)
        fixture.recorder.flush()
        await waitUntil { fixture.transport.sendCount == 1 }
        withExtendedLifetime(fixture.recorder) {}

        #expect(fixture.transport.sentSignalNames == ["Game.started", "Round.started"])
    }

    /// A host that cannot resolve an identifier yet halts every drain before
    /// the claim, and the restart keys on a queue that is not empty — which
    /// stays true for as long as the identifier is missing. Counting the halt
    /// as a failure is what keeps that from costing a wake-up at the steady
    /// interval for the life of the process.
    ///
    /// Bounded on both sides, because from one sample the two defects look
    /// alike: never reaching a second wake says the halt scheduled nothing at
    /// all, and more than ten by the end of a window after it says nothing
    /// damped it — flat retries across that window would be roughly fifty,
    /// and the backoff makes five.
    ///
    /// The halves are measured differently because a starved pool pushes them
    /// the same way. The lower bound waits to a deadline rather than counting
    /// inside a window, so a slow runner reaches it late instead of failing;
    /// the upper bound counts inside one, where starvation only lowers it.
    @Test("A drain halted for want of an identifier backs off instead of waking at the interval")
    func haltedDrainBacksOffRatherThanWakingAtTheInterval() async throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let transport = SpyTransport()
        let claims = Counter()
        let recorder = SignalRecorder(
            configuration: testConfiguration(transmitInterval: 0.01),
            transport: transport,
            queueStorage: RecordingQueueStorage(directory: directory),
            retentionStore: SpyRetentionStore(),
            clientUserProvider: {
                claims.increment()
                return nil
            },
            environmentProvider: { ["env.key": "env-value"] },
            calendar: testCalendar,
            now: steppingClock(from: start)
        )

        recorder.updateConsent(.granted)
        recorder.record("stranded")
        await waitUntil { claims.count >= 2 }
        #expect(claims.count >= 2)
        try await Task.sleep(for: .milliseconds(500))
        withExtendedLifetime(recorder) {}

        #expect(claims.count <= 10)
        // The identifier is what the halt is for: nothing may leave without it.
        #expect(transport.sendCount == 0)
    }

    /// Installs that failed together must not come back together. Three
    /// recorders that each owe within a second of the ceiling is what a fixed
    /// retry shows; a uniform draw does so about once in a million runs. Both
    /// paths that owe a retry: a refused send and a missing identifier.
    @Test("A retry after a failure is owed at a jittered draw, not the fixed ceiling", arguments: [true, false])
    func retryAfterAFailureIsJittered(identifierResolves: Bool) async throws {
        let directory = try #require(TestTempDirectory.url)
        let configuration = testConfiguration(transmitInterval: 100, maxBackoffInterval: 7200)
        let ceiling = configuration.backoffInterval(consecutiveFailures: 1)

        var nearTheCeiling = 0
        for install in 1 ... 3 {
            let fixture = try makeFixture(
                directory: directory.appendingPathComponent("install-\(install)"),
                configuration: configuration,
                transport: SpyTransport(defaultOutcome: .retryable(reason: "offline")),
                clientUser: identifierResolves ? "client-user" : nil,
                now: steppingClock(from: testDate(year: 2026, month: 3, day: 4))
            )
            fixture.recorder.updateConsent(.granted)
            fixture.recorder.record("Game.started")
            await fixture.recorder.flushAndWait()

            let owed = fixture.recorder.secondsUntilRetry
            #expect(owed > max(100, ceiling / 2) - 5 && owed <= ceiling)
            if owed > ceiling - 1 { nearTheCeiling += 1 }
        }
        #expect(nearTheCeiling < 3)
    }

    /// The invariant through the recorder rather than the pure
    /// functions: a process that dies without calling `endSession()` still
    /// contributes a duration, because the next activation closes its session
    /// from the persisted checkpoint.
    @Test("A session killed without an end call is closed by the next activation")
    func killedSessionIsClosedByTheNextActivation() throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let retention = SpyRetentionStore()

        // First process: open a session, record past the checkpoint interval,
        // then vanish. No endSession(), no flush, nothing.
        let dead = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            retention: retention,
            now: steppingClock(from: start, step: 30)
        )
        dead.recorder.updateConsent(.granted)
        dead.recorder.beginSession()
        dead.recorder.record("alpha")
        dead.recorder.record("beta")

        let afterKill = try #require(retention.record)
        #expect(afterKill.completedSessionsCount == 0)
        #expect(afterKill.openSessionStartedAt != nil)

        // Second process over the same store, an hour later.
        let reborn = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            retention: retention,
            now: steppingClock(from: start.addingTimeInterval(3600), step: 30)
        )
        reborn.recorder.updateConsent(.granted)
        reborn.recorder.beginSession()

        let afterRelaunch = try #require(retention.record)
        #expect(afterRelaunch.completedSessionsCount == 1)
        // The dead session's own activity span, not the hour it spent dead.
        #expect(afterRelaunch.totalSessionSeconds == 60)
        #expect(afterRelaunch.previousSessionSeconds == 60)
        #expect(afterRelaunch.totalSessionsCount == 2)
    }

    /// Two `beginSession()` calls land in one activation whenever consent is
    /// adopted from another device: the host grants on that arrival, before the
    /// cycle's own session emit. Without a guard the second call closes the
    /// first at a near-zero duration and counts the cycle twice, dragging the
    /// average down with a session nobody had.
    @Test("A second begin in the same activation leaves the open session alone")
    func repeatBeginInOneActivationIsIgnored() throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let retention = SpyRetentionStore()
        let fixture = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            retention: retention,
            now: steppingClock(from: start, step: 30)
        )

        fixture.recorder.updateConsent(.granted)
        // The consent grant opens one, then the cycle's own emit asks again.
        fixture.recorder.beginSession()
        let opened = try #require(retention.record?.openSessionStartedAt)
        fixture.recorder.beginSession()

        let after = try #require(retention.record)
        #expect(after.openSessionStartedAt == opened)
        #expect(after.totalSessionsCount == 1)
        #expect(after.completedSessionsCount == 0)
        #expect(after.previousSessionSeconds == nil)
    }

    /// The guard is keyed to this instance's own stamp, not to the mere
    /// presence of an open session — a process that died also leaves one open,
    /// and closing that is the whole point of the inference path.
    @Test("A new instance still closes a session the previous process left open")
    func guardDoesNotBlockInheritedSessions() throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let retention = SpyRetentionStore()

        let dead = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            retention: retention,
            now: steppingClock(from: start, step: 30)
        )
        dead.recorder.updateConsent(.granted)
        dead.recorder.beginSession()
        dead.recorder.record("alpha")

        let reborn = makeFixture(
            directory: directory,
            configuration: testConfiguration(transmitInterval: 3600),
            retention: retention,
            now: steppingClock(from: start.addingTimeInterval(600), step: 30)
        )
        reborn.recorder.updateConsent(.granted)
        reborn.recorder.beginSession()

        let after = try #require(retention.record)
        #expect(after.completedSessionsCount == 1)
        #expect(after.totalSessionsCount == 2)
    }

    /// A host records the new-install preset on `beginSession()`'s answer,
    /// so a second true is a second install on the dashboard. Only the call
    /// that creates the retention record answers true: not a repeat in the
    /// same activation, not the next session, and not the next process over
    /// the same store. A record made before that first session reads the
    /// store without creating anything, so it leaves the answer to the
    /// session.
    @Test("Only the session that creates the retention record reports a new install")
    func onlyTheFirstCountedSessionReportsANewInstall() throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let retention = SpyRetentionStore()
        let first = makeFixture(directory: directory, retention: retention, now: steppingClock(from: start, step: 30))
        first.recorder.updateConsent(.granted)
        first.recorder.record("launch")

        #expect(first.recorder.beginSession())
        #expect(!first.recorder.beginSession())
        first.recorder.endSession()
        #expect(!first.recorder.beginSession())

        let next = makeFixture(
            directory: directory,
            retention: retention,
            now: steppingClock(from: start.addingTimeInterval(3600), step: 30)
        )
        next.recorder.updateConsent(.granted)
        #expect(!next.recorder.beginSession())
        #expect(retention.record?.totalSessionsCount == 3)
    }

    /// An erase drops the retention record, and with it the acquisition
    /// date, so the session after it is counted as the first again and the
    /// host can report it as one.
    @Test(
        "An erase makes the next session report a new install again",
        arguments: ConsentEnforcementTests.Erasure.allCases
    )
    func eraseMakesTheNextSessionReportANewInstall(erasure: ConsentEnforcementTests.Erasure) throws {
        let directory = try #require(TestTempDirectory.url)
        let start = try testDate(year: 2026, month: 3, day: 4)
        let fixture = makeFixture(directory: directory, now: steppingClock(from: start, step: 30))
        fixture.recorder.updateConsent(.granted)
        #expect(fixture.recorder.beginSession())

        erasure.apply(to: fixture.recorder)

        #expect(fixture.recorder.beginSession())
        #expect(!fixture.recorder.beginSession())
        #expect(fixture.retention.record?.totalSessionsCount == 1)
    }

    /// A record in the next process lands before its `beginSession()` often
    /// enough — a launch emit, a restored queue — and it must not move the
    /// dead session's checkpoint. Moved to now, the inference closes that
    /// session across the whole gap it spent dead, and a gap past a day
    /// discards it outright, losing the time it really ran.
    @Test(
        "A record before the next activation does not stretch a dead process's session",
        arguments: [3.0, 25.0]
    )
    func recordBeforeActivationLeavesInheritedSessionAlone(hoursDead: Double) throws {
        let directory = try #require(TestTempDirectory.url)
        let retention = SpyRetentionStore()
        let opened = try testDate(year: 2026, month: 3, day: 4, hour: 10)
        let clock = SettableClock(opened)
        try deadSession(directory: directory, retention: retention, clock: clock, opened: opened)

        clock.set(opened.addingTimeInterval(hoursDead * 3600))
        let reborn = makeFixture(directory: directory, retention: retention, now: clock.read)
        reborn.recorder.updateConsent(.granted)
        reborn.recorder.record("beta")
        reborn.recorder.beginSession()

        let after = try #require(retention.record)
        #expect(after.completedSessionsCount == 1)
        #expect(after.previousSessionSeconds == 300)
        #expect(after.totalSessionSeconds == 300)
    }

    /// `endSession()` closes the session this instance opened. One it
    /// inherited is left to the next `beginSession()`, which closes it
    /// against its own checkpoint: the store may be shared with a process
    /// that is still running it, and closing someone else's session against
    /// this instance's clock is the error the inference exists to avoid.
    @Test("An end call without a begin does not close a dead process's session against now")
    func endWithoutBeginLeavesInheritedSessionToTheInference() throws {
        let directory = try #require(TestTempDirectory.url)
        let retention = SpyRetentionStore()
        let opened = try testDate(year: 2026, month: 3, day: 4, hour: 10)
        let clock = SettableClock(opened)
        try deadSession(directory: directory, retention: retention, clock: clock, opened: opened)

        clock.set(opened.addingTimeInterval(3 * 3600))
        let reborn = makeFixture(directory: directory, retention: retention, now: clock.read)
        reborn.recorder.updateConsent(.granted)
        // Loads the inherited record, so the end call has one to act on.
        reborn.recorder.record("beta")
        reborn.recorder.endSession()

        let ended = try #require(retention.record)
        #expect(ended.completedSessionsCount == 0)
        #expect(ended.openSessionStartedAt == opened)

        reborn.recorder.beginSession()
        let after = try #require(retention.record)
        #expect(after.completedSessionsCount == 1)
        #expect(after.previousSessionSeconds == 300)
    }

    /// A process that opens a session at `opened`, records five minutes into
    /// it, and dies without an end call.
    private func deadSession(
        directory: URL,
        retention: SpyRetentionStore,
        clock: SettableClock,
        opened: Date
    ) throws {
        let dead = makeFixture(directory: directory, retention: retention, now: clock.read)
        dead.recorder.updateConsent(.granted)
        dead.recorder.beginSession()
        clock.set(opened.addingTimeInterval(300))
        dead.recorder.record("alpha")
        dead.recorder.writer.waitForPendingWrites()
        let afterKill = try #require(retention.record)
        #expect(afterKill.openSessionStartedAt == opened)
        #expect(afterKill.lastActivityAt == opened.addingTimeInterval(300))
    }
}

// MARK: - Waiting on scheduled work

/// Returns as soon as `condition` holds, and at the deadline regardless, so the
/// assertion that follows reports the state rather than a timeout. The deadline
/// is wall time: what is being waited on is a task the pool schedules, not
/// anything the recorder's own clock advances.
func waitUntil(within seconds: TimeInterval = 10, _ condition: @Sendable () -> Bool) async {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition(), Date() < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Racing one lock handoff

/// A flag two threads spin on rather than park on.
///
/// Parking is what the reset race cannot afford: a thread the kernel has to
/// wake reaches the lock long after the handoff it is aiming at. A spin costs
/// a core for microseconds and puts the racer on the lock while the section it
/// is racing is still running.
private final class SpinFlag: @unchecked Sendable {
    var isRaised: Bool {
        lock.withLock { raised }
    }

    func raise() {
        lock.withLock { raised = true }
    }

    /// Whether the flag was seen, rather than the deadline reached. The
    /// difference decides whether an attempt raced anything at all: work done
    /// after a wait that timed out lands wherever it lands, which for this
    /// test is before the erase rather than after it.
    func waitUntilRaised(within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if lock.withLock({ raised }) { return true }
        }
        return lock.withLock { raised }
    }

    private let lock = NSLock()
    private var raised = false
}

/// Burns the current thread for `nanoseconds` without yielding it. Used inside
/// a lock section, where a sleep would park the racer waiting on that lock
/// alongside this thread.
private func spin(nanoseconds: UInt64) {
    let deadline = DispatchTime.now().uptimeNanoseconds + nanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {}
}
