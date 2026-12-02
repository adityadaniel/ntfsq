import Foundation
import NTFSQCore

/// Scripted stand-in for the system that both fakes share, so a fake operation shows up
/// in the fake monitor the way a real one would show up in the real one: ejecting removes
/// the volume from the snapshots, enabling writing appears in `backendSnapshot()`.
///
/// Used only by SwiftUI previews (`PreviewScenario`); the app itself runs on the real
/// services.
actor FakeDiskWorld {
    /// How one kind of operation behaves.
    enum Behavior: Sendable {
        /// Succeeds after the delay.
        case succeed(after: Duration = .milliseconds(800))
        /// Throws the error after a short delay.
        case fail(MountError)
        /// Never finishes (until its task is cancelled). Shows the in-progress state.
        case hang
    }

    struct Script: Sendable {
        var backend: BackendStatus = .ready
        var enableWriting: Behavior = .succeed()
        var revertToReadOnly: Behavior = .succeed()
        var eject: Behavior = .succeed()
    }

    private var volumes: [NTFSVolume]
    private var readWriteMounts: [String: URL]
    private var heldBSDNames: Set<String>
    private let script: Script
    private var subscribers: [UUID: AsyncStream<[NTFSVolume]>.Continuation] = [:]

    /// - Parameters:
    ///   - volumes: what the monitor reports; use `.unmounted` or `.readOnly` only, with
    ///     an `appearanceTime`.
    ///   - readWriteBSDNames: volumes that start out mounted read-write by NTFSQ.
    ///   - heldBSDNames: volumes whose driver instance is still shutting down.
    init(
        volumes: [NTFSVolume],
        readWriteBSDNames: Set<String> = [],
        heldBSDNames: Set<String> = [],
        script: Script = Script()
    ) {
        self.script = script
        self.heldBSDNames = heldBSDNames
        var mounts: [String: URL] = [:]
        var monitored = volumes
        for index in monitored.indices
        where readWriteBSDNames.contains(monitored[index].bsdName) || heldBSDNames.contains(monitored[index].bsdName) {
            if readWriteBSDNames.contains(monitored[index].bsdName) {
                mounts[monitored[index].bsdName] = Self.mountPoint(for: monitored[index])
            }
            // macOS has no mount of a partition the driver holds.
            monitored[index].access = .unmounted
            monitored[index].mountPoint = nil
        }
        self.volumes = monitored
        readWriteMounts = mounts
    }

    // MARK: Monitor side

    func snapshot() -> [NTFSVolume] { volumes }

    func subscribe(_ id: UUID, _ continuation: AsyncStream<[NTFSVolume]>.Continuation) {
        subscribers[id] = continuation
        continuation.yield(volumes)
    }

    func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
    }

    // MARK: Mounting side

    func backendStatus() -> BackendStatus { script.backend }

    /// What the real service would report for this world.
    func backendSnapshot() -> BackendSnapshot {
        var instances: [BackendMount] = []
        var table: [MountTableEntry] = []
        var records: [MountRecord] = []
        for volume in volumes {
            if let mountPoint = readWriteMounts[volume.bsdName] {
                // Without the trailing slash, as the kernel and the real records have it.
                var path = mountPoint.path(percentEncoded: false)
                while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
                instances.append(BackendMount(bsdName: volume.bsdName, mountPoint: mountPoint, isReadOnly: false))
                table.append(MountTableEntry(source: "vm.local:/mnt", mountPoint: path,
                                             fileSystemType: "nfs", isReadOnly: false))
                if let appeared = volume.appearanceTime {
                    records.append(MountRecord(
                        bsdName: volume.bsdName,
                        appearanceTime: appeared.timeIntervalSinceReferenceDate,
                        volumeUUID: volume.volumeUUID,
                        mountPoint: path
                    ))
                }
            } else if heldBSDNames.contains(volume.bsdName) {
                instances.append(BackendMount(bsdName: volume.bsdName, mountPoint: nil, isReadOnly: true))
            }
        }
        return BackendSnapshot(instances: instances, mountTable: table, records: records)
    }

    func enableWriting(on volume: NTFSVolume) async throws(MountError) -> NTFSVolume {
        if let existing = readWriteMounts[volume.bsdName] {
            return Self.writable(volume, at: existing)
        }
        if case .missing(let missing) = script.backend {
            throw .backendNotInstalled(backendName: "anylinuxfs", missing: missing)
        }
        try await perform(script.enableWriting)
        guard let index = volumes.firstIndex(where: { $0.bsdName == volume.bsdName }) else {
            throw .deviceDisappeared(volumeName: volume.displayName)
        }
        let mountPoint = Self.mountPoint(for: volume)
        readWriteMounts[volume.bsdName] = mountPoint
        // The system sees the partition unmounted; the share is the driver's.
        volumes[index].access = .unmounted
        volumes[index].mountPoint = nil
        publish()
        return Self.writable(volumes[index], at: mountPoint)
    }

    func revertToReadOnly(_ volume: NTFSVolume) async throws(MountError) {
        guard readWriteMounts[volume.bsdName] != nil else { return }
        try await perform(script.revertToReadOnly)
        readWriteMounts[volume.bsdName] = nil
        if let index = volumes.firstIndex(where: { $0.bsdName == volume.bsdName }) {
            volumes[index].access = .readOnly
            volumes[index].mountPoint = Self.mountPoint(for: volume)
        }
        publish()
    }

    func eject(_ volume: NTFSVolume) async throws(MountError) {
        try await perform(script.eject)
        let disk = volume.wholeDiskBSDName
        for gone in volumes where gone.wholeDiskBSDName == disk {
            readWriteMounts[gone.bsdName] = nil
            heldBSDNames.remove(gone.bsdName)
        }
        volumes.removeAll { $0.wholeDiskBSDName == disk }
        publish()
    }

    // MARK: Helpers

    private func perform(_ behavior: Behavior) async throws(MountError) {
        switch behavior {
        case .succeed(let delay):
            try? await Task.sleep(for: delay)
        case .fail(let error):
            try? await Task.sleep(for: .milliseconds(300))
            throw error
        case .hang:
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
            }
            throw .cancelledByUser
        }
    }

    private func publish() {
        for continuation in subscribers.values {
            continuation.yield(volumes)
        }
    }

    private static func mountPoint(for volume: NTFSVolume) -> URL {
        URL(filePath: "/Volumes", directoryHint: .isDirectory)
            .appending(path: volume.displayName, directoryHint: .isDirectory)
    }

    private static func writable(_ volume: NTFSVolume, at mountPoint: URL) -> NTFSVolume {
        var volume = volume
        volume.access = .readWrite
        volume.mountPoint = mountPoint
        return volume
    }
}

/// `DiskMonitoring` backed by a `FakeDiskWorld`.
struct FakeDiskMonitor: DiskMonitoring {
    let world: FakeDiskWorld

    func currentVolumes() async -> [NTFSVolume] {
        await world.snapshot()
    }

    func volumeSnapshots() -> AsyncStream<[NTFSVolume]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [NTFSVolume].self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        let world = world
        continuation.onTermination = { _ in
            Task { await world.unsubscribe(id) }
        }
        Task { await world.subscribe(id, continuation) }
        return stream
    }
}

/// `VolumeMounting` backed by a `FakeDiskWorld`.
struct FakeVolumeMounting: VolumeMounting {
    let world: FakeDiskWorld

    func backendStatus() async -> BackendStatus {
        await world.backendStatus()
    }

    func enableWriting(on volume: NTFSVolume) async throws(MountError) -> NTFSVolume {
        try await world.enableWriting(on: volume)
    }

    func revertToReadOnly(_ volume: NTFSVolume) async throws(MountError) {
        try await world.revertToReadOnly(volume)
    }

    func eject(_ volume: NTFSVolume) async throws(MountError) {
        try await world.eject(volume)
    }

    func backendSnapshot() async -> BackendSnapshot {
        await world.backendSnapshot()
    }
}
