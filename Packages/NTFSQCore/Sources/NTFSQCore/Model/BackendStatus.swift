/// One piece a mount backend needs that is not present or not usable,
/// together with what the user must do about it.
public struct MissingComponent: Sendable, Hashable, Codable, Identifiable {
    /// Short name of the component, for example `macFUSE` or `ntfs-3g`. Unique within
    /// one `BackendStatus`.
    public var name: String
    /// Human-readable instruction that fixes it, written as a full sentence for the UI.
    public var fix: String

    public init(name: String, fix: String) {
        self.name = name
        self.fix = fix
    }

    public var id: String { name }
}

/// Whether a `MountBackend` can be used right now.
public enum BackendStatus: Sendable, Hashable, Codable {
    /// Every component is present; mounts may be attempted.
    case ready
    /// The backend cannot be used. The array lists each specific missing or unusable
    /// component and is never empty.
    case missing([MissingComponent])

    /// `true` for `.ready`.
    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    /// The missing components; empty for `.ready`.
    public var missingComponents: [MissingComponent] {
        switch self {
        case .ready: []
        case .missing(let components): components
        }
    }
}
