import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Shared platform-independent editor helpers

nonisolated enum EditorAutoCloseEdit: Equatable, Sendable {
    case insert(String, caretOffset: Int)
    case moveCaret(Int)
}

nonisolated enum EditorTextHelpers {
    /// Returns the dotted identifier at (or immediately before) the caret so
    /// the Docs button can resolve `np.zeros`, `input`, etc.
    static func symbol(atUTF16Offset location: Int, in text: NSString) -> String? {
        guard text.length > 0 else { return nil }

        func isIdentifierUnit(_ unit: unichar) -> Bool {
            (unit >= 48 && unit <= 57)
                || (unit >= 65 && unit <= 90)
                || (unit >= 97 && unit <= 122)
                || unit == 95
                || unit == 46
        }

        var start = min(max(location, 0), text.length)
        var end = start
        while start > 0 && isIdentifierUnit(text.character(at: start - 1)) { start -= 1 }
        while end < text.length && isIdentifierUnit(text.character(at: end)) { end += 1 }
        guard end > start else { return nil }

        var candidate = text.substring(with: NSRange(location: start, length: end - start))
        while candidate.hasPrefix(".") { candidate.removeFirst() }
        while candidate.hasSuffix(".") { candidate.removeLast() }

        guard let first = candidate.first, first.isLetter || first == "_" else { return nil }
        guard !candidate.contains("..") else { return nil }
        return candidate
    }

    /// Computes tab expansion, bracket auto-closing/step-over, and quote
    /// auto-closing/step-over edits for a single keystroke.
    static func autoCloseEdit(
        forReplacement text: String,
        at range: NSRange,
        in existing: NSString,
        autoClosesBrackets: Bool,
        autoClosesQuotes: Bool
    ) -> EditorAutoCloseEdit? {
        // Expand tabs so pasted/runnable Python never fails on mixed indentation.
        if text == "\t" {
            return .insert("    ", caretOffset: range.location + 4)
        }

        guard range.length == 0, text.count == 1 else { return nil }

        if autoClosesQuotes, text == "\"" || text == "'" {
            return quoteEdit(text, in: existing, at: range.location)
        }

        guard autoClosesBrackets else { return nil }

        let pairs: [String: String] = ["(": ")", "[": "]", "{": "}"]
        if let closer = pairs[text] {
            let nextUnit: unichar? = range.location < existing.length
                ? existing.character(at: range.location)
                : nil
            guard allowsAutoCloseBefore(nextUnit) else { return nil }
            return .insert(text + closer, caretOffset: range.location + 1)
        }

        if text == ")" || text == "]" || text == "}" {
            if range.location < existing.length,
               existing.substring(with: NSRange(location: range.location, length: 1)) == text {
                return .moveCaret(range.location + 1)
            }
        }

        return nil
    }

    /// Auto-closing is only appropriate when the caret sits before end-of-line,
    /// whitespace, or a closing/separating delimiter — never directly before
    /// content such as an identifier, literal, operator, or another opener.
    private static func allowsAutoCloseBefore(_ nextUnit: unichar?) -> Bool {
        guard let unit = nextUnit else { return true }
        switch unit {
        case 0x20, 0x09, 0x0A, 0x0D, // space, tab, LF, CR
             0x29, 0x5D, 0x7D,       // ), ], }
             0x2C, 0x3A, 0x3B:       // ,, :, ;
            return true
        default:
            return false
        }
    }

    private static func quoteEdit(_ quote: String, in existing: NSString, at location: Int) -> EditorAutoCloseEdit? {
        let nextUnit: unichar? = location < existing.length
            ? existing.character(at: location)
            : nil
        let next = nextUnit.flatMap(UnicodeScalar.init).map(String.init) ?? ""

        if next == quote {
            return .moveCaret(location + 1)
        }

        // Don't auto-close a quote directly before existing content.
        guard allowsAutoCloseBefore(nextUnit) else { return nil }

        let previous = location > 0
            ? existing.substring(with: NSRange(location: location - 1, length: 1))
            : ""
        let preceding = previous.unicodeScalars.first
        let followsWord = preceding.map {
            CharacterSet.alphanumerics.contains($0) || $0 == "_"
        } ?? false

        // Don't pair the third quote of a triple-quoted string, or turn an
        // apostrophe after a word into `''`.
        if previous == quote || followsWord { return nil }

        return .insert(quote + quote, caretOffset: location + 1)
    }

    static func gutterWidth(forLineCount lines: Int, digitWidth: CGFloat) -> CGFloat {
        let digits = CGFloat(String(max(1, lines)).count)
        return max(38, digits * digitWidth + 18)
    }

    @MainActor
    static func gutterWidth(forLineCount lines: Int) -> CGFloat {
        gutterWidth(forLineCount: lines, digitWidth: EditorTheme.gutterDigitWidth)
    }
}

// MARK: - iOS / iPadOS (UIKit)

#if canImport(UIKit)

/// UIKit-backed code editor wrapping `UITextView` with a visible-range gutter
/// view, O(log L) caret tracking, Spyder-style code completion, and single-pass
/// syntax highlighting.
struct PythonTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var cursor: EditorCursor
    let errorLine: Int?
    let autoClosesBrackets: Bool
    let autoClosesQuotes: Bool
    let autoCompletes: Bool
    let autoInsertsColons: Bool
    let autoIndents: Bool
    let completionController: CodeCompletionController
    let workspaceVariables: [PythonVariable]
    let runtimeCompletions: (CompletionContext, Int, Int) async -> [CompletionItem]

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> CodeEditorContainerView {
        let container = CodeEditorContainerView()
        container.textView.delegate = context.coordinator
        container.textView.text = text
        container.textView.inputAccessoryView = context.coordinator.makeAccessoryToolbar()
        context.coordinator.attachCompletionHooks(to: container.textView)
        context.coordinator.container = container
        context.coordinator.syncFromExternalText(text)
        return container
    }

    func updateUIView(_ container: CodeEditorContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.bindCompletionCallbacks()

        let errorChanged = context.coordinator.errorLine != errorLine
        context.coordinator.errorLine = errorLine

        // O(1) COW equality check avoids bridging `UITextView.text` on every
        // cursor movement or status bar update.
        if text != context.coordinator.lastSyncedText {
            let textView = container.textView
            if textView.text != text {
                let selection = textView.selectedRange
                textView.text = text
                let length = (text as NSString).length
                let location = min(selection.location, length)
                textView.selectedRange = NSRange(location: location, length: min(selection.length, length - location))
            }
            context.coordinator.syncFromExternalText(text)
            completionController.dismiss()
        } else if errorChanged {
            context.coordinator.applyHighlight()
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PythonTextEditor
        weak var container: CodeEditorContainerView?
        var errorLine: Int?
        var lastSyncedText = ""
        private(set) var lineIndex = LineIndex(text: "")

        private var highlightTask: Task<Void, Never>?
        private var isApplyingHighlight = false
        private var isApplyingCompletion = false
        private var isApplyingProgrammaticEdit = false

        init(parent: PythonTextEditor) {
            self.parent = parent
            self.errorLine = parent.errorLine
        }

        func bindCompletionCallbacks() {
            parent.completionController.onAcceptItem = { [weak self] item in
                self?.applyCompletion(item)
            }
        }

        func attachCompletionHooks(to textView: PythonTextView) {
            bindCompletionCallbacks()
            textView.isCompletionVisible = { [weak self] in
                self?.parent.completionController.isPresented ?? false
            }
            textView.onCompletionMoveUp = { [weak self] in
                self?.parent.completionController.moveSelection(delta: -1)
            }
            textView.onCompletionMoveDown = { [weak self] in
                self?.parent.completionController.moveSelection(delta: 1)
            }
            textView.onCompletionAccept = { [weak self] in
                self?.parent.completionController.acceptSelected()
            }
            textView.onCompletionDismiss = { [weak self] in
                self?.parent.completionController.dismiss()
            }
            textView.onCompletionTrigger = { [weak self] in
                self?.triggerCompletion(isManual: true)
            }
            textView.onUnindent = { [weak self] in
                self?.handleUnindent()
            }
        }

        func syncFromExternalText(_ text: String) {
            lastSyncedText = text
            lineIndex = LineIndex(text: text)
            container?.gutterView.lineIndex = lineIndex
            applyHighlight()
            updateGutterWidth()
        }

        // MARK: Highlighting

        func scheduleHighlight() {
            highlightTask?.cancel()
            guard (container?.textView.textStorage.length ?? 0) < 120_000 else { return }

            highlightTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
                self?.applyHighlight()
            }
        }

        func applyHighlight() {
            guard let textView = container?.textView, !isApplyingHighlight else { return }
            guard textView.markedTextRange == nil else { return }

            isApplyingHighlight = true
            defer { isApplyingHighlight = false }

            let text = textView.text ?? ""
            let storage = textView.textStorage
            let selection = textView.selectedRange

            if storage.length > 0 && storage.length < 120_000 {
                storage.beginEditing()
                storage.setAttributes(PythonSyntaxHighlighter.baseAttributes, range: NSRange(location: 0, length: storage.length))
                PythonSyntaxHighlighter.apply(to: storage, text: text)
                if let errorLine, let range = lineIndex.range(forLine: errorLine), range.length > 0, NSMaxRange(range) <= storage.length {
                    storage.addAttribute(.backgroundColor, value: EditorTheme.errorBackground, range: range)
                }
                storage.endEditing()
                textView.selectedRange = selection
            }

            textView.typingAttributes = PythonSyntaxHighlighter.baseAttributes
            container?.gutterView.errorLine = errorLine
            container?.gutterView.setNeedsDisplay()
        }

        // MARK: Gutter

        func updateGutterWidth() {
            guard let container else { return }
            let width = EditorTextHelpers.gutterWidth(forLineCount: lineIndex.lineCount)
            if abs(container.gutterWidth - width) > 0.5 {
                container.gutterWidth = width
            }
            container.gutterView.setNeedsDisplay()
        }

        // MARK: Caret tracking

        private func publishCursor() {
            guard let textView = container?.textView else { return }

            let string = (textView.text ?? "") as NSString
            let range = textView.selectedRange
            let location = min(range.location, string.length)

            let (line, column) = lineIndex.lineAndColumn(atUTF16Offset: location)

            let selectedLength = min(range.length, string.length - location)
            let selectedText = selectedLength > 0
                ? string.substring(with: NSRange(location: location, length: selectedLength))
                : ""

            let symbol = EditorTextHelpers.symbol(atUTF16Offset: location, in: string)
            let updated = EditorCursor(line: line, column: column, selectedText: selectedText, symbol: symbol)
            if parent.cursor != updated {
                parent.cursor = updated
            }
        }

        // MARK: Keyboard accessory

        func makeAccessoryToolbar() -> UIToolbar {
            let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
            toolbar.barStyle = .black
            toolbar.isTranslucent = true
            toolbar.tintColor = EditorTheme.caret
            toolbar.items = [
                UIBarButtonItem(systemItem: .flexibleSpace),
                UIBarButtonItem(title: "Tab", style: .plain, target: self, action: #selector(tabTapped)),
                UIBarButtonItem(
                    image: UIImage(systemName: "keyboard.chevron.compact.down"),
                    style: .plain,
                    target: self,
                    action: #selector(dismissTapped)
                ),
            ]
            return toolbar
        }

        @objc private func tabTapped() {
            if parent.completionController.isPresented {
                parent.completionController.acceptSelected()
                return
            }
            if let textView = container?.textView {
                let selection = textView.selectedRange
                if selection.length > 0,
                   let edit = PythonIndentation.indentSelectionEdit(
                       in: (textView.text ?? "") as NSString,
                       selectedRange: selection
                   ) {
                    applyIndentEdit(edit, in: textView)
                    return
                }
                if selection.length == 0,
                   CompletionAnalyzer.context(
                       in: textView.text ?? "",
                       atUTF16Offset: selection.location
                   )?.allowsTabTriggerWhenClosed == true {
                    triggerCompletion(isManual: true)
                    return
                }
            }
            container?.textView.insertText("    ")
        }

        private func handleUnindent() {
            guard let textView = container?.textView,
                  textView.markedTextRange == nil,
                  let edit = PythonIndentation.unindentEdit(
                      in: (textView.text ?? "") as NSString,
                      selectedRange: textView.selectedRange
                  )
            else { return }
            applyIndentEdit(edit, in: textView)
        }

        @objc private func dismissTapped() {
            parent.completionController.dismiss()
            container?.textView.resignFirstResponder()
        }

        // MARK: Code completion (UIKit)

        func triggerCompletion(isManual: Bool) {
            guard let textView = container?.textView else { return }
            guard textView.markedTextRange == nil else {
                parent.completionController.dismiss()
                return
            }
            let selection = textView.selectedRange
            guard selection.length == 0 else {
                parent.completionController.dismiss()
                return
            }
            let source = textView.text ?? ""
            let offset = min(selection.location, (source as NSString).length)
            let (line, column) = lineIndex.lineAndColumn(atUTF16Offset: offset)

            let anchorOffset = CompletionAnalyzer.context(in: source, atUTF16Offset: offset)?.anchorUTF16Offset ?? offset
            let rect = anchorRect(forUTF16Offset: anchorOffset)

            parent.completionController.update(
                source: source,
                utf16Offset: offset,
                line: line,
                column: column,
                anchorRect: rect,
                autoEnabled: parent.autoCompletes,
                isManual: isManual,
                workspaceVariables: parent.workspaceVariables,
                runtimeProvider: parent.runtimeCompletions
            )
        }

        private func anchorRect(forUTF16Offset offset: Int) -> CGRect {
            guard let container else { return .zero }
            let textView = container.textView
            let length = (textView.text ?? "" as String).utf16.count
            let clamped = min(max(offset, 0), length)
            guard let position = textView.position(from: textView.beginningOfDocument, offset: clamped) else {
                return .zero
            }
            let caret = textView.caretRect(for: position)
            guard !caret.isNull && !caret.isInfinite else { return .zero }
            return container.convert(caret, from: textView)
        }

        func applyCompletion(_ item: CompletionItem) {
            guard let textView = container?.textView,
                  let context = parent.completionController.activeContext
            else { return }

            let nsText = (textView.text ?? "") as NSString
            let edit = CompletionAnalyzer.insertionEdit(for: item, context: context, in: nsText)

            isApplyingCompletion = true
            parent.completionController.dismiss()

            if let startPos = textView.position(from: textView.beginningOfDocument, offset: edit.replacementRange.location),
               let endPos = textView.position(from: textView.beginningOfDocument, offset: NSMaxRange(edit.replacementRange)),
               let textRange = textView.textRange(from: startPos, to: endPos) {
                textView.replace(textRange, withText: edit.insertedText)
                moveCaret(in: textView, to: edit.caretUTF16Offset)
            }

            isApplyingCompletion = false
            applyHighlight()
        }

        // MARK: UITextViewDelegate

        func textViewDidChange(_ textView: UITextView) {
            let updated = textView.text ?? ""
            lastSyncedText = updated
            lineIndex = LineIndex(text: updated)
            container?.gutterView.lineIndex = lineIndex
            parent.text = updated
            updateGutterWidth()
            publishCursor()
            scheduleHighlight()
            if !isApplyingCompletion {
                triggerCompletion(isManual: false)
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            publishCursor()
            if !isApplyingCompletion {
                parent.completionController.handleSelectionChange(utf16Range: textView.selectedRange)
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.completionController.dismiss()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            container?.gutterView.setNeedsDisplay()
            if parent.completionController.isPresented,
               let context = parent.completionController.activeContext,
               let container {
                let rect = anchorRect(forUTF16Offset: context.anchorUTF16Offset)
                if rect.maxY < 0 || rect.minY > container.bounds.height {
                    parent.completionController.dismiss()
                } else {
                    parent.completionController.updateAnchor(rect)
                }
            }
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            guard !isApplyingProgrammaticEdit else { return true }

            if parent.completionController.isPresented {
                if text == "\n" || text == "\r" || text == "\t" {
                    parent.completionController.acceptSelected()
                    return false
                }
            } else if text == "\t" {
                let existing = (textView.text ?? "") as NSString
                if range.length > 0,
                   let edit = PythonIndentation.indentSelectionEdit(in: existing, selectedRange: range) {
                    applyIndentEdit(edit, in: textView)
                    return false
                }
                if range.length == 0,
                   CompletionAnalyzer.context(
                       in: textView.text ?? "",
                       atUTF16Offset: range.location
                   )?.allowsTabTriggerWhenClosed == true {
                    triggerCompletion(isManual: true)
                    return false
                }
            }

            let existing = (textView.text ?? "") as NSString

            if textView.markedTextRange == nil {
                if text == "\n" || text == "\r",
                   let edit = PythonIndentation.returnEdit(
                       in: existing,
                       selectedRange: range,
                       autoInsertColons: parent.autoInsertsColons,
                       autoIndent: parent.autoIndents
                   ) {
                    applyIndentEdit(edit, in: textView)
                    return false
                }

                if text == ":", range.length == 0,
                   let edit = PythonIndentation.colonDedentEdit(
                       in: existing,
                       at: range,
                       autoIndent: parent.autoIndents
                   ) {
                    applyIndentEdit(edit, in: textView)
                    return false
                }

                if text.isEmpty, range.length == 1,
                   textView.selectedRange.length == 0,
                   NSMaxRange(range) == textView.selectedRange.location,
                   let edit = PythonIndentation.backspaceEdit(
                       in: existing,
                       selectedRange: textView.selectedRange,
                       autoIndent: parent.autoIndents
                   ) {
                    applyIndentEdit(edit, in: textView)
                    return false
                }
            }

            guard let edit = EditorTextHelpers.autoCloseEdit(
                forReplacement: text,
                at: range,
                in: existing,
                autoClosesBrackets: parent.autoClosesBrackets,
                autoClosesQuotes: parent.autoClosesQuotes
            ) else {
                return true
            }

            switch edit {
            case .insert(let inserted, let caretOffset):
                isApplyingProgrammaticEdit = true
                textView.insertText(inserted)
                moveCaret(in: textView, to: caretOffset)
                isApplyingProgrammaticEdit = false
            case .moveCaret(let offset):
                moveCaret(in: textView, to: offset)
            }
            return false
        }

        private func applyIndentEdit(_ edit: EditorIndentEdit, in textView: UITextView) {
            guard let startPos = textView.position(from: textView.beginningOfDocument, offset: edit.replacementRange.location),
                  let endPos = textView.position(from: textView.beginningOfDocument, offset: NSMaxRange(edit.replacementRange)),
                  let textRange = textView.textRange(from: startPos, to: endPos)
            else { return }

            isApplyingProgrammaticEdit = true
            textView.replace(textRange, withText: edit.insertedText)
            setSelection(in: textView, to: edit.selectedRange)
            isApplyingProgrammaticEdit = false
        }

        private func setSelection(in textView: UITextView, to range: NSRange) {
            let length = (textView.text ?? "").utf16.count
            let loc = min(max(range.location, 0), length)
            let end = min(max(NSMaxRange(range), loc), length)
            guard let start = textView.position(from: textView.beginningOfDocument, offset: loc),
                  let finish = textView.position(from: textView.beginningOfDocument, offset: end)
            else { return }
            textView.selectedTextRange = textView.textRange(from: start, to: finish)
        }

        private func moveCaret(in textView: UITextView, to offset: Int) {
            guard let position = textView.position(from: textView.beginningOfDocument, offset: offset) else { return }
            textView.selectedTextRange = textView.textRange(from: position, to: position)
        }
    }
}

// MARK: - Container (UIKit)

final class CodeEditorContainerView: UIView {
    let gutterView = GutterView()
    let textView = PythonTextView()

    var gutterWidth: CGFloat = 44 {
        didSet {
            guard abs(gutterWidth - oldValue) > 0.5 else { return }
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = EditorTheme.background
        gutterView.textView = textView
        addSubview(gutterView)
        addSubview(textView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gutterView.frame = CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        textView.frame = CGRect(x: gutterWidth, y: 0, width: max(0, bounds.width - gutterWidth), height: bounds.height)
    }
}

// MARK: - Text view (UIKit)

final class PythonTextView: UITextView {
    var isCompletionVisible: (() -> Bool)?
    var onCompletionMoveUp: (() -> Void)?
    var onCompletionMoveDown: (() -> Void)?
    var onCompletionAccept: (() -> Void)?
    var onCompletionDismiss: (() -> Void)?
    var onCompletionTrigger: (() -> Void)?
    var onUnindent: (() -> Void)?

    private lazy var triggerCompletionCommand: UIKeyCommand = {
        let cmd = UIKeyCommand(input: " ", modifierFlags: .control, action: #selector(handleTriggerCompletion))
        cmd.wantsPriorityOverSystemBehavior = true
        return cmd
    }()

    private lazy var unindentCommand: UIKeyCommand = {
        let cmd = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(handleUnindent))
        cmd.wantsPriorityOverSystemBehavior = true
        return cmd
    }()

    private lazy var popupNavigationCommands: [UIKeyCommand] = {
        let down = UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(handleCompletionDown))
        let up = UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(handleCompletionUp))
        let acceptReturn = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(handleCompletionAccept))
        let acceptTab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(handleCompletionAccept))
        let dismiss = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleCompletionDismiss))
        for cmd in [down, up, acceptReturn, acceptTab, dismiss] {
            cmd.wantsPriorityOverSystemBehavior = true
        }
        return [down, up, acceptReturn, acceptTab, dismiss]
    }()

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        commands.append(triggerCompletionCommand)
        if isCompletionVisible?() == true {
            commands.append(contentsOf: popupNavigationCommands)
        } else {
            commands.append(unindentCommand)
        }
        return commands
    }

    @objc private func handleTriggerCompletion() { onCompletionTrigger?() }
    @objc private func handleUnindent() { onUnindent?() }
    @objc private func handleCompletionDown() { onCompletionMoveDown?() }
    @objc private func handleCompletionUp() { onCompletionMoveUp?() }
    @objc private func handleCompletionAccept() { onCompletionAccept?() }
    @objc private func handleCompletionDismiss() { onCompletionDismiss?() }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = EditorTheme.background
        textColor = EditorTheme.text
        tintColor = EditorTheme.caret
        font = EditorTheme.font
        typingAttributes = PythonSyntaxHighlighter.baseAttributes

        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardAppearance = .dark
        keyboardDismissMode = .interactive

        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .never
        contentInset = .zero
        textContainerInset = UIEdgeInsets(top: 14, left: 14, bottom: 48, right: 14)
        textContainer.lineFragmentPadding = 0

        showsVerticalScrollIndicator = true
        indicatorStyle = .white
        allowsEditingTextAttributes = false
    }
}

// MARK: - Line numbers (UIKit, visible-rect only)

final class GutterView: UIView {
    private static let numberAttributes: [NSAttributedString.Key: Any] = [
        .font: EditorTheme.gutterFont,
        .foregroundColor: EditorTheme.gutterText,
    ]

    weak var textView: PythonTextView? {
        didSet { setNeedsDisplay() }
    }

    var lineIndex = LineIndex(text: "") {
        didSet { setNeedsDisplay() }
    }

    var errorLine: Int? {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = EditorTheme.gutterBackground
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        EditorTheme.gutterBackground.setFill()
        UIRectFill(bounds)

        EditorTheme.gutterSeparator.setFill()
        UIRectFill(CGRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height))

        guard let textView else { return }
        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        guard textView.textStorage.length > 0 else {
            drawLine(1, y: textView.textContainerInset.top, fragmentHeight: EditorTheme.font.lineHeight)
            return
        }

        // Only query and draw glyphs intersecting the visible viewport.
        let inset = textView.textContainerInset
        let visibleRect = CGRect(
            x: 0,
            y: max(0, textView.contentOffset.y - inset.top - 40),
            width: max(1, textView.bounds.width),
            height: bounds.height + 80
        )
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let nsText = (textView.text ?? "") as NSString
        let originY = inset.top - textView.contentOffset.y

        if visibleGlyphRange.length > 0 {
            layoutManager.enumerateLineFragments(forGlyphRange: visibleGlyphRange) { fragmentRect, _, _, glyphRange, _ in
                let characterIndex = layoutManager.characterIndexForGlyph(at: glyphRange.location)
                let startsLogicalLine = characterIndex == 0
                    || (characterIndex > 0
                        && characterIndex <= nsText.length
                        && nsText.character(at: characterIndex - 1) == 0x0A)
                guard startsLogicalLine else { return }

                let y = originY + fragmentRect.minY
                guard y > -30, y < self.bounds.height else { return }

                let lineNumber = self.lineIndex.line(atUTF16Offset: characterIndex)
                self.drawLine(lineNumber, y: y, fragmentHeight: fragmentRect.height)
            }
        }

        // Draw trailing blank line number when the document ends with a newline.
        let extraRect = layoutManager.extraLineFragmentRect
        if extraRect.height > 0 {
            let y = originY + extraRect.minY
            if y > -30, y < bounds.height {
                drawLine(lineIndex.lineCount, y: y, fragmentHeight: extraRect.height)
            }
        }
    }

    private func drawLine(_ lineNumber: Int, y: CGFloat, fragmentHeight: CGFloat) {
        if errorLine == lineNumber {
            EditorTheme.error.setFill()
            UIBezierPath(
                roundedRect: CGRect(
                    x: 4,
                    y: y + 1,
                    width: 3,
                    height: max(4, fragmentHeight - 2)
                ),
                cornerRadius: 1.5
            ).fill()
        }

        let label = "\(lineNumber)" as NSString
        let size = label.size(withAttributes: Self.numberAttributes)
        let lineHeight = EditorTheme.gutterFont.lineHeight
        let point = CGPoint(
            x: bounds.width - 10 - size.width,
            y: y + max(0, (lineHeight - size.height) / 2)
        )
        label.draw(at: point, withAttributes: Self.numberAttributes)
    }
}

// MARK: - macOS (AppKit)

#elseif canImport(AppKit)

/// AppKit-backed code editor providing full parity with iPadOS: syntax
/// highlighting, visible-range gutter, error markers, auto-closing, Spyder-style
/// code completion, and caret/symbol tracking for Run Line and Docs.
struct PythonTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var cursor: EditorCursor
    let errorLine: Int?
    let autoClosesBrackets: Bool
    let autoClosesQuotes: Bool
    let autoCompletes: Bool
    let autoInsertsColons: Bool
    let autoIndents: Bool
    let completionController: CodeCompletionController
    let workspaceVariables: [PythonVariable]
    let runtimeCompletions: (CompletionContext, Int, Int) async -> [CompletionItem]

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> MacCodeEditorContainerView {
        let container = MacCodeEditorContainerView()
        container.textView.delegate = context.coordinator
        container.textView.string = text
        context.coordinator.attachCompletionHooks(to: container.textView)
        context.coordinator.container = container
        context.coordinator.observeScroll(in: container.scrollView)
        context.coordinator.syncFromExternalText(text)
        return container
    }

    func updateNSView(_ container: MacCodeEditorContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.bindCompletionCallbacks()

        let errorChanged = context.coordinator.errorLine != errorLine
        context.coordinator.errorLine = errorLine

        if text != context.coordinator.lastSyncedText {
            let textView = container.textView
            if textView.string != text {
                let selection = textView.selectedRange()
                textView.string = text
                let length = (text as NSString).length
                let location = min(selection.location, length)
                textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
            }
            context.coordinator.syncFromExternalText(text)
            completionController.dismiss()
        } else if errorChanged {
            context.coordinator.applyHighlight()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PythonTextEditor
        weak var container: MacCodeEditorContainerView?
        var errorLine: Int?
        var lastSyncedText = ""
        private(set) var lineIndex = LineIndex(text: "")

        private var highlightTask: Task<Void, Never>?
        private var isApplyingHighlight = false
        private var isApplyingCompletion = false
        private var isApplyingProgrammaticEdit = false
        private var scrollObserver: NSObjectProtocol?

        init(parent: PythonTextEditor) {
            self.parent = parent
            self.errorLine = parent.errorLine
        }

        deinit {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
        }

        func bindCompletionCallbacks() {
            parent.completionController.onAcceptItem = { [weak self] item in
                self?.applyCompletion(item)
            }
        }

        func attachCompletionHooks(to textView: MacPythonTextView) {
            bindCompletionCallbacks()
            textView.onTriggerCompletion = { [weak self] in
                self?.triggerCompletion(isManual: true)
            }
        }

        func observeScroll(in scrollView: NSScrollView) {
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.container?.gutterView.needsDisplay = true
                    if self.parent.completionController.isPresented,
                       let context = self.parent.completionController.activeContext,
                       let container = self.container {
                        let rect = self.anchorRect(forUTF16Offset: context.anchorUTF16Offset)
                        if rect.maxY < 0 || rect.minY > container.bounds.height {
                            self.parent.completionController.dismiss()
                        } else {
                            self.parent.completionController.updateAnchor(rect)
                        }
                    }
                }
            }
        }

        func syncFromExternalText(_ text: String) {
            lastSyncedText = text
            lineIndex = LineIndex(text: text)
            container?.gutterView.lineIndex = lineIndex
            applyHighlight()
            updateGutterWidth()
            publishCursor()
        }

        func scheduleHighlight() {
            highlightTask?.cancel()
            guard (container?.textView.textStorage?.length ?? 0) < 120_000 else { return }

            highlightTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
                self?.applyHighlight()
            }
        }

        func applyHighlight() {
            guard let textView = container?.textView,
                  let storage = textView.textStorage,
                  !isApplyingHighlight
            else { return }
            guard !textView.hasMarkedText() else { return }

            isApplyingHighlight = true
            defer { isApplyingHighlight = false }

            let text = textView.string
            let selection = textView.selectedRange()

            if storage.length > 0 && storage.length < 120_000 {
                storage.beginEditing()
                storage.setAttributes(PythonSyntaxHighlighter.baseAttributes, range: NSRange(location: 0, length: storage.length))
                PythonSyntaxHighlighter.apply(to: storage, text: text)
                if let errorLine, let range = lineIndex.range(forLine: errorLine), range.length > 0, NSMaxRange(range) <= storage.length {
                    storage.addAttribute(.backgroundColor, value: EditorTheme.errorBackground, range: range)
                }
                storage.endEditing()
                textView.setSelectedRange(selection)
            }

            textView.typingAttributes = PythonSyntaxHighlighter.baseAttributes
            container?.gutterView.errorLine = errorLine
            container?.gutterView.needsDisplay = true
        }

        func updateGutterWidth() {
            guard let container else { return }
            let width = EditorTextHelpers.gutterWidth(forLineCount: lineIndex.lineCount)
            if abs(container.gutterWidth - width) > 0.5 {
                container.gutterWidth = width
            }
            container.gutterView.needsDisplay = true
        }

        private func publishCursor() {
            guard let textView = container?.textView else { return }

            let string = textView.string as NSString
            let range = textView.selectedRange()
            let location = min(range.location, string.length)

            let (line, column) = lineIndex.lineAndColumn(atUTF16Offset: location)

            let selectedLength = min(range.length, string.length - location)
            let selectedText = selectedLength > 0
                ? string.substring(with: NSRange(location: location, length: selectedLength))
                : ""

            let symbol = EditorTextHelpers.symbol(atUTF16Offset: location, in: string)
            let updated = EditorCursor(line: line, column: column, selectedText: selectedText, symbol: symbol)
            if parent.cursor != updated {
                parent.cursor = updated
            }
        }

        // MARK: Code completion (AppKit)

        func triggerCompletion(isManual: Bool) {
            guard let textView = container?.textView else { return }
            guard !textView.hasMarkedText() else {
                parent.completionController.dismiss()
                return
            }
            let selection = textView.selectedRange()
            guard selection.length == 0 else {
                parent.completionController.dismiss()
                return
            }
            let source = textView.string
            let offset = min(selection.location, (source as NSString).length)
            let (line, column) = lineIndex.lineAndColumn(atUTF16Offset: offset)

            let anchorOffset = CompletionAnalyzer.context(in: source, atUTF16Offset: offset)?.anchorUTF16Offset ?? offset
            let rect = anchorRect(forUTF16Offset: anchorOffset)

            parent.completionController.update(
                source: source,
                utf16Offset: offset,
                line: line,
                column: column,
                anchorRect: rect,
                autoEnabled: parent.autoCompletes,
                isManual: isManual,
                workspaceVariables: parent.workspaceVariables,
                runtimeProvider: parent.runtimeCompletions
            )
        }

        private func anchorRect(forUTF16Offset offset: Int) -> CGRect {
            guard let container else { return .zero }
            let textView = container.textView
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer,
                  let storage = textView.textStorage
            else { return .zero }

            let origin = textView.textContainerOrigin
            let lineHeight = max(16, EditorTheme.font.ascender - EditorTheme.font.descender + EditorTheme.font.leading)
            let length = storage.length
            let clamped = min(max(offset, 0), length)

            let localRect: NSRect
            if length == 0 {
                localRect = NSRect(x: origin.x, y: origin.y, width: 2, height: lineHeight)
            } else if clamped >= length {
                let extraRect = layoutManager.extraLineFragmentRect
                if extraRect.height > 0 {
                    localRect = NSRect(
                        x: origin.x + extraRect.minX,
                        y: origin.y + extraRect.minY,
                        width: 2,
                        height: extraRect.height
                    )
                } else {
                    let prevGlyph = layoutManager.glyphIndexForCharacter(at: length - 1)
                    let prevRect = layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: prevGlyph, length: 1),
                        in: textContainer
                    )
                    localRect = NSRect(
                        x: origin.x + prevRect.maxX,
                        y: origin.y + prevRect.minY,
                        width: 2,
                        height: max(lineHeight, prevRect.height)
                    )
                }
            } else {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: clamped)
                let glyphRect = layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: glyphIndex, length: 1),
                    in: textContainer
                )
                localRect = NSRect(
                    x: origin.x + glyphRect.minX,
                    y: origin.y + glyphRect.minY,
                    width: max(2, glyphRect.width),
                    height: max(lineHeight, glyphRect.height)
                )
            }

            return container.convert(localRect, from: textView)
        }

        func applyCompletion(_ item: CompletionItem) {
            guard let textView = container?.textView,
                  let context = parent.completionController.activeContext
            else { return }

            let nsText = textView.string as NSString
            let edit = CompletionAnalyzer.insertionEdit(for: item, context: context, in: nsText)

            isApplyingCompletion = true
            parent.completionController.dismiss()

            if textView.shouldChangeText(in: edit.replacementRange, replacementString: edit.insertedText) {
                textView.replaceCharacters(in: edit.replacementRange, with: edit.insertedText)
                textView.didChangeText()
                textView.setSelectedRange(NSRange(location: edit.caretUTF16Offset, length: 0))
            }

            isApplyingCompletion = false
            applyHighlight()
            textView.window?.makeFirstResponder(textView)
        }

        // MARK: NSTextViewDelegate

        func textDidChange(_ notification: Notification) {
            guard let textView = container?.textView else { return }
            let updated = textView.string
            lastSyncedText = updated
            lineIndex = LineIndex(text: updated)
            container?.gutterView.lineIndex = lineIndex
            parent.text = updated
            updateGutterWidth()
            publishCursor()
            scheduleHighlight()
            if !isApplyingCompletion {
                triggerCompletion(isManual: false)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            publishCursor()
            if let textView = container?.textView, !isApplyingCompletion {
                parent.completionController.handleSelectionChange(utf16Range: textView.selectedRange())
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.completionController.dismiss()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if parent.completionController.isPresented {
                switch commandSelector {
                case #selector(NSResponder.moveDown(_:)):
                    parent.completionController.moveSelection(delta: 1)
                    return true
                case #selector(NSResponder.moveUp(_:)):
                    parent.completionController.moveSelection(delta: -1)
                    return true
                case #selector(NSResponder.pageDown(_:)):
                    parent.completionController.pageSelection(delta: 7)
                    return true
                case #selector(NSResponder.pageUp(_:)):
                    parent.completionController.pageSelection(delta: -7)
                    return true
                case #selector(NSResponder.insertNewline(_:)),
                     #selector(NSResponder.insertTab(_:)):
                    parent.completionController.acceptSelected()
                    return true
                case #selector(NSResponder.cancelOperation(_:)):
                    parent.completionController.dismiss()
                    return true
                default:
                    break
                }
            } else {
                if commandSelector == #selector(NSResponder.complete(_:)) {
                    triggerCompletion(isManual: true)
                    return true
                }
                if commandSelector == #selector(NSResponder.insertNewline(_:)),
                   !textView.hasMarkedText(),
                   let edit = PythonIndentation.returnEdit(
                       in: textView.string as NSString,
                       selectedRange: textView.selectedRange(),
                       autoInsertColons: parent.autoInsertsColons,
                       autoIndent: parent.autoIndents
                   ) {
                    applyIndentEdit(edit, in: textView)
                    return true
                }
                if commandSelector == #selector(NSResponder.deleteBackward(_:)),
                   !textView.hasMarkedText(),
                   let edit = PythonIndentation.backspaceEdit(
                       in: textView.string as NSString,
                       selectedRange: textView.selectedRange(),
                       autoIndent: parent.autoIndents
                   ) {
                    applyIndentEdit(edit, in: textView)
                    return true
                }
                if commandSelector == #selector(NSResponder.insertTab(_:)) {
                    let selection = textView.selectedRange()
                    if selection.length > 0,
                       let edit = PythonIndentation.indentSelectionEdit(
                           in: textView.string as NSString,
                           selectedRange: selection
                       ) {
                        applyIndentEdit(edit, in: textView)
                        return true
                    }
                    if selection.length == 0,
                       CompletionAnalyzer.context(
                           in: textView.string,
                           atUTF16Offset: selection.location
                       )?.allowsTabTriggerWhenClosed == true {
                        triggerCompletion(isManual: true)
                        return true
                    }
                    textView.insertText("    ", replacementRange: selection)
                    return true
                }
                if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                    if !textView.hasMarkedText(),
                       let edit = PythonIndentation.unindentEdit(
                           in: textView.string as NSString,
                           selectedRange: textView.selectedRange()
                       ) {
                        applyIndentEdit(edit, in: textView)
                    }
                    return true
                }
            }
            return false
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            guard !isApplyingProgrammaticEdit else { return true }
            guard let replacement = replacementString else { return true }
            let existing = textView.string as NSString

            if replacement == ":", affectedCharRange.length == 0,
               !textView.hasMarkedText(),
               let edit = PythonIndentation.colonDedentEdit(
                   in: existing,
                   at: affectedCharRange,
                   autoIndent: parent.autoIndents
               ) {
                applyIndentEdit(edit, in: textView)
                return false
            }

            guard let edit = EditorTextHelpers.autoCloseEdit(
                forReplacement: replacement,
                at: affectedCharRange,
                in: existing,
                autoClosesBrackets: parent.autoClosesBrackets,
                autoClosesQuotes: parent.autoClosesQuotes
            ) else {
                return true
            }

            switch edit {
            case .insert(let inserted, let caretOffset):
                isApplyingProgrammaticEdit = true
                textView.insertText(inserted, replacementRange: affectedCharRange)
                textView.setSelectedRange(NSRange(location: caretOffset, length: 0))
                isApplyingProgrammaticEdit = false
            case .moveCaret(let offset):
                textView.setSelectedRange(NSRange(location: offset, length: 0))
            }
            return false
        }

        private func applyIndentEdit(_ edit: EditorIndentEdit, in textView: NSTextView) {
            isApplyingProgrammaticEdit = true
            defer { isApplyingProgrammaticEdit = false }

            if textView.shouldChangeText(in: edit.replacementRange, replacementString: edit.insertedText) {
                textView.replaceCharacters(in: edit.replacementRange, with: edit.insertedText)
                textView.didChangeText()
                let length = (textView.string as NSString).length
                let loc = min(max(edit.selectedRange.location, 0), length)
                let len = min(max(edit.selectedRange.length, 0), length - loc)
                textView.setSelectedRange(NSRange(location: loc, length: len))
            }
        }
    }
}

final class MacPythonTextView: NSTextView {
    var onTriggerCompletion: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) && event.charactersIgnoringModifiers == " " {
            onTriggerCompletion?()
            return
        }
        super.keyDown(with: event)
    }
}

final class MacCodeEditorContainerView: NSView {
    let gutterView = MacGutterView()
    let scrollView = NSScrollView()
    let textView: MacPythonTextView

    override var isFlipped: Bool { true }

    var gutterWidth: CGFloat = 44 {
        didSet {
            guard abs(gutterWidth - oldValue) > 0.5 else { return }
            needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        self.textView = MacPythonTextView(frame: .zero, textContainer: container)
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.backgroundColor = EditorTheme.background.cgColor

        configureTextView()
        configureScrollView()

        gutterView.textView = textView
        gutterView.scrollView = scrollView
        addSubview(gutterView)
        addSubview(scrollView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureTextView() {
        textView.backgroundColor = EditorTheme.background
        textView.textColor = EditorTheme.text
        textView.insertionPointColor = EditorTheme.caret
        textView.font = EditorTheme.font
        textView.typingAttributes = PythonSyntaxHighlighter.baseAttributes
        textView.isRichText = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
    }

    private func configureScrollView() {
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = EditorTheme.background
        scrollView.borderType = .noBorder
    }

    override func layout() {
        super.layout()
        gutterView.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        scrollView.frame = NSRect(
            x: gutterWidth,
            y: 0,
            width: max(0, bounds.width - gutterWidth),
            height: bounds.height
        )
    }
}

final class MacGutterView: NSView {
    private static let numberAttributes: [NSAttributedString.Key: Any] = [
        .font: EditorTheme.gutterFont,
        .foregroundColor: EditorTheme.gutterText,
    ]

    weak var textView: NSTextView?
    weak var scrollView: NSScrollView?

    var lineIndex = LineIndex(text: "") {
        didSet { needsDisplay = true }
    }

    var errorLine: Int? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        EditorTheme.gutterBackground.setFill()
        bounds.fill()

        EditorTheme.gutterSeparator.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()

        guard
            let textView,
            let scrollView,
            let layoutManager = textView.layoutManager,
            let textContainer = textView.textContainer
        else { return }

        let insetTop = textView.textContainerInset.height
        let scrollOffsetY = scrollView.contentView.bounds.origin.y

        guard (textView.textStorage?.length ?? 0) > 0 else {
            drawLine(1, y: insetTop, fragmentHeight: EditorTheme.font.ascender - EditorTheme.font.descender)
            return
        }

        let visibleRect = NSRect(
            x: 0,
            y: max(0, scrollOffsetY - insetTop - 40),
            width: max(1, textView.bounds.width),
            height: bounds.height + 80
        )
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let nsText = textView.string as NSString
        let originY = insetTop - scrollOffsetY

        if visibleGlyphRange.length > 0 {
            layoutManager.enumerateLineFragments(forGlyphRange: visibleGlyphRange) { fragmentRect, _, _, glyphRange, _ in
                let characterIndex = layoutManager.characterIndexForGlyph(at: glyphRange.location)
                let startsLogicalLine = characterIndex == 0
                    || (characterIndex > 0
                        && characterIndex <= nsText.length
                        && nsText.character(at: characterIndex - 1) == 0x0A)
                guard startsLogicalLine else { return }

                let y = originY + fragmentRect.minY
                guard y > -30, y < self.bounds.height else { return }

                let lineNumber = self.lineIndex.line(atUTF16Offset: characterIndex)
                self.drawLine(lineNumber, y: y, fragmentHeight: fragmentRect.height)
            }
        }

        let extraRect = layoutManager.extraLineFragmentRect
        if extraRect.height > 0 {
            let y = originY + extraRect.minY
            if y > -30, y < bounds.height {
                drawLine(lineIndex.lineCount, y: y, fragmentHeight: extraRect.height)
            }
        }
    }

    private func drawLine(_ lineNumber: Int, y: CGFloat, fragmentHeight: CGFloat) {
        if errorLine == lineNumber {
            EditorTheme.error.setFill()
            NSBezierPath(
                roundedRect: NSRect(
                    x: 4,
                    y: y + 1,
                    width: 3,
                    height: max(4, fragmentHeight - 2)
                ),
                xRadius: 1.5,
                yRadius: 1.5
            ).fill()
        }

        let label = "\(lineNumber)" as NSString
        let size = label.size(withAttributes: Self.numberAttributes)
        let point = NSPoint(
            x: bounds.width - 10 - size.width,
            y: y + max(0, (fragmentHeight - size.height) / 2)
        )
        label.draw(at: point, withAttributes: Self.numberAttributes)
    }
}

#endif
