import Foundation
#if canImport(os)
    import os
#endif

/// Durable backing for the pending-signal queue.
///
/// A protocol rather than a concrete type because where the queue lives is
/// host-specific: an app extension writes to its own Application Support
/// directory, a host app may want somewhere else, and tests want memory.
///
/// A conformance must not call back into the recorder. `load()` is called
/// under the recorder's non-recursive lock, where a call back in fails a
/// precondition and terminates the process. `persist` and `purge` run on the
/// writer queue that `flush()`, `reset()`, `resetClosingCollection(during:)`
/// and a decline wait on, where a call back into one of those waits on the
/// queue it is running on.
///
/// One store backs one recorder, and it owns what it is backed by. Two live
/// stores over one file — in one process or two — is not a configuration this
/// supports: each would write its own queue over the other's.
public protocol SignalQueueStorage: Sendable {
    /// Everything persisted and not yet delivered. Empty on first read and
    /// after `purge()`.
    ///
    /// Throw when a queue may be there and cannot be read now, such as a file
    /// still protected or a container out of reach. The recorder then writes
    /// nothing over it and asks again, at the next grant, record, flush, or
    /// send, until a load returns or an erase replaces it. What it records
    /// meanwhile is sent from memory. Answering with an empty queue instead
    /// has the next write replace the one that could not be read.
    ///
    /// `Signal`'s `Codable` form is not API: a conformance that stores it
    /// encoded must treat a decode failure as an empty queue rather than
    /// throw or trap, as `FileSignalQueueStorage` does, because a queue that
    /// does not decode now never will.
    func load() throws -> [Signal]

    /// Replaces the persisted queue wholesale. Callers pass the full pending
    /// set, so a partial write can never leave the queue half-updated. Called
    /// only once a `load()` has returned or a `purge()` was asked for.
    func persist(_ signals: [Signal])

    /// Deletes the persisted queue. Called on every non-granted
    /// `updateConsent`, including one made before anything was granted, and
    /// on a data reset; after this the store must read back empty, not stale.
    func purge()
}

/// Atomic-file queue storage.
///
/// `Data.write(to:options:[.atomic])` writes an auxiliary file and then
/// replaces the queue file with it, so a reader finds the old queue or the new
/// one, never part of either. Once it returns the bytes are the kernel's, not
/// the process's, which is what survives the SIGKILL the OS hands a suspended
/// extension without warning; a write still buffered in the process would lose
/// the queue at exactly the moment the queue exists to survive. That is the
/// whole claim: it is not a promise the bytes reached the storage device.
///
/// It owns its file, in the sense the protocol describes. A copy of one store
/// is the same store; a store constructed separately is not. Give a second
/// consumer in one process a `filename` of its own, and give a second process
/// a container of its own.
public struct FileSignalQueueStorage: SignalQueueStorage {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - directory: Created if absent. The consumer picks it, because a
    ///     package cannot know which container the host is allowed to write to.
    ///   - filename: Overridable so two consumers in one process cannot collide.
    ///   - logSubsystem: The host's logging subsystem; the package has none of
    ///     its own to avoid a constant that means nothing in another app.
    public init(
        directory: URL,
        filename: String = "aethergram-signal-queue.json",
        logSubsystem: String
    ) {
        self.init(
            directory: directory,
            filename: filename,
            logSubsystem: logSubsystem,
            operations: FoundationQueueFileOperations()
        )
    }

    init(
        directory: URL,
        filename: String = "aethergram-signal-queue.json",
        logSubsystem: String,
        operations: any QueueFileOperations
    ) {
        fileURL = directory.appendingPathComponent(filename)
        logger = Logger(subsystem: logSubsystem, category: "aethergram-queue")
        self.operations = operations
    }

    // MARK: Public

    /// Throws where the file, or the mark a failed erase leaves beside it,
    /// may be there and cannot be read.
    public func load() throws -> [Signal] {
        try eraseOwed.withLock { owed in
            // An erase that never landed outranks whatever the file holds:
            // those signals were collected under an answer that has since been
            // withdrawn. Retried here because the refusal that stopped it may
            // be over.
            if try owed || isMarkedForErasure() {
                erase(&owed)
                return []
            }
            guard let data = try found({ try operations.read(fileURL) }) else { return [] }
            do {
                return try JSONDecoder().decode([Signal].self, from: data)
            } catch {
                // It will not decode later either, and dropping it beats
                // retrying a corrupt file on every launch forever.
                logger.error("queue decode fail \(error.localizedDescription, privacy: .public)")
                erase(&owed)
                return []
            }
        }
    }

    public func persist(_ signals: [Signal]) {
        eraseOwed.withLock { owed in
            // Finished before anything is written, or this queue would sit
            // under the mark that has the next load erase it.
            if owed { erase(&owed) }
            guard !owed else {
                logger.error("queue persist skip reason=erase-owed")
                return
            }
            guard !signals.isEmpty else {
                erase(&owed)
                return
            }
            do {
                try operations.createDirectory(fileURL.deletingLastPathComponent())
                try operations.replaceAtomically(JSONEncoder().encode(signals), at: fileURL)
                logger.debug("queue persist ok count=\(signals.count)")
            } catch {
                logger.error("queue persist fail \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func purge() {
        eraseOwed.withLock { erase(&$0) }
    }

    // MARK: Private

    private let fileURL: URL
    private let logger: Logger
    private let operations: any QueueFileOperations

    /// Whether an erase has reached neither the bytes nor, for certain, a mark
    /// beside them, so this store refuses the file for as long as it lives.
    ///
    /// Held for the length of every read, write, and erase, so none overwrites
    /// what another is protecting. Copies of the store share it, because it is
    /// about the file rather than the value.
    private let eraseOwed = OSAllocatedUnfairLock(initialState: false)

    /// Sibling of the queue file, because what failed is every write to the
    /// queue file itself. Its presence is the whole message; it has no
    /// contents.
    private var markURL: URL {
        fileURL.appendingPathExtension("erase-required")
    }

    /// Asked through a call that can fail rather than through `fileExists`,
    /// which answers "no" both for a mark that is not there and for a
    /// directory it could not look inside.
    private func isMarkedForErasure() throws -> Bool {
        try found { try operations.findMarker(markURL) } != nil
    }

    /// What `operation` returned, or nil when it failed because nothing is
    /// there. Any other failure is thrown: it cannot rule a file out.
    private func found<T>(_ operation: () throws -> T) throws -> T? {
        do {
            return try operation()
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // On Linux the cast goes by the code alone, so another domain's error can get this far.
            guard (error as NSError).domain == NSCocoaErrorDomain else { throw error }
            return nil
        }
    }

    private func erase(_ owed: inout Bool) {
        do {
            try emptyTheQueueFile()
        } catch {
            // Nothing this store can do reaches the bytes. What it can do is
            // say so — durably where the mark can be written, and in memory
            // regardless, because a refusal that stops the delete and the
            // overwrite stops the mark too.
            logger.error("queue purge fail \(error.localizedDescription, privacy: .public)")
            owed = true
            do {
                try operations.writeMarker(markURL)
            } catch {
                logger.error("queue erasure mark fail \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        logger.info("queue purge ok")
        // A debt rather than a tombstone: a mark left in place would end
        // restoration for this directory permanently.
        do {
            _ = try found { try operations.removeMarker(markURL) }
            owed = false
        } catch {
            logger.error("queue erasure mark clear fail \(error.localizedDescription, privacy: .public)")
            owed = true
        }
    }

    /// Returns once the queue file holds nothing.
    private func emptyTheQueueFile() throws {
        do {
            _ = try found { try operations.remove(fileURL) }
        } catch {
            // Removal can fail on a directory that refuses it while the file
            // itself still accepts writes. Overwriting in place reaches the
            // same postcondition: nothing left to restore under a later grant.
            _ = try found { try operations.overwriteInPlace(Data("[]".utf8), at: fileURL) }
        }
    }
}

/// Every file operation the file store performs, so a test can fail one
/// and watch what the store recovers and what it writes.
///
/// A conformance performs and rethrows; it never classifies. What a failure
/// means — nothing there, out of reach, erased — is the store's to decide,
/// because that decision is what a scripted fault exists to exercise.
protocol QueueFileOperations: Sendable {
    func read(_ url: URL) throws -> Data
    /// Leaves the old contents or the new, never a mixture.
    func replaceAtomically(_ data: Data, at url: URL) throws
    func remove(_ url: URL) throws
    /// Writes `data` over the file where it stands, for a directory that
    /// refused the delete. Must not create the file: an erase runs before
    /// anything was granted, and a file it made would be a write consent
    /// never allowed.
    func overwriteInPlace(_ data: Data, at url: URL) throws
    /// Returns when the file is there, and throws when it is not.
    func findMarker(_ url: URL) throws
    func writeMarker(_ url: URL) throws
    func removeMarker(_ url: URL) throws
    func createDirectory(_ url: URL) throws
}

/// The operations on the device's file system.
struct FoundationQueueFileOperations: QueueFileOperations {
    func read(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func replaceAtomically(_ data: Data, at url: URL) throws {
        try data.write(to: url, options: [.atomic])
    }

    func remove(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    /// Non-atomic, deliberately: an atomic write needs a temp file in the
    /// same directory, which the failed delete already refused.
    func overwriteInPlace(_ data: Data, at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
    }

    /// Reachability rather than attributes, because the answer is presence
    /// alone and the attribute calls return file timestamps.
    func findMarker(_ url: URL) throws {
        _ = try url.checkResourceIsReachable()
    }

    func writeMarker(_ url: URL) throws {
        try Data().write(to: url)
    }

    func removeMarker(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
