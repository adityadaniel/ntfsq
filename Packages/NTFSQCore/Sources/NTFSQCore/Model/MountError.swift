import Foundation

/// A user-presentable failure from detecting, mounting, unmounting or ejecting a volume.
///
/// Every case has a short `title` (fits an alert headline) and a longer
/// `suggestion` (tells the user what to do next). Both are also exposed through
/// `LocalizedError` (`errorDescription`, `recoverySuggestion`). Volume-specific cases carry
/// the volume's `displayName` so messages can name it.
public enum MountError: Error, Sendable, Hashable, Codable {
    /// The mount backend (third-party NTFS driver) is missing or unusable.
    /// `missing` lists each component and its fix; it may be empty when unknown.
    case backendNotInstalled(backendName: String, missing: [MissingComponent])
    /// The user dismissed or cancelled the administrator password prompt.
    case cancelledByUser
    /// Windows hibernated the volume (Fast Startup or hibernation). Mounting it
    /// read-write would risk data loss, so NTFSQ refuses.
    case volumeHibernated(volumeName: String)
    /// The volume was not cleanly unmounted (its journal needs replaying or it needs a
    /// disk check). Mounting it read-write would risk data loss, so NTFSQ refuses.
    case volumeDirty(volumeName: String)
    /// The volume could not be unmounted because files on it are open.
    case volumeBusy(volumeName: String)
    /// The device was disconnected or is no longer present.
    case deviceDisappeared(volumeName: String)
    /// Any other failure. `exitCode` is the command's exit status, or `nil` if the
    /// command could not be started at all. `stderr` is the command's standard error
    /// (or a launch error message), unmodified.
    case commandFailed(exitCode: Int32?, stderr: String)

    /// Maximum number of characters of `stderr` included in `suggestion`.
    public static let maxPresentedStderrLength = 500

    /// Short headline for the UI.
    public var title: String {
        switch self {
        case .backendNotInstalled:
            "NTFS driver not installed"
        case .cancelledByUser:
            "Cancelled"
        case .volumeHibernated(let name):
            "“\(name)” is hibernated by Windows"
        case .volumeDirty(let name):
            "“\(name)” was not safely removed"
        case .volumeBusy(let name):
            "“\(name)” is in use"
        case .deviceDisappeared(let name):
            "“\(name)” is no longer connected"
        case .commandFailed:
            "The disk operation failed"
        }
    }

    /// Longer explanation and next step for the UI (the recovery suggestion).
    public var suggestion: String {
        switch self {
        case .backendNotInstalled(let backendName, let missing):
            if missing.isEmpty {
                return "\(backendName) is required to write to NTFS disks. Install it, then try again."
            }
            let fixes = missing.map { "• \($0.name): \($0.fix)" }.joined(separator: "\n")
            return "\(backendName) is required to write to NTFS disks. To fix this:\n\(fixes)"
        case .cancelledByUser:
            return "Administrator permission is needed to change how the disk is mounted. Nothing was changed."
        case .volumeHibernated:
            return "Windows left this disk in a hibernated state, usually because of Fast Startup. "
                + "Connect it to the Windows PC, turn off Fast Startup, and choose Shut Down (not Restart "
                + "or Sleep). The disk stays read-only until then to protect your data."
        case .volumeDirty:
            return "The disk was disconnected without being ejected, so it needs a check before it can be "
                + "written safely. Connect it to a Windows PC and run “chkdsk /f” on it, then eject it "
                + "properly. The disk stays read-only until then to protect your data."
        case .volumeBusy:
            return "Quit apps that are using files on this disk, close any Finder windows showing it, "
                + "and try again."
        case .deviceDisappeared:
            return "Reconnect the disk and try again. If it was unplugged while being written to, "
                + "check it on Windows with “chkdsk /f” before writing to it again."
        case .commandFailed(let exitCode, let stderr):
            let detail = Self.presentableStderr(stderr)
            let status = exitCode.map { "exit code \($0)" } ?? "the command could not be started"
            if detail.isEmpty {
                return "The driver reported no details (\(status)). Make sure the disk is connected and try again."
            }
            // No exit code: the text is NTFSQ's own explanation (a refusal, or a command
            // that could not run), not driver output.
            guard exitCode != nil else { return detail }
            return "The driver reported (\(status)):\n\(detail)"
        }
    }

    /// `stderr` trimmed of surrounding whitespace and truncated to
    /// `maxPresentedStderrLength` characters, with a trailing `…` when truncated.
    static func presentableStderr(_ stderr: String) -> String {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxPresentedStderrLength else { return trimmed }
        return String(trimmed.prefix(maxPresentedStderrLength)) + "…"
    }
}

extension MountError: LocalizedError {
    /// Same as `title`.
    public var errorDescription: String? { title }
    /// Same as `suggestion`.
    public var recoverySuggestion: String? { suggestion }
}
