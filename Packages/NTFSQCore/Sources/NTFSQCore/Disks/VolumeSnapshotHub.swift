import Foundation
import Synchronization

/// One DiskArbitration event, already reduced to `Sendable` values.
enum DiskEvent: Sendable, Equatable {
    /// A disk appeared, or its description changed. Both carry the full description.
    case described(DiskDescription)
    /// A disk disappeared.
    case disappeared(bsdName: String)
}

/// Holds the tracker and fans snapshots out to any number of `AsyncStream` subscribers.
///
/// Isolation: all mutable state lives in one `Mutex`, so this class is `Sendable`
/// without `@unchecked`. Events arrive from the monitor's serial DiskArbitration queue;
/// subscriptions, `current()` and termination handlers arrive from any thread.
///
/// Lifecycle:
/// - **Not ready**: events are applied but nothing is published, so subscribers do not
///   see the half-built list while DiskArbitration replays the disks that already
///   exist. `current()` waits.
/// - **Ready** (`markReady()`): the snapshot is published to every subscriber and every
///   waiter; from then on each change that alters the snapshot is published once.
/// - **Finished** (`finish()`): every stream finishes, `current()` returns `[]`, and
///   later events are ignored. Terminal.
final class VolumeSnapshotHub: Sendable {
    private typealias Subscriber = AsyncStream<[NTFSVolume]>.Continuation

    private struct State {
        var tracker = NTFSVolumeTracker()
        var isReady = false
        var isFinished = false
        /// Bumped by every event before `isReady`; used to detect a quiet period.
        var activityGeneration = 0
        /// The last snapshot sent to subscribers; the dedup reference.
        var published: [NTFSVolume] = []
        var subscribers: [UInt64: Subscriber] = [:]
        var nextSubscriberID: UInt64 = 0
        var waiters: [CheckedContinuation<[NTFSVolume], Never>] = []
    }

    private let state = Mutex(State())

    init() {}

    // MARK: Events

    /// Applies one event and publishes the new snapshot if it differs from the last one.
    func handle(_ event: DiskEvent) {
        state.withLock { state in
            guard !state.isFinished else { return }
            switch event {
            case .described(let description):
                state.tracker.update(with: description)
            case .disappeared(let bsdName):
                state.tracker.remove(bsdName: bsdName)
            }
            guard state.isReady else {
                state.activityGeneration &+= 1
                return
            }
            Self.publishIfChanged(&state)
        }
    }

    /// Ends the initial replay: publishes the first snapshot and releases waiters.
    /// Later calls do nothing.
    func markReady() {
        let release: (waiters: [CheckedContinuation<[NTFSVolume], Never>], snapshot: [NTFSVolume])? =
            state.withLock { state in
                guard !state.isReady, !state.isFinished else { return nil }
                state.isReady = true
                let snapshot = state.tracker.snapshot
                state.published = snapshot
                for subscriber in state.subscribers.values {
                    subscriber.yield(snapshot)
                }
                let waiters = state.waiters
                state.waiters = []
                return (waiters, snapshot)
            }
        guard let release else { return }
        for waiter in release.waiters {
            waiter.resume(returning: release.snapshot)
        }
    }

    /// Finishes every stream and releases every waiter with `[]`. Terminal.
    func finish() {
        let ended: (subscribers: [Subscriber], waiters: [CheckedContinuation<[NTFSVolume], Never>]) =
            state.withLock { state in
                guard !state.isFinished else { return ([], []) }
                state.isFinished = true
                let subscribers = Array(state.subscribers.values)
                state.subscribers = [:]
                let waiters = state.waiters
                state.waiters = []
                return (subscribers, waiters)
            }
        // Outside the lock: `finish()` runs `onTermination`, which takes the lock.
        for subscriber in ended.subscribers {
            subscriber.finish()
        }
        for waiter in ended.waiters {
            waiter.resume(returning: [])
        }
    }

    // MARK: Queries

    var isReady: Bool { state.withLock { $0.isReady } }
    var isFinished: Bool { state.withLock { $0.isFinished } }
    var activityGeneration: Int { state.withLock { $0.activityGeneration } }
    var subscriberCount: Int { state.withLock { $0.subscribers.count } }

    /// The current snapshot. Waits until ready; `[]` once finished.
    func current() async -> [NTFSVolume] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[NTFSVolume], Never>) in
            let immediate: [NTFSVolume]? = state.withLock { state in
                if state.isFinished { return [] }
                if state.isReady { return state.tracker.snapshot }
                state.waiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    /// A new, independent stream. Its first element is the current snapshot (as soon as
    /// the hub is ready), then one element per change.
    func subscribe() -> AsyncStream<[NTFSVolume]> {
        // Unbounded: a newest-only buffer could drop the middle of A, B, A and hand a
        // slow consumer two identical snapshots in a row. Snapshots are small and rare.
        let (stream, continuation) = AsyncStream.makeStream(
            of: [NTFSVolume].self,
            bufferingPolicy: .unbounded
        )
        let accepted: Bool = state.withLock { state in
            guard !state.isFinished else { return false }
            let id = state.nextSubscriberID
            state.nextSubscriberID &+= 1
            continuation.onTermination = { [weak self] _ in
                self?.removeSubscriber(id)
            }
            state.subscribers[id] = continuation
            // Yield under the lock so no later publish can overtake the first element.
            if state.isReady {
                continuation.yield(state.published)
            }
            return true
        }
        if !accepted {
            continuation.finish()
        }
        return stream
    }

    // MARK: Private

    private func removeSubscriber(_ id: UInt64) {
        state.withLock { state in
            state.subscribers[id] = nil
        }
    }

    private static func publishIfChanged(_ state: inout State) {
        let snapshot = state.tracker.snapshot
        guard snapshot != state.published else { return }
        state.published = snapshot
        for subscriber in state.subscribers.values {
            subscriber.yield(snapshot)
        }
    }
}
