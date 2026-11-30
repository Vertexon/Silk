import Foundation

/// One message posted from JavaScript through `webkit.messageHandlers.spyder`.
/// Every field except `type` is optional so a single type can describe the
/// whole bridge protocol.
nonisolated struct BridgeMessage: Decodable, Sendable {
    let type: String
    let id: String?
    let ok: Bool?
    let error: String?
    let durationMs: Double?
    let text: String?
    let stream: String?
    let detail: String?
    let version: String?
    let packages: [String]?
    let message: String?
    let variables: [VariablePayload]?
    let plots: [PlotPayload]?
    let preview: VariablePreviewPayload?
    let help: SymbolHelpPayload?
    let items: [CompletionItemPayload]?
    let name: String?
    let removed: Bool?
    let files: [FilePayload]?
    let base64: String?
    let size: Int?
    let count: Int?

    private static let decoder = JSONDecoder()

    init?(jsonString: String) {
        guard let decoded = try? Self.decoder.decode(BridgeMessage.self, from: Data(jsonString.utf8)) else {
            return nil
        }
        self = decoded
    }

    init?(body: Any) {
        // Fast path: bootstrap.js posts pre-serialized JSON strings so we avoid
        // WebKit NSDictionary boxing + JSONSerialization re-encoding.
        if let jsonString = body as? String {
            self.init(jsonString: jsonString)
            return
        }

        // Fallback for raw JS objects.
        guard
            let dictionary = body as? [String: Any],
            dictionary["type"] is String,
            let data = try? JSONSerialization.data(withJSONObject: dictionary),
            let decoded = try? Self.decoder.decode(BridgeMessage.self, from: data)
        else {
            return nil
        }
        self = decoded
    }
}

nonisolated struct VariablePayload: Decodable, Sendable {
    let name: String?
    let type: String?
    let shape: String?
    let summary: String?
    let kind: String?
}

nonisolated struct PlotPayload: Decodable, Sendable {
    let png: String
    let width: Int?
    let height: Int?
    let figure: Int?
}

nonisolated struct VariablePreviewPayload: Decodable, Sendable {
    let name: String?
    let kind: String?
    let columns: [String]?
    let rows: [[String]]?
    let totalRows: Int?
    let totalColumns: Int?
    let note: String?
    let repr: String?
    let error: String?
}

nonisolated struct FilePayload: Decodable, Sendable {
    let name: String?
    let size: Int?
}

nonisolated struct SymbolHelpPayload: Decodable, Sendable {
    let symbol: String?
    let title: String?
    let signature: String?
    let module: String?
    let doc: String?
    let error: String?
}
nonisolated struct CompletionItemPayload: Decodable, Sendable {
    let label: String?
    let insertText: String?
    let kind: String?
    let detail: String?
    let signature: String?
    let doc: String?
    let priority: Int?
}

