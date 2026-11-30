import Foundation
import Testing
@testable import Silk

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - LineIndex & String helpers

@Suite("LineIndex & String Helpers")
struct LineIndexTests {
    @Test func emptyString() {
        let index = LineIndex(text: "")
        #expect(index.lineCount == 1)
        #expect(index.line(atUTF16Offset: 0) == 1)
        #expect(index.lineAndColumn(atUTF16Offset: 0) == (1, 1))
        #expect(index.range(forLine: 1) == NSRange(location: 0, length: 0))
        #expect(index.range(forLine: 0) == nil)
        #expect(index.range(forLine: 2) == nil)
        #expect("".logicalLineCount == 1)
    }

    @Test func singleAndMultiLineOffsets() {
        let text = "ab\ncd\nef"
        let index = LineIndex(text: text)
        #expect(index.lineCount == 3)
        #expect(text.logicalLineCount == 3)

        #expect(index.lineAndColumn(atUTF16Offset: 0) == (1, 1))
        #expect(index.lineAndColumn(atUTF16Offset: 2) == (1, 3))
        #expect(index.lineAndColumn(atUTF16Offset: 3) == (2, 1))
        #expect(index.lineAndColumn(atUTF16Offset: 5) == (2, 3))
        #expect(index.lineAndColumn(atUTF16Offset: 6) == (3, 1))
        #expect(index.lineAndColumn(atUTF16Offset: 8) == (3, 3))

        // Clamping out-of-bounds offsets
        #expect(index.lineAndColumn(atUTF16Offset: -10) == (1, 1))
        #expect(index.lineAndColumn(atUTF16Offset: 999) == (3, 3))

        #expect(index.range(forLine: 1) == NSRange(location: 0, length: 2))
        #expect(index.range(forLine: 2) == NSRange(location: 3, length: 2))
        #expect(index.range(forLine: 3) == NSRange(location: 6, length: 2))
    }

    @Test func trailingNewlineAndEmptyLines() {
        let text = "first\n\nthird\n"
        let index = LineIndex(text: text)
        #expect(index.lineCount == 4)
        #expect(text.logicalLineCount == 4)
        #expect(index.range(forLine: 1) == NSRange(location: 0, length: 5))
        #expect(index.range(forLine: 2) == NSRange(location: 6, length: 0))
        #expect(index.range(forLine: 3) == NSRange(location: 7, length: 5))
        #expect(index.range(forLine: 4) == NSRange(location: 13, length: 0))
    }

    @Test func surrogatePairUTF16Offsets() {
        // "🚀" occupies 2 UTF-16 code units.
        let text = "🚀\nx"
        let index = LineIndex(text: text)
        #expect(index.lineCount == 2)
        #expect(index.lineStarts == [0, 3])
        #expect(index.lineAndColumn(atUTF16Offset: 3) == (2, 1))
        #expect(index.range(forLine: 1) == NSRange(location: 0, length: 2))
        #expect(index.range(forLine: 2) == NSRange(location: 3, length: 1))
    }

    @Test func logicalLineCountMatchesTwoLineBugFix() {
        #expect("one".logicalLineCount == 1)
        #expect("one\ntwo".logicalLineCount == 2)
        #expect("one\ntwo\nthree".logicalLineCount == 3)
        #expect("\n".logicalLineCount == 2)
    }

    @Test func stringLineExtraction() {
        let text = "alpha\n\nbeta\ngamma"
        #expect(text.line(number: 0) == nil)
        #expect(text.line(number: 1) == "alpha")
        #expect(text.line(number: 2) == "")
        #expect(text.line(number: 3) == "beta")
        #expect(text.line(number: 4) == "gamma")
        #expect(text.line(number: 5) == nil)
    }
}

// MARK: - PythonTokenizer & Highlighter

@Suite("PythonTokenizer & Syntax Highlighter")
struct PythonTokenizerTests {
    private struct TokenPair: Equatable {
        let text: String
        let kind: PythonTokenKind
    }

    private func tokenPairs(in source: String) -> [TokenPair] {
        let ns = source as NSString
        return PythonTokenizer.tokenize(source).map { token in
            TokenPair(text: ns.substring(with: token.range), kind: token.kind)
        }
    }

    @Test func keywordsConstantsBuiltinsAndDefinitions() {
        let source = """
        @dataclass
        class Solver:
            def __init__(self, limit=10):
                self.ok = True
                return None

            async def solve(cls):
                print(len([1, 2]))
        """
        let pairs = tokenPairs(in: source)
        #expect(pairs.contains(TokenPair(text: "@dataclass", kind: .decorator)))
        #expect(pairs.contains(TokenPair(text: "class", kind: .keyword)))
        #expect(pairs.contains(TokenPair(text: "Solver", kind: .className)))
        #expect(pairs.contains(TokenPair(text: "def", kind: .keyword)))
        #expect(pairs.contains(TokenPair(text: "__init__", kind: .magic)))
        #expect(pairs.contains(TokenPair(text: "self", kind: .selfKeyword)))
        #expect(pairs.contains(TokenPair(text: "10", kind: .number)))
        #expect(pairs.contains(TokenPair(text: "True", kind: .constant)))
        #expect(pairs.contains(TokenPair(text: "None", kind: .constant)))
        #expect(pairs.contains(TokenPair(text: "async", kind: .keyword)))
        #expect(pairs.contains(TokenPair(text: "solve", kind: .functionName)))
        #expect(pairs.contains(TokenPair(text: "cls", kind: .selfKeyword)))
        #expect(pairs.contains(TokenPair(text: "print", kind: .builtin)))
        #expect(pairs.contains(TokenPair(text: "len", kind: .builtin)))
    }

    @Test func matrixMultiplyAtSignIsNotDecorator() {
        let source = "c = a @ b"
        let pairs = tokenPairs(in: source)
        #expect(!pairs.contains { $0.kind == .decorator })
    }

    @Test func numbersFormats() {
        let source = "a = 0xFF_00 + 0b1010 + 0o755 + 3.14e-2 + 2j + 1_000"
        let numbers = tokenPairs(in: source).filter { $0.kind == .number }.map(\.text)
        #expect(numbers == ["0xFF_00", "0b1010", "0o755", "3.14e-2", "2j", "1_000"])
    }

    @Test func commentsAndStringsDoNotCorruptEachOther() {
        let source = """
        # don't let \"\"\" in a comment swallow the next line
        x = "hello # not a comment" # trailing "quote"
        y = f'value={42}'
        z = \"\"\"multi
        line # still string\"\"\"
        w = 99
        """
        let pairs = tokenPairs(in: source)

        let comments = pairs.filter { $0.kind == .comment }.map(\.text)
        #expect(comments.count == 2)
        #expect(comments[0].hasPrefix("# don't"))
        #expect(comments[1] == "# trailing \"quote\"")

        let strings = pairs.filter { $0.kind == .string }.map(\.text)
        #expect(strings.count == 3)
        #expect(strings[0] == "\"hello # not a comment\"")
        #expect(strings[1] == "f'value={42}'")
        #expect(strings[2].hasPrefix("\"\"\"multi"))

        #expect(pairs.contains(TokenPair(text: "99", kind: .number)))
    }

    @Test func escapedQuotesAndBackslashesInStrings() {
        let source = #"s = "a\"b\\" # comment"#
        let pairs = tokenPairs(in: source)
        #expect(pairs.contains(TokenPair(text: #""a\"b\\""#, kind: .string)))
        #expect(pairs.contains(TokenPair(text: "# comment", kind: .comment)))
    }

    @Test func unterminatedStringsAndPartialNumbersAreBoundsSafe() {
        // Adversarial inputs mid-typing must never crash or produce out-of-bounds ranges.
        let trickyInputs = [
            "\"",
            "\"abc\\",
            "'''unterminated triple",
            "x = 1e+",
            "x = 0x",
            "f\"",
            "rb'",
            "@",
            "#",
            "def ",
            "class ",
        ]
        for input in trickyInputs {
            let utf16Length = (input as NSString).length
            let tokens = PythonTokenizer.tokenize(input)
            for token in tokens {
                #expect(token.range.location >= 0)
                #expect(NSMaxRange(token.range) <= utf16Length)
            }
        }
    }

    @Test func utf16RangesWithEmoji() {
        let source = "# 🚀\ndef run():\n    return 7"
        let pairs = tokenPairs(in: source)
        #expect(pairs == [
            TokenPair(text: "# 🚀", kind: .comment),
            TokenPair(text: "def", kind: .keyword),
            TokenPair(text: "run", kind: .functionName),
            TokenPair(text: "return", kind: .keyword),
            TokenPair(text: "7", kind: .number),
        ])
    }

    @Test @MainActor func syntaxHighlighterAppliesToTextStorage() {
        let source = "def f(): # hi\n    return \"ok\""
        let storage = NSTextStorage(string: source)
        storage.setAttributes(PythonSyntaxHighlighter.baseAttributes, range: NSRange(location: 0, length: storage.length))
        PythonSyntaxHighlighter.apply(to: storage, text: source)

        let keywordColor = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? PlatformColor
        let commentFont = storage.attribute(.font, at: 10, effectiveRange: nil) as? PlatformFont
        #expect(keywordColor == EditorTheme.keyword)
        #expect(commentFont == EditorTheme.italicFont)
    }
}

// MARK: - EditorTextHelpers

@Suite("EditorTextHelpers")
struct EditorTextHelpersTests {
    @Test func symbolExtractionAtCaret() {
        let source = "result = np.linalg.norm(x) + 123" as NSString
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 9, in: source) == "np.linalg.norm")
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 15, in: source) == "np.linalg.norm")
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 23, in: source) == "np.linalg.norm")
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 24, in: source) == "x")
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 30, in: source) == nil)
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 0, in: "" as NSString) == nil)
        #expect(EditorTextHelpers.symbol(atUTF16Offset: 2, in: "a..b" as NSString) == nil)
    }

    @Test func autoCloseTabsBracketsAndQuotes() {
        let empty = "" as NSString

        // Tab -> 4 spaces
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "\t",
                at: NSRange(location: 2, length: 0),
                in: "  " as NSString,
                autoClosesBrackets: false,
                autoClosesQuotes: false
            ) == .insert("    ", caretOffset: 6)
        )

        // Opening bracket pairs
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "(",
                at: NSRange(location: 0, length: 0),
                in: empty,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == .insert("()", caretOffset: 1)
        )

        // Step over matching closing bracket
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: ")",
                at: NSRange(location: 1, length: 0),
                in: "()" as NSString,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == .moveCaret(2)
        )

        // Don't auto-pair apostrophe after a word ("don't")
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "'",
                at: NSRange(location: 3, length: 0),
                in: "don" as NSString,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == nil
        )

        // Don't auto-pair third quote of triple-quote
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "\"",
                at: NSRange(location: 2, length: 0),
                in: "\"\"" as NSString,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == nil
        )

        // Respect disabled settings
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "(",
                at: NSRange(location: 0, length: 0),
                in: empty,
                autoClosesBrackets: false,
                autoClosesQuotes: false
            ) == nil
        )
    }

    @Test func autoCloseSkipsWhenCaretNextToContent() {
        // Brackets and quotes must NOT auto-close directly before content (identifiers,
        // numbers, operators, openers, or emoji).
        let blockingNext: [NSString] = ["foo", "123", "(x)", "-x", "😀"]
        for existing in blockingNext {
            for opener in ["(", "[", "{", "\"", "'"] {
                #expect(
                    EditorTextHelpers.autoCloseEdit(
                        forReplacement: opener,
                        at: NSRange(location: 0, length: 0),
                        in: existing,
                        autoClosesBrackets: true,
                        autoClosesQuotes: true
                    ) == nil
                )
            }
        }

        // Before an existing quoted string, mismatched openers/quotes don't auto-close
        // and the matching quote steps over rather than inserting a duplicate pair.
        for opener in ["(", "[", "{", "'"] {
            #expect(
                EditorTextHelpers.autoCloseEdit(
                    forReplacement: opener,
                    at: NSRange(location: 0, length: 0),
                    in: "\"hi\"" as NSString,
                    autoClosesBrackets: true,
                    autoClosesQuotes: true
                ) == nil
            )
        }
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "\"",
                at: NSRange(location: 0, length: 0),
                in: "'hi'" as NSString,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == nil
        )

        // Auto-closing MUST still work before end-of-line, whitespace, and closing/separating delimiters.
        let allowedNext: [NSString] = ["", " x", "\tx", "\nx", ")", "]", "}", ",", ":", ";"]
        for existing in allowedNext {
            #expect(
                EditorTextHelpers.autoCloseEdit(
                    forReplacement: "(",
                    at: NSRange(location: 0, length: 0),
                    in: existing,
                    autoClosesBrackets: true,
                    autoClosesQuotes: true
                ) == .insert("()", caretOffset: 1)
            )
            #expect(
                EditorTextHelpers.autoCloseEdit(
                    forReplacement: "\"",
                    at: NSRange(location: 0, length: 0),
                    in: existing,
                    autoClosesBrackets: true,
                    autoClosesQuotes: true
                ) == .insert("\"\"", caretOffset: 1)
            )
        }

        // Stepping over an existing matching quote or closing bracket still works.
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: "\"",
                at: NSRange(location: 1, length: 0),
                in: "\"\"x" as NSString,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == .moveCaret(2)
        )
        #expect(
            EditorTextHelpers.autoCloseEdit(
                forReplacement: ")",
                at: NSRange(location: 1, length: 0),
                in: "()x" as NSString,
                autoClosesBrackets: true,
                autoClosesQuotes: true
            ) == .moveCaret(2)
        )
    }
}

// MARK: - BridgePayloads

@Suite("BridgeMessage Decoding")
struct BridgePayloadsTests {
    @Test func decodesJSONStringFastPath() {
        let json = """
        {
          "type": "result",
          "id": "run-1",
          "ok": true,
          "durationMs": 14.5,
          "variables": [{"name": "x", "type": "int", "shape": "-", "summary": "42", "kind": "number"}],
          "plots": [{"png": "AAAA", "width": 100, "height": 80, "figure": 1}]
        }
        """
        let message = BridgeMessage(body: json)
        #expect(message != nil)
        #expect(message?.type == "result")
        #expect(message?.id == "run-1")
        #expect(message?.ok == true)
        #expect(message?.durationMs == 14.5)
        #expect(message?.variables?.first?.name == "x")
        #expect(message?.plots?.first?.width == 100)
    }

    @Test func decodesDictionaryFallback() {
        let dict: [String: Any] = [
            "type": "ready",
            "version": "3.14.0",
            "packages": ["numpy", "matplotlib"],
        ]
        let message = BridgeMessage(body: dict)
        #expect(message?.type == "ready")
        #expect(message?.version == "3.14.0")
        #expect(message?.packages == ["numpy", "matplotlib"])
    }

    @Test func rejectsMalformedPayloads() {
        #expect(BridgeMessage(body: "not json") == nil)
        #expect(BridgeMessage(body: "{}") == nil)
        #expect(BridgeMessage(body: 42) == nil)
        #expect(BridgeMessage(body: ["missingType": true]) == nil)
    }

    @Test func normalizesEmptyErrorsInPreviewAndHelp() {
        let preview = VariablePreview(payload: VariablePreviewPayload(
            name: "arr",
            kind: "array",
            columns: ["Index", "Value"],
            rows: [["0", "1"]],
            totalRows: 1,
            totalColumns: 1,
            note: "dtype int64",
            repr: "[1]",
            error: ""
        ))
        #expect(preview != nil)
        #expect(preview?.error == nil)

        let help = SymbolHelp(payload: SymbolHelpPayload(
            symbol: "math.sqrt",
            title: "sqrt",
            signature: "math.sqrt(x)",
            module: "math",
            doc: "Return square root.",
            error: ""
        ))
        #expect(help != nil)
        #expect(help?.error == nil)
    }
}

// MARK: - ConsoleBuffer

@Suite("ConsoleBuffer")
struct ConsoleBufferTests {
    @Test func streamsPartialChunksAndFlushes() {
        var buffer = ConsoleBuffer(maxLines: 100)
        buffer.appendOutput("hel", isError: false)
        #expect(buffer.lines.isEmpty)

        buffer.appendOutput("lo\nwor", isError: false)
        #expect(buffer.lines.count == 1)
        #expect(buffer.lines[0].text == "hello")
        #expect(buffer.lines[0].level == .stdout)

        buffer.appendOutput("warn\nerr_tail", isError: true)
        #expect(buffer.lines.count == 2)
        #expect(buffer.lines[1].text == "warn")
        #expect(buffer.lines[1].level == .stderr)

        buffer.flush()
        #expect(buffer.lines.count == 4)
        #expect(buffer.lines[2].text == "wor")
        #expect(buffer.lines[3].text == "err_tail")
    }

    @Test func evictsOldestLinesAndRotatesLastIDAtCap() {
        var buffer = ConsoleBuffer(maxLines: 3)
        for i in 1...5 {
            buffer.append(.stdout, "line \(i)")
        }
        #expect(buffer.lines.map(\.text) == ["line 3", "line 4", "line 5"])

        let previousLastID = buffer.lines.last?.id
        buffer.append(.stdout, "line 6")
        #expect(buffer.lines.count == 3)
        #expect(buffer.lines.last?.id != previousLastID)
        #expect(buffer.lines.map(\.text) == ["line 4", "line 5", "line 6"])
    }
}

// MARK: - TracebackParser

@Suite("TracebackParser")
struct TracebackParserTests {
    @Test func picksDeepestUserCellFrameOverOuterAndLibraryFrames() {
        let traceback = """
        Traceback (most recent call last):
          File "<silk-cell>", line 10, in <module>
            compute()
          File "<silk-cell>", line 4, in compute
            return np.array(bad)
          File "/lib/python3.14/site-packages/numpy/core.py", line 99, in array
            raise ValueError("bad")
        ValueError: bad
        """
        #expect(TracebackParser.parseErrorLine(in: traceback, startLine: 1) == 4)
        #expect(TracebackParser.parseErrorLine(in: traceback, startLine: 20) == 23)
    }

    @Test func supportsLegacySpyderCellAndGenericLineFallback() {
        let legacy = "File \"<spyder-cell>\", line 3, in <module>\nNameError: name 'a' is not defined"
        #expect(TracebackParser.parseErrorLine(in: legacy, startLine: 5) == 7)

        let syntax = "SyntaxError: invalid syntax (line 2)"
        #expect(TracebackParser.parseErrorLine(in: syntax, startLine: 1) == 2)
    }

    @Test func detectsMissingFileErrorsAndImportFingerprints() {
        #expect(TracebackParser.isMissingFileError("FileNotFoundError: [Errno 2] No such file or directory: 'data.csv'"))
        #expect(!TracebackParser.isMissingFileError("ZeroDivisionError: division by zero"))

        let fp1 = TracebackParser.importFingerprint(for: "import numpy as np\nx = 1")
        let fp2 = TracebackParser.importFingerprint(for: "import numpy as np\nx = 2")
        let fp3 = TracebackParser.importFingerprint(for: "import pandas as np\nx = 2")
        #expect(fp1 == fp2)
        #expect(fp1 != fp3)
    }
}

// MARK: - Variable Sorting

@Suite("Variable Filtering & Sorting")
struct VariableSortingTests {
    private let sample: [PythonVariable] = [
        PythonVariable(name: "zeta", typeName: "numpy.ndarray", shape: "10x20", summary: "array(...)", kind: .array),
        PythonVariable(name: "alpha", typeName: "list", shape: "len 5", summary: "[1, 2, 3, 4, 5]", kind: .list),
        PythonVariable(name: "beta", typeName: "int", shape: "-", summary: "42", kind: .number),
    ]

    @Test func sortSizeHintParsing() {
        #expect(sample[0].sortSizeHint == 200)
        #expect(sample[1].sortSizeHint == 5)
        #expect(sample[2].sortSizeHint == 1)

        let huge = PythonVariable(name: "huge", typeName: "ndarray", shape: "999999999999x999999999999", summary: "", kind: .array)
        #expect(huge.sortSizeHint == Int.max)
    }

    @Test func filtersAndSortsBySizeAndType() {
        let bySizeAsc = PythonVariable.filterAndSort(sample, query: "", option: .size, ascending: true)
        #expect(bySizeAsc.map(\.name) == ["beta", "alpha", "zeta"])

        let bySizeDesc = PythonVariable.filterAndSort(sample, query: "", option: .size, ascending: false)
        #expect(bySizeDesc.map(\.name) == ["zeta", "alpha", "beta"])

        let byType = PythonVariable.filterAndSort(sample, query: "", option: .type, ascending: true)
        #expect(byType.map(\.name) == ["beta", "alpha", "zeta"])

        let filtered = PythonVariable.filterAndSort(sample, query: "NDARRAY", option: .name, ascending: true)
        #expect(filtered.map(\.name) == ["zeta"])
    }
}

// MARK: - IDEStore & Preferences

@Suite("IDEStore State & Regression Tests")
@MainActor
struct IDEStoreTests {
    // Valid 1x1 transparent PNG
    private static let samplePNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    @Test func cachedLineCountAndUnsavedState() {
        let store = IDEStore(bootsAutomatically: false)
        #expect(store.lineCount == 1)
        #expect(!store.hasUnsavedChanges)

        store.source = "x = 1\ny = 2\nz = 3"
        #expect(store.lineCount == 3)
        #expect(store.hasUnsavedChanges)

        store.markDocumentSaved(name: "analysis.py")
        #expect(store.documentName == "analysis.py")
        #expect(!store.hasUnsavedChanges)

        store.loadDocument(text: "a = 10\nb = 20", name: "other.py")
        #expect(store.documentName == "other.py")
        #expect(store.lineCount == 2)
        #expect(!store.hasUnsavedChanges)
    }

    @Test func multiLineSelectionMapsErrorLineFromSelectionStart() {
        let store = IDEStore(bootsAutomatically: false)
        store.source = """
        # line 1
        # line 2
        # line 3
        # line 4
        a = 1
        b = 1 / 0
        c = 3
        """
        // Selection starts at line 5 (`a = 1`) and spans 3 lines.
        store.cursor = EditorCursor(line: 5, column: 1, selectedText: "a = 1\nb = 1 / 0\nc = 3", symbol: nil)
        store.runLineOrSelection()

        // Runtime reports error on line 2 of the selected snippet -> document line 6.
        store.handle(.result(RunOutcome(
            requestId: "run-1",
            succeeded: false,
            durationMs: 3,
            errorText: "Traceback:\n  File \"<silk-cell>\", line 2, in <module>\nZeroDivisionError: division by zero",
            variables: [],
            plots: []
        )))

        #expect(store.errorLine == 6)
        #expect(!store.isExecuting)
    }

    @Test func missingFileErrorAppendsFileHint() {
        let store = IDEStore(bootsAutomatically: false)
        store.clearConsole()
        store.handle(.result(RunOutcome(
            requestId: "run-1",
            succeeded: false,
            durationMs: 2,
            errorText: "FileNotFoundError: [Errno 2] No such file or directory: 'missing.csv'",
            variables: [],
            plots: []
        )))

        #expect(store.console.contains { $0.level == .fileHint })
    }

    @Test func asyncPlotDecodingAndClearGenerationGuard() async throws {
        let store = IDEStore(bootsAutomatically: false)
        let payload = PlotPayload(png: Self.samplePNG, width: 1, height: 1, figure: 1)

        store.handle(.result(RunOutcome(
            requestId: "run-1",
            succeeded: true,
            durationMs: 12,
            errorText: nil,
            variables: [],
            plots: [payload]
        )))

        // Wait briefly for detached base64 + image decode to publish on MainActor.
        for _ in 0..<50 where store.plots.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(store.plots.count == 1)
        #expect(store.plots.first?.pixelWidth == 1)
        // Rerunning stays on Console instead of forcing a switch to Plots.
        #expect(store.selectedTab == .console)

        // When already viewing Plots, rerunning stays on Plots as new figures arrive.
        store.selectedTab = .plots
        store.handle(.result(RunOutcome(
            requestId: "run-1b",
            succeeded: true,
            durationMs: 8,
            errorText: nil,
            variables: [],
            plots: [payload]
        )))
        for _ in 0..<50 where store.plots.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.plots.count == 2)
        #expect(store.selectedTab == .plots)

        // Trigger a decode and immediately clear plots -> stale decode must be discarded.
        store.handle(.result(RunOutcome(
            requestId: "run-2",
            succeeded: true,
            durationMs: 5,
            errorText: nil,
            variables: [],
            plots: [payload]
        )))
        store.clearPlots()
        try await Task.sleep(for: .milliseconds(80))
        #expect(store.plots.isEmpty)
    }

    @Test func runtimeEventsUpdateStoreState() {
        let store = IDEStore(bootsAutomatically: false)
        store.clearConsole()

        store.handle(.status("Loading numpy..."))
        // Status while already ready should not regress runtime state
        #expect(store.runtime.isReady)

        store.handle(.output(channel: .stdout, text: "hello\n"))
        store.handle(.output(channel: .stderr, text: "warning\n"))
        #expect(store.console.count == 2)
        #expect(store.console[0].level == .stdout)
        #expect(store.console[1].level == .stderr)

        let v1 = PythonVariable(name: "spyder_url", typeName: "str", shape: "len 5", summary: "'hello'", kind: .string)
        let v2 = PythonVariable(name: "count", typeName: "int", shape: "-", summary: "3", kind: .number)
        store.handle(.workspace([v1, v2]))
        #expect(store.variables.map(\.name) == ["spyder_url", "count"])

        store.handle(.variableDeleted(name: "count", removed: true))
        #expect(store.variables.map(\.name) == ["spyder_url"])

        store.handle(.variablesCleared(count: 1))
        #expect(store.variables.isEmpty)

        store.handle(.failure("Wasm crashed"))
        if case .failed(let message) = store.runtime {
            #expect(message == "Wasm crashed")
        } else {
            Issue.record("Expected runtime to enter .failed state")
        }
        #expect(!store.isExecuting)
    }

    @Test func preferenceMigrationPreservesExistingNewKey() {
        let suiteName = "com.isaacheung.silk.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(SplitAxisPreference.stacked.rawValue, forKey: IDEPreferences.legacyPaneAxis)
        IDEPreferences.migrateIfNeeded(defaults: defaults)
        #expect(defaults.string(forKey: IDEPreferences.paneAxis) == SplitAxisPreference.stacked.rawValue)
        #expect(defaults.object(forKey: IDEPreferences.legacyPaneAxis) == nil)

        // Should not overwrite when new key already exists
        defaults.set(SplitAxisPreference.sideBySide.rawValue, forKey: IDEPreferences.paneAxis)
        defaults.set(SplitAxisPreference.stacked.rawValue, forKey: IDEPreferences.legacyPaneAxis)
        IDEPreferences.migrateIfNeeded(defaults: defaults)
        #expect(defaults.string(forKey: IDEPreferences.paneAxis) == SplitAxisPreference.sideBySide.rawValue)
    }

    @Test func saveDocumentWritesInPlaceWithoutOpeningDialog() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SilkSaveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("analysis.py")
        try "x = 1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let store = IDEStore(bootsAutomatically: false)

        // Saving before any file is attached opens the Save dialog.
        store.saveDocument()
        #expect(store.isPresentingSaveDocument)
        store.isPresentingSaveDocument = false

        // Attaching a file and editing allows silent in-place save without reopening the dialog.
        store.loadDocument(text: "x = 1\n", name: fileURL.lastPathComponent, url: fileURL)
        store.source = "x = 42\nprint(x)\n"
        #expect(store.hasUnsavedChanges)

        store.saveDocument()
        #expect(!store.isPresentingSaveDocument)
        #expect(!store.hasUnsavedChanges)
        #expect(store.documentError == nil)
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "x = 42\nprint(x)\n")

        // If the attached parent directory disappears, saving falls back to the Save dialog.
        let missingURL = tempDir
            .appendingPathComponent("removed-folder", isDirectory: true)
            .appendingPathComponent("gone.py")
        store.documentURL = missingURL
        store.source = "x = 99\n"
        store.saveDocument()
        #expect(store.isPresentingSaveDocument)
        #expect(store.documentURL == nil)
    }

    @Test func attachedDocumentBookmarkRestoresAcrossLaunches() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SilkBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.isaacheung.silk.tests.bookmark.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let bookmarkStore = DocumentBookmarkStore(suiteName: suiteName)
        let fileURL = tempDir.appendingPathComponent("experiment.py")
        try "result = 2 + 2\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let firstLaunch = IDEStore(bootsAutomatically: false, documentBookmarkStore: bookmarkStore)
        firstLaunch.loadDocument(text: "result = 2 + 2\n", name: fileURL.lastPathComponent, url: fileURL)
        #expect(firstLaunch.documentURL == fileURL)

        // Simulate app relaunch with the same bookmark store.
        let relaunch = IDEStore(bootsAutomatically: false, documentBookmarkStore: bookmarkStore)
        #expect(relaunch.documentName == "experiment.py")
        #expect(relaunch.documentURL?.standardizedFileURL == fileURL.standardizedFileURL)
        #expect(relaunch.source == "result = 2 + 2\n")
        #expect(!relaunch.hasUnsavedChanges)
    }

    @Test func workspaceFileStoragePersistsAndRejectsPathTraversal() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SilkWorkspaceFilesTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storage = WorkspaceFileStorage(directoryURL: tempDir)
        storage.save(named: "b.csv", data: Data("col\n2\n".utf8))
        storage.save(named: "a.csv", data: Data("col\n1\n".utf8))

        // Path traversal / nested path names must be ignored.
        storage.save(named: "../evil.txt", data: Data("nope".utf8))
        storage.save(named: "nested/file.csv", data: Data("nope".utf8))
        storage.save(named: "..", data: Data("nope".utf8))
        storage.save(named: ".", data: Data("nope".utf8))

        let loaded = storage.loadAll()
        #expect(loaded.map(\.name) == ["a.csv", "b.csv"])
        #expect(String(data: loaded[0].data, encoding: .utf8) == "col\n1\n")
        #expect(String(data: loaded[1].data, encoding: .utf8) == "col\n2\n")

        storage.delete(named: "a.csv")
        #expect(storage.loadAll().map(\.name) == ["b.csv"])
    }
}

// MARK: - Spyder Code Completion

@Suite("Spyder Code Completion")
struct CodeCompletionTests {
    @Test func attributeAndFloatRejectionContexts() {
        let dotSource = "import numpy as np\nnp."
        let dotCtx = CompletionAnalyzer.context(in: dotSource, atUTF16Offset: dotSource.utf16.count)
        #expect(dotCtx?.trigger == .attribute(expression: "np"))
        #expect(dotCtx?.prefix == "")
        #expect(dotCtx?.isAutomaticEligible() == true)
        #expect(dotCtx?.allowsTabTriggerWhenClosed == true)

        let chained = "result = np.linalg.no"
        let chainedCtx = CompletionAnalyzer.context(in: chained, atUTF16Offset: chained.utf16.count)
        #expect(chainedCtx?.trigger == .attribute(expression: "np.linalg"))
        #expect(chainedCtx?.prefix == "no")
        #expect(chainedCtx?.replacementRange == NSRange(location: 19, length: 2))

        // Numeric literals and ellipses must NOT trigger attribute completion.
        #expect(CompletionAnalyzer.context(in: "x = 3.", atUTF16Offset: 6) == nil)
        #expect(CompletionAnalyzer.context(in: "x = 3.14", atUTF16Offset: 8) == nil)
        #expect(CompletionAnalyzer.context(in: "x = ...", atUTF16Offset: 7) == nil)
    }

    @Test func suppressesStringsCommentsAndDefinitionSites() {
        let comment = "# np.lin"
        let commentCtx = CompletionAnalyzer.context(in: comment, atUTF16Offset: comment.utf16.count)
        #expect(commentCtx?.isInStringOrComment == true)
        #expect(commentCtx?.isAutomaticEligible() == false)

        let str = "msg = \"np.lin\""
        let strCtx = CompletionAnalyzer.context(in: str, atUTF16Offset: 12)
        #expect(strCtx?.isInStringOrComment == true)
        #expect(strCtx?.isAutomaticEligible() == false)

        let defLine = "def compute_val"
        let defCtx = CompletionAnalyzer.context(in: defLine, atUTF16Offset: defLine.utf16.count)
        #expect(defCtx?.isDefinitionSite == true)
        #expect(defCtx?.isAutomaticEligible() == false)
    }

    @Test func importAndFromImportContexts() {
        let imp = "import num"
        let impCtx = CompletionAnalyzer.context(in: imp, atUTF16Offset: imp.utf16.count)
        #expect(impCtx?.trigger == .importModule(parentModule: nil))
        #expect(impCtx?.prefix == "num")

        let sub = "import matplotlib."
        let subCtx = CompletionAnalyzer.context(in: sub, atUTF16Offset: sub.utf16.count)
        #expect(subCtx?.trigger == .importModule(parentModule: "matplotlib"))
        #expect(subCtx?.isAutomaticEligible() == true)

        let fromImp = "from numpy import lin"
        let fromCtx = CompletionAnalyzer.context(in: fromImp, atUTF16Offset: fromImp.utf16.count)
        #expect(fromCtx?.trigger == .fromImport(module: "numpy"))
        #expect(fromCtx?.prefix == "lin")
    }

    @Test func callKeywordArgumentContextAndExclusions() {
        let call = "np.linspace(0, 1, num=50,\n    en"
        let ctx = CompletionAnalyzer.context(in: call, atUTF16Offset: call.utf16.count)
        #expect(ctx?.trigger == .callArgument(callableExpression: "np.linspace", usedKeywords: ["num"]))
        #expect(ctx?.prefix == "en")

        // Inside `def foo(a` must NOT be treated as a call argument
        let defParams = "def foo(a"
        let defCtx = CompletionAnalyzer.context(in: defParams, atUTF16Offset: defParams.utf16.count)
        #expect(defCtx?.trigger == .identifier)
    }

    @Test func spyderPrivateDunderVisibilityAndRanking() {
        let candidates = [
            CompletionItem(label: "__init__", kind: .method, sourcePriority: 1),
            CompletionItem(label: "_helper", kind: .function, sourcePriority: 1),
            CompletionItem(label: "linspace", kind: .function, sourcePriority: 1),
            CompletionItem(label: "Linear", kind: .class, sourcePriority: 1),
            CompletionItem(label: "my_line_spacing", kind: .variable, sourcePriority: 2),
        ]

        // Public-only when prefix doesn't start with `_`
        let pub = CompletionAnalyzer.filterAndRank(candidates, prefix: "")
        #expect(!pub.contains { $0.label.hasPrefix("_") })

        // Prefix `"lin"` ranks exact-case prefix (`linspace`) before case-insensitive (`Linear`) before subsequence (`my_line_spacing`)
        let ranked = CompletionAnalyzer.filterAndRank(candidates, prefix: "lin")
        #expect(ranked.map(\.label) == ["linspace", "Linear", "my_line_spacing"])

        // Prefix `"_"` surfaces `_helper` before `__init__`
        let priv = CompletionAnalyzer.filterAndRank(candidates, prefix: "_")
        #expect(priv.first?.label == "_helper")
        #expect(priv.contains { $0.label == "__init__" })

        // Prefix `"__"` surfaces `__init__`
        let dunder = CompletionAnalyzer.filterAndRank(candidates, prefix: "__")
        #expect(dunder.map(\.label) == ["__init__"])
    }

    @Test func localStaticExtractionHandlesDefsClassesSelfAndIncompleteSyntax() {
        let source = """
        import numpy as np
        class Model:
            def __init__(self, learning_rate=0.01):
                self.weights = []
                self.bias = 0.0

            def predict(self, x_input):
                return self.
        """
        // `self.` on the last line should surface `weights`, `bias`, and `predict`.
        let selfCtx = CompletionAnalyzer.context(in: source, atUTF16Offset: source.utf16.count)!
        let selfItems = CompletionAnalyzer.localCompletions(in: source, context: selfCtx)
        let selfLabels = Set(selfItems.map(\.label))
        #expect(selfLabels.contains("weights"))
        #expect(selfLabels.contains("bias"))
        #expect(selfLabels.contains("predict"))

        // Calling a local `def` should suggest its keyword parameters (`alpha=`, `beta=`).
        let callSource = """
        def integrate(func, alpha=1.0, beta=2.0):
            return func(alpha)
        integrate(f, al
        """
        let callCtx = CompletionAnalyzer.context(in: callSource, atUTF16Offset: callSource.utf16.count)!
        let callItems = CompletionAnalyzer.localCompletions(in: callSource, context: callCtx)
        #expect(callItems.first?.label == "alpha=")
        #expect(callItems.first?.kind == .parameter)
    }

    @Test func smartSpyderInsertionAvoidsTrailingWordDuplication() {
        let text = "np.linspace" as NSString
        // Caret right after `np.lin` (offset 6), trailing `space` matches suffix of `linspace`.
        let ctx = CompletionAnalyzer.context(in: text as String, atUTF16Offset: 6)!
        let item = CompletionItem(label: "linspace", kind: .function)
        let edit = CompletionAnalyzer.insertionEdit(for: item, context: ctx, in: text)

        #expect(edit.replacementRange == NSRange(location: 3, length: 8))
        #expect(edit.insertedText == "linspace")
        #expect(edit.caretUTF16Offset == 11)
        #expect(text.replacingCharacters(in: edit.replacementRange, with: edit.insertedText) == "np.linspace")
    }

    @Test func bridgeDecodesCompletionsPayload() {
        let json = """
        {
          "type": "completions",
          "id": "cmp-1",
          "items": [
            {"label": "linspace", "insertText": "linspace", "kind": "function", "detail": "function", "signature": "linspace(start, stop, num=50)", "doc": "Return evenly spaced numbers.", "priority": 1}
          ]
        }
        """
        let message = BridgeMessage(body: json)
        #expect(message?.type == "completions")
        #expect(message?.id == "cmp-1")
        let item = message?.items?.first.flatMap(CompletionItem.init(payload:))
        #expect(item?.label == "linspace")
        #expect(item?.kind == .function)
        #expect(item?.signature == "linspace(start, stop, num=50)")
        #expect(item?.hasCalltip == true)
    }

    @Test @MainActor func completionControllerNavigationAutoDismissAndAsyncMerge() async throws {
        let controller = CodeCompletionController()
        let source = "pr"

        controller.update(
            source: source,
            utf16Offset: 2,
            line: 1,
            column: 3,
            anchorRect: CGRect(x: 20, y: 14, width: 2, height: 18),
            autoEnabled: true,
            isManual: false,
            workspaceVariables: [],
            runtimeProvider: { _, _, _ in
                [CompletionItem(label: "process_signal", kind: .function, signature: "process_signal(x)", sourcePriority: 1)]
            }
        )

        // Instant local completions should already be visible (`print`, `property`, ...).
        #expect(controller.isPresented)
        let initialCount = controller.items.count
        #expect(initialCount >= 2)

        // Wrap-around selection (0 -> last -> 0).
        controller.moveSelection(delta: -1)
        #expect(controller.selectedIndex == initialCount - 1)
        controller.moveSelection(delta: 1)
        #expect(controller.selectedIndex == 0)

        // Wait for debounced async runtime merge (`process_signal` should appear).
        for _ in 0..<40 where !controller.items.contains(where: { $0.label == "process_signal" }) {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.items.contains { $0.label == "process_signal" })

        // Navigating caret outside the prefix range dismisses the popup.
        controller.handleSelectionChange(utf16Range: NSRange(location: 10, length: 0))
        #expect(!controller.isPresented)

        // Exact single match auto-dismisses when automatic, but stays visible when manual.
        let exactSource = "isinstance"
        controller.update(
            source: exactSource,
            utf16Offset: exactSource.utf16.count,
            line: 1,
            column: exactSource.count + 1,
            anchorRect: .zero,
            autoEnabled: true,
            isManual: false,
            workspaceVariables: [],
            runtimeProvider: nil
        )
        #expect(!controller.isPresented)

        controller.update(
            source: exactSource,
            utf16Offset: exactSource.utf16.count,
            line: 1,
            column: exactSource.count + 1,
            anchorRect: .zero,
            autoEnabled: true,
            isManual: true,
            workspaceVariables: [],
            runtimeProvider: nil
        )
        #expect(controller.isPresented)
        #expect(controller.selectedItem?.label == "isinstance")
    }

    @Test @MainActor func calltipExpansionTogglesAndResetsOnDismiss() {
        let controller = CodeCompletionController()
        let source = "pr"

        controller.update(
            source: source,
            utf16Offset: 2,
            line: 1,
            column: 3,
            anchorRect: CGRect(x: 10, y: 10, width: 2, height: 18),
            autoEnabled: true,
            isManual: false,
            workspaceVariables: [],
            runtimeProvider: nil
        )

        #expect(controller.isPresented)
        #expect(!controller.isCalltipExpanded)

        controller.toggleCalltipExpanded()
        #expect(controller.isCalltipExpanded)

        // Navigating between items preserves the expanded parameter view.
        controller.moveSelection(delta: 1)
        #expect(controller.isCalltipExpanded)

        // Collapsing toggles back to single-line signature.
        controller.toggleCalltipExpanded()
        #expect(!controller.isCalltipExpanded)

        // Dismissing resets expansion state cleanly.
        controller.toggleCalltipExpanded()
        #expect(controller.isCalltipExpanded)
        controller.dismiss()
        #expect(!controller.isPresented)
        #expect(!controller.isCalltipExpanded)
    }

    @Test @MainActor func calltipTruncationDetectionMatchesOverflow() {
        let popupTextWidth: CGFloat = 290

        // Short signature and 1-line doc fit cleanly -> arrow hidden
        #expect(!CalltipTextMetrics.isTruncated(
            signature: "abs(x)",
            documentation: "Return the absolute value of a number.",
            availableWidth: popupTextWidth
        ))

        // Long parameter list overflows 1 line -> arrow shown
        #expect(CalltipTextMetrics.isTruncated(
            signature: "linspace(start, stop, num=50, endpoint=True, retstep=False, dtype=None, axis=0)",
            documentation: "",
            availableWidth: popupTextWidth
        ))

        // Short signature with long >2-line documentation -> arrow shown
        #expect(CalltipTextMetrics.isTruncated(
            signature: "foo(x)",
            documentation: "This documentation string is deliberately quite verbose so that when rendered at 10.5pt inside a 290pt completion footer it wraps onto at least three full lines and triggers the expand arrow.",
            availableWidth: popupTextWidth
        ))
    }
}

// MARK: - Spyder Auto-Colon & Auto-Indent

@Suite("Spyder Auto-Colon & Auto-Indent")
struct PythonIndentationTests {
    /// Applies an `EditorIndentEdit` to a string and renders the resulting
    /// caret as `|` (or selection as `[...]`) for concise assertions.
    private func applyEdit(_ edit: EditorIndentEdit, to source: String) -> (text: String, selectedRange: NSRange) {
        let ns = source as NSString
        let updated = ns.replacingCharacters(in: edit.replacementRange, with: edit.insertedText)
        return (updated, edit.selectedRange)
    }

    private func simulateReturn(
        _ marked: String,
        autoColons: Bool = true,
        autoIndent: Bool = true
    ) -> String {
        let marker = marked.range(of: "|")!
        let offset = marked[..<marker.lowerBound].utf16.count
        var plain = marked
        plain.removeSubrange(marker)

        guard let edit = PythonIndentation.returnEdit(
            in: plain as NSString,
            selectedRange: NSRange(location: offset, length: 0),
            autoInsertColons: autoColons,
            autoIndent: autoIndent
        ) else {
            return marked
        }
        let (updated, sel) = applyEdit(edit, to: plain)
        let ns = updated as NSString
        let prefix = ns.substring(to: sel.location)
        let suffix = ns.substring(from: sel.location)
        return prefix + "|" + suffix
    }

    @Test func autoInsertsColonsForAllCompoundStatements() {
        #expect(simulateReturn("def compute(x, y)|") == "def compute(x, y):\n    |")
        #expect(simulateReturn("async def fetch(url: str) -> dict|") == "async def fetch(url: str) -> dict:\n    |")
        #expect(simulateReturn("class Model|") == "class Model:\n    |")
        #expect(simulateReturn("class Child(Base)|") == "class Child(Base):\n    |")
        #expect(simulateReturn("if x > 0|") == "if x > 0:\n    |")
        #expect(simulateReturn("elif x == 0|") == "elif x == 0:\n    |")
        #expect(simulateReturn("else|") == "else:\n    |")
        #expect(simulateReturn("for i in range(10)|") == "for i in range(10):\n    |")
        #expect(simulateReturn("async for row in rows|") == "async for row in rows:\n    |")
        #expect(simulateReturn("while running|") == "while running:\n    |")
        #expect(simulateReturn("with open('a.txt') as f|") == "with open('a.txt') as f:\n    |")
        #expect(simulateReturn("async with lock|") == "async with lock:\n    |")
        #expect(simulateReturn("try|") == "try:\n    |")
        #expect(simulateReturn("except|") == "except:\n    |")
        #expect(simulateReturn("except ValueError as err|") == "except ValueError as err:\n    |")
        #expect(simulateReturn("except* ValueError|") == "except* ValueError:\n    |")
        #expect(simulateReturn("finally|") == "finally:\n    |")
        #expect(simulateReturn("match command|") == "match command:\n    |")
        #expect(simulateReturn("    case 'quit'|") == "    case 'quit':\n        |")
    }

    @Test func autoColonRespectsNegativeAndEdgeCases() {
        // Already ends with colon
        #expect(simulateReturn("if x > 0:|") == "if x > 0:\n    |")
        // Comment & string suppression
        #expect(simulateReturn("# if x > 0|") == "# if x > 0\n|")
        #expect(simulateReturn("msg = \"\"\"\nif x > 0|") == "msg = \"\"\"\nif x > 0\n|")
        // Incomplete headers must not get colons
        #expect(simulateReturn("if|") == "if\n|")
        #expect(simulateReturn("def foo|") == "def foo\n|")
        #expect(simulateReturn("for x|") == "for x\n|")
        #expect(simulateReturn("for x in|") == "for x in\n|")
        #expect(simulateReturn("while|") == "while\n|")
        #expect(simulateReturn("class|") == "class\n|")
        // Unclosed parentheses align instead of adding colon
        #expect(simulateReturn("def foo(x|") == "def foo(x\n        |")
        // Caret mid-line does not insert colon and trims leading spaces on the split tail (Spyder `fix_indent`)
        #expect(simulateReturn("if x| > 0") == "if x\n|> 0")
        #expect(simulateReturn("    x = a +| b") == "    x = a +\n    |b")
        // Inline ternary expression is not an `if` header
        #expect(simulateReturn("y = 1 if x else 2|") == "y = 1 if x else 2\n|")
        // Auto-colon disabled
        #expect(simulateReturn("if x > 0|", autoColons: false, autoIndent: true) == "if x > 0\n|")
        // Auto-colon enabled, auto-indent disabled
        #expect(simulateReturn("    if x > 0|", autoColons: true, autoIndent: false) == "    if x > 0:\n|")
    }

    @Test func multiLineDefHeaderAutoColonAndBaseIndent() {
        let multi = """
        class Calc:
            def add(
                self,
                a,
                b
            )|
        """
        let expected = """
        class Calc:
            def add(
                self,
                a,
                b
            ):
                |
        """
        #expect(simulateReturn(multi) == expected)
    }

    @Test func spyderAutoIndentRules() {
        // Carry existing indentation
        #expect(simulateReturn("    x = 1|") == "    x = 1\n    |")
        // Increase indent after colon with trailing comment
        #expect(simulateReturn("    if ok:  # branch|") == "    if ok:  # branch\n        |")
        // Dedent after return / pass / break / continue / raise
        #expect(simulateReturn("    return x|") == "    return x\n|")
        #expect(simulateReturn("        pass|") == "        pass\n    |")
        #expect(simulateReturn("        break|") == "        break\n    |")
        #expect(simulateReturn("        continue|") == "        continue\n    |")
        #expect(simulateReturn("        raise ValueError('bad')|") == "        raise ValueError('bad')\n    |")
        // Identifiers starting with dedent keywords must NOT dedent
        #expect(simulateReturn("    return_value = 1|") == "    return_value = 1\n    |")
        #expect(simulateReturn("    passed = True|") == "    passed = True\n    |")
        #expect(simulateReturn("    breakpoint()|") == "    breakpoint()\n    |")
        // Don't dedent below column 0
        #expect(simulateReturn("return 1|") == "return 1\n|")
    }

    @Test func bracketAlignmentEmptySplitAndClosingRestore() {
        // Open bracket with argument aligns to opening bracket + 1
        #expect(simulateReturn("result = compute(a, |") == "result = compute(a, \n                 |")
        // Open bracket at end of line uses hanging +4 indent
        #expect(simulateReturn("    items = [|") == "    items = [\n        |")
        // Empty bracket pair splits onto 3 lines with caret indented inside
        #expect(simulateReturn("    data = (|)") == "    data = (\n        |\n    )")
        #expect(simulateReturn("    arr = [|]") == "    arr = [\n        |\n    ]")
        #expect(simulateReturn("    cfg = {|}") == "    cfg = {\n        |\n    }")
        // Closing a multi-line call restores the opening line's indent
        let closedCall = """
            total = compute(
                alpha,
                beta
            )|
        """
        let expectedAfterClose = """
            total = compute(
                alpha,
                beta
            )
            |
        """
        #expect(simulateReturn(closedCall) == expectedAfterClose)
    }

    @Test func autoDedentsElseElifExceptFinallyAndCase() {
        // Pressing Enter on indented `else` auto-dedents AND inserts `:`
        let ifElse = """
        if x > 0:
            y = 1
            else|
        """
        let expectedIfElse = """
        if x > 0:
            y = 1
        else:
            |
        """
        #expect(simulateReturn(ifElse) == expectedIfElse)

        // Nested `if` aligns `elif` with the inner `if` (4 spaces), not outer (0 spaces)
        let nestedElif = """
        if outer:
            if inner:
                run()
                elif other|
        """
        let expectedNestedElif = """
        if outer:
            if inner:
                run()
            elif other:
                |
        """
        #expect(simulateReturn(nestedElif) == expectedNestedElif)

        // Typing `:` directly on indented `except ValueError` dedents to match `try`
        let tryExcept = "    try:\n        work()\n        except ValueError"
        let colonEdit = PythonIndentation.colonDedentEdit(
            in: tryExcept as NSString,
            at: NSRange(location: tryExcept.utf16.count, length: 0),
            autoIndent: true
        )
        #expect(colonEdit != nil)
        if let colonEdit {
            let (updated, sel) = applyEdit(colonEdit, to: tryExcept)
            #expect(updated == "    try:\n        work()\n    except ValueError:")
            #expect(sel == NSRange(location: updated.utf16.count, length: 0))
        }

        // `match`/`case`: subsequent `case` aligns with sibling `case` (4 spaces), not `match` (0 spaces)
        let matchCase = """
        match cmd:
            case 'a':
                go()
                case 'b'|
        """
        let expectedMatchCase = """
        match cmd:
            case 'a':
                go()
            case 'b':
                |
        """
        #expect(simulateReturn(matchCase) == expectedMatchCase)

        // First `case` right after `match` stays indented at 4 spaces
        let firstCase = "match cmd:\n    case 'a'|"
        #expect(simulateReturn(firstCase) == "match cmd:\n    case 'a':\n        |")
    }

    @Test func smartFourSpaceBackspace() {
        let eightSpaces = "        x = 1" as NSString
        // Caret at col 8 deletes 4 spaces back to col 4
        let edit8 = PythonIndentation.backspaceEdit(
            in: eightSpaces,
            selectedRange: NSRange(location: 8, length: 0),
            autoIndent: true
        )
        #expect(edit8?.replacementRange == NSRange(location: 4, length: 4))
        #expect(edit8?.selectedRange == NSRange(location: 4, length: 0))

        // Caret at col 6 deletes 2 spaces back to tab stop col 4
        let edit6 = PythonIndentation.backspaceEdit(
            in: eightSpaces,
            selectedRange: NSRange(location: 6, length: 0),
            autoIndent: true
        )
        #expect(edit6?.replacementRange == NSRange(location: 4, length: 2))
        #expect(edit6?.selectedRange == NSRange(location: 4, length: 0))

        // Caret after non-space character falls back to default 1-char delete (`nil`)
        #expect(PythonIndentation.backspaceEdit(
            in: eightSpaces,
            selectedRange: NSRange(location: 9, length: 0),
            autoIndent: true
        ) == nil)
    }

    @Test func multiLineTabIndentAndShiftTabUnindent() {
        let block = "a = 1\n\nb = 2"
        let fullRange = NSRange(location: 0, length: block.utf16.count)

        let indented = PythonIndentation.indentSelectionEdit(in: block as NSString, selectedRange: fullRange)
        #expect(indented != nil)
        let indentedText = indented.map { applyEdit($0, to: block).text }
        #expect(indentedText == "    a = 1\n\n    b = 2")

        // Unindent the indented block back to original
        if let indentedText {
            let sel = NSRange(location: 0, length: indentedText.utf16.count)
            let unindented = PythonIndentation.unindentEdit(in: indentedText as NSString, selectedRange: sel)
            #expect(unindented != nil)
            let restored = unindented.map { applyEdit($0, to: indentedText).text }
            #expect(restored == block)
        }

        // Unindent single line with 0-length caret shifts caret back with removed spaces
        let single = "    value = 42"
        let singleEdit = PythonIndentation.unindentEdit(
            in: single as NSString,
            selectedRange: NSRange(location: 7, length: 0)
        )
        #expect(singleEdit != nil)
        if let singleEdit {
            let (updated, sel) = applyEdit(singleEdit, to: single)
            #expect(updated == "value = 42")
            #expect(sel == NSRange(location: 3, length: 0))
        }
    }
}


