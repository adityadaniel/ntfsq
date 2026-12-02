import Foundation
import Testing
@testable import NTFSQCore

@Suite("NTFSVolumeTracker")
struct NTFSVolumeTrackerTests {
    private func describe(_ dictionary: [String: Any]) -> DiskDescription {
        DiskFixtures.description(dictionary)
    }

    @Test("A partition keeps its identity through read-only, unmounted and driver-mounted states")
    func stateChangesKeepIdentity() throws {
        var tracker = NTFSVolumeTracker()
        tracker.update(with: describe(DiskFixtures.wholeDisk()))
        tracker.update(with: describe(DiskFixtures.partition(mountPath: "/Volumes/Backup")))
        #expect(tracker.snapshot.map(\.access) == [.readOnly])

        // NTFSQ unmounted the system's read-only mount.
        tracker.update(with: describe(DiskFixtures.partition(mountPath: nil)))
        #expect(tracker.snapshot.map(\.bsdName) == ["disk4s1"])
        #expect(tracker.snapshot.map(\.access) == [.unmounted])

        // A userspace driver took over: DiskArbitration lost the volume keys.
        tracker.update(with: describe(DiskFixtures.partition(
            kind: nil, type: nil, name: nil, uuid: nil, mountPath: nil
        )))
        let remembered = try #require(tracker.snapshot.first)
        #expect(tracker.snapshot.count == 1)
        #expect(remembered.bsdName == "disk4s1")
        #expect(remembered.volumeLabel == "Backup")
        #expect(remembered.volumeUUID == UUID(uuidString: DiskFixtures.ntfsUUIDString))

        // A driver-specific kind with a mount point is still the same volume.
        tracker.update(with: describe(DiskFixtures.partition(
            kind: "macfuse", type: nil, name: nil, mountPath: "/Volumes/Backup 1"
        )))
        #expect(tracker.snapshot.map(\.bsdName) == ["disk4s1"])
        #expect(tracker.snapshot.first?.mountPoint?.path == "/Volumes/Backup 1")
        #expect(tracker.snapshot.first?.access == .readOnly)

        // macOS mounts it read-only again.
        tracker.update(with: describe(DiskFixtures.partition(mountPath: "/Volumes/Backup")))
        #expect(tracker.snapshot.first?.access == .readOnly)
        #expect(tracker.snapshot.first?.volumeLabel == "Backup")
    }

    @Test("A partition never identified as NTFS is not adopted when its kind is missing")
    func noAdoptionWithoutIdentification() {
        var tracker = NTFSVolumeTracker()
        tracker.update(with: describe(DiskFixtures.partition(kind: nil, type: nil)))
        #expect(tracker.snapshot.isEmpty)
    }

    @Test("Disappearance removes the volume and forgets its identity")
    func disappearance() {
        var tracker = NTFSVolumeTracker()
        tracker.update(with: describe(DiskFixtures.partition()))
        tracker.update(with: describe(DiskFixtures.partition(bsdName: "disk4s2", name: "Data")))
        tracker.remove(bsdName: "disk4s1")
        #expect(tracker.snapshot.map(\.bsdName) == ["disk4s2"])

        // The BSD name is reused by a different, unprobed disk: not NTFS any more.
        tracker.update(with: describe(DiskFixtures.partition(kind: nil, type: nil)))
        #expect(tracker.snapshot.map(\.bsdName) == ["disk4s2"])
    }

    @Test("Reformatting to exFAT drops the volume")
    func reformat() {
        var tracker = NTFSVolumeTracker()
        tracker.update(with: describe(DiskFixtures.partition()))
        tracker.update(with: describe(DiskFixtures.partition(kind: "exfat", type: "ExFAT")))
        #expect(tracker.snapshot.isEmpty)
    }

    @Test("Snapshot is sorted numerically and has one entry per BSD name")
    func sorting() {
        var tracker = NTFSVolumeTracker()
        for name in ["disk10s1", "disk2s3", "disk2s10", "disk2s2"] {
            tracker.update(with: describe(DiskFixtures.partition(bsdName: name)))
        }
        tracker.update(with: describe(DiskFixtures.partition(bsdName: "disk2s2", name: "Renamed")))
        #expect(tracker.snapshot.map(\.bsdName) == ["disk2s2", "disk2s3", "disk2s10", "disk10s1"])
        #expect(tracker.snapshot.first?.volumeLabel == "Renamed")
    }

    @Test("Non-NTFS and whole-disk entries never enter the snapshot")
    func ignoresOthers() {
        var tracker = NTFSVolumeTracker()
        tracker.update(with: describe(DiskFixtures.wholeDisk()))
        tracker.update(with: describe(DiskFixtures.partition(bsdName: "disk6s1", kind: "apfs", type: "APFS")))
        tracker.update(with: describe(DiskFixtures.partition(bsdName: "disk7s1", kind: "msdos", type: "MS-DOS (FAT32)")))
        #expect(tracker.snapshot.isEmpty)
    }
}

@Suite("VolumeSnapshotHub")
struct VolumeSnapshotHubTests {
    private func described(_ dictionary: [String: Any]) -> DiskEvent {
        .described(DiskFixtures.description(dictionary))
    }

    @Test("Nothing is published during the initial replay; first element is the full snapshot")
    func initialReplay() async {
        let hub = VolumeSnapshotHub()
        let stream = hub.subscribe()
        hub.handle(described(DiskFixtures.wholeDisk()))
        hub.handle(described(DiskFixtures.partition()))
        hub.handle(described(DiskFixtures.partition(bsdName: "disk4s2", name: "Data")))
        #expect(hub.activityGeneration == 3)
        hub.markReady()
        hub.finish()

        var received: [[NTFSVolume]] = []
        for await snapshot in stream { received.append(snapshot) }
        #expect(received.map { $0.map(\.bsdName) } == [["disk4s1", "disk4s2"]])
    }

    @Test("Changes publish full snapshots without consecutive duplicates")
    func publishesChanges() async {
        let hub = VolumeSnapshotHub()
        hub.markReady()
        let stream = hub.subscribe()
        hub.handle(described(DiskFixtures.partition(mountPath: "/Volumes/Backup")))
        hub.handle(described(DiskFixtures.partition(mountPath: "/Volumes/Backup")))  // duplicate
        hub.handle(described(DiskFixtures.wholeDisk()))                               // no NTFS change
        hub.handle(described(DiskFixtures.partition(mountPath: nil)))                 // unmounted
        hub.handle(.disappeared(bsdName: "disk4s1"))
        hub.handle(.disappeared(bsdName: "disk4"))                                    // no change
        hub.finish()

        var received: [[NTFSVolume]] = []
        for await snapshot in stream { received.append(snapshot) }
        #expect(received.count == 4)
        #expect(received[0].isEmpty)
        #expect(received[1].first?.access == .readOnly)
        #expect(received[2].first?.access == .unmounted)
        #expect(received[3].isEmpty)
        for (previous, next) in zip(received, received.dropFirst()) {
            #expect(previous != next)
        }
    }

    @Test("A late subscriber first receives the current snapshot")
    func lateSubscriber() async {
        let hub = VolumeSnapshotHub()
        hub.markReady()
        hub.handle(described(DiskFixtures.partition()))
        let stream = hub.subscribe()
        hub.finish()
        var received: [[NTFSVolume]] = []
        for await snapshot in stream { received.append(snapshot) }
        #expect(received.map { $0.map(\.bsdName) } == [["disk4s1"]])
    }

    @Test("currentVolumes waits for readiness, then returns the snapshot")
    func currentWaits() async {
        let hub = VolumeSnapshotHub()
        hub.handle(described(DiskFixtures.partition()))
        async let pending = hub.current()
        // Give the waiter a chance to register before readiness.
        try? await Task.sleep(for: .milliseconds(20))
        hub.markReady()
        let volumes = await pending
        #expect(volumes.map(\.bsdName) == ["disk4s1"])
        #expect(await hub.current().map(\.bsdName) == ["disk4s1"])
    }

    @Test("Finishing releases waiters with [] and ends every stream")
    func finishing() async {
        let hub = VolumeSnapshotHub()
        let first = hub.subscribe()
        let second = hub.subscribe()
        async let pending = hub.current()
        try? await Task.sleep(for: .milliseconds(20))
        hub.finish()
        #expect(await pending.isEmpty)
        var count = 0
        for await _ in first { count += 1 }
        for await _ in second { count += 1 }
        #expect(count == 0)
        #expect(await hub.current().isEmpty)

        // Subscribing after the end yields a finished stream; events are ignored.
        hub.handle(described(DiskFixtures.partition()))
        var late = 0
        for await _ in hub.subscribe() { late += 1 }
        #expect(late == 0)
    }

    @Test("Cancelling one subscriber does not affect the others")
    func independentSubscribers() async {
        let hub = VolumeSnapshotHub()
        hub.markReady()
        let kept = hub.subscribe()
        let doomed = hub.subscribe()
        let cancelled = Task {
            for await _ in doomed {}
        }
        #expect(hub.subscriberCount == 2)
        cancelled.cancel()
        await cancelled.value
        #expect(hub.subscriberCount == 1)

        hub.handle(described(DiskFixtures.partition()))
        hub.finish()
        var received: [[NTFSVolume]] = []
        for await snapshot in kept { received.append(snapshot) }
        #expect(received.map(\.count) == [0, 1])
    }
}
