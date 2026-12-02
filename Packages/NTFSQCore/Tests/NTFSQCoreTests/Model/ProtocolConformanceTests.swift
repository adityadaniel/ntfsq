import Foundation
import Testing
@testable import NTFSQCore

// Proves that every shared protocol can be implemented under Swift 6 strict
// concurrency by both an actor and a plain struct, including the typed throws.
// The fakes are `private` so they never clash with fakes other areas add to this target.

private struct StructDiskMonitor: DiskMonitoring {
    let volumes: [NTFSVolume]

    func currentVolumes() async -> [NTFSVolume] { volumes }

    func volumeSnapshots() -> AsyncStream<[NTFSVolume]> {
        AsyncStream { continuation in
            continuation.yield(volumes)
            continuation.finish()
        }
    }
}

private actor ActorDiskMonitor: DiskMonitoring {
    private var volumes: [NTFSVolume] = []

    func currentVolumes() async -> [NTFSVolume] { volumes }

    nonisolated func volumeSnapshots() -> AsyncStream<[NTFSVolume]> {
        AsyncStream { continuation in
            continuation.yield([])
            continuation.finish()
        }
    }
}

private struct StructBackend: MountBackend {
    let id = "fake"
    let displayName = "Fake Driver"
    let installed: Bool

    func status() async -> BackendStatus {
        installed ? .ready : .missing([MissingComponent(name: "fake", fix: "Install fake.")])
    }

    func mountCommand(for volume: NTFSVolume) throws(MountError) -> PrivilegedCommand {
        guard installed else {
            throw .backendNotInstalled(backendName: displayName, missing: [])
        }
        return PrivilegedCommand(
            executablePath: "/usr/local/bin/fake-mount",
            arguments: [volume.devicePath]
        )
    }

    func readOnlyMountError(for result: CommandResult, volume: NTFSVolume) -> MountError {
        .volumeHibernated(volumeName: volume.displayName)
    }

    var activeMountsCommand: PrivilegedCommand {
        PrivilegedCommand(executablePath: "/usr/local/bin/fake-mount", arguments: ["status"])
    }

    func activeMounts(from result: CommandResult) -> [BackendMount]? {
        result.succeeded ? [] : nil
    }

    func stopCommand(for volume: NTFSVolume) -> PrivilegedCommand {
        PrivilegedCommand(executablePath: "/usr/local/bin/fake-mount", arguments: ["stop", volume.devicePath])
    }

    /// Arbitrary exit code for this fake only; not any real driver's code.
    static let fakeHibernatedExitCode: Int32 = 201

    func mountError(for result: CommandResult, volume: NTFSVolume) -> MountError {
        result.exitCode == Self.fakeHibernatedExitCode
            ? .volumeHibernated(volumeName: volume.displayName)
            : .commandFailed(exitCode: result.exitCode, stderr: result.standardError)
    }
}

private actor RecordingRunner: PrivilegedCommandRunning {
    private(set) var commands: [PrivilegedCommand] = []
    let cancel: Bool

    init(cancel: Bool) { self.cancel = cancel }

    func run(_ command: PrivilegedCommand) async throws(MountError) -> CommandResult {
        if cancel { throw .cancelledByUser }
        commands.append(command)
        return CommandResult(exitCode: 0)
    }
}

private actor FakeMountService: VolumeMounting {
    let backend: any MountBackend
    let runner: any PrivilegedCommandRunning
    private var mounts: [String: URL] = [:]
    private var records: [MountRecord] = []

    init(backend: any MountBackend, runner: any PrivilegedCommandRunning) {
        self.backend = backend
        self.runner = runner
    }

    func backendStatus() async -> BackendStatus { await backend.status() }

    func enableWriting(on volume: NTFSVolume) async throws(MountError) -> NTFSVolume {
        if let existing = mounts[volume.bsdName] {
            var updated = volume
            updated.access = .readWrite
            updated.mountPoint = existing
            return updated
        }
        let status = await backend.status()
        guard status.isReady else {
            throw .backendNotInstalled(backendName: backend.displayName, missing: status.missingComponents)
        }
        let mountPoint = URL(filePath: "/Volumes/\(volume.displayName)", directoryHint: .isDirectory)
        let command = try backend.mountCommand(for: volume)
        let result = try await runner.run(command)
        guard result.succeeded else { throw backend.mountError(for: result, volume: volume) }
        mounts[volume.bsdName] = mountPoint
        records.append(MountRecord(
            bsdName: volume.bsdName,
            appearanceTime: volume.appearanceTime?.timeIntervalSinceReferenceDate ?? 0,
            volumeUUID: volume.volumeUUID,
            mountPoint: MountService.path(mountPoint)
        ))
        var updated = volume
        updated.access = .readWrite
        updated.mountPoint = mountPoint
        return updated
    }

    func revertToReadOnly(_ volume: NTFSVolume) async throws(MountError) {
        mounts[volume.bsdName] = nil
        records.removeAll { $0.bsdName == volume.bsdName }
    }

    func eject(_ volume: NTFSVolume) async throws(MountError) {
        mounts[volume.bsdName] = nil
        records.removeAll { $0.bsdName == volume.bsdName }
    }

    func backendSnapshot() async -> BackendSnapshot {
        BackendSnapshot(
            instances: mounts.map { BackendMount(bsdName: $0.key, mountPoint: $0.value, isReadOnly: false) },
            mountTable: mounts.values.map {
                MountTableEntry(source: "vm:/mnt", mountPoint: MountService.path($0), fileSystemType: "nfs", isReadOnly: false)
            },
            records: records
        )
    }
}

@Suite("Protocol contracts are implementable")
struct ProtocolConformanceTests {
    let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: "Backup", access: .readOnly,
                            appearanceTime: Date(timeIntervalSinceReferenceDate: 800_000_000))

    /// `volume` as the monitor reports it while the backend holds it.
    var heldByBackend: NTFSVolume {
        var monitored = volume
        monitored.access = .unmounted
        monitored.mountPoint = nil
        return monitored
    }

    @Test func monitorsYieldSnapshots() async {
        let monitor: any DiskMonitoring = StructDiskMonitor(volumes: [volume])
        #expect(await monitor.currentVolumes() == [volume])
        var snapshots: [[NTFSVolume]] = []
        for await snapshot in monitor.volumeSnapshots() { snapshots.append(snapshot) }
        #expect(snapshots == [[volume]])

        let actorMonitor: any DiskMonitoring = ActorDiskMonitor()
        #expect(await actorMonitor.currentVolumes().isEmpty)
    }

    @Test func serviceMountsThroughBackendAndRunner() async throws {
        let runner = RecordingRunner(cancel: false)
        let service: any VolumeMounting = FakeMountService(backend: StructBackend(installed: true), runner: runner)
        let mounted = try await service.enableWriting(on: volume)
        #expect(mounted.access == .readWrite)
        let shown = VolumeAccessResolver.resolve([heldByBackend], backend: await service.backendSnapshot())
        #expect(shown.first?.access == .readWrite)
        #expect(shown.first?.mountPoint == mounted.mountPoint)
        #expect(await runner.commands.first?.arguments.first == "/dev/disk4s1")

        // A raw monitor snapshot (still .readOnly) must not trigger a second mount.
        let again = try await service.enableWriting(on: volume)
        #expect(again == mounted)
        #expect(await runner.commands.count == 1)

        try await service.revertToReadOnly(mounted)
        #expect(await service.backendSnapshot().instances?.isEmpty == true)
    }

    @Test func serviceReportsMissingBackend() async {
        let service: any VolumeMounting = FakeMountService(
            backend: StructBackend(installed: false),
            runner: RecordingRunner(cancel: false)
        )
        #expect(await !service.backendStatus().isReady)
        await #expect(throws: MountError.backendNotInstalled(backendName: "Fake Driver", missing: [
            MissingComponent(name: "fake", fix: "Install fake."),
        ])) {
            try await service.enableWriting(on: volume)
        }
    }

    @Test func runnerCancellationPropagates() async {
        let service: any VolumeMounting = FakeMountService(
            backend: StructBackend(installed: true),
            runner: RecordingRunner(cancel: true)
        )
        await #expect(throws: MountError.cancelledByUser) {
            try await service.enableWriting(on: volume)
        }
    }

    @Test func backendClassifiesFailures() {
        let backend = StructBackend(installed: true)
        let error = backend.mountError(
            for: CommandResult(exitCode: StructBackend.fakeHibernatedExitCode),
            volume: volume
        )
        #expect(error == .volumeHibernated(volumeName: "Backup"))
    }
}
