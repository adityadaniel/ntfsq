import Foundation
import Testing
@testable import NTFSQCore

/// Describes an anylinuxfs installation in memory.
struct FakeFiles: FileProbing {
    var executables: Set<String> = []
    var contents: [String: String] = [:]
    var symlinks: [String: String] = [:]

    func isExecutableFile(atPath path: String) -> Bool { executables.contains(path) }
    func contentsOfFile(atPath path: String) -> String? { contents[path] }
    func resolvingSymlinks(inPath path: String) -> String { symlinks[path] ?? path }

    static let installed = FakeFiles(
        executables: [AnyLinuxFSBackend.defaultExecutablePath],
        contents: [
            "/Users/me/.anylinuxfs/alpine/rootfs.ver": "1.5.3\n",
            "/opt/homebrew/Cellar/anylinuxfs/0.21.1/share/alpine/rootfs.ver": "1.5.3",
        ],
        symlinks: [AnyLinuxFSBackend.defaultExecutablePath: "/opt/homebrew/Cellar/anylinuxfs/0.21.1/bin/anylinuxfs"]
    )
}

func makeBackend(
    files: FakeFiles = .installed,
    version: CommandResult = CommandResult(exitCode: 0, standardOutput: "anylinuxfs 0.21.1\n")
) async -> (AnyLinuxFSBackend, FakeCommandRunner) {
    let runner = FakeCommandRunner()
    await runner.script.on([AnyLinuxFSBackend.defaultExecutablePath, "--version"], [.success(version)])
    let backend = AnyLinuxFSBackend(
        homeDirectory: "/Users/me",
        userID: 501,
        groupID: 20,
        commandRunner: runner,
        files: files
    )
    return (backend, runner)
}

@Suite("AnyLinuxFSBackend")
struct AnyLinuxFSBackendTests {
    let volume = NTFSVolume(bsdName: "disk4s1", volumeLabel: "Backup", access: .readOnly)

    // MARK: Status

    @Test func readyWhenInstalledAndInitialised() async {
        let (backend, runner) = await makeBackend()
        #expect(await backend.status() == .ready)
        #expect(await runner.script.argvs() == [["/opt/homebrew/bin/anylinuxfs", "--version"]])
    }

    @Test func missingBinaryListsExactBrewCommands() async {
        let (backend, runner) = await makeBackend(files: FakeFiles())
        let status = await backend.status()
        #expect(status.missingComponents.count == 1)
        let fix = status.missingComponents[0].fix
        #expect(fix.contains("`brew tap nohajc/anylinuxfs`"))
        #expect(fix.contains("`brew trust --formula nohajc/anylinuxfs/anylinuxfs`"))
        #expect(fix.contains("`brew install nohajc/anylinuxfs/anylinuxfs`"))
        // Nothing is run when the binary is missing.
        #expect(await runner.commands.isEmpty)
    }

    @Test func unreadableVersionIsReported() async {
        let (backend, _) = await makeBackend(version: CommandResult(exitCode: 1, standardError: "dyld: missing"))
        let status = await backend.status()
        #expect(status.missingComponents.map(\.name) == ["anylinuxfs"])
        #expect(status.missingComponents[0].fix.contains("`brew reinstall nohajc/anylinuxfs/anylinuxfs`"))
    }

    @Test func oldVersionAsksForUpgrade() async {
        let (backend, _) = await makeBackend(version: CommandResult(exitCode: 0, standardOutput: "anylinuxfs 0.20.9"))
        let status = await backend.status()
        #expect(status.missingComponents.first?.fix.contains("`brew upgrade nohajc/anylinuxfs/anylinuxfs`") == true)
    }

    @Test func missingRootfsAsksForInit() async {
        var files = FakeFiles.installed
        files.contents["/Users/me/.anylinuxfs/alpine/rootfs.ver"] = nil
        let (backend, _) = await makeBackend(files: files)
        let status = await backend.status()
        #expect(status.missingComponents.map(\.name) == ["anylinuxfs Linux system"])
        #expect(status.missingComponents[0].fix.contains("`anylinuxfs init`"))
    }

    @Test func outdatedRootfsAsksForInit() async {
        var files = FakeFiles.installed
        files.contents["/Users/me/.anylinuxfs/alpine/rootfs.ver"] = "1.5.2"
        let (backend, _) = await makeBackend(files: files)
        #expect(await backend.status().missingComponents.map(\.name) == ["anylinuxfs Linux system update"])
    }

    @Test func everyFixWrapsCommandsInBackticks() {
        let fixes = [
            AnyLinuxFSBackend.installFix, AnyLinuxFSBackend.reinstallFix,
            AnyLinuxFSBackend.upgradeFix, AnyLinuxFSBackend.initFix,
        ]
        for fix in fixes {
            // Remove every backtick span; no command words may remain outside one.
            let outside = fix.split(separator: "`", omittingEmptySubsequences: false)
                .enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element).joined()
            #expect(fix.filter { $0 == "`" }.count.isMultiple(of: 2))
            #expect(!outside.contains("brew "))
            #expect(!outside.contains("anylinuxfs init"))
        }
    }

    @Test func versionParsing() {
        #expect(Version(anylinuxfsVersionOutput: "anylinuxfs 0.21.1\n") == Version(major: 0, minor: 21, patch: 1))
        #expect(Version(anylinuxfsVersionOutput: "anylinuxfs 1.2.3-beta") == Version(major: 1, minor: 2, patch: 3))
        #expect(Version(anylinuxfsVersionOutput: "something 0.21.1") == nil)
        #expect(Version(anylinuxfsVersionOutput: "") == nil)
        #expect(Version(major: 0, minor: 21, patch: 0) < AnyLinuxFSBackend.minimumVersion)
    }

    // MARK: Commands

    @Test func mountArgumentVector() async throws {
        let (backend, _) = await makeBackend()
        let command = try backend.mountCommand(for: volume)
        #expect(command.executablePath == "/opt/homebrew/bin/anylinuxfs")
        #expect(command.arguments == [
            "mount", "-t", "ntfs-3g", "-o", "norecover", "--remount", "--window", "false", "/dev/disk4s1",
        ])
        #expect(command.environment == [
            "SUDO_UID": "501",
            "SUDO_GID": "20",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ])
        #expect(command.shellCommandLine == "'/usr/bin/env' '-i' 'PATH=/usr/bin:/bin:/usr/sbin:/sbin' "
            + "'SUDO_GID=20' 'SUDO_UID=501' '/opt/homebrew/bin/anylinuxfs' 'mount' '-t' 'ntfs-3g' "
            + "'-o' 'norecover' '--remount' '--window' 'false' '/dev/disk4s1'")
    }

    @Test func mountNeverUsesUnsafeOptions() async throws {
        let (backend, _) = await makeBackend()
        let words = try backend.mountCommand(for: volume).arguments.joined(separator: " ")
        for forbidden in ["remove_hiberfile", "force", "recover,", "-f", "ro", "--ignore-permissions"] {
            #expect(!words.split(separator: " ").contains(Substring(forbidden)))
        }
        #expect(!words.contains("remove_hiberfile"))
        #expect(!words.contains("force"))
    }

    @Test func mountThrowsWhenBinaryMissing() async {
        let (backend, _) = await makeBackend(files: FakeFiles())
        #expect(throws: MountError.self) { try backend.mountCommand(for: volume) }
    }

    @Test func stopAndStatusArgumentVectors() async {
        let (backend, _) = await makeBackend()
        let stop = backend.stopCommand(for: volume)
        #expect([stop.executablePath] + stop.arguments == ["/opt/homebrew/bin/anylinuxfs", "stop", "/dev/disk4s1"])
        #expect(!stop.arguments.contains("-f") && !stop.arguments.contains("--force"))
        #expect(stop.environment == nil)
        let status = backend.activeMountsCommand
        #expect([status.executablePath] + status.arguments == ["/opt/homebrew/bin/anylinuxfs", "status"])
    }

    // MARK: Status parsing

    @Test func parsesStatusLines() {
        let output = """
        /dev/disk4s1 on /Volumes/Backup (ntfs-3g, norecover, uid=501, gid=20, mounted by me) VM[cpus: 1, ram: 512 MiB]
        /dev/disk5s2 on /Volumes/My Disk (1) (ntfs-3g, ro, norecover, uid=501, gid=20, mounted by me) VM[cpus: 1, ram: 512 MiB]
        lvm:vg:disk6s1:lv on /Volumes/lv (ext4, mounted by me) VM[cpus: 1, ram: 512 MiB]

        """
        let mounts = AnyLinuxFSBackend.parseStatus(CommandResult(exitCode: 0, standardOutput: output))
        #expect(mounts == [
            BackendMount(bsdName: "disk4s1", mountPoint: URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory), isReadOnly: false),
            BackendMount(bsdName: "disk5s2", mountPoint: URL(filePath: "/Volumes/My Disk (1)", directoryHint: .isDirectory), isReadOnly: true),
        ])
    }

    @Test func emptyStatusMeansNoMounts() {
        #expect(AnyLinuxFSBackend.parseStatus(CommandResult(exitCode: 0)) == [])
    }

    @Test func startingUpAndStaleInstancesAreListedButNeverReadWrite() {
        // These go to stderr with exit 0; the instance still holds the disk.
        let result = CommandResult(
            exitCode: 0,
            standardError: "Drive /dev/disk4s1 not mounted yet, please wait\n"
                + "Drive /dev/disk5s1 no longer mounted but anylinuxfs is still running; try `anylinuxfs stop`."
        )
        #expect(AnyLinuxFSBackend.parseStatus(result) == [
            BackendMount(bsdName: "disk4s1", mountPoint: nil, isReadOnly: true),
            BackendMount(bsdName: "disk5s1", mountPoint: nil, isReadOnly: true),
        ])
    }

    @Test func unexpectedStatusOutputFailsSafe() {
        #expect(AnyLinuxFSBackend.parseStatus(CommandResult(exitCode: 0, standardOutput: "{\"json\": true}")) == nil)
        #expect(AnyLinuxFSBackend.parseStatus(CommandResult(exitCode: 1, standardOutput: "")) == nil)
        #expect(AnyLinuxFSBackend.parseStatusLine("/dev/disk4s1 on /Volumes/X ntfs-3g VM[cpus: 1]") == nil)
        #expect(AnyLinuxFSBackend.parseStatusLine("/dev/disk4s1 on relative (ntfs-3g) VM[cpus: 1]") == nil)
        #expect(AnyLinuxFSBackend.parseStatusLine("/dev/disk4s1;rm on /Volumes/X (ntfs-3g) VM[]") == nil)
        #expect(AnyLinuxFSBackend.parseStatusLine("/dev/rdisk4s1 on /Volumes/X (ntfs-3g) VM[]") == nil)
    }

    // MARK: Error mapping

    @Test(arguments: [
        ("Linux: Windows is hibernated, refused to mount.", "hibernated"),
        ("Linux: The disk contains an unclean file system (0, 0).\nMetadata kept in Windows cache, refused to mount.", "hibernated"),
        ("Linux: The NTFS partition is in an unsafe state. Please resume and shutdown Windows fully (no hibernation or fast restarting.)", "hibernated"),
        ("Linux: The disk contains an unclean file system (0, 0).\nThe file system wasn't safely closed on Windows.", "dirty"),
        // norecover + dirty journal: the specific line wins over ntfs-3g's generic fallback text.
        ("Linux: The disk contains an unclean file system (0, 0).\nFalling back to read-only mount because the NTFS partition is in an\nunsafe state. Please resume and shutdown Windows fully (no hibernation\nor fast restarting.)", "dirty"),
        ("Linux: Falling back to read-only mount because the NTFS partition is in an\nunsafe state.", "hibernated"),
        ("Linux: ntfs3: volume is dirty and \"force\" flag is not set!", "dirty"),
        ("macOS: Error: disk /dev/disk4s1 not found", "gone"),
        ("macOS: Error: Failed to open device", "gone"),
        ("macOS: Error: umount failed with exit code 1", "busy"),
        ("macOS: Error: Failed to acquire lock on device: file already locked", "failed"),
        ("", "failed"),
    ])
    func mapsMountFailures(output: String, expected: String) async {
        let (backend, _) = await makeBackend()
        let error = backend.mountError(
            for: CommandResult(exitCode: 1, standardOutput: output, standardError: output),
            volume: volume
        )
        switch expected {
        case "hibernated": #expect(error == .volumeHibernated(volumeName: "Backup"))
        case "dirty": #expect(error == .volumeDirty(volumeName: "Backup"))
        case "gone": #expect(error == .deviceDisappeared(volumeName: "Backup"))
        case "busy": #expect(error == .volumeBusy(volumeName: "Backup"))
        default: #expect(error == .commandFailed(exitCode: 1, stderr: output))
        }
    }

    @Test func readOnlyFallbackIsReportedAsUnsafe() async {
        let (backend, _) = await makeBackend()
        #expect(backend.readOnlyMountError(for: CommandResult(exitCode: 0), volume: volume)
            == .volumeHibernated(volumeName: "Backup"))
        #expect(backend.readOnlyMountError(
            for: CommandResult(exitCode: 0, standardOutput: "The disk contains an unclean file system (0, 0)."),
            volume: volume
        ) == .volumeDirty(volumeName: "Backup"))
    }
}
