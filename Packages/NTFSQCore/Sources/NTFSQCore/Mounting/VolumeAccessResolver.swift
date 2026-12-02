import Foundation

/// Everything the backend side knows at one moment, read without privileges and
/// without prompting: the backend's instances, the kernel mount table and NTFSQ's own
/// mount records. Input to `VolumeAccessResolver`.
public struct BackendSnapshot: Sendable, Hashable {
    /// The backend's instances, or `nil` when its list could not be read (command
    /// failed, timed out, or printed something the parser does not understand). `nil`
    /// means "state unknown", never "nothing running".
    public var instances: [BackendMount]?
    /// The kernel mount table.
    public var mountTable: [MountTableEntry]
    /// What NTFSQ recorded about the read-write mounts it made.
    public var records: [MountRecord]

    public init(instances: [BackendMount]?, mountTable: [MountTableEntry] = [], records: [MountRecord] = []) {
        self.instances = instances
        self.mountTable = mountTable
        self.records = records
    }

    /// A snapshot whose backend list could not be read.
    public static let unreadable = BackendSnapshot(instances: nil)
}

/// The one rule that decides how a volume is reachable once the backend is taken into
/// account. Pure: the app (`AppModel`), `ntfsq-cli` and `MountService` all use it.
///
/// For a volume from a monitor snapshot and a backend instance listed for its BSD name,
/// the volume is `.readWrite` only when **all** of these hold, and `.held` otherwise:
/// 1. The backend reports the instance mounted, not read-only.
/// 2. The kernel mount table has a writable mount at that mount point.
/// 3. macOS has no mount of the partition itself: no non-NFS mount-table entry for the
///    BSD name and no mount point in the monitor's value. A system mount next to a
///    listed instance proves the instance belongs to an earlier attachment.
/// 4. Identity: NTFSQ has a `MountRecord` for the BSD name with the same appearance
///    time as this attachment of the disk, the same mount point, and (when both are
///    known) the same volume UUID. A missing appearance time on either side fails.
///
/// A volume with no listed instance keeps the monitor's access. When the backend list
/// is unreadable, a volume that was `.readWrite` or `.held` before becomes `.held`
/// (state unknown), and any other keeps the monitor's access.
public enum VolumeAccessResolver {
    /// What the backend side means for one volume.
    public enum Resolution: Sendable, Hashable {
        /// No backend instance for this partition: the monitor's access stands.
        case system
        /// A verified writable mount of this attachment, at this mount point.
        case readWrite(URL)
        /// An instance is listed but is not a verified writable mount of this disk.
        case held
    }

    /// The resolution for `volume`, or `nil` when the backend's list is unreadable.
    public static func resolution(for volume: NTFSVolume, in backend: BackendSnapshot) -> Resolution? {
        guard let instances = backend.instances else { return nil }
        guard let instance = instances.first(where: { $0.bsdName == volume.bsdName }) else { return .system }
        if let mountPoint = verifiedMountPoint(of: instance, for: volume, in: backend) {
            return .readWrite(mountPoint)
        }
        return .held
    }

    /// `snapshot` (monitor values) with the backend laid over it. `previous` is the
    /// last result, used only when the backend list is unreadable.
    public static func resolve(
        _ snapshot: [NTFSVolume],
        backend: BackendSnapshot,
        previous: [NTFSVolume] = []
    ) -> [NTFSVolume] {
        snapshot.map { volume in
            var volume = volume
            switch resolution(for: volume, in: backend) {
            case nil:
                let before = previous.first { $0.bsdName == volume.bsdName }?.access
                if before == .readWrite || before == .held {
                    volume.access = .held
                }
            case .system?:
                break
            case .readWrite(let mountPoint)?:
                volume.access = .readWrite
                volume.mountPoint = mountPoint
            case .held?:
                volume.access = .held
            }
            return volume
        }
    }

    /// `true` while any volume can change without a disk event, so callers must
    /// re-query the backend on a timer.
    public static func needsLiveRefresh(_ volumes: [NTFSVolume]) -> Bool {
        volumes.contains { $0.access.needsLiveRefresh }
    }

    /// macOS's own mount of the partition in `table` (any type except NFS, which is
    /// the backend's share).
    public static func systemMount(of bsdName: String, in table: [MountTableEntry]) -> MountTableEntry? {
        table.first { $0.sourceBSDName == bsdName && !$0.fileSystemType.lowercased().hasPrefix("nfs") }
    }

    /// The last mount-table entry at `mountPoint`.
    public static func entry(at mountPoint: URL, in table: [MountTableEntry]) -> MountTableEntry? {
        let wanted = MountService.path(mountPoint)
        return table.last { MountService.normalised($0.mountPoint) == wanted }
    }

    /// Rules 1 and 2: the backend and the kernel both say writable.
    static func isWritable(_ instance: BackendMount, in table: [MountTableEntry]) -> Bool {
        guard !instance.isReadOnly, let mountPoint = instance.mountPoint,
              let entry = entry(at: mountPoint, in: table) else { return false }
        return !entry.isReadOnly
    }

    /// Rules 1–4.
    static func verifiedMountPoint(
        of instance: BackendMount,
        for volume: NTFSVolume,
        in backend: BackendSnapshot
    ) -> URL? {
        guard isWritable(instance, in: backend.mountTable), let mountPoint = instance.mountPoint else { return nil }
        guard volume.mountPoint == nil, systemMount(of: volume.bsdName, in: backend.mountTable) == nil else {
            return nil
        }
        guard let appeared = volume.appearanceTime?.timeIntervalSinceReferenceDate,
              let record = backend.records.first(where: { $0.bsdName == volume.bsdName }),
              record.appearanceTime == appeared,
              record.mountPoint == MountService.path(mountPoint) else { return nil }
        if let recorded = record.volumeUUID, let current = volume.volumeUUID, recorded != current {
            return nil
        }
        return mountPoint
    }
}
