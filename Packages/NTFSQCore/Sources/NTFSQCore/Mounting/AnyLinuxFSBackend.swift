import Darwin
import Foundation

/// `MountBackend` for anylinuxfs (https://github.com/nohajc/anylinuxfs), which mounts
/// the NTFS partition inside a Linux microVM with ntfs-3g and exports it to macOS
/// over NFS. Verified against the 0.21.1 source; see the mounting report.
public struct AnyLinuxFSBackend: MountBackend {
    /// Where the Homebrew formula installs the executable on Apple Silicon.
    public static let defaultExecutablePath = "/opt/homebrew/bin/anylinuxfs"
    /// Oldest version whose behaviour NTFSQ was written against.
    public static let minimumVersion = Version(major: 0, minor: 21, patch: 1)
    /// `PATH` for the privileged run. anylinuxfs calls `diskutil`, `sh`, `mount` and
    /// friends by bare name; its own helpers are found next to its executable.
    public static let privilegedSearchPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    /// Linux driver used inside the VM.
    public static let fileSystemDriver = "ntfs-3g"
    /// Options for the Linux mount. `norecover` makes ntfs-3g refuse (or mount
    /// read-only) a volume whose journal is unclean instead of clearing the journal,
    /// which is ntfs-3g's default `recover` behaviour.
    public static let linuxMountOptions = "norecover"

    public let id = "anylinuxfs"
    public let displayName = "anylinuxfs"

    public let executablePath: String
    let homeDirectory: String
    let userID: uid_t
    let groupID: gid_t
    let commandRunner: any CommandRunning
    let files: any FileProbing

    /// - Parameters:
    ///   - executablePath: absolute path of `anylinuxfs`.
    ///   - homeDirectory: home of the user the VM runs as (where `~/.anylinuxfs` lives).
    ///   - userID / groupID: the logged-in user; passed as `SUDO_UID` / `SUDO_GID` so
    ///     anylinuxfs drops to this user for the VM, logs and NFS mount.
    ///   - commandRunner: runs the unprivileged `--version` query in `status()`.
    ///   - files: file system probe for `status()`.
    public init(
        executablePath: String = AnyLinuxFSBackend.defaultExecutablePath,
        homeDirectory: String = NSHomeDirectory(),
        userID: uid_t = getuid(),
        groupID: gid_t = getgid(),
        commandRunner: any CommandRunning = ProcessCommandRunner(),
        files: any FileProbing = LocalFileProbe()
    ) {
        self.executablePath = executablePath
        self.homeDirectory = homeDirectory
        self.userID = userID
        self.groupID = groupID
        self.commandRunner = commandRunner
        self.files = files
    }

    // MARK: - Status

    static let formula = "nohajc/anylinuxfs/anylinuxfs"

    static let installFix = "Open Terminal and run `brew tap nohajc/anylinuxfs`, then "
        + "`brew trust --formula nohajc/anylinuxfs/anylinuxfs`, then "
        + "`brew install nohajc/anylinuxfs/anylinuxfs`. Then reopen NTFSQ's menu."

    static let reinstallFix = "Open Terminal and run `brew reinstall nohajc/anylinuxfs/anylinuxfs`."

    static let upgradeFix = "Open Terminal and run `brew update`, then "
        + "`brew upgrade nohajc/anylinuxfs/anylinuxfs`."

    static let initFix = "Open Terminal and run `anylinuxfs init` (without sudo). It downloads "
        + "the small Linux system that anylinuxfs uses, so it needs an internet connection "
        + "and takes a minute or two."

    var rootfsVersionPath: String { homeDirectory + "/.anylinuxfs/alpine/rootfs.ver" }

    /// `share/alpine/rootfs.ver` of the installed keg: the version a mount expects.
    var bundledRootfsVersionPath: String {
        let resolved = URL(filePath: files.resolvingSymlinks(inPath: executablePath))
        return resolved
            .deletingLastPathComponent()   // bin
            .deletingLastPathComponent()   // keg prefix
            .appending(path: "share/alpine/rootfs.ver")
            .path(percentEncoded: false)
    }

    public func status() async -> BackendStatus {
        guard files.isExecutableFile(atPath: executablePath) else {
            return .missing([MissingComponent(name: "anylinuxfs", fix: Self.installFix)])
        }
        var missing: [MissingComponent] = []

        let versionQuery = PrivilegedCommand(executablePath: executablePath, arguments: ["--version"])
        let output = try? await commandRunner.run(versionQuery, timeout: .seconds(10))
        if let output, output.succeeded, let version = Version(anylinuxfsVersionOutput: output.standardOutput) {
            if version < Self.minimumVersion {
                missing.append(MissingComponent(
                    name: "anylinuxfs \(Self.minimumVersion) or later",
                    fix: "Version \(version) is installed. " + Self.upgradeFix
                ))
            }
        } else {
            missing.append(MissingComponent(
                name: "anylinuxfs",
                fix: "anylinuxfs is installed at \(executablePath) but does not run. " + Self.reinstallFix
            ))
        }

        let installedRootfs = files.contentsOfFile(atPath: rootfsVersionPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if installedRootfs?.isEmpty ?? true {
            missing.append(MissingComponent(name: "anylinuxfs Linux system", fix: Self.initFix))
        } else if let bundled = files.contentsOfFile(atPath: bundledRootfsVersionPath)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !bundled.isEmpty, bundled != installedRootfs {
            missing.append(MissingComponent(
                name: "anylinuxfs Linux system update",
                fix: "anylinuxfs was updated and its Linux system must be refreshed. " + Self.initFix
            ))
        }
        return missing.isEmpty ? .ready : .missing(missing)
    }

    // MARK: - Commands

    public func mountCommand(for volume: NTFSVolume) throws(MountError) -> PrivilegedCommand {
        guard executablePath.hasPrefix("/"), files.isExecutableFile(atPath: executablePath) else {
            throw .backendNotInstalled(
                backendName: displayName,
                missing: [MissingComponent(name: "anylinuxfs", fix: Self.installFix)]
            )
        }
        return PrivilegedCommand(
            executablePath: executablePath,
            arguments: [
                "mount",
                "-t", Self.fileSystemDriver,
                "-o", Self.linuxMountOptions,
                "--remount",
                "--window", "false",
                volume.devicePath,
            ],
            environment: [
                "SUDO_UID": String(userID),
                "SUDO_GID": String(groupID),
                "PATH": Self.privilegedSearchPath,
            ]
        )
    }

    public var activeMountsCommand: PrivilegedCommand {
        PrivilegedCommand(executablePath: executablePath, arguments: ["status"])
    }

    /// `anylinuxfs stop <device>` without `-f`: for a mounted instance it runs
    /// `diskutil unmount` on the mount point; for an instance without a mount it sends
    /// the VM a Quit command, after which the driver unmounts inside the VM and exits.
    /// (`anylinuxfs unmount` is not used: it skips instances without a mount and its
    /// `--wait-for-vm` never waits once the share is already unmounted.)
    public func stopCommand(for volume: NTFSVolume) -> PrivilegedCommand {
        PrivilegedCommand(executablePath: executablePath, arguments: ["stop", volume.devicePath])
    }

    // MARK: - Status parsing

    public func activeMounts(from result: CommandResult) -> [BackendMount]? {
        Self.parseStatus(result)
    }

    /// Parses `anylinuxfs status`, strictly. Each mounted instance prints one stdout line:
    /// `<disk> on <mount point> (<driver>, <opt>, …, mounted by <user>) VM[cpus: N, ram: M MiB]`.
    /// Instances without a mount print to stderr, still with exit 0:
    /// `Drive <disk> not mounted yet, please wait` or
    /// `Drive <disk> no longer mounted but anylinuxfs is still running; …`; they are
    /// returned with a `nil` mount point because the instance still holds the disk.
    /// Nothing running prints nothing.
    ///
    /// Well-formed lines for other kinds of disk identifiers (LVM, RAID) are skipped.
    /// Everything else makes the whole result `nil` ("state unknown"): a failed command,
    /// any non-empty stdout line that is not a well-formed mount line, any non-empty
    /// stderr line that is not one of the two shapes above, and any line naming a
    /// `/dev/` device that is not a plain `/dev/diskN…` partition. An instance NTFSQ
    /// cannot read must never look like "nothing running".
    static func parseStatus(_ result: CommandResult) -> [BackendMount]? {
        guard result.succeeded else { return nil }
        // When a runner merges the streams, the stderr lines are in stdout too.
        let merged = result.standardOutput == result.standardError
        var mounts: [BackendMount] = []
        var unmounted: [String] = []

        for line in nonEmptyLines(result.standardOutput) {
            if let fields = statusLineFields(line) {
                guard let disk = partition(named: fields.disk) else { return nil }
                if let bsdName = disk {
                    mounts.append(BackendMount(
                        bsdName: bsdName,
                        mountPoint: URL(filePath: fields.mountPoint, directoryHint: .isDirectory),
                        isReadOnly: fields.options.contains("ro")
                    ))
                }
            } else if merged, let disk = unmountedInstanceDisk(line) {
                guard let name = partition(named: disk) else { return nil }
                if let bsdName = name { unmounted.append(bsdName) }
            } else {
                return nil
            }
        }
        if !merged {
            for line in nonEmptyLines(result.standardError) {
                guard let disk = unmountedInstanceDisk(line), let name = partition(named: disk) else { return nil }
                if let bsdName = name { unmounted.append(bsdName) }
            }
        }
        for bsdName in unmounted where !mounts.contains(where: { $0.bsdName == bsdName }) {
            mounts.append(BackendMount(bsdName: bsdName, mountPoint: nil, isReadOnly: true))
        }
        return mounts
    }

    static func nonEmptyLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// For a disk identifier from a status line: `.some(bsdName)` for `/dev/diskN…`,
    /// `.some(nil)` for an identifier that is not a `/dev/` path (LVM, RAID; skipped),
    /// and `nil` for any other `/dev/` path, which NTFSQ cannot interpret.
    private static func partition(named disk: String) -> String?? {
        if let bsdName = bsdName(fromDevicePath: disk) { return .some(bsdName) }
        return disk.hasPrefix("/dev/") ? nil : .some(nil)
    }

    /// The disk identifier in a "Drive … not mounted yet" / "Drive … no longer mounted"
    /// line, or `nil` when the line has neither shape.
    static func unmountedInstanceDisk(_ line: String) -> String? {
        let prefix = "Drive "
        guard line.hasPrefix(prefix) else { return nil }
        let disk = String(line.dropFirst(prefix.count).prefix { $0 != " " })
        let rest = line.dropFirst(prefix.count + disk.count)
        guard !disk.isEmpty,
              rest.hasPrefix(" not mounted yet") || rest.hasPrefix(" no longer mounted") else { return nil }
        return disk
    }

    /// The partition named by a "Drive … not mounted yet" / "Drive … no longer mounted"
    /// line, or `nil`.
    static func parseUnmountedInstanceLine(_ line: String) -> String? {
        unmountedInstanceDisk(line).flatMap(bsdName(fromDevicePath:))
    }

    /// A mount line for a `/dev/diskN…` partition, or `nil`.
    static func parseStatusLine(_ line: String) -> BackendMount? {
        guard let fields = statusLineFields(line), let bsdName = bsdName(fromDevicePath: fields.disk) else {
            return nil
        }
        return BackendMount(
            bsdName: bsdName,
            mountPoint: URL(filePath: fields.mountPoint, directoryHint: .isDirectory),
            isReadOnly: fields.options.contains("ro")
        )
    }

    /// Splits a well-formed mount line, whatever its disk identifier, into its fields;
    /// `nil` when the line does not have that shape.
    static func statusLineFields(_ line: String) -> (disk: String, mountPoint: String, options: [String])? {
        guard let onRange = line.range(of: " on ") else { return nil }
        let disk = String(line[..<onRange.lowerBound])
        guard !disk.isEmpty, !disk.contains(" ") else { return nil }
        guard let vmRange = line.range(of: " VM[", options: .backwards),
              vmRange.lowerBound > onRange.upperBound, line.hasSuffix("]") else { return nil }
        let beforeVM = line[onRange.upperBound..<vmRange.lowerBound]
        guard beforeVM.hasSuffix(")"),
              let openRange = beforeVM.range(of: " (", options: .backwards) else { return nil }
        let mountPoint = String(beforeVM[..<openRange.lowerBound])
        guard mountPoint.hasPrefix("/") else { return nil }
        let optionText = beforeVM[openRange.upperBound..<beforeVM.index(before: beforeVM.endIndex)]
        let options = optionText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return (disk, mountPoint, options)
    }

    /// `disk4s1` for exactly `/dev/disk4s1`; `nil` for images, LVM, RAID, `rdisk`, etc.
    static func bsdName(fromDevicePath path: String) -> String? {
        let prefix = "/dev/disk"
        guard path.hasPrefix(prefix) else { return nil }
        let name = String(path.dropFirst("/dev/".count))
        let allowed = name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return allowed ? name : nil
    }

    // MARK: - Error mapping

    public func mountError(for result: CommandResult, volume: NTFSVolume) -> MountError {
        let output = Self.combinedOutput(result)
        if let reason = Self.unsafeVolumeReason(in: output, volume: volume) { return reason }
        let lower = output.lowercased()
        if Self.mentionsMissingDevice(lower, volume: volume) {
            return .deviceDisappeared(volumeName: volume.displayName)
        }
        // anylinuxfs --remount runs `diskutil unmount` on the system mount; it fails
        // almost only when files are open.
        if lower.contains("umount failed") || Self.mentionsBusy(lower) {
            return .volumeBusy(volumeName: volume.displayName)
        }
        return .commandFailed(exitCode: result.exitCode, stderr: output)
    }

    public func readOnlyMountError(for result: CommandResult, volume: NTFSVolume) -> MountError {
        // With `norecover`, ntfs-3g falls back to read-only (exit 0) for exactly three
        // states: hibernated, Fast Startup, and an unclean journal. Its fallback message
        // tells the user to shut Windows down fully (no hibernation or fast restart),
        // which is the `.volumeHibernated` advice, so that is the default when the
        // output does not say which state it was.
        Self.unsafeVolumeReason(in: Self.combinedOutput(result), volume: volume)
            ?? .volumeHibernated(volumeName: volume.displayName)
    }

    static func combinedOutput(_ result: CommandResult) -> String {
        if result.standardOutput == result.standardError { return result.standardError }
        return [result.standardError, result.standardOutput]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Recognises ntfs-3g's (and the kernel ntfs3 driver's) messages for unsafe volumes.
    /// Order matters: ntfs-3g prints its generic "unsafe state … no hibernation or fast
    /// restarting" fallback message for a dirty journal too, so the specific messages
    /// are checked first.
    static func unsafeVolumeReason(in output: String, volume: NTFSVolume) -> MountError? {
        let lower = output.lowercased()
        let specificHibernated = [
            "windows is hibernated",            // libntfs-3g volume.c, hiberfile check
            "hibernated non-system partition",
            "metadata kept in windows cache",   // Fast Startup
        ]
        if specificHibernated.contains(where: lower.contains) {
            return .volumeHibernated(volumeName: volume.displayName)
        }
        let dirty = [
            "unclean file system",              // libntfs-3g logfile.c
            "wasn't safely closed",
            "wasn't safely powered",            // norecover refusal
            "volume is dirty",                  // ntfs3: "volume is dirty and \"force\" flag is not set!"
            "chkdsk",
        ]
        if dirty.contains(where: lower.contains) {
            return .volumeDirty(volumeName: volume.displayName)
        }
        let genericUnsafe = ["hibernat", "fast restart", "fast startup", "unsafe state"]
        if genericUnsafe.contains(where: lower.contains) {
            return .volumeHibernated(volumeName: volume.displayName)
        }
        return nil
    }

    static func mentionsMissingDevice(_ lower: String, volume: NTFSVolume) -> Bool {
        let device = volume.devicePath.lowercased()
        return lower.contains("\(device) not found")
            || lower.contains("failed to open device")
            || lower.contains("unable to find disk")
            || lower.contains("could not find disk")
            || (lower.contains("no such file or directory") && lower.contains("/dev/"))
    }

    static func mentionsBusy(_ lower: String) -> Bool {
        ["resource busy", "dissented", "in use", "is busy"].contains(where: lower.contains)
    }
}

/// A `major.minor.patch` version.
public struct Version: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses `anylinuxfs --version` output, for example `anylinuxfs 0.21.1`.
    init?(anylinuxfsVersionOutput output: String) {
        let words = output.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2, words[0] == "anylinuxfs" else { return nil }
        let parts = words[1].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]), let minor = Int(parts[1]),
              let patch = Int(parts[2].prefix { $0.isNumber }) else { return nil }
        self.init(major: major, minor: minor, patch: patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: Version, rhs: Version) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
