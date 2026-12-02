import Foundation
import Testing
@testable import NTFSQCore

@Suite("VolumeAccessResolver")
struct VolumeAccessResolverTests {
    static let appeared = Date(timeIntervalSinceReferenceDate: 817_734_994.087882)
    static let uuid = UUID(uuidString: "6B1E4A52-0C7F-4D0E-9A31-6E1D2F3B4C5D")!
    static let share = URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory)

    /// The monitor's value while anylinuxfs holds the partition: no macOS mount.
    let monitored = NTFSVolume(bsdName: "disk4s1", volumeLabel: "Backup", volumeUUID: uuid,
                               access: .unmounted, appearanceTime: appeared)
    let other = NTFSVolume(bsdName: "disk5s1", volumeLabel: "Other",
                           mountPoint: URL(filePath: "/Volumes/Other"), access: .readOnly,
                           appearanceTime: appeared)

    let writable = BackendMount(bsdName: "disk4s1", mountPoint: share, isReadOnly: false)
    let nfs = MountTableEntry(source: "vm.local:/mnt/Backup", mountPoint: "/Volumes/Backup",
                              fileSystemType: "nfs", isReadOnly: false)
    let record = MountRecord(bsdName: "disk4s1", appearanceTime: appeared.timeIntervalSinceReferenceDate,
                             volumeUUID: uuid, mountPoint: "/Volumes/Backup")

    func snapshot(
        instances: [BackendMount]? = nil,
        table: [MountTableEntry]? = nil,
        records: [MountRecord]? = nil
    ) -> BackendSnapshot {
        BackendSnapshot(instances: instances ?? [writable], mountTable: table ?? [nfs], records: records ?? [record])
    }

    func access(_ volume: NTFSVolume, _ backend: BackendSnapshot, previous: [NTFSVolume] = []) -> VolumeAccess? {
        VolumeAccessResolver.resolve([volume], backend: backend, previous: previous).first?.access
    }

    @Test func verifiedMountIsReadWriteAtItsMountPoint() {
        let result = VolumeAccessResolver.resolve([monitored, other], backend: snapshot())
        #expect(result[0].access == .readWrite)
        #expect(result[0].mountPoint == Self.share)
        // A volume with no instance keeps exactly what the monitor said.
        #expect(result[1] == other)
        #expect(VolumeAccessResolver.needsLiveRefresh(result))
    }

    @Test func noInstanceKeepsMonitorValuesAndNeedsNoTimer() {
        let result = VolumeAccessResolver.resolve([monitored, other], backend: snapshot(instances: []))
        #expect(result == [monitored, other])
        #expect(!VolumeAccessResolver.needsLiveRefresh(result))
    }

    @Test func startingOrShuttingDownIsHeld() {
        let noMount = BackendMount(bsdName: "disk4s1", mountPoint: nil, isReadOnly: true)
        #expect(access(monitored, snapshot(instances: [noMount])) == .held)
    }

    @Test func readOnlyInstanceIsHeld() {
        let readOnly = BackendMount(bsdName: "disk4s1", mountPoint: Self.share, isReadOnly: true)
        #expect(access(monitored, snapshot(instances: [readOnly])) == .held)
    }

    @Test func missingOrReadOnlyKernelMountIsHeld() {
        #expect(access(monitored, snapshot(table: [])) == .held)
        var readOnlyNFS = nfs
        readOnlyNFS.isReadOnly = true
        #expect(access(monitored, snapshot(table: [readOnlyNFS])) == .held)
    }

    @Test func systemMountNextToAnInstanceProvesItStale() {
        // Mount table names the partition (the shape observed on macOS 27.2).
        let system = MountTableEntry(source: "/dev/disk4s1", mountPoint: "/Volumes/Backup 1",
                                     fileSystemType: "ntfs", isReadOnly: true)
        #expect(access(monitored, snapshot(table: [nfs, system])) == .held)
        // Or only the monitor knows (an unrecognised mount source).
        var mountedPerMonitor = monitored
        mountedPerMonitor.mountPoint = URL(filePath: "/Volumes/Backup 1")
        mountedPerMonitor.access = .readOnly
        #expect(access(mountedPerMonitor, snapshot()) == .held)
    }

    @Test func identityMustMatchThisAttachment() {
        // No record at all (mounted by hand, or by an older NTFSQ).
        #expect(access(monitored, snapshot(records: [])) == .held)
        // A record from an earlier attachment: the disk was pulled and plugged back in.
        var earlier = record
        earlier.appearanceTime -= 60
        #expect(access(monitored, snapshot(records: [earlier])) == .held)
        // Another volume with the same BSD name and attachment time cannot happen, but a
        // different UUID is refused too.
        var otherUUID = record
        otherUUID.volumeUUID = UUID()
        #expect(access(monitored, snapshot(records: [otherUUID])) == .held)
        // Recorded at a different mount point.
        var elsewhere = record
        elsewhere.mountPoint = "/Volumes/Backup 1"
        #expect(access(monitored, snapshot(records: [elsewhere])) == .held)
        // No appearance time on the volume: identity cannot be established.
        var anonymous = monitored
        anonymous.appearanceTime = nil
        #expect(access(anonymous, snapshot()) == .held)
    }

    @Test func unknownUUIDOnEitherSideIsNotAMismatch() {
        var noUUID = record
        noUUID.volumeUUID = nil
        #expect(access(monitored, snapshot(records: [noUUID])) == .readWrite)
        var monitoredWithoutUUID = monitored
        monitoredWithoutUUID.volumeUUID = nil
        #expect(access(monitoredWithoutUUID, snapshot()) == .readWrite)
    }

    @Test func recordSurvivesJSONRoundTripExactly() throws {
        let data = try JSONEncoder().encode([record])
        let decoded = try JSONDecoder().decode([MountRecord].self, from: data)
        #expect(access(monitored, snapshot(records: decoded)) == .readWrite)
    }

    @Test func unreadableBackendHoldsWhatWasWritableOrHeld() {
        var wasWritable = monitored
        wasWritable.access = .readWrite
        var wasHeld = other
        wasHeld.access = .held
        let result = VolumeAccessResolver.resolve(
            [monitored, other],
            backend: .unreadable,
            previous: [wasWritable, wasHeld]
        )
        #expect(result.map(\.access) == [.held, .held])
        #expect(VolumeAccessResolver.needsLiveRefresh(result))
        #expect(result.allSatisfy { !$0.access.allowsDismissingErrors })
    }

    @Test func unreadableBackendLeavesOrdinaryVolumesAlone() {
        // For example: anylinuxfs is not installed, so `status` never runs.
        let result = VolumeAccessResolver.resolve([monitored, other], backend: .unreadable, previous: [monitored, other])
        #expect(result == [monitored, other])
        #expect(VolumeAccessResolver.resolution(for: monitored, in: .unreadable) == nil)
    }

    @Test func heldClearsOnceTheBackendNoLongerListsIt() {
        var held = monitored
        held.access = .held
        let result = VolumeAccessResolver.resolve([monitored], backend: snapshot(instances: []), previous: [held])
        #expect(result.first?.access == .unmounted)
        #expect(result.first?.access.allowsDismissingErrors == true)
    }
}

@Suite("MountRecordStore")
struct MountRecordStoreTests {
    let record = MountRecord(bsdName: "disk4s1", appearanceTime: 817_734_994.087882, volumeUUID: nil,
                             mountPoint: "/Volumes/Backup")

    @Test func fileStoreRoundTripsAndReplacesPerBSDName() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "ntfsq-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileMountRecordStore(fileURL: directory.appending(path: "NTFSQ/mounts.json"))

        #expect(store.records().isEmpty)
        store.save(record)
        var newer = record
        newer.appearanceTime += 10
        store.save(newer)
        let sibling = MountRecord(bsdName: "disk4s2", appearanceTime: 1, volumeUUID: UUID(), mountPoint: "/Volumes/B")
        store.save(sibling)
        #expect(store.records() == [newer, sibling])
        // Another process (the CLI) sees the same file.
        #expect(FileMountRecordStore(fileURL: store.fileURL).records() == [newer, sibling])
        store.remove(bsdName: "disk4s1")
        #expect(store.records() == [sibling])
    }

    @Test func unreadableFileMeansNoRecords() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "ntfsq-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "mounts.json")
        try Data("not json".utf8).write(to: file)
        #expect(FileMountRecordStore(fileURL: file).records().isEmpty)
    }

    @Test func defaultLocationIsInApplicationSupport() {
        #expect(FileMountRecordStore.defaultFileURL.path(percentEncoded: false)
            .hasSuffix("/Library/Application Support/NTFSQ/mounts.json"))
    }
}
