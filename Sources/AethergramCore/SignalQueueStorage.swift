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
/// supports: each would write its own queue over the other's, and
/// `FileSignalQueueStorage` can lose both.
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
/// A write goes to a second file beside the queue file, which then takes its
/// name, so with one store over the file a reader finds the old queue or the
/// new one, never part of either. The second file has a fixed name rather than
/// the one an atomic `Data.write` makes up, so an erase can find the copy a
/// kill between the two steps leaves. Once a write returns the bytes are the
/// kernel's, not the process's, which is what survives the SIGKILL the OS
/// hands a suspended extension without warning; a write still buffered in the
/// process would lose the queue at exactly the moment the queue exists to
/// survive. That is the whole claim: it is not a promise the bytes reached the
/// storage device.
///
/// The queue stays out of device backups, because a restore would bring back
/// signals already sent or erased. The flag belongs to a file and not to its
/// path, so each write sets it, before the new file takes the name.
///
/// It owns its file, in the sense the protocol describes. A copy of one store
/// is the same store; a store constructed separately is not. Two of those over
/// one file share the second file too, so one can rename it while the other is
/// still writing it. That leaves part of a queue under the queue file's name,
/// and the next load erases what it cannot decode. Give a second consumer in
/// one process a `filename` of its own, and give a second process a container
/// of its own.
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
                try operations.write(JSONEncoder().encode(signals), to: unfinishedURL)
                excludeFromBackups(unfinishedURL)
                try operations.replace(fileURL, with: unfinishedURL)
                logger.debug("queue persist ok count=\(signals.count)")
            } catch {
                logger.error("queue persist fail \(error.localizedDescription, privacy: .public)")
                // A disk that filled up gets back what the write took of it.
                try? operations.remove(unfinishedURL)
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

    /// Where a write puts the new queue before it takes the queue file's name.
    /// A sibling, because a rename is atomic only within a volume and a new
    /// file takes the data protection of its directory. Never read: a kill can
    /// leave part of a queue in it.
    private var unfinishedURL: URL {
        fileURL.appendingPathExtension("unfinished")
    }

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

    /// A refusal costs the flag and not the queue: signals in a backup are
    /// better than signals lost.
    private func excludeFromBackups(_ url: URL) {
        do {
            try operations.excludeFromBackups(url)
        } catch {
            logger.error("queue backup exclusion fail \(error.localizedDescription, privacy: .public)")
        }
    }

    private func erase(_ owed: inout Bool) {
        do {
            // The queue file first: it is the only one a load would restore.
            try empty(fileURL)
            try empty(unfinishedURL)
            for copy in atomicWriteCopies() {
                try empty(copy)
            }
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

    /// None where the directory refuses to be listed, which it then does every
    /// time. Nothing reads these copies, so one that goes unseen costs less
    /// than an erase that is owed for good and stops every write.
    private func atomicWriteCopies() -> [URL] {
        do {
            return try found { try operations.findAtomicWriteCopies(of: fileURL) } ?? []
        } catch {
            logger.error("queue copy search fail \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// Returns once the file at `url` holds nothing.
    private func empty(_ url: URL) throws {
        do {
            _ = try found { try operations.remove(url) }
        } catch {
            // Removal can fail on a directory that refuses it while the file
            // itself still accepts writes. Overwriting in place reaches the
            // same postcondition: nothing left to restore under a later grant.
            _ = try found { try operations.overwriteInPlace(Data("[]".utf8), at: url) }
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
    /// Writes `data` over whatever is there. Not atomic.
    func write(_ data: Data, to url: URL) throws
    func excludeFromBackups(_ url: URL) throws
    /// Gives `replacement` the name `url`. Leaves the old file or the new one
    /// there, never neither.
    func replace(_ url: URL, with replacement: URL) throws
    func remove(_ url: URL) throws
    /// Writes `data` over the file where it stands, for a directory that
    /// refused the delete. Must not create the file: an erase runs before
    /// anything was granted, and a file it made would be a write consent
    /// never allowed.
    func overwriteInPlace(_ data: Data, at url: URL) throws
    /// The copies of `url` that a kill during an atomic `Data.write` left beside
    /// it, which is how releases to 3.0.0 wrote the queue.
    func findAtomicWriteCopies(of url: URL) throws -> [URL]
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

    func write(_ data: Data, to url: URL) throws {
        try data.write(to: url)
    }

    func excludeFromBackups(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// `rename(2)`, because `FileManager.moveItem` refuses a name that is taken.
    func replace(_ url: URL, with replacement: URL) throws {
        let result = replacement.withUnsafeFileSystemRepresentation { from in
            url.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else {
                    errno = EINVAL
                    return -1
                }
                return rename(from, to)
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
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

    /// The system names such a file after the one it is to replace, followed by
    /// `.sb-`, eight hexadecimal digits, a dash, and six characters. Anything
    /// else that starts like the queue file may be the host's.
    ///
    /// Only an unsandboxed process put it here. A sandboxed one's went to the
    /// system's temporary directory, which is the system's to clear.
    func findAtomicWriteCopies(of url: URL) throws -> [URL] {
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".sb-"
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { name in
                name.hasPrefix(prefix)
                    && name.dropFirst(prefix.count).wholeMatch(of: /[0-9a-f]{8}-[0-9A-Za-z]{6}/) != nil
            }
            .map { directory.appendingPathComponent($0) }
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
