import NTFSQCore

/// The services `AppModel` runs on. This file is the app's only composition point.
struct AppDependencies: Sendable {
    /// Reports NTFS partitions (never `.readWrite`).
    let monitor: any DiskMonitoring
    /// Mounts, unmounts and ejects; the only source of `.readWrite`.
    let mounting: any VolumeMounting

    /// The dependencies the running app uses: the real DiskArbitration monitor and the
    /// real anylinuxfs mount service, both with their production defaults. The scripted
    /// fakes in `App/Preview/` are used only by previews (`PreviewScenario`).
    static func forApp() -> AppDependencies {
        AppDependencies(monitor: DiskArbitrationMonitor(), mounting: MountService())
    }
}
