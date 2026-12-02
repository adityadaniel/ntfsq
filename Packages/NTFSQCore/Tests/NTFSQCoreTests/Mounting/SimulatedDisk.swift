import Foundation
@testable import NTFSQCore

/// An in-memory model of one NTFS partition (`disk4s1`, label "Backup"), macOS's
/// read-only mount of it, and an anylinuxfs instance. Answers the exact commands the
/// service builds, so tests check behaviour and ordering without touching the system.
final class SimulatedDisk: @unchecked Sendable {
    enum MountOutcome {
        case readWrite
        /// ntfs-3g fell back to read-only; exit 0 with this output.
        case readOnlyFallback(output: String)
        /// Driver reports RW, but macOS's NFS mount is read-only.
        case nfsReadOnly
        case fails(exitCode: Int32, output: String)
        case cancelled
        /// Exit 0, VM up, but the macOS NFS mount failed; the instance shuts itself down.
        case noNFSMount
        /// The admin run timed out or `osascript` was killed: the runner throws
        /// `.commandFailed(nil, …)`. When `instanceAfterPolls` is set, the root
        /// `anylinuxfs` kept running and its mount is listed after that many status polls.
        case interrupted(instanceAfterPolls: Int?)
    }

    static let anylinuxfs = AnyLinuxFSBackend.defaultExecutablePath
    static let diskutil = MountService.diskutilPath
    static let mountPoint = "/Volumes/Backup"

    private let lock = NSLock()

    // Knobs.
    var mountOutcome: MountOutcome = .readWrite
    var systemMountBusy = false
    var nfsBusy = false
    var nfsNeedsRoot = false
    var ejectBusy = false
    var deviceGone = false
    var statusBroken = false
    var instanceNeverExits = false
    /// Status polls an exiting instance stays listed for.
    var lingerPolls = 2
    /// `f_mntfromname` of macOS's own read-only mount. Real macOS 27.2 uses
    /// `/dev/diskXsY` (type `ntfs`); other shapes check that nothing depends on it.
    var systemMountSource = "ntfs://disk4s1/Backup"
    /// `diskutil unmount /dev/disk4s1` exits 0 but the volume stays mounted.
    var unmountLies = false
    /// `diskutil info -plist` fails.
    var infoBroken = false
    /// `anylinuxfs status` prints this extra stderr line.
    var extraStatusStderr: String?
    /// Status polls left until an interrupted run's instance shows up (`nil`: never).
    var pendingInstancePolls: Int?
    /// `anylinuxfs status` starts failing once the privileged mount has run.
    var statusBreaksOnMount = false

    // State.
    var systemMounted = true
    var instanceMountPoint: String?
    var instanceRunning = false
    var instanceReadOnly = false
    var instanceStopping = false
    var stoppingPollsLeft = 0
    var nfsMounted = false
    var nfsReadOnly = false
    var ejected = false
    var lastMountOutput = ""

    // Observations.
    private(set) var log: [String] = []
    private(set) var privilegedArgvs: [[String]] = []
    /// Set if macOS was asked to mount or eject the disk while anylinuxfs held it.
    private(set) var unsafeAccessWhileHeld = false

    init(configure: (SimulatedDisk) -> Void = { _ in }) { configure(self) }

    func with<T>(_ body: (SimulatedDisk) -> T) -> T { lock.withLock { body(self) } }

    /// Starts with NTFSQ's read-write mount already in place (as after an app restart).
    func startMountedReadWrite() {
        lock.withLock {
            systemMounted = false
            instanceRunning = true
            instanceMountPoint = Self.mountPoint
            nfsMounted = true
        }
    }

    // MARK: Runners

    var unprivileged: Unprivileged { Unprivileged(disk: self) }
    var privileged: Privileged { Privileged(disk: self) }
    var table: Table { Table(disk: self) }

    struct Unprivileged: CommandRunning {
        let disk: SimulatedDisk
        func run(_ command: PrivilegedCommand, timeout: Duration) async throws(MountError) -> CommandResult {
            try disk.handle(command, privileged: false)
        }
    }

    struct Privileged: PrivilegedCommandRunning {
        let disk: SimulatedDisk
        func run(_ command: PrivilegedCommand) async throws(MountError) -> CommandResult {
            try disk.handle(command, privileged: true)
        }
    }

    struct Table: MountTableReading {
        let disk: SimulatedDisk
        func entries() -> [MountTableEntry] { disk.tableEntries() }
    }

    func tableEntries() -> [MountTableEntry] {
        lock.withLock {
            var rows = [MountTableEntry(source: "/dev/disk1s1", mountPoint: "/", fileSystemType: "apfs", isReadOnly: true)]
            if systemMounted {
                rows.append(MountTableEntry(source: systemMountSource, mountPoint: Self.mountPoint,
                                            fileSystemType: "lifs", isReadOnly: true))
            }
            if nfsMounted {
                rows.append(MountTableEntry(source: "disk4s1.local:/mnt/Backup", mountPoint: Self.mountPoint,
                                            fileSystemType: "nfs", isReadOnly: nfsReadOnly))
            }
            return rows
        }
    }

    // MARK: Command handling

    func handle(_ command: PrivilegedCommand, privileged: Bool) throws(MountError) -> CommandResult {
        let result: Result<CommandResult, MountError> = lock.withLock {
            let argv = [command.executablePath] + command.arguments
            log.append((privileged ? "root: " : "") + argv.dropFirst().joined(separator: " "))
            if privileged { privilegedArgvs.append(argv) }
            return respond(argv, privileged: privileged)
        }
        return try result.get()
    }

    private func respond(_ argv: [String], privileged: Bool) -> Result<CommandResult, MountError> {
        let ok = CommandResult(exitCode: 0)
        switch Array(argv) {
        case [Self.anylinuxfs, "--version"]:
            return .success(CommandResult(exitCode: 0, standardOutput: "anylinuxfs 0.21.1\n"))

        case [Self.anylinuxfs, "status"]:
            return .success(status())

        case [Self.diskutil, "unmount", "/dev/disk4s1"]:
            if deviceGone { return .success(CommandResult(exitCode: 1, standardError: "Unable to find disk for /dev/disk4s1")) }
            if systemMountBusy {
                return .success(CommandResult(exitCode: 1, standardError:
                    "Volume Backup on disk4s1 failed to unmount: dissented by PID 812 (/Applications/Preview.app)"))
            }
            if !unmountLies { systemMounted = false }
            return .success(ok)

        case [Self.diskutil, "unmount", Self.mountPoint]:
            if nfsBusy {
                return .success(CommandResult(exitCode: 1, standardError:
                    "Unmount failed for /Volumes/Backup: dissented by PID 812 (/Applications/Preview.app)"))
            }
            if nfsNeedsRoot && !privileged {
                return .success(CommandResult(exitCode: 1, standardError: "Unmount failed for /Volumes/Backup: Operation not permitted"))
            }
            if nfsMounted {
                nfsMounted = false
                beginStopping()
            }
            return .success(ok)

        case [Self.anylinuxfs, "stop", "/dev/disk4s1"]:
            guard instanceRunning else {
                return .success(CommandResult(exitCode: 1, standardError: "No anylinuxfs instance found for: /dev/disk4s1"))
            }
            if !instanceNeverExits { instanceRunning = false }
            return .success(CommandResult(exitCode: 0, standardOutput: "VM exited gracefully"))

        case [Self.diskutil, "mount", "readOnly", "/dev/disk4s1"]:
            if deviceGone { return .success(CommandResult(exitCode: 1, standardError: "Unable to find disk for /dev/disk4s1")) }
            if instanceRunning { unsafeAccessWhileHeld = true }
            systemMounted = true
            return .success(ok)

        case [Self.diskutil, "eject", "/dev/disk4"]:
            if deviceGone { return .success(CommandResult(exitCode: 1, standardError: "Unable to find disk for /dev/disk4")) }
            if ejectBusy {
                return .success(CommandResult(exitCode: 1, standardError:
                    "Disk /dev/disk4 failed to eject: dissented by PID 812 (/Applications/Preview.app)"))
            }
            if instanceRunning { unsafeAccessWhileHeld = true }
            systemMounted = false
            ejected = true
            return .success(ok)

        case [Self.diskutil, "info", "/dev/disk4s1"]:
            return .success(deviceGone
                ? CommandResult(exitCode: 1, standardError: "Could not find disk: /dev/disk4s1")
                : CommandResult(exitCode: 0, standardOutput: "Device Identifier: disk4s1"))

        case [Self.diskutil, "info", "-plist", "/dev/disk4s1"]:
            if deviceGone { return .success(CommandResult(exitCode: 1, standardError: "Could not find disk: /dev/disk4s1")) }
            if infoBroken { return .success(CommandResult(exitCode: 1, standardError: "diskutil: internal error")) }
            return .success(CommandResult(exitCode: 0, standardOutput: Self.infoPlist(mountPoint: systemMounted ? Self.mountPoint : "")))

        default:
            if privileged, argv.first == "/usr/bin/env" || argv.first == Self.anylinuxfs,
               argv.contains("mount") {
                return mount()
            }
            return .success(CommandResult(exitCode: 127, standardError: "unexpected command \(argv)"))
        }
    }

    private func mount() -> Result<CommandResult, MountError> {
        if statusBreaksOnMount { statusBroken = true }
        switch mountOutcome {
        case .cancelled:
            return .failure(.cancelledByUser)
        case .fails(let code, let output):
            return .success(CommandResult(exitCode: code, standardOutput: output, standardError: output))
        case .interrupted(let polls):
            systemMounted = false   // `--remount` got as far as unmounting
            pendingInstancePolls = polls
            return .failure(.commandFailed(exitCode: nil, stderr:
                "/usr/bin/osascript did not finish within 600 seconds and was stopped."))
        default:
            break
        }
        systemMounted = false
        instanceRunning = true
        instanceStopping = false
        switch mountOutcome {
        case .readWrite:
            instanceMountPoint = Self.mountPoint
            nfsMounted = true
        case .readOnlyFallback(let output):
            instanceMountPoint = Self.mountPoint
            instanceReadOnly = true
            nfsMounted = true
            nfsReadOnly = true
            lastMountOutput = output
            return .success(CommandResult(exitCode: 0, standardOutput: output, standardError: output))
        case .nfsReadOnly:
            instanceMountPoint = Self.mountPoint
            nfsMounted = true
            nfsReadOnly = true
        case .noNFSMount:
            instanceMountPoint = nil
            beginStopping()
        case .cancelled, .fails, .interrupted:
            break
        }
        return .success(CommandResult(exitCode: 0))
    }

    private func beginStopping() {
        instanceStopping = true
        stoppingPollsLeft = lingerPolls
    }

    /// The shape of `diskutil info -plist` as observed on macOS 27.2 (trimmed).
    static func infoPlist(mountPoint: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>DeviceIdentifier</key><string>disk4s1</string>
            <key>FilesystemType</key><string>ntfs</string>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>VolumeName</key><string>Backup</string>
        </dict>
        </plist>
        """
    }

    private func status() -> CommandResult {
        if statusBroken { return CommandResult(exitCode: 1, standardError: "Error: permission denied") }
        if let polls = pendingInstancePolls {
            if polls <= 0 {
                pendingInstancePolls = nil
                // The late VM opens the device while macOS has it mounted again.
                if systemMounted { unsafeAccessWhileHeld = true }
                instanceRunning = true
                instanceMountPoint = Self.mountPoint
                nfsMounted = true
            } else {
                pendingInstancePolls = polls - 1
            }
        }
        if let extra = extraStatusStderr {
            var result = instanceRunning ? runningStatus() : CommandResult(exitCode: 0)
            result.standardError += extra + "\n"
            return result
        }
        guard instanceRunning else { return CommandResult(exitCode: 0) }
        return runningStatus()
    }

    private func runningStatus() -> CommandResult {
        if instanceStopping && !instanceNeverExits {
            if stoppingPollsLeft <= 0 {
                instanceRunning = false
                instanceMountPoint = nil
                instanceReadOnly = false
                return CommandResult(exitCode: 0)
            }
            stoppingPollsLeft -= 1
        }
        if let mountPoint = instanceMountPoint, nfsMounted {
            let options = instanceReadOnly ? "ntfs-3g, ro, norecover" : "ntfs-3g, norecover"
            return CommandResult(exitCode: 0, standardOutput:
                "/dev/disk4s1 on \(mountPoint) (\(options), uid=501, gid=20, mounted by me) VM[cpus: 1, ram: 512 MiB]\n")
        }
        let text = instanceMountPoint == nil
            ? "Drive /dev/disk4s1 not mounted yet, please wait\n"
            : "Drive /dev/disk4s1 no longer mounted but anylinuxfs is still running; try `anylinuxfs stop`.\n"
        return CommandResult(exitCode: 0, standardError: text)
    }
}
