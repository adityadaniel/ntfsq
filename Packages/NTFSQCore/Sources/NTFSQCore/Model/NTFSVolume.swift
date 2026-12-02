import Foundation

/// One NTFS partition known to the system, as a plain value snapshot.
///
/// The BSD name (for example `disk4s1`) is the identity: two values with the same
/// `bsdName` describe the same partition at different moments. Equality and hashing
/// still compare every field, so a changed mount point or access state is a change.
public struct NTFSVolume: Sendable, Hashable, Codable, Identifiable {
    /// BSD name of the partition, for example `disk4s1`. Never includes `/dev/`.
    public var bsdName: String
    /// The NTFS volume label exactly as the system reports it. May be empty or
    /// whitespace. Use `displayName` for anything shown to the user.
    public var volumeLabel: String
    /// Volume UUID if the system reports one.
    public var volumeUUID: UUID?
    /// Size of the partition in bytes, or `nil` if unknown.
    public var sizeBytes: Int64?
    /// Name of the physical device or media, for example `Samsung T7`, if known.
    public var mediaName: String?
    /// `true` if the partition is on an external (not built-in) device.
    public var isExternal: Bool
    /// `true` if the media is removable or ejectable.
    public var isRemovable: Bool
    /// Where the volume is mounted right now, or `nil` when it is unmounted.
    public var mountPoint: URL?
    /// Current access state. See `VolumeAccess` for who sets which value.
    public var access: VolumeAccess
    /// When this attachment of the partition appeared (DiskArbitration's
    /// `DAAppearanceTime`). A disk that is unplugged and plugged back in, or another disk
    /// that reuses the BSD name, gets a new value, so this tells one attachment from the
    /// next. `nil` if the system did not report it.
    public var appearanceTime: Date?

    public init(
        bsdName: String,
        volumeLabel: String = "",
        volumeUUID: UUID? = nil,
        sizeBytes: Int64? = nil,
        mediaName: String? = nil,
        isExternal: Bool = false,
        isRemovable: Bool = false,
        mountPoint: URL? = nil,
        access: VolumeAccess = .unmounted,
        appearanceTime: Date? = nil
    ) {
        self.bsdName = bsdName
        self.volumeLabel = volumeLabel
        self.volumeUUID = volumeUUID
        self.sizeBytes = sizeBytes
        self.mediaName = mediaName
        self.isExternal = isExternal
        self.isRemovable = isRemovable
        self.mountPoint = mountPoint
        self.access = access
        self.appearanceTime = appearanceTime
    }

    /// Stable identity: the BSD name.
    public var id: String { bsdName }

    /// Block device path, for example `/dev/disk4s1`.
    public var devicePath: String { "/dev/" + bsdName }

    /// BSD name of the whole disk that holds this partition, for example `disk4` for
    /// `disk4s1`. Equals `bsdName` when the name has no `s<number>` slice suffix.
    public var wholeDiskBSDName: String {
        guard let sIndex = bsdName.lastIndex(of: "s") else { return bsdName }
        let prefix = bsdName[..<sIndex]
        let suffix = bsdName[bsdName.index(after: sIndex)...]
        let prefixIsDisk = prefix.hasPrefix("disk")
            && prefix.count > 4
            && prefix.dropFirst(4).allSatisfy(\.isASCIIDigitCharacter)
        let suffixIsSlice = !suffix.isEmpty && suffix.allSatisfy(\.isASCIIDigitCharacter)
        return prefixIsDisk && suffixIsSlice ? String(prefix) : bsdName
    }

    /// Name to show the user. The trimmed `volumeLabel` when it is not empty;
    /// otherwise `"<mediaName> (<bsdName>)"` when a non-empty media name is known;
    /// otherwise `"NTFS Volume (<bsdName>)"`.
    public var displayName: String {
        let label = volumeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { return label }
        let media = mediaName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !media.isEmpty { return "\(media) (\(bsdName))" }
        return "NTFS Volume (\(bsdName))"
    }
}

private extension Character {
    var isASCIIDigitCharacter: Bool {
        isASCII && isNumber
    }
}
