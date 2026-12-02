/// How an NTFS volume is currently reachable from macOS.
///
/// Who sets which value:
/// - A `DiskMonitoring` implementation reports only what the system says. It sets
///   `.unmounted` when the system has no mount for the partition and `.readOnly` when
///   the system reports a mount for it (macOS's own NTFS mount is always read-only).
///   It never sets `.readWrite` or `.held`, even if some other tool mounted the
///   partition writable.
/// - `VolumeAccessResolver` is the only source of `.readWrite` and `.held`. It lays the
///   backend's instances (`VolumeMounting.backendSnapshot()`) over monitor snapshots;
///   `VolumeMounting.enableWriting(on:)` returns volumes with `.readWrite`.
public enum VolumeAccess: String, Sendable, Hashable, Codable, CaseIterable {
    /// The partition is present but not mounted anywhere.
    case unmounted
    /// Mounted by macOS's built-in NTFS driver, which is read-only.
    case readOnly
    /// Mounted read-write by NTFSQ through a third-party `MountBackend`, verified.
    case readWrite
    /// A backend instance is listed for this partition but it is not a verified
    /// writable mount of the disk attached now: it is starting, shutting down (still
    /// flushing), read-only, or cannot be tied to this attachment of the disk, or the
    /// backend's state could not be read. Fails closed: never writable, never a reason
    /// to prompt, and the disk must not be unplugged until it clears.
    case held

    /// `true` when the volume has a usable mount point (`.readOnly` or `.readWrite`).
    public var isMounted: Bool {
        switch self {
        case .readOnly, .readWrite: true
        case .unmounted, .held: false
        }
    }

    /// `true` only for `.readWrite`.
    public var isWritable: Bool {
        self == .readWrite
    }

    /// `true` while the backend may change this volume without any disk event (a Finder
    /// eject, a finished flush, a pulled disk), so the UI must re-query it on a timer.
    public var needsLiveRefresh: Bool {
        switch self {
        case .readWrite, .held: true
        case .unmounted, .readOnly: false
        }
    }

    /// `false` while an error on the volume may still be the only thing telling the user
    /// not to unplug it.
    public var allowsDismissingErrors: Bool {
        self != .held
    }
}
