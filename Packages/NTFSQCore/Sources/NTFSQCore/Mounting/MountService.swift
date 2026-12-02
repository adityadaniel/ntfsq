import Foundation

/// `VolumeMounting` built from a `MountBackend` (anylinuxfs), an unprivileged
/// `CommandRunning`, a `PrivilegedCommandRunning`, the live mount table and a
/// `MountRecordStoring`.
///
/// Privilege: only the backend's mount command runs as root (one administrator prompt
/// per "enable writing"). Unmounting the system's read-only mount, releasing the
/// backend's mount, restoring the read-only mount and ejecting all run as the
/// logged-in user. One fallback exists: if unmounting a read-write mount as the user
/// fails for a reason other than "busy", it is retried once as root.
///
/// Truth comes from the system, not from memory: the backend's own mount list
/// (`anylinuxfs status`), the kernel mount table and `diskutil info`. The only stored
/// state is a `MountRecord` per mount NTFSQ made, which ties a backend instance to one
/// attachment of the disk (see `VolumeAccessResolver`).
///
/// Fail closed: whenever the backend's state cannot be read, or a privileged run ended
/// without a known outcome, the service does not restore the read-only mount, eject or
/// report a release.
///
/// Operations are serialised per whole disk, so an eject never interleaves with a
/// mount of a sibling partition.
public actor MountService: VolumeMounting {
    public static let diskutilPath = "/usr/sbin/diskutil"

    private let backend: any MountBackend
    private let commandRunner: any CommandRunning
    private let privilegedRunner: any PrivilegedCommandRunning
    private let mountTable: any MountTableReading
    private let records: any MountRecordStoring
    private let readinessAttempts: Int
    private let releaseAttempts: Int
    private let pollInterval: Duration

    /// Timeout for quick unprivileged queries (`status`, `diskutil info`).
    let queryTimeout: Duration = .seconds(15)
    /// Timeout for `diskutil unmount` / `mount` / `eject` and `anylinuxfs stop`.
    let diskutilTimeout: Duration = .seconds(90)

    /// - Parameters:
    ///   - backend: the driver, normally `AnyLinuxFSBackend()`.
    ///   - commandRunner: runs unprivileged tools; normally `ProcessCommandRunner()`.
    ///   - privilegedRunner: runs the mount as root; normally `AdminPromptCommandRunner()`.
    ///   - mountTable: the kernel mount table; normally `SystemMountTable()`.
    ///   - records: where NTFSQ remembers the mounts it made; normally
    ///     `FileMountRecordStore()`.
    ///   - readinessAttempts: polls of the backend's mount list after its mount command
    ///     succeeded, until the mount shows up; also how long `enableWriting` waits for
    ///     a held volume to be released.
    ///   - releaseAttempts: polls after an unmount until the driver has exited (the VM
    ///     retries its internal unmount for up to about 30 seconds), and after an
    ///     interrupted privileged run until its outcome is known.
    ///   - pollInterval: pause between polls.
    public init(
        backend: any MountBackend = AnyLinuxFSBackend(),
        commandRunner: any CommandRunning = ProcessCommandRunner(),
        privilegedRunner: any PrivilegedCommandRunning = AdminPromptCommandRunner(),
        mountTable: any MountTableReading = SystemMountTable(),
        records: any MountRecordStoring = FileMountRecordStore(),
        readinessAttempts: Int = 15,
        releaseAttempts: Int = 90,
        pollInterval: Duration = .seconds(1)
    ) {
        self.backend = backend
        self.commandRunner = commandRunner
        self.privilegedRunner = privilegedRunner
        self.mountTable = mountTable
        self.records = records
        self.readinessAttempts = max(1, readinessAttempts)
        self.releaseAttempts = max(1, releaseAttempts)
        self.pollInterval = pollInterval
    }

    // MARK: - VolumeMounting

    public func backendStatus() async -> BackendStatus {
        await backend.status()
    }

    public func backendSnapshot() async -> BackendSnapshot {
        let instances = await backendMounts()
        return BackendSnapshot(instances: instances, mountTable: mountTable.entries(), records: records.records())
    }

    public func enableWriting(on volume: NTFSVolume) async throws(MountError) -> NTFSVolume {
        let key = volume.wholeDiskBSDName
        await acquire(key)
        defer { release(key) }

        let status = await backend.status()
        guard status.isReady else {
            throw .backendNotInstalled(backendName: backend.displayName, missing: status.missingComponents)
        }

        // Never unmount or prompt without knowing what the backend holds (F5).
        guard let instances = await backendMounts() else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "NTFSQ could not read the list of anylinuxfs mounts, so it did not change "
                    + "“\(volume.displayName)”. Try again in a moment, or run `anylinuxfs status` in Terminal."
            )
        }

        // An instance already holds this partition: either it is this disk's verified
        // writable mount, or the volume is held and must be left alone.
        if instances.contains(where: { $0.bsdName == volume.bsdName }) {
            if let mountPoint = await verifiedReadWriteMountPoint(of: volume, instances: instances) {
                return Self.readWrite(volume, at: mountPoint)
            }
            guard await waitUntilReleased(volume, attempts: readinessAttempts) else {
                throw .volumeBusy(volumeName: volume.displayName)
            }
        }

        if let refusal = Self.unsafeLabelError(volume) { throw refusal }
        guard volume.appearanceTime != nil else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "macOS did not report when “\(volume.displayName)” was connected, so NTFSQ could "
                    + "not recognise its writable mount afterwards. Nothing was changed."
            )
        }

        // Step 1: remove macOS's read-only mount as the user, before any password
        // prompt, so a busy volume is reported without asking for a password. Either
        // the mount table or the monitor saying "mounted" is enough (F1).
        var removedSystemMount = false
        if systemMount(of: volume) != nil || volume.mountPoint != nil {
            try await unmountSystemMount(of: volume)
            removedSystemMount = true
        }

        // Step 1b: confirm from a fresh source that macOS no longer has it mounted.
        do throws(MountError) {
            try await confirmNotSystemMounted(volume)
        } catch {
            if removedSystemMount { try? await restoreSystemMount(of: volume) }
            throw error
        }

        // Steps 2–3: mount as root, then verify. Every failure after this cleans up,
        // except when the outcome of the privileged run is unknown (F6).
        do throws(MountFailure) {
            let mounted = try await mountAndVerify(volume)
            if let appeared = volume.appearanceTime, let mountPoint = mounted.mountPoint {
                records.save(MountRecord(
                    bsdName: volume.bsdName,
                    appearanceTime: appeared.timeIntervalSinceReferenceDate,
                    volumeUUID: volume.volumeUUID,
                    mountPoint: Self.path(mountPoint)
                ))
            }
            return mounted
        } catch {
            guard error.stateKnown else { throw error.error }
            if let cleanupError = await cleanUpFailedMount(of: volume, restoreSystemMount: removedSystemMount) {
                throw cleanupError
            }
            throw error.error
        }
    }

    public func revertToReadOnly(_ volume: NTFSVolume) async throws(MountError) {
        let key = volume.wholeDiskBSDName
        await acquire(key)
        defer { release(key) }

        guard let mounts = await backendMounts() else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "Could not read the list of anylinuxfs mounts, so nothing was changed. "
                    + "Do not unplug “\(volume.displayName)”; run `anylinuxfs status` in Terminal to check."
            )
        }
        guard let mount = mounts.first(where: { $0.bsdName == volume.bsdName }) else { return }

        try await releaseBackendMount(mount, of: volume)
        try await restoreSystemMount(of: volume)
    }

    public func eject(_ volume: NTFSVolume) async throws(MountError) {
        let key = volume.wholeDiskBSDName
        await acquire(key)
        defer { release(key) }

        guard let mounts = await backendMounts() else {
            throw .commandFailed(
                exitCode: nil,
                stderr: "Could not read the list of anylinuxfs mounts, so the disk was not ejected. "
                    + "Do not unplug it; run `anylinuxfs status` in Terminal to check."
            )
        }
        for mount in mounts {
            let partition = Self.partition(mount.bsdName, like: volume)
            guard partition.wholeDiskBSDName == volume.wholeDiskBSDName else { continue }
            try await releaseBackendMount(mount, of: partition)
        }

        let wholeDisk = "/dev/" + volume.wholeDiskBSDName
        let result = try await commandRunner.run(Self.diskutil(["eject", wholeDisk]), timeout: diskutilTimeout)
        guard result.succeeded else {
            throw await diskutilError(result, volume: volume)
        }
    }

    // MARK: - Enable writing

    /// A failed mount attempt. `stateKnown` is `false` when the privileged run ended
    /// without an outcome (timed out, killed, or failed after it may have started) and
    /// the backend never showed what became of it: then nothing may be restored.
    private struct MountFailure: Error {
        var error: MountError
        var stateKnown: Bool
    }

    /// The mount point when `instances` holds a verified writable mount of this
    /// attachment of `volume`; `nil` when the volume is held. Whether macOS has the
    /// partition mounted is read fresh from `diskutil`, because the caller's value may
    /// be older than the instance.
    private func verifiedReadWriteMountPoint(of volume: NTFSVolume, instances: [BackendMount]) async -> URL? {
        guard let state = await diskutilMountState(of: volume) else { return nil }
        var current = volume
        current.mountPoint = state.mountPoint
        let snapshot = BackendSnapshot(instances: instances, mountTable: mountTable.entries(), records: records.records())
        guard case .readWrite(let mountPoint)? = VolumeAccessResolver.resolution(for: current, in: snapshot) else {
            return nil
        }
        return mountPoint
    }

    private func mountAndVerify(_ volume: NTFSVolume) async throws(MountFailure) -> NTFSVolume {
        let command: PrivilegedCommand
        do throws(MountError) {
            command = try backend.mountCommand(for: volume)
        } catch {
            throw MountFailure(error: error, stateKnown: true)
        }

        let result: CommandResult
        do throws(MountError) {
            result = try await privilegedRunner.run(command)
        } catch {
            // The user dismissed the password dialog: nothing ran.
            if error == .cancelledByUser { throw MountFailure(error: error, stateKnown: true) }
            // Anything else (a timeout, a killed `osascript`) may have left the root
            // command running.
            return try await settleAfterInterruptedRun(volume, error: error)
        }
        guard result.succeeded else {
            throw MountFailure(error: backend.mountError(for: result, volume: volume), stateKnown: true)
        }

        // Exit 0 is not proof: anylinuxfs also exits 0 when the VM is up but the macOS
        // NFS mount failed. Wait for the backend to list the mount.
        var listed: BackendMount?
        for attempt in 0..<readinessAttempts {
            listed = await backendMounts()?.first { $0.bsdName == volume.bsdName }
            if listed?.mountPoint != nil { break }
            if attempt + 1 < readinessAttempts {
                try? await Task.sleep(for: pollInterval)
            }
        }
        guard let listed, listed.mountPoint != nil else {
            throw MountFailure(error: .commandFailed(
                exitCode: result.exitCode,
                stderr: "anylinuxfs reported success but “\(volume.displayName)” did not appear as mounted.\n"
                    + AnyLinuxFSBackend.combinedOutput(result)
            ), stateKnown: true)
        }
        return try verify(listed, of: volume, result: result)
    }

    /// The privileged run ended without an outcome (F6). Waits for the backend to show
    /// what happened. An empty or unreadable list proves nothing: the daemon's socket
    /// may not be up yet. Only an instance that shows up settles the state.
    private func settleAfterInterruptedRun(_ volume: NTFSVolume, error: MountError) async throws(MountFailure) -> NTFSVolume {
        var listed: BackendMount?
        for attempt in 0..<releaseAttempts {
            if let mounts = await backendMounts() {
                listed = mounts.first { $0.bsdName == volume.bsdName }
                if listed?.mountPoint != nil { break }
            }
            if attempt + 1 < releaseAttempts {
                try? await Task.sleep(for: pollInterval)
            }
        }
        guard let listed else {
            var detail = ""
            if case .commandFailed(_, let stderr) = error, !stderr.isEmpty { detail = "\n" + stderr }
            throw MountFailure(error: .commandFailed(
                exitCode: nil,
                stderr: "The administrator command was interrupted, and NTFSQ cannot tell whether "
                    + "anylinuxfs started using “\(volume.displayName)”. NTFSQ left the disk as it is. "
                    + "Do not unplug it: run `anylinuxfs status` in Terminal, and eject the disk once "
                    + "that lists nothing for \(volume.devicePath)." + detail
            ), stateKnown: false)
        }
        // The instance exists, so the state is known from here on.
        guard listed.mountPoint != nil else { throw MountFailure(error: error, stateKnown: true) }
        return try verify(listed, of: volume, result: CommandResult(exitCode: 0))
    }

    /// Checks a listed instance after the mount: the backend and the kernel must both
    /// say writable.
    private func verify(_ listed: BackendMount, of volume: NTFSVolume, result: CommandResult) throws(MountFailure) -> NTFSVolume {
        guard let mountPoint = listed.mountPoint else {
            throw MountFailure(error: .commandFailed(exitCode: result.exitCode, stderr: ""), stateKnown: true)
        }
        if listed.isReadOnly {
            throw MountFailure(error: backend.readOnlyMountError(for: result, volume: volume), stateKnown: true)
        }
        guard let entry = tableEntry(at: mountPoint) else {
            throw MountFailure(error: .commandFailed(
                exitCode: result.exitCode,
                stderr: "anylinuxfs reported “\(volume.displayName)” at \(Self.path(mountPoint)), "
                    + "but macOS has nothing mounted there."
            ), stateKnown: true)
        }
        guard !entry.isReadOnly else {
            throw MountFailure(error: .commandFailed(
                exitCode: result.exitCode,
                stderr: "macOS mounted “\(volume.displayName)” at \(Self.path(mountPoint)) read-only."
            ), stateKnown: true)
        }
        return Self.readWrite(volume, at: mountPoint)
    }

    /// Unmounts macOS's read-only mount. A failure is always an error, never "it was
    /// not mounted" (F1).
    private func unmountSystemMount(of volume: NTFSVolume) async throws(MountError) {
        let result = try await commandRunner.run(
            Self.diskutil(["unmount", volume.devicePath]),
            timeout: diskutilTimeout
        )
        guard result.succeeded else {
            throw await diskutilError(result, volume: volume)
        }
    }

    /// Throws unless `diskutil info` says, right now, that the partition has no mount
    /// point. Never prompts.
    private func confirmNotSystemMounted(_ volume: NTFSVolume) async throws(MountError) {
        switch await diskutilMountState(of: volume) {
        case .unmounted?:
            return
        case .mounted(let mountPoint)?:
            throw .commandFailed(
                exitCode: nil,
                stderr: "macOS still has “\(volume.displayName)” mounted at \(Self.path(mountPoint)), so NTFSQ "
                    + "did not mount it a second time. Quit apps using the disk, or eject it and connect it again."
            )
        case nil:
            if await !deviceExists(volume) {
                throw .deviceDisappeared(volumeName: volume.displayName)
            }
            throw .commandFailed(
                exitCode: nil,
                stderr: "NTFSQ could not confirm that macOS let go of “\(volume.displayName)” "
                    + "(`diskutil info` gave no answer it understands), so it did not ask for your password."
            )
        }
    }

    /// What `diskutil info -plist` says about the partition right now, or `nil` when it
    /// cannot be read.
    private func diskutilMountState(of volume: NTFSVolume) async -> DiskutilMountState? {
        guard let result = try? await commandRunner.run(
            Self.diskutil(["info", "-plist", volume.devicePath]),
            timeout: queryTimeout
        ), result.succeeded else { return nil }
        return Self.mountState(fromDiskutilInfoPlist: result.standardOutput)
    }

    /// The mount state in `diskutil info -plist` output.
    enum DiskutilMountState: Equatable {
        case unmounted
        case mounted(URL)

        var mountPoint: URL? {
            switch self {
            case .unmounted: nil
            case .mounted(let url): url
            }
        }
    }

    /// Parses `diskutil info -plist`. `MountPoint` absent or empty means unmounted
    /// (only the mounted shape has been observed). Returns `nil` for anything that is
    /// not a property-list dictionary or has a non-string `MountPoint`.
    static func mountState(fromDiskutilInfoPlist text: String) -> DiskutilMountState? {
        guard let data = text.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = plist as? [String: Any] else { return nil }
        switch dictionary["MountPoint"] {
        case nil:
            return .unmounted
        case let path as String:
            let trimmed = path.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? .unmounted : .mounted(URL(filePath: trimmed, directoryHint: .isDirectory))
        default:
            return nil
        }
    }

    /// Undoes whatever a failed `enableWriting` left behind. Returns an error that must
    /// replace the original one when the disk could not be returned to a safe state.
    private func cleanUpFailedMount(of volume: NTFSVolume, restoreSystemMount: Bool) async -> MountError? {
        guard let mounts = await backendMounts() else {
            // Unknown whether anylinuxfs still holds the disk: never mount it a second
            // time on top of a possibly running VM.
            return .commandFailed(
                exitCode: nil,
                stderr: "The mount failed and NTFSQ could not check whether anylinuxfs still uses "
                    + "“\(volume.displayName)”. Do not unplug it: eject the disk, or run `anylinuxfs status` in Terminal."
            )
        }
        if let leftover = mounts.first(where: { $0.bsdName == volume.bsdName }) {
            do {
                try await releaseBackendMount(leftover, of: volume)
            } catch {
                return error
            }
        }
        if restoreSystemMount {
            try? await self.restoreSystemMount(of: volume)
        }
        return nil
    }

    // MARK: - Release and restore

    /// Unmounts the backend's file system (never forced), then waits until the backend
    /// no longer lists the instance: the driver has unmounted inside the VM, flushed
    /// and exited. If the instance lingers, asks it once to stop (never forced) and
    /// waits again. Succeeds only when the instance is confirmed gone by a readable
    /// list; then NTFSQ forgets its record of the mount.
    private func releaseBackendMount(_ mount: BackendMount, of volume: NTFSVolume) async throws(MountError) {
        if let mountPoint = mount.mountPoint, tableEntry(at: mountPoint) != nil {
            let unmount = Self.diskutil(["unmount", Self.path(mountPoint)])
            var result = try await commandRunner.run(unmount, timeout: diskutilTimeout)
            if !result.succeeded, tableEntry(at: mountPoint) != nil {
                if AnyLinuxFSBackend.mentionsBusy(AnyLinuxFSBackend.combinedOutput(result).lowercased()) {
                    throw .volumeBusy(volumeName: volume.displayName)
                }
                // The NFS mount may have been made as root; retry once with privileges.
                result = try await privilegedRunner.run(unmount)
                if !result.succeeded, tableEntry(at: mountPoint) != nil {
                    throw await diskutilError(result, volume: volume, defaultToBusy: true)
                }
            }
        }

        if await waitUntilReleased(volume, attempts: releaseAttempts) {
            records.remove(bsdName: volume.bsdName)
            return
        }

        let stop = try await commandRunner.run(backend.stopCommand(for: volume), timeout: diskutilTimeout)
        if await waitUntilReleased(volume, attempts: releaseAttempts) {
            records.remove(bsdName: volume.bsdName)
            return
        }

        if await !deviceExists(volume) {
            throw .deviceDisappeared(volumeName: volume.displayName)
        }
        throw .commandFailed(
            exitCode: stop.exitCode,
            stderr: "anylinuxfs did not confirm that it finished writing to “\(volume.displayName)”. "
                + "Do not unplug the disk. Run `anylinuxfs status` in Terminal to check.\n"
                + AnyLinuxFSBackend.combinedOutput(stop)
        )
    }

    /// Polls the backend until it no longer lists `volume`. An unreadable list counts
    /// as "not released yet".
    private func waitUntilReleased(_ volume: NTFSVolume, attempts: Int) async -> Bool {
        for attempt in 0..<attempts {
            if let mounts = await backendMounts(), !mounts.contains(where: { $0.bsdName == volume.bsdName }) {
                return true
            }
            if attempt + 1 < attempts {
                try? await Task.sleep(for: pollInterval)
            }
        }
        return false
    }

    private func restoreSystemMount(of volume: NTFSVolume) async throws(MountError) {
        guard systemMount(of: volume) == nil else { return }
        let result = try await commandRunner.run(
            Self.diskutil(["mount", "readOnly", volume.devicePath]),
            timeout: diskutilTimeout
        )
        guard !result.succeeded, systemMount(of: volume) == nil else { return }
        throw await diskutilError(result, volume: volume)
    }

    // MARK: - System state

    /// The backend's mounts, or `nil` if they cannot be determined.
    private func backendMounts() async -> [BackendMount]? {
        guard let result = try? await commandRunner.run(backend.activeMountsCommand, timeout: queryTimeout) else {
            return nil
        }
        return backend.activeMounts(from: result)
    }

    private func tableEntry(at mountPoint: URL) -> MountTableEntry? {
        VolumeAccessResolver.entry(at: mountPoint, in: mountTable.entries())
    }

    /// macOS's own mount of the partition (any type except the backend's NFS mount).
    private func systemMount(of volume: NTFSVolume) -> MountTableEntry? {
        VolumeAccessResolver.systemMount(of: volume.bsdName, in: mountTable.entries())
    }

    private func deviceExists(_ volume: NTFSVolume) async -> Bool {
        guard let result = try? await commandRunner.run(
            Self.diskutil(["info", volume.devicePath]),
            timeout: queryTimeout
        ) else {
            return true   // unknown: do not claim the device is gone
        }
        if result.succeeded { return true }
        let lower = AnyLinuxFSBackend.combinedOutput(result).lowercased()
        return !(lower.contains("could not find disk") || lower.contains("unable to find disk"))
    }

    private func diskutilError(_ result: CommandResult, volume: NTFSVolume, defaultToBusy: Bool = false) async -> MountError {
        let output = AnyLinuxFSBackend.combinedOutput(result)
        let lower = output.lowercased()
        let missing = AnyLinuxFSBackend.mentionsMissingDevice(lower, volume: volume)
        if missing { return .deviceDisappeared(volumeName: volume.displayName) }
        if await !deviceExists(volume) {
            return .deviceDisappeared(volumeName: volume.displayName)
        }
        if AnyLinuxFSBackend.mentionsBusy(lower) || defaultToBusy {
            return .volumeBusy(volumeName: volume.displayName)
        }
        return .commandFailed(exitCode: result.exitCode, stderr: output)
    }

    // MARK: - Label check (S1)

    /// Characters refused in a volume label. anylinuxfs may put the label inside a
    /// double-quoted `sh -c` string of its own (unconfirmed), where these would be
    /// interpreted. Remove this check once that is ruled out.
    static let unsafeLabelCharacters: Set<Character> = ["$", "`", "\"", "\\"]

    /// An error refusing `volume` when its label contains a character from
    /// `unsafeLabelCharacters` or a control character; `nil` otherwise.
    static func unsafeLabelError(_ volume: NTFSVolume) -> MountError? {
        let label = volume.volumeLabel
        let isUnsafe = label.contains { unsafeLabelCharacters.contains($0) }
            || label.unicodeScalars.contains { $0.properties.generalCategory == .control }
        guard isUnsafe else { return nil }
        let shown = String(String.UnicodeScalarView(label.unicodeScalars.map {
            $0.properties.generalCategory == .control ? "?" : $0
        }))
        return .commandFailed(
            exitCode: nil,
            stderr: "NTFSQ does not enable writing on a volume named “\(shown)”: names containing $, `, \", \\ "
                + "or control characters are not passed to the driver safely. Rename the volume (on Windows, "
                + "or with Disk Utility), then try again. Nothing was changed."
        )
    }

    // MARK: - Per-disk serialisation

    private var busyDisks: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    private func acquire(_ key: String) async {
        guard busyDisks.contains(key) else {
            busyDisks.insert(key)
            return
        }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
        // Ownership was handed over by `release`; `key` stays in `busyDisks`.
    }

    private func release(_ key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            busyDisks.remove(key)
        }
    }

    // MARK: - Helpers

    static func diskutil(_ arguments: [String]) -> PrivilegedCommand {
        PrivilegedCommand(executablePath: diskutilPath, arguments: arguments)
    }

    static func readWrite(_ volume: NTFSVolume, at mountPoint: URL) -> NTFSVolume {
        var updated = volume
        updated.access = .readWrite
        updated.mountPoint = mountPoint
        return updated
    }

    /// A value for a sibling partition, used only for its BSD name and messages.
    static func partition(_ bsdName: String, like volume: NTFSVolume) -> NTFSVolume {
        bsdName == volume.bsdName ? volume : NTFSVolume(bsdName: bsdName, mediaName: volume.mediaName)
    }

    /// The file system path of `url` without a trailing slash.
    static func path(_ url: URL) -> String {
        normalised(url.path(percentEncoded: false))
    }

    static func normalised(_ path: String) -> String {
        var path = path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
