import Foundation
import Testing
@testable import NTFSQCore

@Suite("MountError")
struct MountErrorTests {
    static let allCases: [MountError] = [
        .backendNotInstalled(backendName: "ntfs-3g", missing: []),
        .backendNotInstalled(
            backendName: "ntfs-3g",
            missing: [MissingComponent(name: "macFUSE", fix: "Install macFUSE.")]
        ),
        .cancelledByUser,
        .volumeHibernated(volumeName: "Backup"),
        .volumeDirty(volumeName: "Backup"),
        .volumeBusy(volumeName: "Backup"),
        .deviceDisappeared(volumeName: "Backup"),
        .commandFailed(exitCode: 1, stderr: "boom"),
        .commandFailed(exitCode: nil, stderr: ""),
    ]

    @Test(arguments: allCases)
    func everyCaseHasTitleAndSuggestion(error: MountError) {
        #expect(!error.title.isEmpty)
        #expect(!error.suggestion.isEmpty)
        #expect(error.errorDescription == error.title)
        #expect(error.recoverySuggestion == error.suggestion)
        #expect(error.localizedDescription == error.title)
    }

    @Test func volumeCasesNameTheVolume() {
        for error: MountError in [
            .volumeHibernated(volumeName: "Backup"),
            .volumeDirty(volumeName: "Backup"),
            .volumeBusy(volumeName: "Backup"),
            .deviceDisappeared(volumeName: "Backup"),
        ] {
            #expect(error.title.contains("Backup"))
        }
    }

    @Test func hibernatedAndDirtyGiveDifferentAdvice() {
        let hibernated = MountError.volumeHibernated(volumeName: "Backup")
        let dirty = MountError.volumeDirty(volumeName: "Backup")
        #expect(hibernated != dirty)
        #expect(hibernated.suggestion.contains("Fast Startup"))
        #expect(dirty.suggestion.contains("chkdsk"))
    }

    @Test func backendNotInstalledListsEachFix() {
        let error = MountError.backendNotInstalled(
            backendName: "ntfs-3g",
            missing: [
                MissingComponent(name: "macFUSE", fix: "Install macFUSE."),
                MissingComponent(name: "ntfs-3g", fix: "Install ntfs-3g."),
            ]
        )
        #expect(error.suggestion.contains("macFUSE: Install macFUSE."))
        #expect(error.suggestion.contains("ntfs-3g: Install ntfs-3g."))
    }

    @Test func commandFailedSurfacesTrimmedStderrAndExitCode() {
        let error = MountError.commandFailed(exitCode: 21, stderr: "\n  fuse: device not found  \n")
        #expect(error.suggestion.contains("fuse: device not found"))
        #expect(error.suggestion.contains("exit code 21"))
        #expect(!error.suggestion.hasSuffix("\n"))
    }

    @Test func commandFailedWithoutDetails() {
        let error = MountError.commandFailed(exitCode: nil, stderr: "  ")
        #expect(error.suggestion.contains("could not be started"))
    }

    @Test func longStderrIsTruncated() {
        let long = String(repeating: "x", count: MountError.maxPresentedStderrLength + 100)
        let presented = MountError.presentableStderr(long)
        #expect(presented.count == MountError.maxPresentedStderrLength + 1)
        #expect(presented.hasSuffix("…"))
        #expect(MountError.presentableStderr("short") == "short")
    }

    @Test func hashableAndCodable() throws {
        #expect(Set(Self.allCases).count == Self.allCases.count)
        let decoded = try JSONDecoder().decode(
            [MountError].self,
            from: JSONEncoder().encode(Self.allCases)
        )
        #expect(decoded == Self.allCases)
    }

    @Test func canBeCaughtAsTypedError() async {
        func fail() async throws(MountError) { throw .cancelledByUser }
        do {
            try await fail()
            Issue.record("expected a throw")
        } catch {
            #expect(error == .cancelledByUser)
        }
    }
}

@Suite("BackendStatus")
struct BackendStatusTests {
    @Test func readyHasNoMissingComponents() {
        #expect(BackendStatus.ready.isReady)
        #expect(BackendStatus.ready.missingComponents.isEmpty)
    }

    @Test func missingListsComponents() throws {
        let component = MissingComponent(name: "macFUSE", fix: "Install macFUSE.")
        let status = BackendStatus.missing([component])
        #expect(!status.isReady)
        #expect(status.missingComponents == [component])
        #expect(component.id == "macFUSE")
        let decoded = try JSONDecoder().decode(BackendStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded == status)
    }
}
