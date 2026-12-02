import DiskArbitration
import Dispatch
import Foundation
import Synchronization

/// `DiskMonitoring` backed by the DiskArbitration framework.
///
/// Observes only: it registers appeared, disappeared and description-changed callbacks
/// and never mounts, unmounts, claims, ejects or opens a device. Which disks count as
/// NTFS is decided by `NTFSIdentification` (see that type for the exact rule).
///
/// ## Lifecycle
/// - `init()` does nothing observable. The session starts on `start()`, or lazily on
///   the first call to `currentVolumes()` or `volumeSnapshots()`.
/// - After starting, DiskArbitration replays every disk that already exists. The first
///   snapshot is published once those callbacks go quiet for `quietPeriod` (the public
///   SDK has no "initial replay done" signal), and at the latest after `readinessCap`.
/// - `stop()` (or deinitialising the monitor) tears the session down and finishes
///   every stream. It is terminal: a stopped monitor reports `[]` and cannot restart.
///
/// ## Isolation
/// DiskArbitration calls its C callbacks on `queue`, a private serial queue. The
/// callbacks only turn the `DADisk` into a `DiskDescription` value (the `DADisk` never
/// leaves the callback) and hand it to `VolumeSnapshotHub`, which is `Sendable` and
/// guards its state with a `Mutex`. The `DASession` itself is not `Sendable`; it lives
/// inside `SessionController`'s `Mutex` and is only touched under that lock. No
/// `@unchecked Sendable` or `nonisolated(unsafe)` is used.
public final class DiskArbitrationMonitor: DiskMonitoring, Sendable {
    private let controller: SessionController

    /// - Parameters:
    ///   - quietPeriod: how long DiskArbitration must stay quiet after start before the
    ///     first snapshot is published.
    ///   - readinessCap: the longest the first snapshot can be delayed.
    public init(
        quietPeriod: Duration = .milliseconds(200),
        readinessCap: Duration = .seconds(2)
    ) {
        controller = SessionController(quietPeriod: quietPeriod, readinessCap: readinessCap)
    }

    deinit {
        controller.stop()
    }

    /// Starts observing. Idempotent; does nothing after `stop()`.
    public func start() {
        controller.start()
    }

    /// Stops observing and finishes every snapshot stream. Terminal.
    public func stop() {
        controller.stop()
    }

    public func currentVolumes() async -> [NTFSVolume] {
        controller.start()
        return await controller.hub.current()
    }

    public func volumeSnapshots() -> AsyncStream<[NTFSVolume]> {
        controller.start()
        return controller.hub.subscribe()
    }
}

/// Owns the `DASession` and its queue. Separate from `DiskArbitrationMonitor` so the
/// monitor's `deinit` can hand teardown to an object that outlives it.
private final class SessionController: Sendable {
    private struct SessionState {
        var session: DASession?
        var hasStopped = false
    }

    let hub = VolumeSnapshotHub()
    private let queue = DispatchQueue(label: "dev.ntfsq.disk-arbitration-monitor")
    private let sessionState = Mutex(SessionState())
    private let quietPeriod: Duration
    private let readinessCap: Duration

    init(quietPeriod: Duration, readinessCap: Duration) {
        self.quietPeriod = quietPeriod
        self.readinessCap = readinessCap
    }

    func start() {
        let started: Bool = sessionState.withLock { state in
            guard state.session == nil, !state.hasStopped else { return false }
            guard let session = DASessionCreate(nil) else {
                // DiskArbitration is unavailable: report an empty, ready monitor.
                return false
            }
            // The hub is retained once for the callbacks' context pointer and released
            // in `stop()` after the session is unscheduled.
            let context = Unmanaged.passRetained(hub).toOpaque()
            DARegisterDiskAppearedCallback(session, nil, { disk, context in
                SessionController.deliver(.described(DiskDescription(disk: disk)), context)
            }, context)
            DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, context in
                SessionController.deliver(.described(DiskDescription(disk: disk)), context)
            }, context)
            DARegisterDiskDisappearedCallback(session, nil, { disk, context in
                guard let name = DADiskGetBSDName(disk) else { return }
                SessionController.deliver(.disappeared(bsdName: String(cString: name)), context)
            }, context)
            DASessionSetDispatchQueue(session, queue)
            state.session = session
            return true
        }
        if started {
            scheduleQuietCheck()
            queue.asyncAfter(deadline: .now() + readinessCap.timeInterval) { [hub] in
                hub.markReady()
            }
        } else if sessionState.withLock({ $0.session == nil && !$0.hasStopped }) {
            // Session creation failed: never leave `currentVolumes()` waiting.
            hub.markReady()
        }
    }

    func stop() {
        let needsRelease: Bool = sessionState.withLock { state in
            guard !state.hasStopped else { return false }
            state.hasStopped = true
            return state.session != nil
        }
        // Unschedule on the callback queue itself: once this block runs, no callback is
        // executing, and none can be delivered after the queue is detached. The hub's
        // context retain is released one queue hop later, after anything already queued.
        queue.async { [self] in
            sessionState.withLock { state in
                if let session = state.session {
                    DASessionSetDispatchQueue(session, nil)
                }
                state.session = nil
            }
            hub.finish()
            if needsRelease {
                queue.async { [hub] in
                    Unmanaged.passUnretained(hub).release()
                }
            }
        }
    }

    /// Publishes the first snapshot once no event arrived for `quietPeriod`.
    private func scheduleQuietCheck() {
        let generation = hub.activityGeneration
        queue.asyncAfter(deadline: .now() + quietPeriod.timeInterval) { [self] in
            guard !hub.isReady, !hub.isFinished else { return }
            if hub.activityGeneration == generation {
                hub.markReady()
            } else {
                scheduleQuietCheck()
            }
        }
    }

    /// Called from the C callbacks, on `queue`.
    private static func deliver(_ event: DiskEvent, _ context: UnsafeMutableRawPointer?) {
        guard let context else { return }
        Unmanaged<VolumeSnapshotHub>.fromOpaque(context).takeUnretainedValue().handle(event)
    }
}

extension DiskDescription {
    /// Reads the live description of a DiskArbitration disk. Synchronous; must be
    /// called while `disk` is valid (inside the callback that delivered it).
    init(disk: DADisk) {
        guard let raw = DADiskCopyDescription(disk),
              let dictionary = raw as NSDictionary as? [String: Any]
        else {
            // No description: keep at least the BSD name, which identifies the disk.
            let name = DADiskGetBSDName(disk).map { String(cString: $0) }
            self.init(bsdName: name)
            return
        }
        self.init(dictionary: dictionary)
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
