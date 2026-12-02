import Foundation
import Testing
@testable import NTFSQCore

/// DiskArbitration appearance time of the simulated disk's current attachment.
let testAppearanceTime = Date(timeIntervalSinceReferenceDate: 817_734_994.087882)

/// The record NTFSQ keeps for a mount it made of disk4s1 at `/Volumes/Backup`.
func recordForSimulatedDisk(appearanceTime: Date = testAppearanceTime) -> MountRecord {
    MountRecord(bsdName: "disk4s1", appearanceTime: appearanceTime.timeIntervalSinceReferenceDate,
                volumeUUID: nil, mountPoint: SimulatedDisk.mountPoint)
}

func makeService(
    _ disk: SimulatedDisk,
    files: FakeFiles = .installed,
    records: InMemoryMountRecordStore = InMemoryMountRecordStore()
) -> MountService {
    let backend = AnyLinuxFSBackend(
        homeDirectory: "/Users/me",
        userID: 501,
        groupID: 20,
        commandRunner: disk.unprivileged,
        files: files
    )
    return MountService(
        backend: backend,
        commandRunner: disk.unprivileged,
        privilegedRunner: disk.privileged,
        mountTable: disk.table,
        records: records,
        readinessAttempts: 3,
        releaseAttempts: 20,
        pollInterval: .zero
    )
}

/// `volume` as the app and the CLI show it: the monitor's value for the simulated disk
/// right now, resolved against the service's backend snapshot.
func resolvedVolume(_ volume: NTFSVolume, _ service: MountService, _ disk: SimulatedDisk) async -> NTFSVolume {
    var monitored = volume
    let mounted = disk.with { $0.systemMounted }
    monitored.mountPoint = mounted ? URL(filePath: SimulatedDisk.mountPoint, directoryHint: .isDirectory) : nil
    monitored.access = mounted ? .readOnly : .unmounted
    return VolumeAccessResolver.resolve([monitored], backend: await service.backendSnapshot())[0]
}

private let mountArgv = [
    "/usr/bin/env", "-i", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "SUDO_GID=20", "SUDO_UID=501",
    "/opt/homebrew/bin/anylinuxfs", "mount", "-t", "ntfs-3g", "-o", "norecover", "--remount",
    "--window", "false", "/dev/disk4s1",
]

@Suite("MountService")
struct MountServiceTests {
    let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: "Backup", isExternal: true,
                            mountPoint: URL(filePath: "/Volumes/Backup"), access: .readOnly,
                            appearanceTime: testAppearanceTime)
    let backupURL = URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory)

    func resolved(_ service: MountService, _ disk: SimulatedDisk) async -> NTFSVolume {
        await resolvedVolume(volume, service, disk)
    }

    // MARK: Enable writing

    @Test func happyPath() async throws {
        let disk = SimulatedDisk()
        let records = InMemoryMountRecordStore()
        let service = makeService(disk, records: records)
        let mounted = try await service.enableWriting(on: volume)

        #expect(mounted.access == .readWrite)
        #expect(mounted.mountPoint == backupURL)
        #expect(records.records() == [recordForSimulatedDisk()])
        let current = await resolved(service, disk)
        #expect(current.access == .readWrite && current.mountPoint == backupURL)
        // Exactly one admin prompt, for the mount itself, run through `env -i`.
        // (The environment travels separately and becomes `env -i …` in the shell line.)
        let anylinuxfsArgv = Array(mountArgv.dropFirst(5))
        #expect(disk.privilegedArgvs == [anylinuxfsArgv])
        #expect(disk.log == [
            "--version",                       // backend status
            "status",                          // what does the backend hold? (must be readable)
            "unmount /dev/disk4s1",            // system RO mount, as the user
            "info -plist /dev/disk4s1",        // fresh check: really unmounted?
            "root: " + anylinuxfsArgv.dropFirst().joined(separator: " "),
            "status",                          // readiness + verification
            "status",                          // backendSnapshot()
        ])
    }

    @Test func mountCommandPassedToRunnerIsExact() async throws {
        let disk = SimulatedDisk()
        _ = try await makeService(disk).enableWriting(on: volume)
        let backend = AnyLinuxFSBackend(homeDirectory: "/Users/me", userID: 501, groupID: 20,
                                        commandRunner: disk.unprivileged, files: FakeFiles.installed)
        let command = try backend.mountCommand(for: volume)
        #expect(command.shellCommandLine == mountArgv.map(PrivilegedCommand.shellQuoted).joined(separator: " "))
    }

    @Test func alreadyReadWriteIsANoOpWithoutPrompt() async throws {
        let disk = SimulatedDisk()
        disk.startMountedReadWrite()
        let service = makeService(disk, records: InMemoryMountRecordStore([recordForSimulatedDisk()]))
        let mounted = try await service.enableWriting(on: volume)
        #expect(mounted.access == .readWrite && mounted.mountPoint == backupURL)
        #expect(disk.privilegedArgvs.isEmpty)
    }

    @Test func backendMissingFailsBeforeTouchingTheVolume() async {
        let disk = SimulatedDisk()
        let service = makeService(disk, files: FakeFiles())
        await #expect(throws: MountError.backendNotInstalled(backendName: "anylinuxfs", missing: [
            MissingComponent(name: "anylinuxfs", fix: AnyLinuxFSBackend.installFix),
        ])) {
            try await service.enableWriting(on: volume)
        }
        #expect(disk.with { $0.systemMounted })
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(!disk.log.contains { $0.hasPrefix("unmount") })
    }

    @Test func userCancelRestoresTheReadOnlyMount() async {
        let disk = SimulatedDisk { $0.mountOutcome = .cancelled }
        let records = InMemoryMountRecordStore()
        let service = makeService(disk, records: records)
        await #expect(throws: MountError.cancelledByUser) {
            try await service.enableWriting(on: volume)
        }
        #expect(disk.with { $0.systemMounted })
        #expect(disk.log.last == "mount readOnly /dev/disk4s1")
        #expect(await resolved(service, disk).access == .readOnly)
        #expect(records.records().isEmpty)
    }

    @Test func systemMountBusyFailsWithoutPrompt() async {
        let disk = SimulatedDisk { $0.systemMountBusy = true }
        let service = makeService(disk)
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await service.enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(disk.with { $0.systemMounted })
    }

    @Test func hibernatedVolumeIsUndoneAndRestored() async {
        let disk = SimulatedDisk {
            $0.mountOutcome = .readOnlyFallback(output: "Linux: Windows is hibernated, refused to mount.\n"
                + "Linux: Falling back to read-only mount because the NTFS partition is in an\nunsafe state.")
        }
        let service = makeService(disk)
        await #expect(throws: MountError.volumeHibernated(volumeName: "Backup")) {
            try await service.enableWriting(on: volume)
        }
        #expect(disk.with { !$0.instanceRunning && !$0.nfsMounted && $0.systemMounted })
        #expect(!disk.unsafeAccessWhileHeld)
        #expect(await resolved(service, disk).access == .readOnly)
    }

    @Test func dirtyVolumeIsUndoneAndRestored() async {
        let disk = SimulatedDisk {
            $0.mountOutcome = .readOnlyFallback(output: "Linux: The disk contains an unclean file system (0, 0).\n"
                + "Linux: Falling back to read-only mount because the NTFS partition is in an\nunsafe state. "
                + "Please resume and shutdown Windows fully (no hibernation\nor fast restarting.)")
        }
        await #expect(throws: MountError.volumeDirty(volumeName: "Backup")) {
            try await makeService(disk).enableWriting(on: volume)
        }
        #expect(disk.with { !$0.instanceRunning && $0.systemMounted })
        #expect(!disk.unsafeAccessWhileHeld)
    }

    @Test func dirtyRefusalExitCodeMapsToDirty() async {
        let disk = SimulatedDisk {
            $0.mountOutcome = .fails(exitCode: 1, output: "Linux: Write access is denied because the disk wasn't safely powered\n"
                + "off and the 'norecover' mount option was specified.")
        }
        await #expect(throws: MountError.volumeDirty(volumeName: "Backup")) {
            try await makeService(disk).enableWriting(on: volume)
        }
        #expect(disk.with { $0.systemMounted })
    }

    @Test func silentReadOnlyFallbackIsStillCaught() async {
        let disk = SimulatedDisk { $0.mountOutcome = .readOnlyFallback(output: "") }
        await #expect(throws: MountError.volumeHibernated(volumeName: "Backup")) {
            try await makeService(disk).enableWriting(on: volume)
        }
        #expect(disk.with { !$0.instanceRunning && $0.systemMounted })
    }

    @Test func readOnlyNFSMountIsCaughtFromTheMountTable() async {
        let disk = SimulatedDisk { $0.mountOutcome = .nfsReadOnly }
        let service = makeService(disk)
        do {
            _ = try await service.enableWriting(on: volume)
            Issue.record("expected an error")
        } catch {
            guard case .commandFailed(_, let message) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(message.contains("read-only"))
        }
        #expect(disk.with { !$0.instanceRunning && $0.systemMounted })
        #expect(await resolved(service, disk).access == .readOnly)
    }

    @Test func deviceVanishedDuringMount() async {
        let disk = SimulatedDisk {
            $0.mountOutcome = .fails(exitCode: 1, output: "macOS: Error: disk /dev/disk4s1 not found")
        }
        let service = makeService(disk)
        await #expect(throws: MountError.deviceDisappeared(volumeName: "Backup")) {
            try await service.enableWriting(on: volume)
        }
    }

    @Test func genericFailureRestoresReadOnlyMount() async {
        let output = "Linux: Mounting /dev/vda on /mnt/Backup failed with error code 32"
        let disk = SimulatedDisk { $0.mountOutcome = .fails(exitCode: 1, output: output) }
        await #expect(throws: MountError.commandFailed(exitCode: 1, stderr: output)) {
            try await makeService(disk).enableWriting(on: volume)
        }
        #expect(disk.with { $0.systemMounted })
        #expect(disk.log.suffix(2) == ["status", "mount readOnly /dev/disk4s1"])
    }

    @Test func nfsFailureWaitsForInstanceBeforeRestoring() async {
        let disk = SimulatedDisk {
            $0.mountOutcome = .noNFSMount
            $0.lingerPolls = 8   // outlives the readiness polls
        }
        let service = makeService(disk)
        await #expect(throws: MountError.self) {
            try await service.enableWriting(on: volume)
        }
        #expect(disk.with { !$0.instanceRunning && $0.systemMounted })
        #expect(!disk.unsafeAccessWhileHeld)
    }

    @Test func instanceThatNeverExitsIsNotRestoredOver() async {
        let disk = SimulatedDisk {
            $0.mountOutcome = .noNFSMount
            $0.instanceNeverExits = true
        }
        let service = makeService(disk)
        do {
            _ = try await service.enableWriting(on: volume)
            Issue.record("expected an error")
        } catch {
            guard case .commandFailed(_, let message) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(message.contains("did not confirm"))
        }
        #expect(disk.log.contains("stop /dev/disk4s1"))
        #expect(!disk.with { $0.systemMounted })
        #expect(!disk.unsafeAccessWhileHeld)
        #expect(!disk.privilegedArgvs.contains { $0.contains("-f") || $0.contains("--force") })
        // The instance is still listed, so the volume shows as held.
        #expect(await resolved(service, disk).access == .held)
    }

    @Test func unreadableStatusAfterFailureDoesNotRestore() async {
        // Cleanup cannot confirm that anylinuxfs let go of the disk, so it must not
        // mount it again on top of a possibly running VM.
        let disk = SimulatedDisk {
            $0.mountOutcome = .fails(exitCode: 1, output: "boom")
            $0.statusBreaksOnMount = true
        }
        do {
            _ = try await makeService(disk).enableWriting(on: volume)
            Issue.record("expected an error")
        } catch {
            guard case .commandFailed(nil, let message) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(message.contains("`anylinuxfs status`"))
        }
        #expect(!disk.with { $0.systemMounted })
        #expect(!disk.log.contains("mount readOnly /dev/disk4s1"))
    }

    // MARK: Revert

    @Test func revertUnmountsWaitsAndRestores() async throws {
        let disk = SimulatedDisk()
        disk.startMountedReadWrite()
        let records = InMemoryMountRecordStore([recordForSimulatedDisk()])
        let service = makeService(disk, records: records)
        try await service.revertToReadOnly(volume)
        #expect(disk.with { !$0.instanceRunning && !$0.nfsMounted && $0.systemMounted })
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(!disk.unsafeAccessWhileHeld)
        #expect(disk.log.first == "status")
        #expect(disk.log.contains("unmount /Volumes/Backup"))
        #expect(disk.log.last == "mount readOnly /dev/disk4s1")
        #expect(await resolved(service, disk).access == .readOnly)
        #expect(records.records().isEmpty)
    }

    @Test func revertWithoutReadWriteMountIsANoOp() async throws {
        let disk = SimulatedDisk()
        try await makeService(disk).revertToReadOnly(volume)
        #expect(disk.log == ["status"])
    }

    @Test func revertBusy() async {
        let disk = SimulatedDisk { $0.nfsBusy = true }
        disk.startMountedReadWrite()
        let records = InMemoryMountRecordStore([recordForSimulatedDisk()])
        let service = makeService(disk, records: records)
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await service.revertToReadOnly(volume)
        }
        #expect(disk.with { $0.nfsMounted && $0.instanceRunning })
        #expect(disk.privilegedArgvs.isEmpty)
        let current = await resolved(service, disk)
        #expect(current.access == .readWrite && current.mountPoint == backupURL)
        #expect(records.records() == [recordForSimulatedDisk()])
    }

    @Test func revertRetriesOnceAsRootWhenUserCannotUnmount() async throws {
        let disk = SimulatedDisk { $0.nfsNeedsRoot = true }
        disk.startMountedReadWrite()
        try await makeService(disk).revertToReadOnly(volume)
        #expect(disk.privilegedArgvs == [["/usr/sbin/diskutil", "unmount", "/Volumes/Backup"]])
        #expect(disk.with { $0.systemMounted })
    }

    @Test func revertWhenDeviceVanished() async {
        let disk = SimulatedDisk {
            $0.deviceGone = true
            $0.instanceNeverExits = true
        }
        disk.startMountedReadWrite()
        await #expect(throws: MountError.deviceDisappeared(volumeName: "Backup")) {
            try await makeService(disk).revertToReadOnly(volume)
        }
    }

    // MARK: Eject

    @Test func ejectReleasesThenEjectsWholeDisk() async throws {
        let disk = SimulatedDisk()
        disk.startMountedReadWrite()
        let records = InMemoryMountRecordStore([recordForSimulatedDisk()])
        let service = makeService(disk, records: records)
        try await service.eject(volume)
        #expect(disk.with { $0.ejected && !$0.instanceRunning })
        #expect(!disk.unsafeAccessWhileHeld)
        #expect(disk.log.last == "eject /dev/disk4")
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(records.records().isEmpty)
    }

    @Test func ejectOfReadOnlyVolume() async throws {
        let disk = SimulatedDisk()
        try await makeService(disk).eject(volume)
        #expect(disk.log == ["status", "eject /dev/disk4"])
    }

    @Test func ejectBusy() async {
        let disk = SimulatedDisk { $0.ejectBusy = true }
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await makeService(disk).eject(volume)
        }
        #expect(!disk.with { $0.ejected })
    }

    @Test func ejectBusyWhileReadWrite() async {
        let disk = SimulatedDisk { $0.nfsBusy = true }
        disk.startMountedReadWrite()
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await makeService(disk).eject(volume)
        }
        #expect(!disk.log.contains("eject /dev/disk4"))
    }

    @Test func ejectDeviceGone() async {
        let disk = SimulatedDisk { $0.deviceGone = true }
        await #expect(throws: MountError.deviceDisappeared(volumeName: "Backup")) {
            try await makeService(disk).eject(volume)
        }
    }

    // MARK: State recovery

    @Test func readWriteMountRecoveredFromSystemAfterRestart() async {
        let disk = SimulatedDisk()
        disk.startMountedReadWrite()
        let service = makeService(disk, records: InMemoryMountRecordStore([recordForSimulatedDisk()]))
        let current = await resolved(service, disk)
        #expect(current.access == .readWrite && current.mountPoint == backupURL)
    }

    @Test func readWriteFailsSafe() async {
        let records = InMemoryMountRecordStore([recordForSimulatedDisk()])

        // Driver says RW but the mount table has nothing there.
        let missing = SimulatedDisk()
        missing.startMountedReadWrite()
        missing.with { $0.nfsMounted = false; $0.instanceStopping = true; $0.instanceNeverExits = true }
        #expect(await resolved(makeService(missing, records: records), missing).access == .held)

        // Driver reports read-only.
        let readOnly = SimulatedDisk()
        readOnly.startMountedReadWrite()
        readOnly.with { $0.instanceReadOnly = true }
        #expect(await resolved(makeService(readOnly, records: records), readOnly).access == .held)

        // Status cannot be read: never read-write.
        let broken = SimulatedDisk()
        broken.startMountedReadWrite()
        broken.with { $0.statusBroken = true }
        #expect(await resolved(makeService(broken, records: records), broken).access != .readWrite)

        // No record of this mount: NTFSQ cannot tie it to this disk.
        let unknown = SimulatedDisk()
        unknown.startMountedReadWrite()
        #expect(await resolved(makeService(unknown), unknown).access == .held)
    }

    // MARK: Serialisation

    @Test func concurrentRequestsForOneDiskAreSerialised() async throws {
        let disk = SimulatedDisk()
        let service = makeService(disk)
        async let first = service.enableWriting(on: volume)
        async let second = service.enableWriting(on: volume)
        let results = try await [first, second]
        #expect(results.allSatisfy { $0.access == .readWrite })
        // The second request waited and found the first one's mount: one prompt only.
        #expect(disk.privilegedArgvs.count == 1)
    }
}
