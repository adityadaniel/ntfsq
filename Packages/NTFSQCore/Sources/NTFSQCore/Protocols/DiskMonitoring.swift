/// Watches the system for NTFS partitions and reports them as snapshots.
///
/// Implementations report raw system facts only. They know nothing about mounts that
/// NTFSQ made through a `MountBackend`: `access` is `.unmounted` or `.readOnly`, never
/// `.readWrite` (see `VolumeAccess`). They never mount, unmount or open devices.
///
/// Snapshot rules, for both requirements:
/// - A snapshot is the complete set of NTFS partitions present right now, not a diff.
/// - It is sorted by `bsdName` in numeric order (`disk2s1` before `disk10s1`), as by
///   `localizedStandardCompare`.
/// - It contains at most one volume per `bsdName`.
/// - An empty array means no NTFS partition is connected.
public protocol DiskMonitoring: Sendable {
    /// The current snapshot. Never blocks on user interaction and never throws; if the
    /// system cannot be queried, returns an empty array.
    func currentVolumes() async -> [NTFSVolume]

    /// A new, independent stream of snapshots. Each call returns its own stream, so any
    /// number of subscribers can listen at once.
    ///
    /// - The first element is the current snapshot, delivered promptly after the call.
    /// - After that, a new snapshot is yielded each time the set changes: a partition
    ///   appears or disappears, or any field of a reported volume changes. Consecutive
    ///   identical snapshots are not yielded.
    /// - The stream finishes only when the monitor itself is torn down. Cancelling the
    ///   consuming task (or dropping the stream) ends that subscription and releases its
    ///   resources without affecting other subscribers.
    func volumeSnapshots() -> AsyncStream<[NTFSVolume]>
}
