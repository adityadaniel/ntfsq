import Foundation

/// The pure rule that turns a DiskArbitration description into an `NTFSVolume`.
///
/// ## Identification rule
///
/// A description is a **candidate partition** when all of these hold:
/// 1. It has a non-empty BSD name (`DAMediaBSDName`). Network and synthetic mounts,
///    such as the NFS mount a userspace driver exports, have none and are ignored.
/// 2. It is not a network volume (`DAVolumeNetwork` is not `true`).
/// 3. It is not a whole disk that carries a partition map (`DAMediaWhole` is `true`
///    and `DAMediaLeaf` is not `true`). A whole disk that *is* a leaf is a
///    partitionless volume, which macOS's `ntfs.fs` bundle probes too (its
///    `Partitionless` media type), so it is allowed.
///
/// A candidate is **positively NTFS** when `DAVolumeKind` is `ntfs` (the name of the
/// `ntfs.fs` bundle whose probe recognised the volume), or `DAVolumeType` names NTFS
/// (`Windows NT File System (NTFS)`, the bundle's `FSName`). Both come from probing the
/// file system itself, so they are present whether the volume is mounted or not.
///
/// The partition type (`DAMediaContent`) is deliberately **not** used: the GPT
/// "Microsoft Basic Data" GUID `EBD0A0A2-B9E5-4433-87C0-68B6B72699C7` and the MBR
/// type `0x07` are shared by NTFS, exFAT and FAT32.
///
/// ## Remembered identity
///
/// When a third-party driver takes the partition over, DiskArbitration may re-describe
/// it with no volume kind, a driver-specific kind, or no mount point. A BSD name that
/// was once positively NTFS therefore **stays NTFS** (see `NTFSVolumeTracker`) for as
/// long as it is still a candidate and its kind is either absent or not one of
/// `nativeNonNTFSKinds`, until DiskArbitration reports the disk gone. A native
/// non-NTFS kind such as `apfs` or `exfat` means the partition was reformatted, so the
/// memory is dropped.
///
/// ## Access
///
/// Only system facts are reported: a volume with a `DAVolumePath` is `.readOnly`
/// (macOS itself only mounts NTFS read-only), otherwise `.unmounted`. Never `.readWrite`.
public enum NTFSIdentification {
    /// `DAVolumeKind` values of file systems that macOS itself recognises and that are
    /// not NTFS. Seeing one of these on a remembered partition means it was reformatted.
    public static let nativeNonNTFSKinds: Set<String> = [
        "apfs", "hfs", "msdos", "exfat", "udf", "cd9660", "cddafs", "ufs",
    ]

    /// Maps a raw DiskArbitration description dictionary to an NTFS volume, or `nil`
    /// when it is not a positively identified NTFS partition. Pure; no memory.
    public static func volume(fromDescription dictionary: [String: Any]) -> NTFSVolume? {
        volume(from: DiskDescription(dictionary: dictionary))
    }

    /// Maps a parsed description to an NTFS volume, or `nil` when it is not a
    /// positively identified NTFS partition. Pure; no memory.
    public static func volume(from description: DiskDescription) -> NTFSVolume? {
        guard isCandidatePartition(description), isPositivelyNTFS(description) else {
            return nil
        }
        return makeVolume(from: description, remembered: nil)
    }

    /// Maps a description of a partition that was identified as NTFS earlier. Returns
    /// `nil` only when the description shows it is no longer an NTFS partition at all
    /// (not a candidate any more, or reformatted to a native non-NTFS file system).
    /// Label, UUID, size and media name missing from the new description are kept from
    /// `remembered`.
    public static func volume(
        from description: DiskDescription,
        remembered: NTFSVolume
    ) -> NTFSVolume? {
        guard isCandidatePartition(description), description.bsdName == remembered.bsdName else {
            return nil
        }
        if isPositivelyNTFS(description) {
            return makeVolume(from: description, remembered: remembered)
        }
        if let kind = normalizedKind(description), nativeNonNTFSKinds.contains(kind) {
            return nil
        }
        return makeVolume(from: description, remembered: remembered)
    }

    /// Rule steps 1–3 above.
    public static func isCandidatePartition(_ description: DiskDescription) -> Bool {
        guard let bsdName = description.bsdName, !bsdName.isEmpty else { return false }
        if description.isNetworkVolume == true { return false }
        if description.isWhole == true && description.isLeaf != true { return false }
        return true
    }

    /// The positive NTFS test above.
    public static func isPositivelyNTFS(_ description: DiskDescription) -> Bool {
        if normalizedKind(description) == "ntfs" { return true }
        if let type = description.volumeType?.lowercased() {
            return type == "windows nt file system (ntfs)" || type.hasSuffix("(ntfs)")
        }
        return false
    }

    // MARK: - Private

    private static func normalizedKind(_ description: DiskDescription) -> String? {
        guard let kind = description.volumeKind?.trimmingCharacters(in: .whitespaces),
              !kind.isEmpty
        else { return nil }
        return kind.lowercased()
    }

    private static func makeVolume(
        from description: DiskDescription,
        remembered: NTFSVolume?
    ) -> NTFSVolume {
        let bsdName = description.bsdName ?? remembered?.bsdName ?? ""
        let isRemovable = description.isRemovable == true || description.isEjectable == true
        let isExternal: Bool
        if let isInternal = description.isInternalDevice {
            isExternal = !isInternal
        } else {
            isExternal = isRemovable
        }
        let mountPoint = description.volumePath
        return NTFSVolume(
            bsdName: bsdName,
            volumeLabel: description.volumeName ?? remembered?.volumeLabel ?? "",
            volumeUUID: description.volumeUUID ?? remembered?.volumeUUID,
            sizeBytes: description.mediaSize ?? remembered?.sizeBytes,
            mediaName: mediaName(of: description) ?? remembered?.mediaName,
            isExternal: isExternal,
            isRemovable: isRemovable,
            mountPoint: mountPoint,
            access: mountPoint == nil ? .unmounted : .readOnly,
            appearanceTime: description.appearanceTime ?? remembered?.appearanceTime
        )
    }

    /// The device model (`Samsung T7`) when known, else the IOMedia name.
    private static func mediaName(of description: DiskDescription) -> String? {
        for candidate in [description.deviceModel, description.mediaName] {
            if let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
        }
        return nil
    }
}

/// The set of NTFS partitions currently known, with the remembered-identity rule from
/// `NTFSIdentification`. A plain value type with no I/O, driven by DiskArbitration
/// events (or by tests).
struct NTFSVolumeTracker: Sendable, Equatable {
    private(set) var volumesByBSDName: [String: NTFSVolume] = [:]

    /// A disk appeared or its description changed.
    mutating func update(with description: DiskDescription) {
        guard let bsdName = description.bsdName, !bsdName.isEmpty else { return }
        let volume: NTFSVolume?
        if let remembered = volumesByBSDName[bsdName] {
            volume = NTFSIdentification.volume(from: description, remembered: remembered)
        } else {
            volume = NTFSIdentification.volume(from: description)
        }
        volumesByBSDName[bsdName] = volume
    }

    /// A disk disappeared. Forgets it, including any remembered NTFS identity.
    mutating func remove(bsdName: String) {
        volumesByBSDName[bsdName] = nil
    }

    /// The snapshot: one volume per BSD name, sorted numerically by BSD name.
    var snapshot: [NTFSVolume] {
        volumesByBSDName.values.sorted {
            $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending
        }
    }
}
