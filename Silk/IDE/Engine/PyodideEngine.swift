import Foundation
import WebKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Events emitted by the headless JavaScript runtime.
enum PyodideEvent {
    case ready(version: String, packages: [String])
    case status(String)
    case output(channel: OutputChannel, text: String)
    case result(RunOutcome)
    case workspace([PythonVariable])
    case variableDeleted(name: String, removed: Bool)
    case variablesCleared(count: Int)
    case failure(String)
    case log(String)
}

/// Owns the headless `WKWebView` that runs Pyodide and translates the
/// JavaScript message protocol into `PyodideEvent` values.
@MainActor
final class PyodideEngine: NSObject {
    var onEvent: ((PyodideEvent) -> Void)?

    let configuration: PyodideConfiguration

    private struct PendingRequest {
        let continuation: CheckedContinuation<BridgeMessage?, Never>
        let timeoutTask: Task<Void, Never>
    }

    private var webView: WKWebView?
    private var isReady = false
    private var bootRequested = false
    private var watchdog: Task<Void, Never>?
    private var hasLoadedDocument = false
    private var pendingRequests: [String: PendingRequest] = [:]

    init(configuration: PyodideConfiguration? = nil) {
        self.configuration = configuration ?? .live
        super.init()
    }

    // MARK: Web view

    func makeWebView() -> WKWebView {
        if let webView { return webView }

        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(target: self), name: WebHostAssets.messageHandlerName)

        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.userContentController = controller
        webConfiguration.websiteDataStore = .default()
        webConfiguration.defaultWebpagePreferences.allowsContentJavaScript = true
        webConfiguration.preferences.javaScriptCanOpenWindowsAutomatically = false

        let view = WKWebView(frame: .zero, configuration: webConfiguration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false

        #if canImport(UIKit)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        #endif

        webView = view
        return view
    }

    // MARK: Lifecycle

    func start() {
        guard !hasLoadedDocument else { return }
        let view = makeWebView()
        do {
            try WebHostAssets.load(into: view)
            hasLoadedDocument = true
        } catch {
            onEvent?(.failure(error.localizedDescription))
        }
    }

    /// Reloads the host page, which tears down Pyodide and its Python state.
    func restart() {
        watchdog?.cancel()
        watchdog = nil
        cancelPendingRequests()
        isReady = false
        bootRequested = false
        hasLoadedDocument = false
        onEvent?(.status("Restarting Python..."))

        guard let webView else {
            start()
            return
        }

        do {
            try WebHostAssets.load(into: webView)
            hasLoadedDocument = true
        } catch {
            onEvent?(.failure(error.localizedDescription))
        }
    }

    // MARK: Fire-and-forget requests

    func execute(requestId: String, code: String) {
        guard isReady, let webView else {
            onEvent?(.failure("Python is not ready yet."))
            return
        }
        send(function: "execute", payload: ["id": requestId, "code": code], to: webView)
    }

    func refreshWorkspace(requestId: String) {
        guard isReady, let webView else { return }
        send(function: "refresh", payload: ["id": requestId], to: webView)
    }

    func deleteVariable(named name: String) {
        guard isReady, let webView else { return }
        send(
            function: "deleteVariable",
            payload: ["id": UUID().uuidString, "name": name],
            to: webView
        )
    }

    func clearVariables() {
        guard isReady, let webView else { return }
        send(function: "clearVariables", payload: ["id": UUID().uuidString], to: webView)
    }

    // MARK: Async request/response queries

    /// Reads a structured page for the variable explorer sheet.
    func previewVariable(named name: String) async -> VariablePreview? {
        guard let message = await sendRequest(
            function: "preview",
            payload: ["name": name],
            timeout: .seconds(8)
        ) else { return nil }
        return message.preview.flatMap(VariablePreview.init(payload:))
    }

    /// Fetches signature and docstring for a dotted symbol. `source` supplies
    /// the editor's imports so aliases resolve before the cell has run.
    func documentation(for symbol: String, source: String) async -> SymbolHelp? {
        guard let message = await sendRequest(
            function: "help",
            payload: ["symbol": symbol, "source": source],
            timeout: .seconds(8)
        ) else { return nil }
        return message.help.flatMap(SymbolHelp.init(payload:))
    }

    /// Queries the live Python runtime for Spyder-style completions at the
    /// given context (members, imports, call keyword arguments, or globals).
    func completions(
        source: String,
        line: Int,
        column: Int,
        triggerKind: String,
        expression: String,
        prefix: String
    ) async -> [CompletionItem]? {
        guard let message = await sendRequest(
            function: "complete",
            payload: [
                "source": source,
                "line": line,
                "column": column,
                "triggerKind": triggerKind,
                "expression": expression,
                "prefix": prefix,
            ],
            timeout: .seconds(2)
        ) else { return nil }
        return (message.items ?? []).compactMap(CompletionItem.init(payload:))
    }

    func listFiles() async -> [WorkspaceFile]? {
        guard let message = await sendRequest(
            function: "listFiles",
            timeout: .seconds(10)
        ) else { return nil }
        if message.error != nil { return nil }
        return (message.files ?? []).compactMap { payload -> WorkspaceFile? in
            guard let name = payload.name, !name.isEmpty else { return nil }
            return WorkspaceFile(name: name, byteCount: payload.size ?? 0)
        }
    }

    func writeFile(named name: String, data: Data) async -> FileOperationResult? {
        guard let message = await sendRequest(
            function: "writeFile",
            payload: [
                "name": name,
                "base64": data.base64EncodedString(),
            ],
            timeout: .seconds(25)
        ) else { return nil }
        return FileOperationResult(
            ok: message.ok ?? false,
            size: message.size ?? 0,
            error: message.error
        )
    }

    func readFile(named name: String) async -> Data? {
        guard let message = await sendRequest(
            function: "readFile",
            payload: ["name": name],
            timeout: .seconds(25)
        ) else { return nil }
        if let error = message.error, !error.isEmpty { return nil }
        return message.base64.flatMap { Data(base64Encoded: $0) }
    }

    func deleteFile(named name: String) async -> FileOperationResult? {
        guard let message = await sendRequest(
            function: "deleteFile",
            payload: ["name": name],
            timeout: .seconds(10)
        ) else { return nil }
        return FileOperationResult(
            ok: message.ok ?? false,
            size: message.size ?? 0,
            error: message.error
        )
    }

    private func sendRequest(
        function: String,
        payload: [String: Any] = [:],
        timeout: Duration
    ) async -> BridgeMessage? {
        guard isReady, let webView else { return nil }
        let requestId = UUID().uuidString
        var fullPayload = payload
        fullPayload["id"] = requestId

        return await withCheckedContinuation { continuation in
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.resolveRequest(requestId, with: nil)
            }
            pendingRequests[requestId] = PendingRequest(
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            send(function: function, payload: fullPayload, to: webView, failRequestId: requestId)
        }
    }

    private func resolveRequest(_ requestId: String, with message: BridgeMessage?) {
        guard let pending = pendingRequests.removeValue(forKey: requestId) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: message)
    }

    private func cancelPendingRequests() {
        let requests = pendingRequests
        pendingRequests.removeAll()
        for pending in requests.values {
            pending.timeoutTask.cancel()
            pending.continuation.resume(returning: nil)
        }
    }

    // MARK: Boot sequence

    private func documentDidLoad() {
        guard !bootRequested else { return }
        bootRequested = true
        onEvent?(.status("Starting Python..."))

        Task { @MainActor [weak self] in
            guard let self, let webView = self.webView else { return }
            do {
                let hasBridge = self.booleanValue(
                    try await webView.evaluateJavaScript("typeof window.SpyderBridge === 'object'")
                )
                guard hasBridge else { throw BridgeError.bridgeMissing }

                let json = try self.configuration.bridgeJSON()
                _ = try await webView.evaluateJavaScript("window.SpyderBridge.boot(\(json));")
                self.startWatchdog()
            } catch {
                self.bootRequested = false
                self.onEvent?(.failure(error.localizedDescription))
            }
        }
    }

    private func send(
        function: String,
        payload: [String: Any],
        to webView: WKWebView,
        failRequestId: String? = nil
    ) {
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let json = String(data: data, encoding: .utf8) else {
                throw BridgeError.encodingFailed
            }
            let script = "window.SpyderBridge && window.SpyderBridge.\(function)(\(json));"

            Task { @MainActor [weak self] in
                do {
                    _ = try await webView.evaluateJavaScript(script)
                } catch {
                    if let failRequestId {
                        self?.resolveRequest(failRequestId, with: nil)
                    } else {
                        self?.onEvent?(.failure("JavaScript bridge error: \(error.localizedDescription)"))
                    }
                }
            }
        } catch {
            if let failRequestId {
                resolveRequest(failRequestId, with: nil)
            } else {
                onEvent?(.failure(error.localizedDescription))
            }
        }
    }

    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(180))
            guard let self, !Task.isCancelled, !self.isReady else { return }
            self.onEvent?(.failure(
                "Python is taking unusually long to start. Check the network connection, or bundle Pyodide with the app for offline use."
            ))
        }
    }

    private func booleanValue(_ value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        if let bool = value as? Bool { return bool }
        return false
    }

    // MARK: Incoming messages

    fileprivate func handle(messageBody: Any) {
        guard let message = BridgeMessage(body: messageBody) else { return }

        switch message.type {
        case "ready":
            isReady = true
            watchdog?.cancel()
            watchdog = nil
            onEvent?(.ready(version: message.version ?? "3.x", packages: message.packages ?? []))

        case "status":
            if let detail = message.detail, !isReady {
                onEvent?(.status(detail))
            }

        case "stdout":
            guard let text = message.text, !text.isEmpty else { return }
            onEvent?(.output(channel: message.stream == "stderr" ? .stderr : .stdout, text: text))

        case "result":
            let variables = (message.variables ?? []).map(PythonVariable.init(payload:))
            let outcome = RunOutcome(
                requestId: message.id ?? "",
                succeeded: message.ok ?? true,
                durationMs: message.durationMs ?? 0,
                errorText: message.error,
                variables: variables,
                plots: message.plots ?? []
            )
            onEvent?(.result(outcome))

        case "workspace":
            onEvent?(.workspace((message.variables ?? []).map(PythonVariable.init(payload:))))

        case "preview", "help", "completions", "files", "fileData", "fileOperation":
            guard let requestId = message.id else { break }
            resolveRequest(requestId, with: message)

        case "variableDeleted":
            onEvent?(.variableDeleted(name: message.name ?? "", removed: message.removed ?? false))

        case "variablesCleared":
            onEvent?(.variablesCleared(count: message.count ?? 0))

        case "failure":
            cancelPendingRequests()
            isReady = false
            bootRequested = false
            watchdog?.cancel()
            watchdog = nil
            onEvent?(.failure(message.message ?? "The Python runtime failed."))

        case "log":
            if let text = message.message, !text.isEmpty {
                onEvent?(.log(text))
            }

        default:
            break
        }
    }
}

// MARK: - WKNavigationDelegate

extension PyodideEngine: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        documentDidLoad()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onEvent?(.failure("Could not load the Python host page: \(error.localizedDescription)"))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onEvent?(.failure("Could not load the Python host page: \(error.localizedDescription)"))
    }
}

// MARK: - WKUIDelegate

extension PyodideEngine: WKUIDelegate {
    /// WKWebView calls this for `window.prompt`, which Pyodide's stdin bridge
    /// uses. JavaScript blocks until `completionHandler` runs, so input() gets
    /// the submitted line (or EOF when cancelled).
    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        #if canImport(UIKit)
        guard let presenter = Self.topViewController() else {
            completionHandler(nil)
            return
        }

        let alert = UIAlertController(
            title: "Python input()",
            message: prompt.isEmpty ? "Enter a value for input()." : prompt,
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "Value"
            field.text = defaultText
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.spellCheckingType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: "Submit", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text ?? "")
        })
        presenter.present(alert, animated: true)
        #elseif canImport(AppKit)
        let alert = NSAlert()
        alert.messageText = "Python input()"
        alert.informativeText = prompt.isEmpty ? "Enter a value for input()." : prompt
        alert.addButton(withTitle: "Submit")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        let response = alert.runModal()
        completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        #endif
    }

    #if canImport(UIKit)
    private static func topViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        var controller = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }
    #endif
}

// MARK: - WKScriptMessageHandler

extension PyodideEngine: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == WebHostAssets.messageHandlerName else { return }
        handle(messageBody: message.body)
    }
}

/// Breaks the `WKUserContentController` -> engine retain cycle.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
