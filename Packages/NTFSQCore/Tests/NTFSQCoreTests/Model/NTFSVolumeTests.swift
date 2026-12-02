import Foundation
import Testing
@testable import NTFSQCore

@Suite("NTFSVolume")
struct NTFSVolumeTests {
    @Test func displayNameUsesTrimmedLabel() {
        let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: "  Backup \n", mediaName: "Samsung T7")
        #expect(volume.displayName == "Backup")
    }

    @Test(arguments: ["", "   ", "\n\t "])
    func displayNameFallsBackToMediaName(label: String) {
        let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: label, mediaName: " Samsung T7 ")
        #expect(volume.displayName == "Samsung T7 (disk4s1)")
    }

    @Test(arguments: [nil, "", "  "] as [String?])
    func displayNameFallsBackToGenericName(mediaName: String?) {
        let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: " ", mediaName: mediaName)
        #expect(volume.displayName == "NTFS Volume (disk4s1)")
    }

    @Test func identityAndDevicePath() {
        let volume = NTFSVolume(bsdName: "disk12s3")
        #expect(volume.id == "disk12s3")
        #expect(volume.devicePath == "/dev/disk12s3")
    }

    @Test(arguments: [
        ("disk4s1", "disk4"),
        ("disk12s10", "disk12"),
        ("disk4", "disk4"),
        ("disks1", "disks1"),
        ("disk4s", "disk4s"),
        ("disk4sX", "disk4sX"),
    ])
    func wholeDiskBSDName(bsdName: String, expected: String) {
        #expect(NTFSVolume(bsdName: bsdName).wholeDiskBSDName == expected)
    }

    @Test func defaultsAreUnmountedAndInternal() {
        let volume = NTFSVolume(bsdName: "disk4s1")
        #expect(volume.access == .unmounted)
        #expect(volume.mountPoint == nil)
        #expect(volume.isExternal == false)
        #expect(volume.isRemovable == false)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        let volume = NTFSVolume(
            bsdName: "disk4s1",
            volumeLabel: "Backup",
            volumeUUID: UUID(uuidString: "6F1D8A4E-2B7C-4C55-9E2A-1B2C3D4E5F60"),
            sizeBytes: 1_000_204_886_016,
            mediaName: "Samsung T7",
            isExternal: true,
            isRemovable: true,
            mountPoint: URL(filePath: "/Volumes/My Backup", directoryHint: .isDirectory),
            access: .readOnly
        )
        let data = try JSONEncoder().encode(volume)
        let decoded = try JSONDecoder().decode(NTFSVolume.self, from: data)
        #expect(decoded == volume)
        #expect(decoded.mountPoint?.path(percentEncoded: false) == "/Volumes/My Backup/")
    }

    @Test func codableRoundTripWithNilOptionals() throws {
        let volume = NTFSVolume(bsdName: "disk5s2")
        let decoded = try JSONDecoder().decode(NTFSVolume.self, from: JSONEncoder().encode(volume))
        #expect(decoded == volume)
    }

    @Test func hashingDistinguishesStateChangesButKeepsIdentity() {
        let unmounted = NTFSVolume(bsdName: "disk4s1", volumeLabel: "Backup")
        var mounted = unmounted
        mounted.access = .readOnly
        mounted.mountPoint = URL(filePath: "/Volumes/Backup")
        #expect(unmounted != mounted)
        #expect(unmounted.id == mounted.id)
        #expect(Set([unmounted, mounted, unmounted]).count == 2)
    }
}

@Suite("VolumeAccess")
struct VolumeAccessTests {
    @Test func flags() {
        #expect(VolumeAccess.unmounted.isMounted == false)
        #expect(VolumeAccess.readOnly.isMounted)
        #expect(VolumeAccess.readWrite.isMounted)
        #expect(VolumeAccess.readOnly.isWritable == false)
        #expect(VolumeAccess.readWrite.isWritable)
    }

    @Test func heldFailsClosed() {
        // Never writable, never offered as a mount to open, always refreshed, and its
        // "do not unplug" errors stay on screen.
        #expect(!VolumeAccess.held.isWritable)
        #expect(!VolumeAccess.held.isMounted)
        #expect(VolumeAccess.held.needsLiveRefresh)
        #expect(!VolumeAccess.held.allowsDismissingErrors)
        #expect(VolumeAccess.readWrite.needsLiveRefresh)
        #expect(!VolumeAccess.readOnly.needsLiveRefresh && !VolumeAccess.unmounted.needsLiveRefresh)
        #expect(VolumeAccess.allCases.filter { !$0.allowsDismissingErrors } == [.held])
    }

    @Test func encodesAsStableRawValue() throws {
        let data = try JSONEncoder().encode([VolumeAccess.readWrite])
        #expect(String(decoding: data, as: UTF8.self) == #"["readWrite"]"#)
    }
}
