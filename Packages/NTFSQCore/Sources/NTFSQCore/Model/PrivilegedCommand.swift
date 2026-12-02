import Foundation

/// One command to run, as an executable plus an argument vector. Never a joined
/// string: arguments are kept separate so no shell interprets them unless a runner
/// explicitly renders `shellCommandLine`.
public struct PrivilegedCommand: Sendable, Hashable, Codable {
    /// Absolute path of the executable, for example `/usr/sbin/diskutil`.
    public var executablePath: String
    /// Arguments, not including the executable itself.
    public var arguments: [String]
    /// Environment variables the command needs set, or `nil` to leave the environment
    /// to the runner. A runner that honours this passes exactly these variables (for
    /// `shellCommandLine`, as an `/usr/bin/env -i` prefix).
    public var environment: [String: String]?

    public init(executablePath: String, arguments: [String] = [], environment: [String: String]? = nil) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
    }

    /// The command as one POSIX `sh` command line in which every word, including the
    /// executable, is single-quoted, so spaces, quotes, `$`, globs and other
    /// metacharacters are passed literally. An empty argument is kept as `''`.
    /// Embedded single quotes are written as `'\''`.
    ///
    /// When `environment` is set the line starts with `'/usr/bin/env' '-i'` followed by
    /// one quoted `NAME=value` word per variable, sorted by name, so the command runs
    /// with exactly that environment and nothing inherited.
    public var shellCommandLine: String {
        var words: [String] = []
        if let environment {
            words += ["/usr/bin/env", "-i"]
            words += environment.keys.sorted().map { "\($0)=\(environment[$0] ?? "")" }
        }
        words.append(executablePath)
        words += arguments
        return words.map(Self.shellQuoted).joined(separator: " ")
    }

    /// `word` wrapped in single quotes for POSIX `sh`, with each embedded `'`
    /// written as `'\''`.
    public static func shellQuoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

/// What a finished command produced.
public struct CommandResult: Sendable, Hashable, Codable {
    /// The process exit status. `0` means success.
    public var exitCode: Int32
    /// Everything the command wrote to standard output, decoded as UTF-8.
    public var standardOutput: String
    /// Everything the command wrote to standard error, decoded as UTF-8.
    public var standardError: String

    public init(exitCode: Int32, standardOutput: String = "", standardError: String = "") {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    /// `true` when `exitCode` is `0`.
    public var succeeded: Bool { exitCode == 0 }
}
