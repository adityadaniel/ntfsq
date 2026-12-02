import Foundation
import Testing
@testable import NTFSQCore

/// Regression tests for the safety review (06-review F1–F6) and its riders. Each was
/// written to fail on the code before the fix.
@Suite("Safety fixes")
struct SafetyFixesTests {
    let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: "Backup", isExternal: true,
                            mountPoint: URL(filePath: "/Volumes/Backup"), access: .readOnly,
                            appearanceTime: testAppearanceTime)

    // MARK: F1: never mount read-write while macOS may still have the volume mounted

    @Test func unrecognisedSystemMountSourceIsStillUnmountedFirst() async throws {
        // Only the monitor's mount point says macOS has it mounted.
        let disk = SimulatedDisk { $0.systemMountSource = "SCRATCH" }
        let service = makeSafetyService(disk)
        _ = try await service.enableWriting(on: volume)
        let unmount = disk.log.firstIndex(of: "unmount /dev/disk4s1")
        let mount = disk.log.firstIndex { $0.hasPrefix("root: ") }
        #expect(unmount != nil && mount != nil && unmount! < mount!)
    }

    @Test func failedUnmountOfUnrecognisedMountIsNeverTreatedAsNotMounted() async {
        let disk = SimulatedDisk {
            $0.systemMountSource = "SCRATCH"
            $0.systemMountBusy = true
        }
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await makeSafetyService(disk).enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
    }

    @Test func stillMountedAfterUnmountFailsWithoutPrompt() async {
        let disk = SimulatedDisk { $0.unmountLies = true }
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(disk.with { $0.systemMounted })
    }

    @Test func unreadableFreshCheckFailsWithoutPromptAndRestores() async {
        let disk = SimulatedDisk { $0.infoBroken = true }
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        // NTFSQ removed the read-only mount, so it puts it back.
        #expect(disk.with { $0.systemMounted })
        #expect(disk.log.last == "mount readOnly /dev/disk4s1")
    }

    @Test func mountedButNotReportedByMonitorIsCaughtByFreshCheck() async {
        // Neither the table (unrecognised source) nor the caller's value says mounted,
        // but diskutil does.
        let disk = SimulatedDisk { $0.systemMountSource = "SCRATCH" }
        var stale = volume
        stale.mountPoint = nil
        stale.access = .unmounted
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).enableWriting(on: stale)
        }
        #expect(disk.privilegedArgvs.isEmpty)
    }

    // MARK: F4: strict status parsing

    @Test func malformedDeviceLineMakesStatusUnreadable() {
        let output = """
        /dev/disk4s1 on /Volumes/Backup (ntfs-3g, norecover, mounted by me) VM[cpus: 1, ram: 512 MiB]
        /dev/disk5s1 on /Volumes/Other [ntfs-3g] cpus=1
        """
        #expect(AnyLinuxFSBackend.parseStatus(CommandResult(exitCode: 0, standardOutput: output)) == nil)
    }

    @Test func unrecognisedStderrLineMakesStatusUnreadable() {
        let result = CommandResult(exitCode: 0, standardError: "Drive /dev/disk4s1 is shutting down, please wait\n")
        #expect(AnyLinuxFSBackend.parseStatus(result) == nil)
    }

    @Test func unreadableStatusNeverReportsReleased() async {
        // An instance whose status line the parser does not understand must not count as
        // gone: no read-only mount on top of it.
        let disk = SimulatedDisk { $0.extraStatusStderr = "Drive /dev/disk4s1 is flushing" }
        disk.startMountedReadWrite()
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).revertToReadOnly(volume)
        }
        #expect(!disk.unsafeAccessWhileHeld)
        #expect(!disk.log.contains("mount readOnly /dev/disk4s1"))
    }

    // MARK: F5: fail closed when status cannot be read

    @Test func unreadableStatusFailsBeforeUnmountOrPrompt() async {
        let disk = SimulatedDisk { $0.statusBroken = true }
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(!disk.log.contains("unmount /dev/disk4s1"))
        #expect(disk.with { $0.systemMounted })
    }

    // MARK: F6: an interrupted privileged run is "state unknown"

    @Test func interruptedRunWithNoInstanceDoesNotRestore() async {
        let disk = SimulatedDisk { $0.mountOutcome = .interrupted(instanceAfterPolls: nil) }
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).enableWriting(on: volume)
        }
        #expect(!disk.log.contains("mount readOnly /dev/disk4s1"))
        #expect(!disk.with { $0.systemMounted })
    }

    @Test func interruptedRunWhoseInstanceAppearsLaterIsNeverMountedOver() async {
        // The daemon's socket comes up only after a few empty status polls.
        let disk = SimulatedDisk { $0.mountOutcome = .interrupted(instanceAfterPolls: 3) }
        _ = try? await makeSafetyService(disk).enableWriting(on: volume)
        #expect(!disk.unsafeAccessWhileHeld)
    }

    // MARK: F2/F3: held instances

    @Test func instanceShuttingDownNeverPrompts() async {
        let disk = SimulatedDisk { $0.instanceNeverExits = true }
        disk.startMountedReadWrite()
        disk.with {
            $0.nfsMounted = false
            $0.instanceStopping = true
        }
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await makeSafetyService(disk).enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(!disk.log.contains("unmount /dev/disk4s1"))
    }

    @Test func staleInstanceIsNotInheritedByAReplugggedDisk() async {
        // The disk was pulled while writable and plugged back in: macOS mounted it
        // read-only again, while the old instance and its NFS share are still listed.
        // Even a matching record does not make the instance this disk's mount.
        let disk = SimulatedDisk { $0.instanceNeverExits = true }
        disk.startMountedReadWrite()
        disk.with { $0.systemMounted = true }
        let service = makeSafetyService(disk, records: InMemoryMountRecordStore([recordForSimulatedDisk()]))
        do {
            let result = try await service.enableWriting(on: volume)
            Issue.record("expected an error, got \(result.access)")
        } catch {
            #expect(error == .volumeBusy(volumeName: "Backup"))
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(await resolvedVolume(volume, service, disk).access == .held)
    }

    @Test func instanceFromAnEarlierAttachmentIsHeld() async {
        // Same BSD name, a writable instance, no system mount, but the record belongs to
        // the attachment before the disk was pulled.
        let disk = SimulatedDisk { $0.instanceNeverExits = true }
        disk.startMountedReadWrite()
        let earlier = recordForSimulatedDisk(appearanceTime: testAppearanceTime.addingTimeInterval(-3600))
        let service = makeSafetyService(disk, records: InMemoryMountRecordStore([earlier]))
        await #expect(throws: MountError.volumeBusy(volumeName: "Backup")) {
            try await service.enableWriting(on: volume)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(await resolvedVolume(volume, service, disk).access == .held)
    }

    @Test func heldVolumeThatIsReleasedDuringTheWaitIsMounted() async throws {
        // Shutting down (Finder eject a moment ago); the instance exits within the wait.
        let disk = SimulatedDisk { $0.lingerPolls = 1 }
        disk.startMountedReadWrite()
        disk.with {
            $0.nfsMounted = false
            $0.instanceStopping = true
            $0.stoppingPollsLeft = 1
        }
        var unmounted = volume
        unmounted.mountPoint = nil
        unmounted.access = .unmounted
        let mounted = try await makeSafetyService(disk).enableWriting(on: unmounted)
        #expect(mounted.access == .readWrite)
        #expect(disk.privilegedArgvs.count == 1)
    }

    // MARK: Identity prerequisites and S1

    @Test func volumeWithoutAppearanceTimeIsRefusedBeforePrompt() async {
        let disk = SimulatedDisk()
        var anonymous = volume
        anonymous.appearanceTime = nil
        await #expect(throws: MountError.self) {
            try await makeSafetyService(disk).enableWriting(on: anonymous)
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(disk.with { $0.systemMounted })
    }

    @Test(arguments: ["a$(id)b", "back`tick`", "say \"hi\"", #"back\slash"#, "tab\there", "nul\u{0}x"])
    func unsafeLabelIsRefusedBeforeUnmountOrPrompt(label: String) async {
        let disk = SimulatedDisk()
        var hostile = volume
        hostile.volumeLabel = label
        do {
            _ = try await makeSafetyService(disk).enableWriting(on: hostile)
            Issue.record("expected a refusal")
        } catch {
            guard case .commandFailed(nil, let message) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(message.contains("Rename the volume"))
            #expect(error.suggestion.contains("Rename the volume"))
            #expect(!error.suggestion.contains("driver reported"))
        }
        #expect(disk.privilegedArgvs.isEmpty)
        #expect(!disk.log.contains("unmount /dev/disk4s1"))
    }

    @Test(arguments: ["Backup", "My Disk (1)", "Dan's Disk", "Ünïcödé 日本語", "50% off & more", ""])
    func ordinaryLabelsAreAccepted(label: String) {
        var ordinary = volume
        ordinary.volumeLabel = label
        #expect(MountService.unsafeLabelError(ordinary) == nil)
    }

    // MARK: diskutil info parsing (F1 fresh check)

    @Test func diskutilInfoPlistMountStates() {
        #expect(MountService.mountState(fromDiskutilInfoPlist: SimulatedDisk.infoPlist(mountPoint: "/Volumes/SCRATCH"))
            == .mounted(URL(filePath: "/Volumes/SCRATCH", directoryHint: .isDirectory)))
        #expect(MountService.mountState(fromDiskutilInfoPlist: SimulatedDisk.infoPlist(mountPoint: "")) == .unmounted)
        let withoutKey = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>DeviceIdentifier</key><string>disk4s1</string></dict></plist>
        """
        #expect(MountService.mountState(fromDiskutilInfoPlist: withoutKey) == .unmounted)
        #expect(MountService.mountState(fromDiskutilInfoPlist: "Device Identifier: disk4s1") == nil)
        #expect(MountService.mountState(fromDiskutilInfoPlist: "") == nil)
    }
}

func makeSafetyService(
    _ disk: SimulatedDisk,
    records: InMemoryMountRecordStore = InMemoryMountRecordStore()
) -> MountService {
    makeService(disk, records: records)
}
