import DiskArbitration
import Foundation
import Testing
@testable import NTFSQCore

@Suite("DiskDescription parsing")
struct DiskDescriptionParsingTests {
    @Test("Keys are DiskArbitration's own constants")
    func keyNames() {
        #expect(DiskDescription.Key.volumeKind == "DAVolumeKind")
        #expect(DiskDescription.Key.volumeType == "DAVolumeType")
        #expect(DiskDescription.Key.volumeName == "DAVolumeName")
        #expect(DiskDescription.Key.volumeUUID == "DAVolumeUUID")
        #expect(DiskDescription.Key.volumePath == "DAVolumePath")
        #expect(DiskDescription.Key.volumeNetwork == "DAVolumeNetwork")
        #expect(DiskDescription.Key.mediaBSDName == "DAMediaBSDName")
        #expect(DiskDescription.Key.mediaWhole == "DAMediaWhole")
        #expect(DiskDescription.Key.mediaLeaf == "DAMediaLeaf")
        #expect(DiskDescription.Key.mediaContent == "DAMediaContent")
        #expect(DiskDescription.Key.mediaSize == "DAMediaSize")
        #expect(DiskDescription.Key.deviceInternal == "DADeviceInternal")
        #expect(DiskDescription.Key.deviceModel == "DADeviceModel")
    }

    @Test("CF value types decode: CFUUID, NSURL, NSNumber")
    func cfValueTypes() {
        let parsed = DiskFixtures.description(DiskFixtures.partition(mountPath: "/Volumes/Backup"))
        #expect(parsed.bsdName == "disk4s1")
        #expect(parsed.volumeUUID == UUID(uuidString: DiskFixtures.ntfsUUIDString))
        #expect(parsed.volumePath?.path == "/Volumes/Backup")
        #expect(parsed.mediaSize == 500_107_862_016)
        #expect(parsed.isWhole == false)
        #expect(parsed.isLeaf == true)
        #expect(parsed.isInternalDevice == false)
        #expect(parsed.volumeKind == "ntfs")
    }

    @Test("Values of unexpected types are treated as absent")
    func wrongTypes() {
        let parsed = DiskDescription(dictionary: [
            DiskDescription.Key.mediaBSDName: NSNumber(value: 4),
            DiskDescription.Key.volumeUUID: "not-a-uuid",
            DiskDescription.Key.volumePath: NSNumber(value: 1),
            DiskDescription.Key.mediaWhole: "yes",
        ])
        #expect(parsed.bsdName == nil)
        #expect(parsed.volumeUUID == nil)
        #expect(parsed.volumePath == nil)
        #expect(parsed.isWhole == nil)
    }
}

@Suite("NTFS identification")
struct NTFSIdentificationTests {
    @Test("Read-only NTFS mounted by macOS")
    func readOnlyNTFS() throws {
        let volume = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(mountPath: "/Volumes/Backup")
        ))
        #expect(volume.bsdName == "disk4s1")
        #expect(volume.volumeLabel == "Backup")
        #expect(volume.volumeUUID == UUID(uuidString: DiskFixtures.ntfsUUIDString))
        #expect(volume.sizeBytes == 500_107_862_016)
        #expect(volume.mediaName == "Samsung T7")
        #expect(volume.isExternal)
        #expect(volume.isRemovable)
        #expect(volume.mountPoint?.path == "/Volumes/Backup")
        #expect(volume.access == .readOnly)
    }

    @Test("Unmounted NTFS stays in the list as unmounted")
    func unmountedNTFS() throws {
        let volume = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(mountPath: nil)
        ))
        #expect(volume.mountPoint == nil)
        #expect(volume.access == .unmounted)
    }

    @Test("Identified by DAVolumeType when DAVolumeKind is missing")
    func volumeTypeOnly() {
        let volume = NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(kind: nil)
        )
        #expect(volume != nil)
    }

    @Test("MBR Windows_NTFS partition is identified by kind, not content")
    func mbrPartition() {
        #expect(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(content: "Windows_NTFS")
        ) != nil)
    }

    @Test(
        "Non-NTFS volumes are ignored, even with the shared Microsoft Basic Data type",
        arguments: [
            ("exfat", "ExFAT", DiskFixtures.microsoftBasicDataGUID),
            ("msdos", "MS-DOS (FAT32)", DiskFixtures.microsoftBasicDataGUID),
            ("msdos", "MS-DOS (FAT32)", "DOS_FAT_32"),
            ("apfs", "APFS", DiskFixtures.apfsGUID),
            ("hfs", "Mac OS Extended (Journaled)", "Apple_HFS"),
        ]
    )
    func nonNTFSIgnored(kind: String, type: String, content: String) {
        #expect(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(
                kind: kind, type: type, mountPath: "/Volumes/X", content: content
            )
        ) == nil)
    }

    @Test("Partition type alone is not enough (unprobed Microsoft Basic Data)")
    func contentAloneNotEnough() {
        #expect(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(kind: nil, type: nil, name: nil, uuid: nil)
        ) == nil)
    }

    @Test("Empty label keeps an empty volumeLabel and displayName falls back")
    func emptyLabel() throws {
        let noName = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(name: nil)
        ))
        #expect(noName.volumeLabel == "")
        #expect(noName.displayName == "Samsung T7 (disk4s1)")

        let blank = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(name: "   ", model: nil, mediaName: nil)
        ))
        #expect(blank.volumeLabel == "   ")
        #expect(blank.displayName == "NTFS Volume (disk4s1)")

        let mediaOnly = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(name: "", model: "  ", mediaName: "Basic data partition")
        ))
        #expect(mediaOnly.displayName == "Basic data partition (disk4s1)")
    }

    @Test("Whole-disk entry of a partitioned disk is ignored")
    func wholeDiskIgnored() {
        #expect(NTFSIdentification.volume(fromDescription: DiskFixtures.wholeDisk()) == nil)
        // Even if it somehow carried an NTFS kind.
        #expect(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(bsdName: "disk4", whole: true, leaf: false)
        ) == nil)
    }

    @Test("Partitionless NTFS (whole disk that is a leaf) is reported")
    func partitionlessNTFS() throws {
        let volume = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(bsdName: "disk5", whole: true, leaf: true)
        ))
        #expect(volume.bsdName == "disk5")
        #expect(volume.wholeDiskBSDName == "disk5")
    }

    @Test("Network volumes and entries without a BSD name are ignored")
    func networkIgnored() {
        #expect(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(network: true)
        ) == nil)
        var noBSD = DiskFixtures.partition()
        noBSD[DiskDescription.Key.mediaBSDName] = nil
        #expect(NTFSIdentification.volume(fromDescription: noBSD) == nil)
    }

    @Test("Internal device is not external; missing internal key falls back to removability")
    func externalFlag() throws {
        let internalVolume = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(internal: true, removable: false, ejectable: false)
        ))
        #expect(!internalVolume.isExternal)
        #expect(!internalVolume.isRemovable)

        var noInternalKey = DiskFixtures.partition(ejectable: true)
        noInternalKey[DiskDescription.Key.deviceInternal] = nil
        let fallback = try #require(NTFSIdentification.volume(fromDescription: noInternalKey))
        #expect(fallback.isExternal)
    }

    @Test("Monitor never reports readWrite")
    func neverReadWrite() throws {
        let volume = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(mountPath: "/Volumes/Backup")
        ))
        #expect(volume.access != .readWrite)
    }

    @Test("Remembered NTFS survives a missing or driver-specific kind")
    func rememberedIdentity() throws {
        let original = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition(mountPath: "/Volumes/Backup")
        ))
        for kind in [nil, "macfuse", "lifs", "nfs"] as [String?] {
            let later = DiskFixtures.description(DiskFixtures.partition(
                kind: kind, type: nil, name: nil, uuid: nil, mountPath: nil
            ))
            let volume = try #require(NTFSIdentification.volume(from: later, remembered: original))
            #expect(volume.bsdName == "disk4s1")
            #expect(volume.volumeLabel == "Backup")
            #expect(volume.volumeUUID == original.volumeUUID)
            #expect(volume.access == .unmounted)
        }
    }

    @Test("Remembered NTFS is dropped when reformatted to a native file system")
    func reformatted() throws {
        let original = try #require(NTFSIdentification.volume(
            fromDescription: DiskFixtures.partition()
        ))
        let reformatted = DiskFixtures.description(DiskFixtures.partition(kind: "exfat", type: "ExFAT"))
        #expect(NTFSIdentification.volume(from: reformatted, remembered: original) == nil)
    }
}
