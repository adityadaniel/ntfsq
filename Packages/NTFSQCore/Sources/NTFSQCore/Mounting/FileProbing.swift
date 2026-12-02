import Foundation

/// Read-only file system queries a backend's status check needs. Behind a protocol so
/// tests describe an installation without touching the real disk.
public protocol FileProbing: Sendable {
    /// `true` if `path` exists and is executable by the current user.
    func isExecutableFile(atPath path: String) -> Bool
    /// The UTF-8 contents of the file at `path`, or `nil` if it cannot be read.
    func contentsOfFile(atPath path: String) -> String?
    /// `path` with every symbolic link resolved.
    func resolvingSymlinks(inPath path: String) -> String
}

/// `FileProbing` backed by `FileManager`.
public struct LocalFileProbe: FileProbing {
    public init() {}

    public func isExecutableFile(atPath path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    public func contentsOfFile(atPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func resolvingSymlinks(inPath path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
    }
}
