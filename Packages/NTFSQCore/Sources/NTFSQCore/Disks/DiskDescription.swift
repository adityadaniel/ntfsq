import DiskArbitration
import Foundation

/// The DiskArbitration description of one disk, parsed into a plain `Sendable` value.
///
/// `DADiskCopyDescription` returns a `CFDictionary` whose values are CF types
/// (`CFString`, `CFBoolean`, `CFNumber`, `CFURL`, `CFUUID`). This type reads only the
/// keys NTFSQ needs and drops everything else, so the rest of the disk code never
/// handles CF values or non-`Sendable` dictionaries. Every field is optional because
/// DiskArbitration omits keys it does not know (an unprobed partition has no volume
/// keys at all, an unmounted volume has no `DAVolumePath`).
public struct DiskDescription: Sendable, Hashable {
    /// `DAMediaBSDName`, for example `disk4s1`.
    public var bsdName: String?
    /// `DAMediaWhole`: the entry is a whole disk, not a slice of one.
    public var isWhole: Bool?
    /// `DAMediaLeaf`: the media has no children (no partition map on it).
    public var isLeaf: Bool?
    /// `DAMediaContent`: partition type (GPT GUID string or MBR name such as `Windows_NTFS`).
    public var mediaContent: String?
    /// `DAMediaName`: IOMedia name, for a partition usually its GPT partition name.
    public var mediaName: String?
    /// `DAMediaSize` in bytes.
    public var mediaSize: Int64?
    /// `DAMediaRemovable`.
    public var isRemovable: Bool?
    /// `DAMediaEjectable`.
    public var isEjectable: Bool?
    /// `DAVolumeKind`: the file system bundle that probed the volume, for example
    /// `ntfs`, `exfat`, `msdos`, `apfs`. Absent when nothing recognised the volume.
    public var volumeKind: String?
    /// `DAVolumeType`: the human-readable personality name, for example
    /// `Windows NT File System (NTFS)`.
    public var volumeType: String?
    /// `DAVolumeName`: the volume label.
    public var volumeName: String?
    /// `DAVolumeUUID`.
    public var volumeUUID: UUID?
    /// `DAVolumePath`: where DiskArbitration has the volume mounted.
    public var volumePath: URL?
    /// `DAVolumeNetwork`: a network file system (NFS, SMB, ...), not a local disk.
    public var isNetworkVolume: Bool?
    /// `DADeviceInternal`: the device is built into the Mac.
    public var isInternalDevice: Bool?
    /// `DADeviceModel`, for example `Samsung T7`.
    public var deviceModel: String?
    /// `DAAppearanceTime`: when DiskArbitration first saw this attachment of the media
    /// (a `CFAbsoluteTime`). New for every attachment.
    public var appearanceTime: Date?

    public init(
        bsdName: String? = nil,
        isWhole: Bool? = nil,
        isLeaf: Bool? = nil,
        mediaContent: String? = nil,
        mediaName: String? = nil,
        mediaSize: Int64? = nil,
        isRemovable: Bool? = nil,
        isEjectable: Bool? = nil,
        volumeKind: String? = nil,
        volumeType: String? = nil,
        volumeName: String? = nil,
        volumeUUID: UUID? = nil,
        volumePath: URL? = nil,
        isNetworkVolume: Bool? = nil,
        isInternalDevice: Bool? = nil,
        deviceModel: String? = nil,
        appearanceTime: Date? = nil
    ) {
        self.bsdName = bsdName
        self.isWhole = isWhole
        self.isLeaf = isLeaf
        self.mediaContent = mediaContent
        self.mediaName = mediaName
        self.mediaSize = mediaSize
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.volumeKind = volumeKind
        self.volumeType = volumeType
        self.volumeName = volumeName
        self.volumeUUID = volumeUUID
        self.volumePath = volumePath
        self.isNetworkVolume = isNetworkVolume
        self.isInternalDevice = isInternalDevice
        self.deviceModel = deviceModel
        self.appearanceTime = appearanceTime
    }

    /// Parses a DiskArbitration description dictionary (`DADiskCopyDescription` bridged
    /// to `[String: Any]`). Accepts the CF types DiskArbitration delivers and their
    /// Foundation equivalents; a value of an unexpected type is treated as absent.
    public init(dictionary: [String: Any]) {
        self.init(
            bsdName: Self.string(dictionary[Key.mediaBSDName]),
            isWhole: Self.bool(dictionary[Key.mediaWhole]),
            isLeaf: Self.bool(dictionary[Key.mediaLeaf]),
            mediaContent: Self.string(dictionary[Key.mediaContent]),
            mediaName: Self.string(dictionary[Key.mediaName]),
            mediaSize: Self.int64(dictionary[Key.mediaSize]),
            isRemovable: Self.bool(dictionary[Key.mediaRemovable]),
            isEjectable: Self.bool(dictionary[Key.mediaEjectable]),
            volumeKind: Self.string(dictionary[Key.volumeKind]),
            volumeType: Self.string(dictionary[Key.volumeType]),
            volumeName: Self.string(dictionary[Key.volumeName]),
            volumeUUID: Self.uuid(dictionary[Key.volumeUUID]),
            volumePath: Self.url(dictionary[Key.volumePath]),
            isNetworkVolume: Self.bool(dictionary[Key.volumeNetwork]),
            isInternalDevice: Self.bool(dictionary[Key.deviceInternal]),
            deviceModel: Self.string(dictionary[Key.deviceModel]),
            appearanceTime: Self.absoluteTime(dictionary[Key.appearanceTime])
        )
    }

    /// The DiskArbitration description keys this type reads, taken from the
    /// framework's own `kDADiskDescription…Key` constants.
    public enum Key {
        public static let mediaBSDName = kDADiskDescriptionMediaBSDNameKey as String
        public static let mediaWhole = kDADiskDescriptionMediaWholeKey as String
        public static let mediaLeaf = kDADiskDescriptionMediaLeafKey as String
        public static let mediaContent = kDADiskDescriptionMediaContentKey as String
        public static let mediaName = kDADiskDescriptionMediaNameKey as String
        public static let mediaSize = kDADiskDescriptionMediaSizeKey as String
        public static let mediaRemovable = kDADiskDescriptionMediaRemovableKey as String
        public static let mediaEjectable = kDADiskDescriptionMediaEjectableKey as String
        public static let volumeKind = kDADiskDescriptionVolumeKindKey as String
        public static let volumeType = kDADiskDescriptionVolumeTypeKey as String
        public static let volumeName = kDADiskDescriptionVolumeNameKey as String
        public static let volumeUUID = kDADiskDescriptionVolumeUUIDKey as String
        public static let volumePath = kDADiskDescriptionVolumePathKey as String
        public static let volumeNetwork = kDADiskDescriptionVolumeNetworkKey as String
        public static let deviceInternal = kDADiskDescriptionDeviceInternalKey as String
        public static let deviceModel = kDADiskDescriptionDeviceModelKey as String
        /// The public SDK has no `kDADiskDescription…Key` constant for this one (the
        /// macOS 27.2 SDK rejects `kDADiskDescriptionAppearanceTimeKey`), but every
        /// description dictionary carries it under this name.
        public static let appearanceTime = "DAAppearanceTime"
    }

    // MARK: - Defensive value decoding

    private static func string(_ value: Any?) -> String? {
        value as? String
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let integer = value as? Int64 { return integer }
        if let integer = value as? Int { return Int64(integer) }
        return nil
    }

    /// `DAAppearanceTime` is a `CFNumber` holding a `CFAbsoluteTime` (seconds since
    /// 2001-01-01).
    private static func absoluteTime(_ value: Any?) -> Date? {
        if let date = value as? Date { return date }
        guard let number = value as? NSNumber else { return nil }
        let seconds = number.doubleValue
        guard seconds.isFinite, seconds > 0 else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    private static func url(_ value: Any?) -> URL? {
        if let url = value as? URL { return url }
        if let path = value as? String, path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    /// DiskArbitration delivers `DAVolumeUUID` as a `CFUUID`, which does not bridge to
    /// Foundation's `UUID`. Accept `CFUUID`, `UUID`/`NSUUID` and UUID strings.
    private static func uuid(_ value: Any?) -> UUID? {
        guard let value else { return nil }
        if let uuid = value as? UUID { return uuid }
        if let text = value as? String { return UUID(uuidString: text) }
        let object = value as AnyObject
        guard CFGetTypeID(object) == CFUUIDGetTypeID() else { return nil }
        let cfUUID = unsafeDowncast(object, to: CFUUID.self)
        guard let text = CFUUIDCreateString(nil, cfUUID) else { return nil }
        return UUID(uuidString: text as String)
    }
}
