import Foundation
import Testing
@testable import NTFSQCore

@Suite("Mount table")
struct MountTableTests {
    /// A canned table, as the integration step would fake it.
    private struct FakeMountTable: MountTableReading {
        var rows: [MountTableEntry]
        func entries() -> [MountTableEntry] { rows }
    }

    @Test(
        "sourceBSDName recognises disk sources",
        arguments: [
            ("/dev/disk4s1", "disk4s1"),
            ("/dev/rdisk4s1", "disk4s1"),
            ("/dev/disk5", "disk5"),
            ("disk4s1", "disk4s1"),
            ("ntfs://disk4s1/Backup", "disk4s1"),
            ("msdos://disk12s3/NO NAME", "disk12s3"),
            ("/dev/disk3s1s1", "disk3s1s1"),
        ]
    )
    func diskSources(source: String, expected: String) {
        let entry = MountTableEntry(source: source, mountPoint: "/Volumes/X", fileSystemType: "ntfs", isReadOnly: true)
        #expect(entry.sourceBSDName == expected)
    }

    @Test(
        "sourceBSDName is nil for non-disk sources",
        arguments: [
            "devfs", "map auto_home", "localhost:/Backup", "127.0.0.1:/mnt/disk4s1",
            "/dev/", "/dev/diskette", "/dev/disk", "/dev/disk4x1", "nfs://host/export", "",
        ]
    )
    func nonDiskSources(source: String) {
        let entry = MountTableEntry(source: source, mountPoint: "/Volumes/X", fileSystemType: "nfs", isReadOnly: false)
        #expect(entry.sourceBSDName == nil)
    }

    @Test("A fake table is usable through the protocol")
    func fake() {
        let table: any MountTableReading = FakeMountTable(rows: [
            MountTableEntry(source: "/dev/disk4s1", mountPoint: "/Volumes/Backup", fileSystemType: "ntfs", isReadOnly: true),
            MountTableEntry(source: "localhost:/Backup", mountPoint: "/Volumes/Backup 1", fileSystemType: "nfs", isReadOnly: false),
        ])
        let writable = table.entries().filter { !$0.isReadOnly }
        #expect(writable.map(\.fileSystemType) == ["nfs"])
        #expect(table.entries().compactMap(\.sourceBSDName) == ["disk4s1"])
    }

    @Test("The real table lists the root file system (read-only query)")
    func systemTableHasRoot() throws {
        let entries = SystemMountTable().entries()
        let root = try #require(entries.first { $0.mountPoint == "/" })
        #expect(!root.fileSystemType.isEmpty)
        #expect(!root.source.isEmpty)
    }
}
