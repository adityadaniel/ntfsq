import Foundation
import Testing
@testable import NTFSQCore

/// `DAAppearanceTime` is what tells one attachment of a disk from the next (F2).
@Suite("Appearance time")
struct AppearanceTimeTests {
    static var ntfs: [String: Any] {
        [
            DiskDescription.Key.mediaBSDName: "disk4s1",
            DiskDescription.Key.volumeKind: "ntfs",
            DiskDescription.Key.volumeName: "Backup",
        ]
    }

    @Test func parsedFromTheDescriptionAsAbsoluteTime() {
        var dictionary = Self.ntfs
        dictionary["DAAppearanceTime"] = NSNumber(value: 817_734_994.087882)
        let volume = NTFSIdentification.volume(fromDescription: dictionary)
        #expect(volume?.appearanceTime == Date(timeIntervalSinceReferenceDate: 817_734_994.087882))
    }

    @Test func missingOrInvalidIsNil() {
        #expect(NTFSIdentification.volume(fromDescription: Self.ntfs)?.appearanceTime == nil)
        var dictionary = Self.ntfs
        dictionary["DAAppearanceTime"] = "yesterday"
        #expect(NTFSIdentification.volume(fromDescription: dictionary)?.appearanceTime == nil)
    }

    @Test func keptWhenADriverTakeoverDropsIt() {
        var first = Self.ntfs
        first["DAAppearanceTime"] = NSNumber(value: 1000.5)
        var tracker = NTFSVolumeTracker()
        tracker.update(with: DiskDescription(dictionary: first))
        // Re-described with no volume keys at all (as during a takeover).
        tracker.update(with: DiskDescription(bsdName: "disk4s1"))
        #expect(tracker.snapshot.first?.appearanceTime == Date(timeIntervalSinceReferenceDate: 1000.5))
    }

    @Test func aNewAttachmentGetsTheNewTime() {
        var first = Self.ntfs
        first["DAAppearanceTime"] = NSNumber(value: 1000.5)
        var tracker = NTFSVolumeTracker()
        tracker.update(with: DiskDescription(dictionary: first))
        tracker.remove(bsdName: "disk4s1")
        var second = Self.ntfs
        second["DAAppearanceTime"] = NSNumber(value: 2000.25)
        tracker.update(with: DiskDescription(dictionary: second))
        #expect(tracker.snapshot.first?.appearanceTime == Date(timeIntervalSinceReferenceDate: 2000.25))
    }
}
