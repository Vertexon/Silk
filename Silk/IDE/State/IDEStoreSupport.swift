import Foundation

/// Buffers streaming stdout/stderr chunks into discrete console lines with a bounded ring size.
nonisolated struct ConsoleBuffer: Sendable {
    private(set) var lines: [ConsoleLine] = []
    private var stdoutBuffer = ""
    private var stderrBuffer = ""
    let maxLines: Int

    init(maxLines: Int = 2_000) {
        self.maxLines = max(1, maxLines)
    }

    var joinedText: String {
        lines.map(\.text).joined(separator: "\n")
    }

    mutating func append(_ level: ConsoleLineLevel, _ text: String, timestamp: Date = .now) {
        lines.append(ConsoleLine(level: level, text: text, timestamp: timestamp))
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    mutating func appendOutput(_ text: String, isError: Bool) {
        var buffer = isError ? stderrBuffer : stdoutBuffer
        buffer += text

        var parts = buffer.components(separatedBy: "\n")
        let remainder = parts.removeLast()
        for line in parts where !line.isEmpty {
            append(isError ? .stderr : .stdout, line)
        }

        if isError {
            stderrBuffer = remainder
        } else {
            stdoutBuffer = remainder
        }
    }

    mutating func flush() {
        if !stdoutBuffer.isEmpty {
            append(.stdout, stdoutBuffer)
            stdoutBuffer = ""
        }
        if !stderrBuffer.isEmpty {
            append(.stderr, stderrBuffer)
            stderrBuffer = ""
        }
    }

    mutating func clear() {
        lines.removeAll()
        stdoutBuffer = ""
        stderrBuffer = ""
    }

    mutating func replaceLines(_ newLines: [ConsoleLine]) {
        lines = Array(newLines.suffix(maxLines))
        stdoutBuffer = ""
        stderrBuffer = ""
    }
}

/// Parses Python tracebacks produced by Pyodide to map failures back to editor lines.
nonisolated enum TracebackParser {
    private static let cellPatterns: [NSRegularExpression] = [
        #"<silk-cell>", line (\d+)"#,
        #"<spyder-cell>", line (\d+)"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let genericLinePattern = try? NSRegularExpression(pattern: #"line (\d+)"#)

    /// Returns the 1-based document line number of the deepest user-cell frame in `message`.
    static func parseErrorLine(in message: String, startLine: Int = 1) -> Int? {
        let baseLine = max(1, startLine)
        let fullRange = NSRange(message.startIndex..., in: message)

        for regex in cellPatterns {
            let matches = regex.matches(in: message, options: [], range: fullRange)
            if let last = matches.last,
               let range = Range(last.range(at: 1), in: message),
               let localLine = Int(message[range]) {
                return max(1, baseLine + localLine - 1)
            }
        }

        if let regex = genericLinePattern,
           let match = regex.firstMatch(in: message, options: [], range: fullRange),
           let range = Range(match.range(at: 1), in: message),
           let localLine = Int(message[range]) {
            return max(1, baseLine + localLine - 1)
        }

        return nil
    }

    /// Pyodide cannot read the host Files app directly, so missing paths are a common first-run error.
    static func isMissingFileError(_ message: String) -> Bool {
        message.contains("FileNotFoundError") || message.contains("No such file or directory")
    }

    /// Computes a lightweight hash of the import statements in `source` so the
    /// symbol documentation cache invalidates when import aliases change.
    static func importFingerprint(for source: String) -> Int {
        var hasher = Hasher()
        source.enumerateLines { line, _ in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("import ") || trimmed.hasPrefix("from ") {
                hasher.combine(trimmed)
            }
        }
        return hasher.finalize()
    }
}
