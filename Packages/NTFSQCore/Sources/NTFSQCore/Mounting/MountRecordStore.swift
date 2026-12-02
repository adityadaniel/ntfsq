import Foundation

/// What NTFSQ remembers about one read-write mount it made: enough to tell whether a
/// backend instance listed for a BSD name later belongs to the disk attached now, or to
/// an earlier attachment (a disk pulled without ejecting, then the same or another disk
/// given the same BSD name).
///
/// anylinuxfs reports no start time, PID or log per device in `status`, and its sockets
/// and logs have random names, so the instance's age cannot be read without talking
/// to its private API. NTFSQ therefore keys on the disk side: the DiskArbitration
/// appearance time of the attachment that was mounted.
public struct MountRecord: Sendable, Hashable, Codable {
    /// BSD name of the partition, for example `disk4s1`.
    public var bsdName: String
    /// `NTFSVolume.appearanceTime` of the attachment that was mounted, as a
    /// `CFAbsoluteTime`.
    public var appearanceTime: Double
    /// The volume UUID at mount time, if known.
    public var volumeUUID: UUID?
    /// Where the backend mounted it, without a trailing slash.
    public var mountPoint: String

    public init(bsdName: String, appearanceTime: Double, volumeUUID: UUID?, mountPoint: String) {
        self.bsdName = bsdName
        self.appearanceTime = appearanceTime
        self.volumeUUID = volumeUUID
        self.mountPoint = mountPoint
    }
}

/// Keeps `MountRecord`s across launches and between the app and `ntfsq-cli`. Behind a
/// protocol so tests never write to the user's home.
public protocol MountRecordStoring: Sendable {
    /// Every record. Empty if none exist or the store cannot be read.
    func records() -> [MountRecord]
    /// Stores `record`, replacing any record for the same BSD name.
    func save(_ record: MountRecord)
    /// Forgets the record for `bsdName`, if any.
    func remove(bsdName: String)
}

/// `MountRecordStoring` backed by a small JSON file, by default
/// `~/Library/Application Support/NTFSQ/mounts.json`.
public struct FileMountRecordStore: MountRecordStoring {
    public let fileURL: URL

    public init(fileURL: URL = FileMountRecordStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public static var defaultFileURL: URL {
        URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
            .appending(path: "Library/Application Support/NTFSQ/mounts.json")
    }

    public func records() -> [MountRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let records = try? JSONDecoder().decode([MountRecord].self, from: data) else { return [] }
        return records
    }

    public func save(_ record: MountRecord) {
        write(records().filter { $0.bsdName != record.bsdName } + [record])
    }

    public func remove(bsdName: String) {
        let current = records()
        guard current.contains(where: { $0.bsdName == bsdName }) else { return }
        write(current.filter { $0.bsdName != bsdName })
    }

    private func write(_ records: [MountRecord]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// In-memory `MountRecordStoring`, for tests and previews.
public final class InMemoryMountRecordStore: MountRecordStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MountRecord]

    public init(_ records: [MountRecord] = []) {
        stored = records
    }

    public func records() -> [MountRecord] {
        lock.withLock { stored }
    }

    public func save(_ record: MountRecord) {
        lock.withLock { stored = stored.filter { $0.bsdName != record.bsdName } + [record] }
    }

    public func remove(bsdName: String) {
        lock.withLock { stored.removeAll { $0.bsdName == bsdName } }
    }
}
