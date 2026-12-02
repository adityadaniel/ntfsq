import Foundation

/// Pulls copyable commands and links out of a `MissingComponent.fix` sentence.
///
/// `MissingComponent` has no structured command field, so commands are recognised in
/// the text: every `` `backtick` `` span, or failing that every quoted span (“…” or "…")
/// that starts with a known command-line tool.
enum InstallInstructions {
    private static let commandTools: Set<String> = ["brew", "anylinuxfs", "sudo", "xcode-select", "softwareupdate"]

    static func commands(in fix: String) -> [String] {
        let backticked = spans(in: fix, open: "`", close: "`")
        if !backticked.isEmpty { return unique(backticked) }
        let quoted = spans(in: fix, open: "“", close: "”") + spans(in: fix, open: "\"", close: "\"")
        return unique(quoted.filter { span in
            guard let tool = span.split(separator: " ").first else { return false }
            return commandTools.contains(String(tool))
        })
    }

    static func links(in fix: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(fix.startIndex..., in: fix)
        let urls = detector.matches(in: fix, range: range).compactMap(\.url)
        return urls.filter { $0.scheme == "https" || $0.scheme == "http" }
    }

    private static func spans(in text: String, open: Character, close: Character) -> [String] {
        var result: [String] = []
        var current: String?
        for character in text {
            if var span = current {
                if character == close {
                    let trimmed = span.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { result.append(trimmed) }
                    current = nil
                } else {
                    span.append(character)
                    current = span
                }
            } else if character == open {
                current = ""
            }
        }
        return result
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0).inserted }
    }
}
