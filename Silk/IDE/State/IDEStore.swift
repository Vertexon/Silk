import Foundation
import Observation

/// Single source of truth for the IDE: document text, runtime status, console,
/// variables and figures. Views observe it through SwiftUI's environment.
@MainActor
@Observable
final class IDEStore {
    // MARK: Observable state

    var source: String {
        didSet {
            lineCount = source.logicalLineCount
            hasUnsavedChanges = source != savedSource
        }
    }

    var savedSource: String {
        didSet {
            hasUnsavedChanges = source != savedSource
        }
    }

    private(set) var lineCount: Int
    private(set) var hasUnsavedChanges = false

    var variables: [PythonVariable] = []
    var plots: [PlotSnapshot] = []
    private var consoleBuffer = ConsoleBuffer(maxLines: 2_000)
    var runtime: RuntimeState = .idle
    var isExecuting = false
    var isRefreshingWorkspace = false
    var cursor = EditorCursor()
    var selectedTab: InspectorTab = .console
    var runSequence = 0
    var documentName = "temp.py"
    var documentURL: URL?
    var documentError: String?
    var errorLine: Int?
    var lastErrorMessage: String?
    var files: [WorkspaceFile] = []
    var isLoadingFiles = false
    var fileError: String?
    var isPresentingOpenDocument = false
    var isPresentingSaveDocument = false
    var isPresentingWorkspaceFiles = false
    var isPresentingPrivacyPolicy = false
    var variableSortOption: VariableSortOption = .name
    var variableSortAscending = true
    var hiddenVariableBarActions: VariableBarHiddenActions = []

    /// `false` in previews and unit tests so no WebKit process is started.
    let usesLiveRuntime: Bool

    // MARK: Private state

    private struct DocumentationCacheKey: Hashable {
        let symbol: String
        let runSequence: Int
        let importFingerprint: Int
    }

    @ObservationIgnored let engine: PyodideEngine
    @ObservationIgnored private let documentBookmarkStore: DocumentBookmarkStore?
    @ObservationIgnored private let workspaceFileStorage: WorkspaceFileStorage?
    @ObservationIgnored private let maxPlots = 24
    @ObservationIgnored private var plotGeneration = 0
    @ObservationIgnored private var documentationCache: [DocumentationCacheKey: SymbolHelp] = [:]
    @ObservationIgnored private var lastRunStartLine = 1
    @ObservationIgnored private static let maxFileBytes = 16 * 1024 * 1024

    // MARK: Init

    init(
        bootsAutomatically: Bool = true,
        configuration: PyodideConfiguration? = nil,
        documentBookmarkStore: DocumentBookmarkStore? = nil,
        workspaceFileStorage: WorkspaceFileStorage? = nil
    ) {
        IDEPreferences.migrateIfNeeded()
        self.usesLiveRuntime = bootsAutomatically
        self.engine = PyodideEngine(configuration: configuration ?? .live)
        let resolvedBookmarkStore = documentBookmarkStore ?? (bootsAutomatically ? DocumentBookmarkStore() : nil)
        self.documentBookmarkStore = resolvedBookmarkStore
        self.workspaceFileStorage = workspaceFileStorage ?? (bootsAutomatically ? WorkspaceFileStorage.live : nil)

        if let restored = resolvedBookmarkStore?.restoreDocument() {
            self.source = restored.text
            self.savedSource = restored.text
            self.documentName = restored.url.lastPathComponent
            self.documentURL = restored.url
            self.lineCount = restored.text.logicalLineCount
            self.hasUnsavedChanges = false
        } else {
            self.source = Self.starterSource
            self.savedSource = Self.starterSource
            self.lineCount = Self.starterSource.logicalLineCount
            self.hasUnsavedChanges = false
        }

        if bootsAutomatically {
            engine.onEvent = { [weak self] event in
                self?.handle(event)
            }
            engine.start()
            runtime = .booting(detail: "Loading Python runtime...")
        } else {
            runtime = .ready(version: "3.14.0", packages: ["numpy", "matplotlib"])
            seedPreviewContent()
        }
    }

    // MARK: Derived state

    var console: [ConsoleLine] { consoleBuffer.lines }

    var consoleText: String { consoleBuffer.joinedText }

    // MARK: Commands

    func runAll() {
        execute(source, startLine: 1)
    }

    /// Runs the selected text when there is a selection, otherwise the line
    /// containing the caret (Spyder's F9 behaviour).
    func runLineOrSelection() {
        if cursor.hasSelection {
            // `cursor.line` is the 1-based line of `selectedRange.location` (start of selection).
            execute(cursor.selectedText, startLine: cursor.line)
            return
        }

        guard let line = source.line(number: cursor.line) else { return }
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        execute(line, startLine: cursor.line)
    }

    func refreshWorkspace() {
        guard runtime.isReady, !isRefreshingWorkspace else { return }
        isRefreshingWorkspace = true
        engine.refreshWorkspace(requestId: "workspace-\(runSequence)")

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.isRefreshingWorkspace else { return }
            self.isRefreshingWorkspace = false
        }
    }

    func restartRuntime() {
        isExecuting = false
        variables = []
        plotGeneration += 1
        plots = []
        files = []
        errorLine = nil
        lastErrorMessage = nil
        fileError = nil
        documentationCache.removeAll()
        cursor = EditorCursor()
        consoleBuffer.flush()
        append(.system, "Restarting the Python runtime. Variables and figures were cleared.")
        runtime = .booting(detail: "Restarting Python...")
        engine.restart()
    }

    func loadDocument(text: String, name: String, url: URL? = nil) {
        source = text
        savedSource = text
        documentName = name
        documentURL = url
        if let url {
            documentBookmarkStore?.saveBookmark(for: url)
        } else {
            documentBookmarkStore?.clearBookmark()
        }
        cursor = EditorCursor()
        errorLine = nil
        lastErrorMessage = nil
        append(.system, "Opened \(name).")
    }

    func markDocumentSaved(name: String, url: URL? = nil) {
        documentName = name
        savedSource = source
        if let url {
            documentURL = url
            documentBookmarkStore?.saveBookmark(for: url)
        }
        append(.system, "Saved \(name).")
    }

    /// Saves directly back to the attached file without opening a save dialog.
    /// Falls back to the Save As dialog when no file is attached yet or if the
    /// attached file is missing/read-only.
    func saveDocument() {
        guard let url = documentURL else {
            isPresentingSaveDocument = true
            return
        }

        do {
            try DocumentBookmarkStore.writeUTF8(source, to: url)
            documentName = url.lastPathComponent
            savedSource = source
            documentBookmarkStore?.saveBookmark(for: url)
            append(.system, "Saved \(documentName).")
        } catch {
            if DocumentBookmarkStore.shouldFallbackToSaveDialog(for: error) {
                documentURL = nil
                documentBookmarkStore?.clearBookmark()
                isPresentingSaveDocument = true
            } else {
                documentError = error.localizedDescription
            }
        }
    }

    func clearVariables() {
        guard runtime.isReady else {
            append(.system, "Python is still starting up.")
            return
        }
        engine.clearVariables()
    }

    /// Reads a structured table for the variable viewer sheet.
    func preview(for variable: PythonVariable) async -> VariablePreview? {
        await engine.previewVariable(named: variable.name)
    }

    /// Returns signature + docstring for a symbol, caching successes per run
    /// sequence and import set so edits or re-runs never serve stale docs.
    func documentation(for symbol: String) async -> SymbolHelp? {
        let key = DocumentationCacheKey(
            symbol: symbol,
            runSequence: runSequence,
            importFingerprint: TracebackParser.importFingerprint(for: source)
        )
        if let cached = documentationCache[key] {
            return cached
        }
        guard let help = await engine.documentation(for: symbol, source: source) else { return nil }
        if help.error == nil {
            documentationCache[key] = help
        }
        return help
    }

    /// Queries the live Python runtime for context-aware completions when the
    /// runtime is ready and idle; returns `[]` otherwise so local static
    /// completions remain instantaneous.
    func completions(
        for context: CompletionContext,
        line: Int,
        column: Int
    ) async -> [CompletionItem] {
        guard usesLiveRuntime, runtime.isReady, !isExecuting else { return [] }
        return await engine.completions(
            source: source,
            line: line,
            column: column,
            triggerKind: context.bridgeTriggerKind,
            expression: context.bridgeExpression,
            prefix: context.prefix
        ) ?? []
    }

    func deleteVariable(_ variable: PythonVariable) {
        guard runtime.isReady else {
            append(.system, "Python is still starting up.")
            return
        }
        engine.deleteVariable(named: variable.name)
    }

    // MARK: Workspace files

    func refreshFiles() async {
        guard runtime.isReady else {
            files = []
            return
        }

        isLoadingFiles = true
        let loaded = await engine.listFiles()
        if let loaded {
            files = loaded
        } else {
            fileError = "Could not list the Python working directory."
        }
        isLoadingFiles = false
    }

    func importFiles(at urls: [URL]) async {
        guard runtime.isReady else {
            fileError = "Python is still starting up."
            return
        }

        var problems: [String] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            do {
                let data = try Data(contentsOf: url)
                guard data.count <= Self.maxFileBytes else {
                    problems.append("\(url.lastPathComponent) is larger than 16 MB.")
                    continue
                }
                guard let operation = await engine.writeFile(named: url.lastPathComponent, data: data) else {
                    problems.append("Could not import \(url.lastPathComponent).")
                    continue
                }
                guard operation.ok else {
                    problems.append(operation.error ?? "Could not import \(url.lastPathComponent).")
                    continue
                }
                workspaceFileStorage?.save(named: url.lastPathComponent, data: data)
            } catch {
                problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        fileError = problems.isEmpty ? nil : problems.joined(separator: "\n")
        await refreshFiles()
    }

    func exportFile(named name: String) async -> Data? {
        guard runtime.isReady else {
            fileError = "Python is still starting up."
            return nil
        }
        guard let data = await engine.readFile(named: name) else {
            fileError = "Could not read \(name)."
            return nil
        }
        return data
    }

    func deleteFile(named name: String) async {
        guard runtime.isReady else { return }
        let result = await engine.deleteFile(named: name)
        if result?.ok != true {
            fileError = result?.error ?? "Could not delete \(name)."
        } else {
            workspaceFileStorage?.delete(named: name)
        }
        await refreshFiles()
    }

    private func restorePersistedWorkspaceFiles() async {
        guard runtime.isReady, let storage = workspaceFileStorage else { return }
        let persisted = storage.loadAll()
        guard !persisted.isEmpty else { return }

        for item in persisted {
            _ = await engine.writeFile(named: item.name, data: item.data)
        }
        await refreshFiles()
    }

    func reportFileError(_ message: String) {
        fileError = message
    }

    func clearConsole() {
        consoleBuffer.clear()
    }

    func clearPlots() {
        plotGeneration += 1
        plots.removeAll()
    }

    // MARK: Execution

    private func execute(_ code: String, startLine: Int = 1) {
        guard runtime.isReady else {
            append(.system, "Python is still starting up.")
            return
        }
        guard !isExecuting else {
            append(.system, "A cell is already running.")
            return
        }

        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        runSequence += 1
        lastRunStartLine = max(1, startLine)
        errorLine = nil
        lastErrorMessage = nil
        isExecuting = true
        consoleBuffer.flush()

        let echo = trimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .map { index, line in
                index == 0 ? "In [\(runSequence)]: \(line)" : "      ...: \(line)"
            }
            .joined(separator: "\n")
        append(.input, echo)

        engine.execute(requestId: "run-\(runSequence)", code: code)
    }

    private func complete(_ outcome: RunOutcome) {
        consoleBuffer.flush()
        isExecuting = false
        variables = outcome.variables
        documentationCache.removeAll()

        if !outcome.plots.isEmpty {
            let payloads = outcome.plots
            let generation = plotGeneration
            let timestamp = Date.now

            Task.detached(priority: .userInitiated) { [weak self] in
                let decoded = payloads.enumerated().compactMap { index, payload in
                    PlotSnapshot(
                        payload: payload,
                        figureNumber: payload.figure ?? index + 1,
                        createdAt: timestamp
                    )
                }
                guard !decoded.isEmpty else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.plotGeneration == generation else { return }
                    self.plots = Array((self.plots + decoded).suffix(self.maxPlots))
                }
            }
        }

        if outcome.succeeded {
            errorLine = nil
            lastErrorMessage = nil
            append(.system, String(format: "Finished in %.0f ms", outcome.durationMs))
        } else {
            let message = (outcome.errorText ?? "Execution failed.").trimmingCharacters(in: .whitespacesAndNewlines)
            errorLine = TracebackParser.parseErrorLine(in: message, startLine: lastRunStartLine)
            lastErrorMessage = message
            append(.error, message)
            if TracebackParser.isMissingFileError(message) {
                append(.fileHint, Self.fileAccessHint)
            }
            append(.system, String(format: "Failed after %.0f ms", outcome.durationMs))
        }
    }

    static let fileAccessHint = "Silk can't access your iPad's files. Add files to the Workspace Files to let Silk use them."

    // MARK: Event handling

    func handle(_ event: PyodideEvent) {
        switch event {
        case .ready(let version, let packages):
            runtime = .ready(version: version, packages: packages)
            append(.success, "Python \(version) ready · \(packages.joined(separator: ", "))")
            if usesLiveRuntime {
                Task { @MainActor [weak self] in
                    await self?.restorePersistedWorkspaceFiles()
                }
            }

        case .status(let detail):
            if !runtime.isReady {
                runtime = .booting(detail: detail)
            }

        case .output(let channel, let text):
            consoleBuffer.appendOutput(text, isError: channel == .stderr)

        case .result(let outcome):
            complete(outcome)

        case .workspace(let variables):
            self.variables = variables
            isRefreshingWorkspace = false

        case .variableDeleted(let name, let removed):
            if removed {
                variables.removeAll { $0.name == name }
                documentationCache = documentationCache.filter { $0.key.symbol != name }
                append(.system, "Deleted '\(name)' from the workspace.")
            } else {
                append(.system, "'\(name)' is no longer defined.")
            }

        case .variablesCleared(let count):
            variables = []
            documentationCache.removeAll()
            errorLine = nil
            lastErrorMessage = nil
            append(.system, count > 0 ? "Removed \(count) variables from the workspace." : "The workspace is already empty.")

        case .failure(let message):
            consoleBuffer.flush()
            isExecuting = false
            isRefreshingWorkspace = false
            runtime = .failed(message: message)
            append(.error, message)

        case .log(let message):
            append(.system, "[runtime] \(message)")
        }
    }

    // MARK: Console helpers

    private func append(_ level: ConsoleLineLevel, _ text: String) {
        consoleBuffer.append(level, text)
    }

    // MARK: Starter document

    /// The editor starts blank instead of with a demo script.
    private static let starterSource = ""

    // MARK: Previews

    private func seedPreviewContent() {
        variables = [
            PythonVariable(name: "x", typeName: "numpy.ndarray", shape: "400", summary: "[0.         0.01574644 0.03149287 ... 6.25134543 6.26710892 6.28287241]", kind: .array),
            PythonVariable(name: "y", typeName: "numpy.ndarray", shape: "400", summary: "[0.00000000e+00 1.55424726e-02 2.98072272e-02 ... 1.52927867e-03 8.59213848e-04 3.38788872e-04]", kind: .array),
            PythonVariable(name: "sample", typeName: "dict", shape: "len 2", summary: "{'x': array([0. , 0.01574644, ...]), 'y': array([0. , 0.01541771, ...])}", kind: .dictionary),
        ]
        consoleBuffer.replaceLines([
            ConsoleLine(level: .success, text: "Python 3.14.0 ready · numpy, matplotlib"),
            ConsoleLine(level: .input, text: "In [1]: print('samples:', x.size)"),
            ConsoleLine(level: .stdout, text: "samples: 400"),
            ConsoleLine(level: .system, text: "Finished in 42 ms"),
        ])
    }
}
