import AppKit
import Foundation
import NTFSQCore
import Observation

/// UI state for the menu bar window, driven only by `DiskMonitoring` and `VolumeMounting`.
///
/// Data flow:
/// - The monitor's latest snapshot is stored as `rawVolumes`. The monitor never reports
///   `.readWrite` or `.held`, so `volumes` is that snapshot resolved against
///   `VolumeMounting.backendSnapshot()` by `VolumeAccessResolver` (the same rule
///   `ntfsq-cli` and `MountService` use).
/// - `backendSnapshot()` has no change stream, so it is re-queried after every snapshot,
///   after every operation returns or throws, on every window open, and every
///   `liveRefreshInterval` while any volume is read-write or held.
/// - Operations are started from the UI and run in a main-actor `Task`. At most one runs
///   per volume, none runs on a volume while its whole disk is being ejected, and none
///   runs on a held volume.
@MainActor
@Observable
final class AppModel {
    /// A long-running action on one volume.
    enum Operation: Sendable, Hashable {
        case enablingWriting
        case makingReadOnly
        case ejecting

        /// Shown next to the progress indicator that replaces the row's actions.
        var progressText: String {
            switch self {
            case .enablingWriting: "Enabling writing…"
            case .makingReadOnly: "Making read-only…"
            case .ejecting: "Ejecting…"
            }
        }
    }

    /// What the menu bar icon shows, in priority order: busy beats read-write beats
    /// read-only beats no disk.
    enum MenuBarState: Sendable, Hashable {
        case noDisks
        case readOnly
        case readWrite
        case busy

        var symbolName: String {
            switch self {
            case .noDisks: "externaldrive"
            case .readOnly: "externaldrive.fill"
            case .readWrite: "externaldrive.fill.badge.checkmark"
            case .busy: "arrow.triangle.2.circlepath"
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .noDisks: "NTFSQ, no NTFS disks connected"
            case .readOnly: "NTFSQ, NTFS disk connected, read-only"
            case .readWrite: "NTFSQ, NTFS disk writable"
            case .busy: "NTFSQ, disk operation in progress"
            }
        }
    }

    /// `UserDefaults` key of the "Enable writing automatically" setting.
    static let enablesWritingAutomaticallyKey = "EnableWritingAutomatically"

    /// How often the backend is re-queried while a volume is read-write or held, so the
    /// menu follows a Finder eject, a finished flush or a pulled disk without reopening.
    static let liveRefreshInterval: Duration = .seconds(3)

    // MARK: Observable state

    /// NTFS volumes to show, with the backend resolved over the monitor's snapshot.
    private(set) var volumes: [NTFSVolume] = []
    /// `false` until the first snapshot arrives, so the UI does not flash the empty state.
    private(set) var hasLoadedVolumes = false
    /// The driver status, or `nil` before the first check finished.
    private(set) var backendStatus: BackendStatus?
    private(set) var isCheckingBackend = false
    /// Running operations, keyed by `bsdName`.
    private(set) var operations: [String: Operation] = [:]
    /// The last failure per volume, keyed by `bsdName`. Cleared when the user dismisses
    /// it, when a new operation starts on the volume, or when the volume disappears.
    private(set) var errors: [String: MountError] = [:]
    /// Display name of the volume whose eject call last returned successfully.
    private(set) var ejectedVolumeName: String?

    /// "Enable writing automatically when a disk is connected". Off by default.
    var enablesWritingAutomatically: Bool {
        didSet { defaults.set(enablesWritingAutomatically, forKey: Self.enablesWritingAutomaticallyKey) }
    }

    // MARK: Private state

    @ObservationIgnored private let monitor: any DiskMonitoring
    @ObservationIgnored private let mounting: any VolumeMounting
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    /// Latest monitor snapshot, unmodified.
    @ObservationIgnored private var rawVolumes: [NTFSVolume] = []
    /// Latest result of `VolumeMounting.backendSnapshot()`, or `nil` before the first.
    @ObservationIgnored private var backend: BackendSnapshot?
    /// Increments per `backendSnapshot()` query so a slow, older answer never overwrites
    /// a newer one.
    @ObservationIgnored private var backendQueryGeneration = 0
    /// Re-queries the backend while `VolumeAccessResolver.needsLiveRefresh(volumes)`.
    @ObservationIgnored private var liveRefreshTask: Task<Void, Never>?
    /// `bsdName`s whose current connection needs no automatic enable any more: present at
    /// launch, connected while the setting was off, already writable, already attempted,
    /// or touched by the user. An entry is removed only when the volume disappears, so a
    /// failed or cancelled attempt is never retried for the same connection.
    @ObservationIgnored private var handledConnections: Set<String> = []
    @ObservationIgnored private var hasReceivedSnapshot = false
    @ObservationIgnored private var isRefreshingForWindowOpen = false

    init(dependencies: AppDependencies, defaults: UserDefaults = .standard) {
        monitor = dependencies.monitor
        mounting = dependencies.mounting
        self.defaults = defaults
        enablesWritingAutomatically = defaults.bool(forKey: Self.enablesWritingAutomaticallyKey)
    }

    // MARK: Lifecycle

    /// Starts following the monitor and checks the driver. Call once at launch, before
    /// the window is ever opened, so the icon and automatic enabling work from the start.
    /// Calling it again does nothing.
    func start() {
        guard monitorTask == nil else { return }
        let snapshots = monitor.volumeSnapshots()
        monitorTask = Task {
            for await snapshot in snapshots {
                await self.receive(snapshot)
            }
        }
        refreshBackendStatus()
    }

    /// Loads one snapshot and the driver status without subscribing. For previews.
    func loadOnce() async {
        await receive(await monitor.currentVolumes())
        await checkBackendStatus()
    }

    // MARK: Queries for the views

    func operation(for volume: NTFSVolume) -> Operation? {
        operations[volume.bsdName]
    }

    func error(for volume: NTFSVolume) -> MountError? {
        errors[volume.bsdName]
    }

    /// `true` while the backend is known to be missing; enabling writing would only fail.
    var isBackendMissing: Bool {
        if case .missing = backendStatus { return true }
        return false
    }

    var menuBarState: MenuBarState {
        if !operations.isEmpty { return .busy }
        // A held volume is still being written to (or cannot be vouched for): never
        // show it as a plain read-only or idle disk.
        if volumes.contains(where: { $0.access == .held }) { return .busy }
        if volumes.contains(where: { $0.access.isWritable }) { return .readWrite }
        if !volumes.isEmpty { return .readOnly }
        return .noDisks
    }

    /// `true` when at least one volume is mounted read-write. Such mounts belong to the
    /// anylinuxfs VM, not to NTFSQ, so they stay writable after NTFSQ quits.
    var hasWritableVolumes: Bool {
        volumes.contains { $0.access.isWritable }
    }

    /// `false` while the volume is held: its error may be the only thing saying "do not
    /// unplug", so it stays until the backend no longer lists the volume.
    func canDismissError(for volume: NTFSVolume) -> Bool {
        current(volume).access.allowsDismissingErrors
    }

    /// `true` if no operation may start on `volume` right now.
    func isBusy(_ volume: NTFSVolume) -> Bool {
        if operations[volume.bsdName] != nil { return true }
        if current(volume).access == .held { return true }
        // Ejecting a partition ejects the whole disk, so its siblings are busy too.
        return operations.contains { bsdName, operation in
            operation == .ejecting && Self.wholeDisk(of: bsdName) == volume.wholeDiskBSDName
        }
    }

    // MARK: Actions

    func enableWriting(_ volume: NTFSVolume) {
        perform(.enablingWriting, on: volume, automatic: false)
    }

    func makeReadOnly(_ volume: NTFSVolume) {
        perform(.makingReadOnly, on: volume, automatic: false)
    }

    func eject(_ volume: NTFSVolume) {
        perform(.ejecting, on: volume, automatic: false)
    }

    /// Opens the volume's mount point in Finder. Does nothing when it is not mounted.
    func showInFinder(_ volume: NTFSVolume) {
        guard let mountPoint = current(volume).mountPoint else { return }
        NSWorkspace.shared.open(mountPoint)
    }

    /// Call whenever the menu bar window opens. Catches up with changes made outside
    /// NTFSQ that produce no monitor snapshot: a writable mount unmounted or ejected in
    /// Finder (its NFS share is invisible to the NTFS monitor, so the snapshot does not
    /// change), and driver components installed in Terminal. Safe to call repeatedly;
    /// a call while the previous one is still running is ignored.
    func menuWindowDidOpen() {
        refreshBackendStatus()
        guard !isRefreshingForWindowOpen else { return }
        isRefreshingForWindowOpen = true
        Task {
            await refreshBackend()
            isRefreshingForWindowOpen = false
        }
    }

    /// Re-checks the driver ("Check Again"). Does nothing while a check is running.
    func refreshBackendStatus() {
        guard !isCheckingBackend else { return }
        isCheckingBackend = true
        Task { await checkBackendStatus() }
    }

    /// Sets `isCheckingBackend` itself, so a second "Check Again" while this runs is ignored.
    private func checkBackendStatus() async {
        isCheckingBackend = true
        defer { isCheckingBackend = false }
        backendStatus = await mounting.backendStatus()
    }

    func dismissError(for volume: NTFSVolume) {
        guard canDismissError(for: volume) else { return }
        errors[volume.bsdName] = nil
    }

    func dismissEjectNotice() {
        ejectedVolumeName = nil
    }

    // MARK: Snapshot handling

    private func receive(_ snapshot: [NTFSVolume]) async {
        rawVolumes = snapshot
        let present = Set(snapshot.map(\.bsdName))
        if errors.keys.contains(where: { !present.contains($0) }) {
            errors = errors.filter { present.contains($0.key) }
        }
        handledConnections.formIntersection(present)
        publishVolumes()
        if !hasLoadedVolumes { hasLoadedVolumes = true }

        await refreshBackend()

        if !hasReceivedSnapshot {
            // Disks already connected at launch were not "connected" while NTFSQ was
            // watching, so they never trigger an automatic admin prompt.
            hasReceivedSnapshot = true
            handledConnections.formUnion(rawVolumes.map(\.bsdName))
        }
        enableWritingOnNewConnections()
    }

    /// Re-queries the backend and resolves it over the latest snapshot.
    private func refreshBackend() async {
        backendQueryGeneration += 1
        let generation = backendQueryGeneration
        let snapshot = await mounting.backendSnapshot()
        guard generation == backendQueryGeneration else { return }
        backend = snapshot
        publishVolumes()
    }

    /// Rebuilds `volumes` from the stored snapshot as it is now (not a copy captured
    /// before an `await`), then starts or stops the live refresh.
    private func publishVolumes() {
        let resolved = backend.map {
            VolumeAccessResolver.resolve(rawVolumes, backend: $0, previous: volumes)
        } ?? rawVolumes
        if resolved != volumes {
            volumes = resolved
        }
        updateLiveRefresh()
    }

    /// Polls the backend while something can change without a disk event; no timer
    /// otherwise.
    private func updateLiveRefresh() {
        if VolumeAccessResolver.needsLiveRefresh(volumes) {
            guard liveRefreshTask == nil else { return }
            liveRefreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.liveRefreshInterval)
                    guard !Task.isCancelled, let self else { return }
                    await self.refreshBackend()
                }
            }
        } else {
            liveRefreshTask?.cancel()
            liveRefreshTask = nil
        }
    }

    /// Implements the automatic setting: each volume gets at most one automatic attempt
    /// per connection, made the first time it is seen read-only after it was connected.
    private func enableWritingOnNewConnections() {
        for volume in volumes where !handledConnections.contains(volume.bsdName) {
            if !enablesWritingAutomatically || volume.access == .readWrite {
                handledConnections.insert(volume.bsdName)
                continue
            }
            // Still `.unmounted`: macOS usually mounts it read-only a moment later.
            guard volume.access == .readOnly, !isBusy(volume) else { continue }
            perform(.enablingWriting, on: volume, automatic: true)
        }
    }

    // MARK: Operations

    private func perform(_ operation: Operation, on volume: NTFSVolume, automatic: Bool) {
        let target = current(volume)
        guard !isBusy(target) else { return }
        if operation == .ejecting {
            let disk = target.wholeDiskBSDName
            guard !operations.keys.contains(where: { Self.wholeDisk(of: $0) == disk }) else { return }
        }

        // Once anything was tried on this connection, never auto-enable it again.
        handledConnections.insert(target.bsdName)
        operations[target.bsdName] = operation
        errors[target.bsdName] = nil

        Task {
            let failure = await self.run(operation, on: target)
            await self.refreshBackend()
            self.operations[target.bsdName] = nil
            self.finish(operation, on: target, failure: failure, automatic: automatic)
        }
    }

    /// Calls the service and returns the error it threw, if any.
    private func run(_ operation: Operation, on volume: NTFSVolume) async -> MountError? {
        do throws(MountError) {
            switch operation {
            case .enablingWriting:
                // The re-query that follows shows the result; only the resolver may
                // mark a volume read-write.
                _ = try await mounting.enableWriting(on: volume)
            case .makingReadOnly:
                try await mounting.revertToReadOnly(volume)
            case .ejecting:
                try await mounting.eject(volume)
            }
            return nil
        } catch {
            return error
        }
    }

    private func finish(_ operation: Operation, on volume: NTFSVolume, failure: MountError?, automatic: Bool) {
        guard let failure else {
            if operation == .ejecting {
                // Only ever claimed after the eject call returned successfully.
                ejectedVolumeName = volume.displayName
            }
            return
        }
        if case .backendNotInstalled = failure {
            refreshBackendStatus()
        }
        // The user knows they cancelled their own action. An automatic attempt they
        // cancelled is explained, because they may not know why the prompt appeared.
        if failure == .cancelledByUser && !automatic { return }
        // A volume that disappeared meanwhile has no row to show the error on.
        guard rawVolumes.contains(where: { $0.bsdName == volume.bsdName }) else { return }
        errors[volume.bsdName] = failure
    }

    // MARK: Helpers

    /// The latest merged copy of `volume`, or `volume` itself if it is no longer listed.
    private func current(_ volume: NTFSVolume) -> NTFSVolume {
        volumes.first { $0.bsdName == volume.bsdName } ?? volume
    }

    private static func wholeDisk(of bsdName: String) -> String {
        NTFSVolume(bsdName: bsdName).wholeDiskBSDName
    }
}
