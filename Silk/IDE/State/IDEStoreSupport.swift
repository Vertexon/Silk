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

// MARK: - Attached document bookmark & in-place saving

/// Persists a security-scoped bookmark for the active `.py` document and
/// handles coordinated in-place UTF-8 saves without reopening a save dialog.
nonisolated struct DocumentBookmarkStore: Sendable {
    private let suiteName: String?
    private let key: String

    init(suiteName: String? = nil, key: String = IDEPreferences.documentBookmark) {
        self.suiteName = suiteName
        self.key = key
    }

    private var defaults: UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    /// Saves a security-scoped bookmark for `url`. Call while security-scoped
    /// access to `url` is active (e.g. inside `fileImporter`/`fileExporter`
    /// completion or an active save).
    func saveBookmark(for url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif

        if let data = try? url.bookmarkData(
            options: options,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            defaults.set(data, forKey: key)
        } else if let fallback = try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            defaults.set(fallback, forKey: key)
        }
    }

    func clearBookmark() {
        defaults.removeObject(forKey: key)
    }

    /// Resolves the persisted bookmark and reads the file's UTF-8 contents.
    func restoreDocument() -> (url: URL, text: String)? {
        guard let data = defaults.data(forKey: key) else { return nil }

        var isStale = false
        #if os(macOS)
        let resolved: URL? = (try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )) ?? (try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ))
        #else
        let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif

        guard let url = resolved else {
            clearBookmark()
            return nil
        }

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let text = try? Self.readUTF8(from: url) else {
            clearBookmark()
            return nil
        }

        if isStale {
            saveBookmark(for: url)
        }
        return (url, text)
    }

    static func readUTF8(from url: URL) throws -> String {
        var coordinatorError: NSError?
        var readResult: Result<String, Error>?

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            readResult = Result {
                try String(contentsOf: coordinatedURL, encoding: .utf8)
            }
        }

        if let coordinatorError {
            throw coordinatorError
        }
        return try readResult?.get() ?? String(contentsOf: url, encoding: .utf8)
    }

    /// Writes `text` directly back to `url` in place using `NSFileCoordinator`.
    static func writeUTF8(_ text: String, to url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let payload = Data(text.utf8)
        var coordinatorError: NSError?
        var writeResult: Result<Void, Error>?

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { coordinatedURL in
            writeResult = Result {
                try payload.write(to: coordinatedURL, options: .atomic)
            }
        }

        if let coordinatorError {
            throw coordinatorError
        }
        if let writeResult {
            try writeResult.get()
        } else {
            try payload.write(to: url, options: .atomic)
        }
    }

    /// Returns `true` when a write failure means the attached URL is missing or
    /// no longer writable, so the app should fall back to presenting Save As.
    static func shouldFallbackToSaveDialog(for error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSCocoaErrorDomain else { return false }
        let fallbackCodes: Set<Int> = [
            NSFileNoSuchFileError,
            NSFileReadNoSuchFileError,
            NSFileWriteNoPermissionError,
            NSFileReadNoPermissionError,
            NSFileWriteVolumeReadOnlyError,
        ]
        return fallbackCodes.contains(nsError.code)
    }
}

// MARK: - Persisted workspace data files

/// Mirrors imported Workspace Files inside Application Support so files attached
/// to `/home/pyodide` survive Python restarts and app relaunches.
nonisolated struct WorkspaceFileStorage: Sendable {
    let directoryURL: URL

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    static var live: WorkspaceFileStorage? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return WorkspaceFileStorage(
            directoryURL: appSupport
                .appendingPathComponent("Silk", isDirectory: true)
                .appendingPathComponent("WorkspaceFiles", isDirectory: true)
        )
    }

    func save(named name: String, data: Data) {
        guard let target = safeFileURL(for: name) else { return }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        } catch {
            // Non-fatal: file still lives in the active Pyodide session.
        }
    }

    func delete(named name: String) {
        guard let target = safeFileURL(for: name) else { return }
        try? FileManager.default.removeItem(at: target)
    }

    func loadAll() -> [(name: String, data: Data)] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .compactMap { url in
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let data = try? Data(contentsOf: url)
                else { return nil }
                return (url.lastPathComponent, data)
            }
    }

    private func safeFileURL(for name: String) -> URL? {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\")
        else { return nil }
        return directoryURL.appendingPathComponent(name, isDirectory: false)
    }
}
