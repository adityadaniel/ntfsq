import Foundation

/// The high-level mount service the UI calls. It combines a `MountBackend` with a
/// `PrivilegedCommandRunning` and is the only source of truth for which volumes NTFSQ
/// has mounted read-write (see `VolumeAccess`).
///
/// Every operation is `async throws(MountError)`. On any thrown error the service
/// leaves the volume in the safest state it can reach and never retries with forcing
/// options. Implementations serialise operations on the same volume.
public protocol VolumeMounting: Sendable {
    /// Status of the backend this service mounts through. Same contract as
    /// `MountBackend.status()`; the UI uses it to show setup instructions before the
    /// user tries to enable writing.
    func backendStatus() async -> BackendStatus

    /// Makes `volume` writable: unmounts the system's read-only mount if there is one,
    /// then mounts the partition read-write through the backend.
    ///
    /// - Returns: `volume` with `access == .readWrite` and `mountPoint` set to where it
    ///   is now mounted.
    /// - Throws: `.backendNotInstalled` before touching the volume if the backend is not
    ///   ready; `.commandFailed` before touching the volume if the backend's state cannot
    ///   be read; `.volumeBusy` without prompting if the volume is held (see
    ///   `VolumeAccess.held`) and is not released within a short wait;
    ///   `.cancelledByUser`; `.volumeBusy` if the read-only mount cannot be unmounted
    ///   because files are open; `.volumeHibernated` / `.volumeDirty` if the driver
    ///   refuses the volume; `.deviceDisappeared`; `.commandFailed`. If the read-write
    ///   mount fails after the service removed the read-only mount, and the backend's
    ///   state is known, the service restores the read-only mount before throwing.
    /// - If `VolumeAccessResolver` already resolves `volume` to a verified read-write
    ///   mount, the service does nothing and returns `volume` with `.readWrite` and that
    ///   mount point. This is decided from the system, not from `volume.access`, because
    ///   monitor snapshots never carry `.readWrite`.
    func enableWriting(on volume: NTFSVolume) async throws(MountError) -> NTFSVolume

    /// Unmounts NTFSQ's read-write mount of `volume` and lets macOS mount it read-only
    /// again. Does nothing if NTFSQ has no read-write mount of it.
    ///
    /// - Throws: `.cancelledByUser`, `.volumeBusy`, `.deviceDisappeared`,
    ///   `.commandFailed`.
    func revertToReadOnly(_ volume: NTFSVolume) async throws(MountError)

    /// Unmounts every mount of `volume` (read-only or read-write) and ejects the whole
    /// disk that holds it (`volume.wholeDiskBSDName`) so it can be unplugged safely.
    /// Other partitions on the same disk are unmounted too.
    ///
    /// - Throws: `.cancelledByUser`, `.volumeBusy`, `.deviceDisappeared`,
    ///   `.commandFailed`.
    func eject(_ volume: NTFSVolume) async throws(MountError)

    /// The backend's side of the system right now: its instances (or `nil` when they
    /// cannot be read), the kernel mount table and NTFSQ's mount records. Callers pass
    /// it with a `DiskMonitoring` snapshot to `VolumeAccessResolver.resolve` to get
    /// `.readWrite` and `.held`.
    ///
    /// - It reflects the system as it is now, not just this process's history: a mount
    ///   made in a previous launch of NTFSQ, or by `ntfsq-cli`, is included.
    /// - There is no change stream. Callers re-query after every `DiskMonitoring`
    ///   snapshot, after every operation of this service completes or throws, and on a
    ///   timer while `VolumeAccessResolver.needsLiveRefresh` is `true`.
    /// - Read-only and cheap enough to call on each of those events; never prompts.
    func backendSnapshot() async -> BackendSnapshot
}
