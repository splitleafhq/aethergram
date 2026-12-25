@testable import AethergramCore
import AethergramTestSupport
import Foundation
import Synchronization
import Testing

/// What the file store recovers when an operation fails, and what it must
/// not write while recovering. Each case fails a real operation on a real
/// directory at a scripted point, then reads the file back through a fresh
/// store, which is what the next process sees.
@Suite("Queue file faults", .tempDirectory, .serialized, .timeLimit(.minutes(1)), .tags(.persistence, .consent))
struct QueueFileFaultTests {
    // MARK: Erases that fail

    /// A decline purges before anything was granted, so a purge that creates
    /// the file, its directory, or a mark is a write consent never allowed.
    /// Both shapes: a directory that exists and one that does not.
    @Test(
        "A purge whose remove is refused over no queue file creates nothing",
        arguments: [false, true]
    )
    func refusedRemoveOverNoFileCreatesNothing(directoryMissing: Bool) throws {
        let root = try #require(TestTempDirectory.url)
        let directory = directoryMissing ? root.appendingPathComponent("never-created") : root
        let operations = FaultingFileOperations()
        operations.script(.remove, .refuse(CocoaError(.fileWriteNoPermission)))
        let storage = faultingStore(directory, operations)

        storage.purge()

        // The second remove is the file a write puts the new queue in.
        #expect(operations.writes == [.remove, .overwrite, .remove, .removeMarker])
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(queueFilename).path))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(markerFilename).path))
        if directoryMissing {
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test("A purge whose remove is refused empties the file where it stands")
    func refusedRemoveOverwritesInPlace() throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("a", "b"))
        let operations = FaultingFileOperations()
        operations.script(.remove, .refuse(CocoaError(.fileWriteNoPermission)))
        let storage = faultingStore(directory, operations)

        storage.purge()

        #expect(operations.writes == [.remove, .overwrite, .remove, .removeMarker])
        // The bytes, because a load purges what it cannot decode and would hide a tail left behind.
        #expect(try Data(contentsOf: directory.appendingPathComponent(queueFilename)) == Data("[]".utf8))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(markerFilename).path))
    }

    /// "No such file" is a Foundation code, and 4 means something else in
    /// another domain: an interrupted call, in POSIX's. Read by its code
    /// alone, a refusal there says the queue is gone while it still stands.
    @Test("A remove refused with another domain's error that shares no-such-file's code still erases the queue")
    func refusalOutsideFoundationIsNotReadAsNothingThere() throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("a", "b"))
        let operations = FaultingFileOperations()
        operations.script(.remove, .refuse(NSError(domain: NSPOSIXErrorDomain, code: Int(EINTR))))
        let storage = faultingStore(directory, operations)

        storage.purge()

        #expect(operations.writes == [.remove, .overwrite, .remove, .removeMarker])
        #expect(try freshLoad(directory).isEmpty)
    }

    /// Written without finishing the erase first, the new queue would sit
    /// under the mark, and the next process would erase it unsent.
    @Test("A refused erase is finished before the next write, which the next process then keeps")
    func refusedEraseIsFinishedBeforeTheNextWrite() throws {
        let directory = try #require(TestTempDirectory.url)
        let operations = FaultingFileOperations()
        operations.script(.remove, .refuse(CocoaError(.fileWriteNoPermission)))
        operations.script(.overwrite, .refuse(CocoaError(.fileWriteNoPermission)))
        let storage = faultingStore(directory, operations)
        storage.persist(signals("erased"))

        storage.purge()
        storage.persist(signals("later"))

        #expect(try freshLoad(directory).map(\.name) == ["later"])
    }

    /// The look for the copies of earlier releases lists the directory, and one
    /// that takes files but refuses the listing refuses it every time. Counted
    /// as a refused erase, that marked the queue before anything was granted
    /// and stopped every write after it.
    @Test("An erase that cannot list the directory leaves no mark, and the next write is kept")
    func unlistableDirectoryStillErases() throws {
        let directory = try #require(TestTempDirectory.url)
        let operations = FaultingFileOperations()
        operations.script(.findCopies, .refuse(CocoaError(.fileReadNoPermission)), times: 2)
        let storage = faultingStore(directory, operations)

        storage.purge()
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(markerFilename).path))

        storage.persist(signals("later"))
        #expect(try freshLoad(directory).map(\.name) == ["later"])
    }

    // MARK: Writes that are killed

    /// A process killed between writing the new queue and renaming it into
    /// place leaves a whole copy of it, and an erase that removes only the
    /// queue file leaves that copy on disk for good. Releases to 3.0.0 left
    /// theirs under a name the system made up.
    @Test("A decline removes each copy a killed write left, and nothing that is not the queue's")
    func declineRemovesTheCopiesOfAKilledWrite() throws {
        let directory = try #require(TestTempDirectory.url)
        let operations = FaultingFileOperations()
        let storage = faultingStore(directory, operations)
        storage.persist(signals("before"))
        // What a kill skips: the rename, and the tidying up after it.
        operations.script(.replace, .refuse(CocoaError(.fileWriteUnknown)))
        operations.script(.remove, .refuse(CocoaError(.fileWriteUnknown)))
        storage.persist(signals("before", "killed"))
        let notOurs = ["\(queueFilename).sb-notes", "notes.json.sb-0123abcd-aM2AUq"]
        for name in ["\(queueFilename).sb-0123abcd-aM2AUq"] + notOurs {
            try JSONEncoder().encode(signals("copy")).write(to: directory.appendingPathComponent(name))
        }
        // The queue file, the copy of the killed write, and the three above.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 5)

        let next = FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem)
        recorder(over: next, transport: SpyTransport()).updateConsent(.declined)

        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == Set(notOurs))
    }

    // MARK: Reads that fail

    /// Read as empty, a queue out of reach for a moment — a protected file
    /// while the device is locked, a container the process cannot look inside —
    /// is written over by the next record. Both shapes, because a directory
    /// that refuses the look also hides whether an erase is owed.
    @Test(
        "A queue that cannot be read throws rather than loading as empty",
        .enabled(if: getuid() != 0, "root reads where the permissions refuse everyone"),
        arguments: [queueFilename, ""]
    )
    func unreadableQueueThrows(refusing path: String) throws {
        let directory = try #require(TestTempDirectory.url)
        let storage = FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem)
        storage.persist(signals("pending"))
        let refused = directory.appendingPathComponent(path).path
        let permissions = try FileManager.default.attributesOfItem(atPath: refused)[.posixPermissions] as Any
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: refused)
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: refused) }

        #expect(throws: CocoaError.self) { try storage.load() }

        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: refused)
        #expect(try storage.load().map(\.name) == ["pending"])
    }

    /// The mark is all that says a readable file holds erased signals, so one
    /// that cannot be looked for is not a mark that is not there.
    @Test("A queue whose erase mark cannot be looked for throws rather than loading")
    func unreadableMarkThrows() throws {
        let directory = try #require(TestTempDirectory.url)
        let operations = FaultingFileOperations()
        let storage = faultingStore(directory, operations)
        storage.persist(signals("pending"))
        operations.script(.findMarker, .refuse(CocoaError(.fileReadNoPermission)))

        #expect(throws: CocoaError.self) { try storage.load() }
        #expect(try storage.load().map(\.name) == ["pending"])
    }

    /// Whichever comes first asks again: the next record, or the next send.
    @Test(
        "A queue that cannot be read is left alone, then goes ahead of what was recorded meanwhile",
        arguments: [true, false]
    )
    func unreadableQueueRejoinsOnceItReads(recordsAgain: Bool) async throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("pending"))
        let operations = FaultingFileOperations()
        operations.script(.read, .refuse(CocoaError(.fileReadNoPermission)), times: 2)
        let transport = SpyTransport(defaultOutcome: .retryable(reason: "held"))
        let recorder = recorder(over: faultingStore(directory, operations), transport: transport)

        recorder.updateConsent(.granted)
        recorder.record("during")
        recorder.writer.waitForPendingWrites()
        #expect(operations.writes.isEmpty)

        var names = ["pending", "during"]
        if recordsAgain {
            names.append("after")
            recorder.record("after")
            recorder.writer.waitForPendingWrites()
            #expect(try freshLoad(directory).map(\.name) == names)
        }
        await recorder.flushAndWait()
        #expect(transport.sentSignalNames == names)
        #expect(try freshLoad(directory).map(\.name) == names)
    }

    /// The batch in flight is counted from the front of the queue, so signals
    /// restored ahead of it would be removed by its verdict unsent. Putting
    /// the read off instead would leave what is recorded meanwhile in memory
    /// alone, through any flush, until the send was answered.
    @Test("A queue that reads again during a send is written then, and costs none of its signals")
    func queueReadableMidSendIsWrittenAndNotCountedAsSent() async throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("pending"))
        let operations = FaultingFileOperations()
        // The grant, the first record, the flush, and the claim.
        operations.script(.read, .refuse(CocoaError(.fileReadNoPermission)), times: 4)
        let transport = MidSendTransport()
        let recorder = recorder(over: faultingStore(directory, operations), transport: transport)

        recorder.updateConsent(.granted)
        recorder.record("first")
        let onDisk = Mutex<[String]>([])
        transport.duringFirstSend = {
            recorder.record("second")
            recorder.flush()
            let names = try? freshLoad(directory).map(\.name)
            onDisk.withLock { $0 = names ?? [] }
        }
        await recorder.flushAndWait()

        #expect(onDisk.withLock { $0 } == ["pending", "first", "second"])
        #expect(transport.batches.map { $0.signals.map(\.name) } == [["first"], ["pending", "second"]])
        #expect(try freshLoad(directory).isEmpty)
    }

    /// The batch in flight is the newest there is once an older queue reads
    /// again, so an overflow that took from it would lose what a refused send
    /// still owes.
    @Test("A queue that reads again during a refused send loses its oldest to the limit, not the batch in flight")
    func queueReadableMidSendOverflowsOldestFirst() async throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("old.0", "old.1"))
        let operations = FaultingFileOperations()
        // The grant, the first record, the flush, and the claim.
        operations.script(.read, .refuse(CocoaError(.fileReadNoPermission)), times: 4)
        let transport = MidSendTransport(outcome: .retryable(reason: "held"))
        let recorder = recorder(
            over: faultingStore(directory, operations),
            transport: transport,
            configuration: testConfiguration(queueLimit: 3, transmitInterval: 3600)
        )

        recorder.updateConsent(.granted)
        recorder.record("in-flight")
        transport.duringFirstSend = { recorder.record("later") }
        await recorder.flushAndWait()

        #expect(try freshLoad(directory).map(\.name) == ["old.1", "in-flight", "later"])
    }

    /// The queue in memory empties while the one on disk is still unread, and
    /// an empty queue written then would erase it.
    @Test("A send delivered while the queue cannot be read leaves it for the next flush to send")
    func deliveryWhileUnreadableKeepsTheQueue() async throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("pending"))
        let operations = FaultingFileOperations()
        // The grant, the record, the flush, its claim, and the claim after the delivery.
        operations.script(.read, .refuse(CocoaError(.fileReadNoPermission)), times: 5)
        let transport = SpyTransport()
        let recorder = recorder(over: faultingStore(directory, operations), transport: transport)

        recorder.updateConsent(.granted)
        recorder.record("recorded")
        await recorder.flushAndWait()
        #expect(transport.sentSignalNames == ["recorded"])
        #expect(try freshLoad(directory).map(\.name) == ["pending"])

        await recorder.flushAndWait()
        #expect(transport.sentSignalNames == ["recorded", "pending"])
    }

    /// A retry owed keeps a flush from sending, not from writing: the host
    /// flushes because the process may not live to the retry. The limit holds
    /// over both halves of the queue.
    @Test("A flush during a backoff writes a queue that reads again, up to the limit", arguments: [true, false])
    func flushDuringBackoffWritesAQueueThatReadsAgain(awaited: Bool) async throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("old.0", "old.1"))
        let operations = FaultingFileOperations()
        // The grant, the record, the first flush, and its claim.
        operations.script(.read, .refuse(CocoaError(.fileReadNoPermission)), times: 4)
        let transport = SpyTransport(defaultOutcome: .retryable(reason: "held"))
        let recorder = recorder(
            over: faultingStore(directory, operations),
            transport: transport,
            configuration: testConfiguration(queueLimit: 2, transmitInterval: 3600)
        )

        recorder.updateConsent(.granted)
        recorder.record("recorded")
        await recorder.flushAndWait()
        #expect(transport.sentSignalNames == ["recorded"])

        if awaited { await recorder.flushAndWait() } else { recorder.flush() }

        #expect(try freshLoad(directory).map(\.name) == ["old.1", "recorded"])
        #expect(transport.batches.count == 1)
    }

    /// A decline reaches the file whether or not this process could read it,
    /// and the writes resume for whatever the next grant records.
    @Test("A decline erases a queue that could not be read, and a later grant writes again")
    func declineErasesAnUnreadableQueue() throws {
        let directory = try #require(TestTempDirectory.url)
        FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).persist(signals("declined"))
        let operations = FaultingFileOperations()
        operations.script(.read, .refuse(CocoaError(.fileReadNoPermission)))
        let recorder = recorder(over: faultingStore(directory, operations), transport: SpyTransport())

        recorder.updateConsent(.granted)
        recorder.updateConsent(.declined)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(queueFilename).path))

        recorder.updateConsent(.granted)
        recorder.record("granted")
        recorder.writer.waitForPendingWrites()
        #expect(try freshLoad(directory).map(\.name) == ["granted"])
    }

    // MARK: Files at the limit

    /// A file within the limit is left as it was written until the next write.
    /// One past it is trimmed and written back, which
    /// `restoredQueuePastTheCapLosesItsOldest` checks.
    @Test("A restored queue file at the limit is kept whole and not written again")
    func restoreLeavesAQueueAtTheLimit() async throws {
        let directory = try #require(TestTempDirectory.url)
        let names = (0 ..< 3).map { "old.\($0)" }
        try JSONEncoder().encode(names.map { signal($0) }).write(to: directory.appendingPathComponent(queueFilename))
        let operations = FaultingFileOperations()
        let transport = SpyTransport(defaultOutcome: .retryable(reason: "held"))
        let recorder = recorder(
            over: faultingStore(directory, operations),
            transport: transport,
            configuration: testConfiguration(queueLimit: 3)
        )

        recorder.updateConsent(.granted)
        await recorder.flushAndWait()
        await recorder.writer.awaitPendingWrites()

        #expect(transport.batches.first?.signals.map(\.name) == names)
        #expect(try freshLoad(directory).map(\.name) == names)
        #expect(operations.writes.isEmpty)
    }
}

private let queueFilename = "aethergram-signal-queue.json"
private let markerFilename = "aethergram-signal-queue.json.erase-required"
private let signalDate = Date(timeIntervalSinceReferenceDate: 790_000_000)

private func faultingStore(_ directory: URL, _ operations: FaultingFileOperations) -> FileSignalQueueStorage {
    FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem, operations: operations)
}

private func recorder(
    over storage: FileSignalQueueStorage,
    transport: any SignalTransport,
    configuration: AethergramConfiguration = testConfiguration(transmitInterval: 3600)
) -> SignalRecorder {
    SignalRecorder(
        configuration: configuration,
        transport: transport,
        queueStorage: storage,
        retentionStore: SpyRetentionStore(),
        clientUserProvider: { "client-user" },
        environmentProvider: { [:] },
        calendar: testCalendar,
        now: fixedClock(at: signalDate)
    )
}

private func freshLoad(_ directory: URL) throws -> [Signal] {
    try FileSignalQueueStorage(directory: directory, logSubsystem: testLogSubsystem).load()
}

private func signal(_ name: String, detail: String = "value") -> Signal {
    Signal(name: name, parameters: ["detail": detail], sessionID: "session-a", recordedAt: signalDate)
}

private func signals(_ names: String...) -> [Signal] {
    names.map { signal($0) }
}
