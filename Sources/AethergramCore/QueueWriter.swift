import Foundation
import Synchronization

/// Serializes every write to the durable queue, in the order the recorder
/// committed them.
///
/// Two problems, one mechanism. Ordering: `record` can be called from the main
/// actor while a background diagnostic emit lands at the same moment, and two
/// unsynchronized `persist` calls can complete out of order — an older, shorter
/// snapshot overwriting a newer one, silently dropping a signal the queue
/// promises to keep. Cost: encoding and atomically rewriting the whole pending
/// set is O(queue) and was running on the caller's thread, up to
/// `queueLimit` entries, worst exactly when the device is offline and the queue
/// is longest.
///
/// The fix for both is to make the storage single-threaded and to take it off
/// the caller. Intent is captured under the recorder's own lock, so the order
/// of writes is the order of the mutations that produced them; the encode and
/// the write, the O(queue) work, happen on one serial queue. What stays on the
/// caller is a copy: a snapshot shares the pending array's storage, so the
/// next append or eviction while the writer still holds it copies the whole
/// queue under the lock.
///
/// **Coalescing is the point, not an optimization.** Only the newest snapshot
/// is ever written: a burst of ten records produces one file write, because
/// each snapshot supersedes the last. That is sound because a snapshot is the
/// whole queue rather than a delta — there is nothing in an older one that a
/// newer one lacks.
///
/// A purge is not superseded by anything. It drops every snapshot submitted
/// before it, so a stale one can never overtake it and resurrect what a decline
/// erased, and it stays pending under any snapshot submitted after it, because
/// a snapshot describes only what the recorder holds: a store can hold more
/// than that — a file it could not read, one it could not reach — and only
/// the erase says to drop it.
///
/// **The barrier.** Each block on the queue is one step: it takes everything
/// pending and makes at most two store calls, the purge, then the newest
/// snapshot. An intent that finds nothing pending queues the step that will
/// write it, and one that finds something pending rides the step already
/// queued. So everything submitted before a call has its step on the queue
/// when the call is made, and a wait is one more block behind it. A submission
/// made after the call can join that step, but never puts another in front of
/// the wait.
///
/// **What this costs.** The write no longer completes before `record` returns,
/// so a kill in the microseconds between them loses that signal where the
/// synchronous version would not have. `flush()` closes that window at the one
/// moment it is known to matter, by waiting on the way out for the writes
/// submitted before it.
final class QueueWriter: Sendable {
    // MARK: Lifecycle

    init(storage: any SignalQueueStorage, label: String) {
        self.storage = storage
        queue = DispatchQueue(label: label, qos: .utility)
    }

    // MARK: Internal

    /// Records the intent to persist `signals`, replacing any unwritten
    /// snapshot but never an unwritten purge. Call from inside the lock that
    /// produced the snapshot: that is what makes write order match commit order.
    func persist(_ signals: [Signal]) {
        submit { $0.contents = signals }
    }

    /// Records the intent to erase the queue. Drops any unwritten snapshot, so
    /// a decline cannot be undone by a write already in flight.
    func purge() {
        submit {
            $0.purge = true
            $0.contents = nil
        }
    }

    /// Blocks until every write submitted before the call has reached the
    /// store. A write submitted after it, from any thread, is not promised by
    /// it. Two callers need it: the consumer's deactivation path, where the
    /// process is about to stop being allowed to run, and an erase, which
    /// promises the file is gone rather than that a delete was asked for.
    ///
    /// `sync` rather than a semaphore because the caller is often the main
    /// thread: Dispatch raises the queue to the waiting thread's priority,
    /// and a semaphore has no owner to raise, which leaves the main thread
    /// waiting on `.utility` work whenever the device is busy.
    ///
    /// Called from the writer's own queue, it traps.
    func waitForPendingWrites() {
        queue.sync {}
    }

    /// `waitForPendingWrites()` for an async caller: the same barrier, reached
    /// by suspending rather than by parking a thread the cooperative pool
    /// cannot get back.
    ///
    /// Cancellation does not end it early, so a return always means the
    /// writes landed. `flushAndWait()` runs it in a task of its own and lets
    /// a cancelled caller stop waiting on that task instead.
    ///
    /// Named apart from the synchronous form because an async overload of one
    /// name wins in every async context, which would turn each existing
    /// unawaited call there into a compile error.
    func awaitPendingWrites() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    // MARK: Private

    /// What is still owed to the store. A purge and a snapshot together mean
    /// the snapshot was submitted after the purge, which is the only order
    /// `purge()` leaves them in.
    private struct Pending {
        var purge = false
        var contents: [Signal]?

        var isEmpty: Bool {
            !purge && contents == nil
        }
    }

    private let storage: any SignalQueueStorage
    private let queue: DispatchQueue
    private let pending = Mutex(Pending())

    private func submit(_ update: (inout Pending) -> Void) {
        pending.withLock { pending in
            let needsStep = pending.isEmpty
            update(&pending)
            guard needsStep else { return }
            // Queued inside the lock: unlocking first would let a wait called
            // after a second submission get ahead of the step that writes it.
            // `self` is captured strongly because a snapshot has to outlive
            // the recorder that submitted it: `record` does not wait, so a
            // recorder released before the queue runs would take the writer,
            // and the unwritten signal, down with it.
            queue.async { self.writePending() }
        }
    }

    /// One step, run on `queue`.
    private func writePending() {
        let next = pending.withLock { pending in
            defer { pending = Pending() }
            return pending
        }
        if next.purge {
            storage.purge()
        }
        if let signals = next.contents {
            storage.persist(signals)
        }
    }
}
