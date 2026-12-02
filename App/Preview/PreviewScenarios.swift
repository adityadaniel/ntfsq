import Foundation
import NTFSQCore
import SwiftUI

/// Scripted states for SwiftUI previews only. The app runs on the real services
/// (`AppDependencies.forApp()`).
enum PreviewScenario: String, CaseIterable, Sendable {
    case noDisks
    case oneReadOnlyDisk
    case oneReadWriteDisk
    case severalDisks
    case backendMissing
    case operationInProgress
    case errorShown
    case finishingWrites

    // MARK: Sample data

    /// A fixed DiskArbitration appearance time, shared by every sample volume.
    static let sampleAppearanceTime = Date(timeIntervalSinceReferenceDate: 817_734_994)

    static let sampleVolume = NTFSVolume(
        bsdName: "disk4s1",
        volumeLabel: "Windows Backup",
        volumeUUID: UUID(uuidString: "6B1E4A52-0C7F-4D0E-9A31-6E1D2F3B4C5D"),
        sizeBytes: 1_000_204_886_016,
        mediaName: "Samsung T7",
        isExternal: true,
        isRemovable: true,
        mountPoint: URL(filePath: "/Volumes/Windows Backup", directoryHint: .isDirectory),
        access: .readOnly,
        appearanceTime: sampleAppearanceTime
    )

    static let unlabelledUnmountedVolume = NTFSVolume(
        bsdName: "disk6s2",
        sizeBytes: 255_869_321_216,
        mediaName: "SanDisk Extreme",
        isExternal: true,
        isRemovable: true,
        access: .unmounted,
        appearanceTime: sampleAppearanceTime
    )

    static let photosVolume = NTFSVolume(
        bsdName: "disk5s1",
        volumeLabel: "Photos",
        sizeBytes: 2_000_398_934_016,
        mediaName: "WD Elements",
        isExternal: true,
        isRemovable: true,
        mountPoint: URL(filePath: "/Volumes/Photos", directoryHint: .isDirectory),
        access: .readOnly,
        appearanceTime: sampleAppearanceTime
    )

    static let sampleMissingComponents = [
        MissingComponent(
            name: "anylinuxfs",
            fix: "Install anylinuxfs with Homebrew: run `brew tap nohajc/anylinuxfs`, then "
                + "`brew install nohajc/anylinuxfs/anylinuxfs`. See https://github.com/nohajc/anylinuxfs."
        ),
        MissingComponent(
            name: "Linux root file system",
            fix: "Run `anylinuxfs init` once to download the small Linux system it uses."
        ),
    ]

    // MARK: Building

    func makeDependencies() -> AppDependencies {
        let world = makeWorld()
        return AppDependencies(monitor: FakeDiskMonitor(world: world), mounting: FakeVolumeMounting(world: world))
    }

    private func makeWorld() -> FakeDiskWorld {
        let sample = Self.sampleVolume
        switch self {
        case .noDisks:
            return FakeDiskWorld(volumes: [])
        case .oneReadOnlyDisk:
            return FakeDiskWorld(volumes: [sample])
        case .oneReadWriteDisk:
            return FakeDiskWorld(volumes: [sample], readWriteBSDNames: [sample.bsdName])
        case .severalDisks:
            return FakeDiskWorld(
                volumes: [sample, Self.photosVolume, Self.unlabelledUnmountedVolume],
                readWriteBSDNames: [Self.photosVolume.bsdName]
            )
        case .backendMissing:
            return FakeDiskWorld(
                volumes: [sample],
                script: .init(backend: .missing(Self.sampleMissingComponents))
            )
        case .operationInProgress:
            return FakeDiskWorld(volumes: [sample], script: .init(enableWriting: .hang))
        case .errorShown:
            return FakeDiskWorld(
                volumes: [sample],
                script: .init(enableWriting: .fail(.volumeHibernated(volumeName: sample.displayName)))
            )
        case .finishingWrites:
            return FakeDiskWorld(volumes: [sample, Self.photosVolume], heldBSDNames: [sample.bsdName])
        }
    }

    /// Brings `model` into this scenario's state through its normal API.
    @MainActor
    func prepare(_ model: AppModel) async {
        await model.loadOnce()
        switch self {
        case .operationInProgress, .errorShown:
            model.enableWriting(Self.sampleVolume)
        default:
            break
        }
    }
}

/// Hosts the menu bar window content for one scenario.
struct ScenarioPreview: View {
    let scenario: PreviewScenario
    @State private var model: AppModel

    init(_ scenario: PreviewScenario) {
        self.scenario = scenario
        _model = State(initialValue: AppModel(
            dependencies: scenario.makeDependencies(),
            defaults: UserDefaults(suiteName: "dev.ntfsq.app.previews") ?? .standard
        ))
    }

    var body: some View {
        MenuContentView(model: model)
            .task { await scenario.prepare(model) }
    }
}

#Preview("No disks") { ScenarioPreview(.noDisks) }
#Preview("One read-only disk") { ScenarioPreview(.oneReadOnlyDisk) }
#Preview("One read-write disk") { ScenarioPreview(.oneReadWriteDisk) }
#Preview("Several disks") { ScenarioPreview(.severalDisks) }
#Preview("Backend missing") { ScenarioPreview(.backendMissing) }
#Preview("Operation in progress") { ScenarioPreview(.operationInProgress) }
#Preview("Error shown") { ScenarioPreview(.errorShown) }
#Preview("Finishing writes") { ScenarioPreview(.finishingWrites) }
