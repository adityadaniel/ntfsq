import Darwin
import Foundation
import NTFSQCore

/// `ntfsq-cli`: the app's real services (`DiskArbitrationMonitor`, `MountService` with
/// its production defaults, `SystemMountTable`) driven from a terminal, for end-to-end
/// testing with a real disk. See `Command.usage`.
@main
enum NTFSQCLI {
    enum ExitCode {
        static let success: Int32 = 0
        static let failure: Int32 = 1
        static let usage: Int32 = 2
    }

    static func main() async {
        let command: Command
        do throws(Command.UsageError) {
            command = try Command(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            Output.error("ntfsq-cli: \(error.message)\n\n\(Command.usage)")
            exit(ExitCode.usage)
        }
        exit(await run(command))
    }

    static func run(_ command: Command) async -> Int32 {
        switch command {
        case .help:
            Output.line(Command.usage)
            return ExitCode.success
        case .status:
            return await status()
        case .list(let json):
            return await list(json: json)
        case .mounts:
            return mounts()
        case .watch:
            return await watch()
        case .enable(let bsdName):
            return await operate(on: bsdName) { service, volume throws(MountError) in
                let mounted = try await service.enableWriting(on: volume)
                let place = mounted.mountPoint.map { " at \(Output.path($0))" } ?? ""
                Output.line("“\(volume.displayName)” (\(volume.bsdName)) is writable\(place).")
                Output.line("Eject it with `ntfsq-cli eject \(volume.bsdName)` before unplugging.")
            }
        case .readOnly(let bsdName):
            return await operate(on: bsdName) { service, volume throws(MountError) in
                let hasInstance = volume.access == .readWrite || volume.access == .held
                if !hasInstance {
                    Output.line("NTFSQ has no writable mount of \(volume.bsdName); nothing to change.")
                }
                try await service.revertToReadOnly(volume)
                if hasInstance {
                    Output.line("“\(volume.displayName)” (\(volume.bsdName)) is read-only again.")
                }
            }
        case .eject(let bsdName):
            return await operate(on: bsdName) { service, volume throws(MountError) in
                try await service.eject(volume)
                Output.line("Ejected \(volume.wholeDiskBSDName). You can disconnect it now.")
            }
        }
    }

    // MARK: - Read-only commands

    static func status() async -> Int32 {
        let service = MountService()
        let status = await service.backendStatus()
        Output.line("Backend: anylinuxfs (\(AnyLinuxFSBackend.defaultExecutablePath))")
        switch status {
        case .ready:
            Output.line("Status: ready")
            return ExitCode.success
        case .missing(let components):
            Output.line("Status: not ready, \(components.count) missing component(s)")
            for component in components {
                Output.line("")
                Output.line("- \(component.name)")
                Output.line("  Fix: \(component.fix)")
            }
            return ExitCode.failure
        }
    }

    static func list(json: Bool) async -> Int32 {
        let volumes = await resolvedVolumes()
        if json {
            guard let text = VolumeJSON.encode(volumes) else {
                Output.error("ntfsq-cli: could not encode the volume list as JSON")
                return ExitCode.failure
            }
            Output.line(text)
        } else if volumes.isEmpty {
            Output.line("No NTFS volumes found.")
        } else {
            Output.table(
                header: ["BSD NAME", "LABEL", "SIZE", "ACCESS", "MOUNT POINT"],
                rows: volumes.map { volume in
                    [
                        volume.bsdName,
                        volume.displayName,
                        volume.sizeBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "-",
                        accessText(volume.access),
                        volume.mountPoint.map(Output.path) ?? "-",
                    ]
                }
            )
        }
        return ExitCode.success
    }

    static func mounts() -> Int32 {
        let entries = SystemMountTable().entries()
        guard !entries.isEmpty else {
            Output.error("ntfsq-cli: the mount table could not be read")
            return ExitCode.failure
        }
        Output.table(
            header: ["SOURCE", "MOUNT POINT", "TYPE", "READ-ONLY", "BSD NAME"],
            rows: entries.map { entry in
                [
                    entry.source,
                    entry.mountPoint,
                    entry.fileSystemType,
                    entry.isReadOnly ? "yes" : "no",
                    entry.sourceBSDName ?? "-",
                ]
            }
        )
        return ExitCode.success
    }

    /// Prints the monitor's snapshots as they arrive (access exactly as the monitor
    /// reports it: never read-write). Runs until the process is interrupted.
    static func watch() async -> Int32 {
        let monitor = DiskArbitrationMonitor()
        Output.error("Watching NTFS volumes. Press Control-C to stop.")
        for await snapshot in monitor.volumeSnapshots() {
            let time = Date.now.formatted(.iso8601.time(includingFractionalSeconds: true))
            Output.line("[\(time)] \(snapshot.count) NTFS volume(s)")
            for volume in snapshot {
                let place = volume.mountPoint.map { " at \(Output.path($0))" } ?? ""
                Output.line("  \(volume.bsdName)  \(volume.displayName)  \(accessText(volume.access))\(place)")
            }
        }
        Output.error("ntfsq-cli: the disk monitor stopped")
        return ExitCode.failure
    }

    // MARK: - Operations

    /// Looks `bsdName` up among the NTFS volumes the monitor reports (never builds a
    /// volume from the typed name, so only a real NTFS partition can be touched), then
    /// runs `body` with the merged volume.
    static func operate(
        on bsdName: String,
        _ body: (MountService, NTFSVolume) async throws(MountError) -> Void
    ) async -> Int32 {
        let service = MountService()
        let volumes = await resolvedVolumes(service: service)
        guard let volume = volumes.first(where: { $0.bsdName == bsdName }) else {
            Output.error("ntfsq-cli: \(bsdName) is not a connected NTFS volume. Run `ntfsq-cli list` to see them.")
            return ExitCode.failure
        }
        do throws(MountError) {
            try await body(service, volume)
            return ExitCode.success
        } catch {
            report(error)
            return ExitCode.failure
        }
    }

    static func report(_ error: MountError) {
        Output.error("Error: \(error.title)")
        Output.error(error.suggestion)
        // `suggestion` shortens the driver's output; print all of it.
        if case .commandFailed(_, let stderr) = error {
            let full = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if full.count > MountError.maxPresentedStderrLength {
                Output.error("\nFull driver output:\n\(full)")
            }
        }
    }

    // MARK: - Helpers

    /// The monitor's snapshot with the backend laid over it by `VolumeAccessResolver`,
    /// exactly as the app's `AppModel` does (the monitor never reports `.readWrite` or
    /// `.held`). Warns on stderr when the backend's state could not be read.
    static func resolvedVolumes(service: MountService = MountService()) async -> [NTFSVolume] {
        let monitor = DiskArbitrationMonitor()
        let snapshot = await monitor.currentVolumes()
        let backend = await service.backendSnapshot()
        if backend.instances == nil, !snapshot.isEmpty {
            Output.error("ntfsq-cli: `anylinuxfs status` could not be read; writable and held disks cannot be shown.")
        }
        return VolumeAccessResolver.resolve(snapshot, backend: backend)
    }

    static func accessText(_ access: VolumeAccess) -> String {
        switch access {
        case .unmounted: "unmounted"
        case .readOnly: "read-only"
        case .readWrite: "read-write"
        case .held: "held (finishing writes, do not unplug)"
        }
    }
}

/// The `list --json` shape: one object per volume, stable key names.
struct VolumeJSON: Encodable {
    let bsdName: String
    let label: String
    let displayName: String
    let sizeBytes: Int64?
    let mediaName: String?
    let isExternal: Bool
    let access: String
    let mountPoint: String?
    /// DiskArbitration's appearance time of this attachment, as a `CFAbsoluteTime`.
    let appearanceTime: Double?

    init(_ volume: NTFSVolume) {
        bsdName = volume.bsdName
        label = volume.volumeLabel
        displayName = volume.displayName
        sizeBytes = volume.sizeBytes
        mediaName = volume.mediaName
        isExternal = volume.isExternal
        access = volume.access.rawValue
        mountPoint = volume.mountPoint.map(Output.path)
        appearanceTime = volume.appearanceTime?.timeIntervalSinceReferenceDate
    }

    static func encode(_ volumes: [NTFSVolume]) -> String? {
        // The pretty printer renders an empty array as "[\n\n]".
        if volumes.isEmpty { return "[]" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(volumes.map(VolumeJSON.init)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Unbuffered output, so `watch` lines appear at once even when piped.
enum Output {
    static func line(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func error(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// The file system path without a trailing slash (`/Volumes/Backup`).
    static func path(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Left-aligned columns separated by two spaces.
    static func table(header: [String], rows: [[String]]) {
        let all = [header] + rows
        let widths = header.indices.map { column in
            all.map { $0[column].count }.max() ?? 0
        }
        for row in all {
            let cells = row.enumerated().map { column, cell in
                column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }
            line(cells.joined(separator: "  "))
        }
    }
}
