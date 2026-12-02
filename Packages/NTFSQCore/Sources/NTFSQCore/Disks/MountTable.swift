import Darwin
import Foundation

/// One row of the kernel mount table (what `mount(8)` prints), as a plain value.
public struct MountTableEntry: Sendable, Hashable {
    /// What is mounted: `/dev/disk4s1` for a local volume, `host:/path` for NFS.
    public var source: String
    /// Where it is mounted, for example `/Volumes/Backup`.
    public var mountPoint: String
    /// Kernel file system type name, for example `ntfs`, `nfs` or `apfs`.
    public var fileSystemType: String
    /// `true` when the mount carries `MNT_RDONLY`.
    public var isReadOnly: Bool

    public init(source: String, mountPoint: String, fileSystemType: String, isReadOnly: Bool) {
        self.source = source
        self.mountPoint = mountPoint
        self.fileSystemType = fileSystemType
        self.isReadOnly = isReadOnly
    }

    /// The BSD name of the mounted device (`disk4s1`), or `nil` when the source does not
    /// name a disk (network, FUSE, synthetic and `devfs` mounts).
    ///
    /// Accepts the shapes a local disk mount can take: `/dev/disk4s1` (kernel file
    /// systems), a bare `disk4s1`, and `<scheme>://disk4s1/<label>`, the form macOS's
    /// user-space file systems (`FSImplementation = UserFS`, type `lifs`) are believed
    /// to use. Only names of the form `disk<N>` or `disk<N>s<M>…` are returned.
    public var sourceBSDName: String? {
        var candidate = Substring(source)
        if candidate.hasPrefix("/dev/") {
            candidate = candidate.dropFirst("/dev/".count)
        } else if let schemeEnd = candidate.range(of: "://") {
            candidate = candidate[schemeEnd.upperBound...]
            if let slash = candidate.firstIndex(of: "/") {
                candidate = candidate[..<slash]
            }
        }
        if candidate.hasPrefix("r") && Self.isBSDDiskName(candidate.dropFirst()) {
            candidate = candidate.dropFirst()  // raw device node, /dev/rdisk4s1
        }
        return Self.isBSDDiskName(candidate) ? String(candidate) : nil
    }

    /// `disk<digits>` followed by zero or more `s<digits>` groups.
    private static func isBSDDiskName(_ name: Substring) -> Bool {
        guard name.hasPrefix("disk") else { return false }
        var rest = name.dropFirst(4)
        func takeDigits() -> Bool {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            rest = rest.dropFirst(digits.count)
            return !digits.isEmpty
        }
        guard takeDigits() else { return false }
        while let first = rest.first {
            guard first == "s" else { return false }
            rest = rest.dropFirst()
            guard takeDigits() else { return false }
        }
        return true
    }
}

/// Reads the live mount table. Behind a protocol so tests feed canned tables.
public protocol MountTableReading: Sendable {
    /// Every current mount. Empty if the table cannot be read.
    func entries() -> [MountTableEntry]
}

/// `MountTableReading` backed by `getfsstat(2)`. Read-only, never blocks on a dead
/// NFS server (`MNT_NOWAIT` returns cached statistics).
public struct SystemMountTable: MountTableReading {
    public init() {}

    public func entries() -> [MountTableEntry] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        // Leave headroom in case a mount appears between the two calls.
        let capacity = Int(count) + 8
        let buffer = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        let filled = getfsstat(buffer, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard filled > 0 else { return [] }
        return UnsafeBufferPointer(start: buffer, count: Int(filled)).map { stat in
            MountTableEntry(
                source: Self.string(from: stat.f_mntfromname),
                mountPoint: Self.string(from: stat.f_mntonname),
                fileSystemType: Self.string(from: stat.f_fstypename),
                isReadOnly: (stat.f_flags & UInt32(MNT_RDONLY)) != 0
            )
        }
    }

    /// Decodes a fixed-size, NUL-terminated C `char[]` field imported as a tuple.
    private static func string<T>(from tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
