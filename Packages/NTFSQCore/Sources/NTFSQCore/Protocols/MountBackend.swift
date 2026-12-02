import Foundation

/// One running backend instance that holds a partition, as the backend itself reports
/// it (for anylinuxfs: one line of `anylinuxfs status`). While an instance is listed,
/// the partition is in use by the driver and must not be mounted by macOS.
public struct BackendMount: Sendable, Hashable {
    /// BSD name of the partition, for example `disk4s1`.
    public var bsdName: String
    /// Where the backend mounted it, for example `/Volumes/Backup`; `nil` while the
    /// instance runs without a usable mount (still starting, or its mount is gone and
    /// it is shutting down).
    public var mountPoint: URL?
    /// `true` when the backend reports the mount as read-only (for example because the
    /// driver fell back to read-only on a hibernated volume), and whenever
    /// `mountPoint` is `nil`.
    public var isReadOnly: Bool

    public init(bsdName: String, mountPoint: URL?, isReadOnly: Bool) {
        self.bsdName = bsdName
        self.mountPoint = mountPoint
        self.isReadOnly = isReadOnly
    }
}

/// One third-party user-space NTFS driver that can mount a partition read-write.
///
/// A backend only inspects the system and builds commands. It never runs a command,
/// never needs root, and never touches a device. Executing what it builds is the job
/// of a `CommandRunning` (unprivileged) or `PrivilegedCommandRunning` (root), driven by
/// a `VolumeMounting` service.
///
/// The backend chooses the mount point itself (anylinuxfs mounts under `/Volumes`);
/// the service learns it from `activeMounts(from:)`. To release a mount the service
/// unmounts the file system at that mount point and waits until the instance is no
/// longer listed, which means the driver has flushed and exited.
public protocol MountBackend: Sendable {
    /// Stable machine identifier, for example `anylinuxfs`. Never shown to the user.
    var id: String { get }

    /// Name shown to the user, for example `anylinuxfs`.
    var displayName: String { get }

    /// Checks whether every component this backend needs is installed and usable.
    ///
    /// Read-only and side-effect free: it may inspect files and run unprivileged,
    /// read-only queries (such as `--version`) but must not run privileged commands,
    /// prompt the user, or install anything. Returns `.missing` with one entry per
    /// specific missing component and a concrete fix for each.
    func status() async -> BackendStatus

    /// Builds the single command that mounts `volume` (via `volume.devicePath`)
    /// read-write at a mount point the driver chooses. The command runs as root through
    /// `PrivilegedCommandRunning` and returns once the volume is mounted (or failed).
    ///
    /// Data-safety contract: the command must make the driver refuse a volume that is
    /// hibernated or was not cleanly unmounted, or mount it read-only (which the service
    /// then detects and undoes). It must never force a mount, repair the volume, clear
    /// or replay-and-discard its journal, or remove the hibernation file.
    ///
    /// - Throws: `MountError.backendNotInstalled` if the driver's executable cannot be
    ///   located. It throws nothing else.
    func mountCommand(for volume: NTFSVolume) throws(MountError) -> PrivilegedCommand

    /// Turns a failed run of `mountCommand(for:)` into a user-presentable error.
    /// Called only with a non-zero exit code. Must recognise this driver's way of
    /// reporting a hibernated volume (`.volumeHibernated`), an unclean or needs-check
    /// volume (`.volumeDirty`), a busy system mount (`.volumeBusy`) and a missing
    /// device (`.deviceDisappeared`); anything unrecognised maps to
    /// `.commandFailed(exitCode:stderr:)` carrying `result`'s exit code and output.
    func mountError(for result: CommandResult, volume: NTFSVolume) -> MountError

    /// The error for a mount command that exited 0 but left `volume` read-only.
    /// `result` is that command's output, which may name the reason.
    func readOnlyMountError(for result: CommandResult, volume: NTFSVolume) -> MountError

    /// Unprivileged, read-only command that lists the backend's current mounts. Run
    /// through `CommandRunning`; its result goes to `activeMounts(from:)`.
    var activeMountsCommand: PrivilegedCommand { get }

    /// Parses the result of `activeMountsCommand`. Returns `nil` ("state unknown") when
    /// the command failed or any line of its output is not understood, so callers
    /// never claim read-write access, or that an instance is gone, from output they do
    /// not understand. Callers must treat `nil` as unknown: no restore of the read-only
    /// mount, no eject, no "released".
    func activeMounts(from result: CommandResult) -> [BackendMount]?

    /// Unprivileged command that asks a backend instance holding `volume` to shut down
    /// cleanly (flush, unmount inside the driver, exit). The service uses it only when
    /// an instance is still listed after its file system was unmounted, or when it has
    /// no mount at all. Must never force or kill. Completion is confirmed by the
    /// instance disappearing from `activeMounts(from:)`, not by the exit code.
    func stopCommand(for volume: NTFSVolume) -> PrivilegedCommand
}
