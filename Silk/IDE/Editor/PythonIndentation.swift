import Foundation

// MARK: - Indentation & Auto-Colon Edit Result

nonisolated struct EditorIndentEdit: Equatable, Sendable {
    let replacementRange: NSRange
    let insertedText: String
    let selectedRange: NSRange

    init(replacementRange: NSRange, insertedText: String, caretUTF16Offset: Int) {
        self.replacementRange = replacementRange
        self.insertedText = insertedText
        self.selectedRange = NSRange(location: caretUTF16Offset, length: 0)
    }

    init(replacementRange: NSRange, insertedText: String, selectedRange: NSRange) {
        self.replacementRange = replacementRange
        self.insertedText = insertedText
        self.selectedRange = selectedRange
    }
}

// MARK: - Spyder-style Auto-Colon & Auto-Indent Engine

/// Implements Spyder's Python auto-colon insertion, smart indentation
/// (`fix_indent`), block dedenting (`else`/`elif`/`except`/`finally`/`case`),
/// smart 4-space Backspace, and multi-line Tab / Shift+Tab indentation.
nonisolated enum PythonIndentation {
    static let defaultIndentWidth = 4

    // MARK: Enter / Return

    /// Computes the edit for pressing `Enter`/`Return` at `selectedRange`,
    /// combining Spyder's `autoinsert_colons` and `fix_indent` rules.
    static func returnEdit(
        in text: NSString,
        selectedRange: NSRange,
        autoInsertColons: Bool,
        autoIndent: Bool,
        indentWidth: Int = defaultIndentWidth
    ) -> EditorIndentEdit? {
        guard autoInsertColons || autoIndent else { return nil }

        let length = text.length
        let location = min(max(selectedRange.location, 0), length)
        let selectionEnd = min(max(NSMaxRange(selectedRange), location), length)

        let units = utf16Units(of: text)
        let lineStart = findLineStart(in: units, from: location)
        let lineEnd = findLineEnd(in: units, from: selectionEnd)

        let beforeCaret = stringFromUTF16(units, start: lineStart, end: location)
        let afterCaret = stringFromUTF16(units, start: selectionEnd, end: lineEnd)
        let currentIndentWidth = leadingIndentWidth(of: beforeCaret, tabWidth: indentWidth)

        // Scan lexical state from start of document up to `location`.
        let state = scanLexicalState(units: units, upTo: location, tabWidth: indentWidth)

        // 1. Determine whether Spyder's auto-colon should fire.
        var shouldInsertColon = false
        var colonDedentTarget: Int?

        if autoInsertColons,
           !state.inString,
           !state.inComment,
           state.openBrackets.isEmpty,
           afterCaret.trimmingCharacters(in: .whitespaces).isEmpty {
            let logical = logicalStatementInfo(
                units: units,
                currentLineStart: lineStart,
                caretOffset: location,
                closingLineStart: state.lastClosedBracketLineStart,
                tabWidth: indentWidth
            )
            if shouldAutoInsertColon(forStatement: logical.code) {
                shouldInsertColon = true
                if autoIndent {
                    let trimmedCurrent = stripCommentFromSingleLine(beforeCaret)
                        .trimmingCharacters(in: .whitespaces)
                    colonDedentTarget = dedentIndentForCompoundHeader(
                        trimmedLine: trimmedCurrent,
                        currentIndent: currentIndentWidth,
                        units: units,
                        currentLineStart: lineStart,
                        indentWidth: indentWidth
                    )
                }
            }
        }

        // 2. If only auto-colon is enabled (auto-indent disabled), insert `:\n` cleanly.
        if !autoIndent {
            guard shouldInsertColon else { return nil }
            let trimmedBeforeEnd = trimTrailingHorizontalWhitespace(in: units, start: lineStart, end: location)
            let replaceRange = NSRange(location: trimmedBeforeEnd, length: selectionEnd - trimmedBeforeEnd)
            let inserted = ":\n"
            return EditorIndentEdit(
                replacementRange: replaceRange,
                insertedText: inserted,
                caretUTF16Offset: trimmedBeforeEnd + 2
            )
        }

        // 3. Compute the next line's indentation (Spyder `fix_indent`).
        var replaceStart = location
        var prefixInsertion = ""

        if shouldInsertColon {
            let trimmedBeforeEnd = trimTrailingHorizontalWhitespace(in: units, start: lineStart, end: location)
            if let dedented = colonDedentTarget, dedented < currentIndentWidth {
                // Dedent the current line (e.g. `    else` -> `else:`) and append `:`.
                let codeStart = firstNonWhitespaceOffset(in: units, from: lineStart, limit: trimmedBeforeEnd)
                let codeSegment = stringFromUTF16(units, start: codeStart, end: trimmedBeforeEnd)
                replaceStart = lineStart
                prefixInsertion = String(repeating: " ", count: dedented) + codeSegment + ":"
            } else {
                replaceStart = trimmedBeforeEnd
                prefixInsertion = ":"
            }
        }

        // Consume horizontal spaces immediately after caret when splitting a line
        // so the moved tail aligns cleanly with the new indentation.
        var replaceEnd = selectionEnd
        if !state.inString && !state.inComment {
            while replaceEnd < lineEnd && (units[replaceEnd] == 0x20 || units[replaceEnd] == 0x09) {
                replaceEnd += 1
            }
        }

        let effectiveCurrentIndent = colonDedentTarget ?? currentIndentWidth

        // Empty-bracket expansion: `func(|)` / `[|]` / `{|}` -> put closing bracket on its own line.
        if !shouldInsertColon,
           !state.inString,
           !state.inComment,
           let topBracket = state.openBrackets.last,
           topBracket.lineStart == lineStart,
           !topBracket.hasContentAfterOnSameLine,
           replaceEnd < lineEnd,
           units[replaceEnd] == matchingCloser(for: topBracket.char) {
            let innerIndent = String(repeating: " ", count: topBracket.lineIndent + indentWidth)
            let outerIndent = String(repeating: " ", count: topBracket.lineIndent)
            let inserted = "\n" + innerIndent + "\n" + outerIndent
            let caretOffset = replaceStart + 1 + innerIndent.utf16.count
            return EditorIndentEdit(
                replacementRange: NSRange(location: replaceStart, length: replaceEnd - replaceStart),
                insertedText: inserted,
                caretUTF16Offset: caretOffset
            )
        }

        let nextIndentCount: Int
        if state.inString {
            nextIndentCount = effectiveCurrentIndent
        } else if let topBracket = state.openBrackets.last {
            // Inside unclosed `(`, `[`, or `{`:
            // - If items follow the opening bracket on that line, align right after it (`col + 1`).
            // - Otherwise use a hanging indent (`lineIndent + indentWidth`).
            if topBracket.hasContentAfterOnSameLine {
                nextIndentCount = topBracket.column + 1
            } else {
                nextIndentCount = topBracket.lineIndent + indentWidth
            }
        } else {
            // Balanced brackets: compute logical statement & base indent.
            let logical = logicalStatementInfo(
                units: units,
                currentLineStart: lineStart,
                caretOffset: location,
                closingLineStart: state.lastClosedBracketLineStart,
                tabWidth: indentWidth
            )
            let baseIndent = (colonDedentTarget != nil) ? effectiveCurrentIndent : logical.baseIndent

            let codeBeforeComment = stripCommentFromSingleLine(beforeCaret)
                .trimmingCharacters(in: .whitespaces)
            let endsWithColon = shouldInsertColon || endsWithUnquotedColon(beforeCaret)
            let endsWithBackslash = !state.inComment && codeBeforeComment.hasSuffix("\\")

            if endsWithColon {
                nextIndentCount = baseIndent + indentWidth
            } else if endsWithBackslash {
                let isContinuationAlready = lineStart > 0 && previousLineEndedWithBackslash(units: units, beforeLineStart: lineStart)
                nextIndentCount = isContinuationAlready ? currentIndentWidth : baseIndent + indentWidth
            } else if isDedentingStatement(logical.code) {
                nextIndentCount = max(0, baseIndent - indentWidth)
            } else {
                nextIndentCount = baseIndent
            }
        }

        let nextIndent = String(repeating: " ", count: max(0, nextIndentCount))
        let inserted = prefixInsertion + "\n" + nextIndent
        let caretOffset = replaceStart + (inserted as NSString).length

        return EditorIndentEdit(
            replacementRange: NSRange(location: replaceStart, length: replaceEnd - replaceStart),
            insertedText: inserted,
            caretUTF16Offset: caretOffset
        )
    }

    // MARK: Colon typing auto-dedent (`else:`, `elif ...:`, `except:`, `finally:`, `case ...:`)

    /// When typing `:` on an indented `else`/`elif`/`except`/`finally`/`case`
    /// line, automatically dedents the line to align with its matching opener
    /// (Spyder's block-header auto-dedent).
    static func colonDedentEdit(
        in text: NSString,
        at range: NSRange,
        autoIndent: Bool,
        indentWidth: Int = defaultIndentWidth
    ) -> EditorIndentEdit? {
        guard autoIndent, range.length == 0 else { return nil }
        let length = text.length
        let location = min(max(range.location, 0), length)
        let units = utf16Units(of: text)
        let lineStart = findLineStart(in: units, from: location)
        let lineEnd = findLineEnd(in: units, from: location)

        let afterCaret = stringFromUTF16(units, start: location, end: lineEnd)
        guard afterCaret.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        let state = scanLexicalState(units: units, upTo: location, tabWidth: indentWidth)
        guard !state.inString, !state.inComment, state.openBrackets.isEmpty else { return nil }

        let beforeCaret = stringFromUTF16(units, start: lineStart, end: location)
        let currentIndent = leadingIndentWidth(of: beforeCaret, tabWidth: indentWidth)
        guard currentIndent > 0 else { return nil }

        let trimmed = beforeCaret.trimmingCharacters(in: .whitespaces)
        guard let targetIndent = dedentIndentForCompoundHeader(
            trimmedLine: trimmed,
            currentIndent: currentIndent,
            units: units,
            currentLineStart: lineStart,
            indentWidth: indentWidth
        ), targetIndent < currentIndent else {
            return nil
        }

        let inserted = String(repeating: " ", count: targetIndent) + trimmed + ":"
        return EditorIndentEdit(
            replacementRange: NSRange(location: lineStart, length: location - lineStart),
            insertedText: inserted,
            caretUTF16Offset: lineStart + (inserted as NSString).length
        )
    }

    // MARK: Smart 4-space Backspace

    /// When backspacing inside leading spaces on a line, deletes back to the
    /// previous indentation stop (multiple of `indentWidth`), matching Spyder.
    static func backspaceEdit(
        in text: NSString,
        selectedRange: NSRange,
        autoIndent: Bool,
        indentWidth: Int = defaultIndentWidth
    ) -> EditorIndentEdit? {
        guard autoIndent, selectedRange.length == 0, selectedRange.location > 0 else { return nil }
        let location = min(selectedRange.location, text.length)
        let units = utf16Units(of: text)
        let lineStart = findLineStart(in: units, from: location)
        guard location > lineStart else { return nil }

        // Only trigger when every character before the caret on this line is a space.
        var spaceCount = 0
        for idx in lineStart..<location {
            guard units[idx] == 0x20 else { return nil }
            spaceCount += 1
        }
        guard spaceCount >= 2 else { return nil }

        let remainder = spaceCount % indentWidth
        let deleteCount = remainder == 0 ? indentWidth : remainder
        guard deleteCount > 1 else { return nil }

        let deleteStart = location - deleteCount
        return EditorIndentEdit(
            replacementRange: NSRange(location: deleteStart, length: deleteCount),
            insertedText: "",
            caretUTF16Offset: deleteStart
        )
    }

    // MARK: Multi-line Tab / Shift+Tab

    /// Indents all lines intersecting a non-empty selection by `indentWidth` spaces.
    static func indentSelectionEdit(
        in text: NSString,
        selectedRange: NSRange,
        indentWidth: Int = defaultIndentWidth
    ) -> EditorIndentEdit? {
        guard selectedRange.length > 0 else { return nil }
        let length = text.length
        let start = min(max(selectedRange.location, 0), length)
        let end = min(max(NSMaxRange(selectedRange), start), length)
        let units = utf16Units(of: text)

        let blockStart = findLineStart(in: units, from: start)
        // If selection ends right at the start of a new line, don't indent that trailing line.
        let effectiveEnd = (end > start && units[end - 1] == 0x0A) ? end - 1 : end
        let blockEnd = findLineEnd(in: units, from: effectiveEnd)

        let block = stringFromUTF16(units, start: blockStart, end: blockEnd)
        let pad = String(repeating: " ", count: indentWidth)
        let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
        var resultLines: [String] = []
        resultLines.reserveCapacity(lines.count)
        var firstLineAdded = 0
        var totalAdded = 0

        for (idx, line) in lines.enumerated() {
            if line.isEmpty && lines.count > 1 {
                resultLines.append("")
            } else {
                resultLines.append(pad + line)
                if idx == 0 { firstLineAdded = indentWidth }
                totalAdded += indentWidth
            }
        }

        let replacement = resultLines.joined(separator: "\n")
        let newStart = start + firstLineAdded
        let newLength = max(0, (end - start) + totalAdded - firstLineAdded)
        return EditorIndentEdit(
            replacementRange: NSRange(location: blockStart, length: blockEnd - blockStart),
            insertedText: replacement,
            selectedRange: NSRange(location: newStart, length: newLength)
        )
    }

    /// Unindents the current line or all selected lines by up to `indentWidth`
    /// leading spaces (Shift+Tab).
    static func unindentEdit(
        in text: NSString,
        selectedRange: NSRange,
        indentWidth: Int = defaultIndentWidth
    ) -> EditorIndentEdit? {
        let length = text.length
        let start = min(max(selectedRange.location, 0), length)
        let end = min(max(NSMaxRange(selectedRange), start), length)
        let units = utf16Units(of: text)

        let blockStart = findLineStart(in: units, from: start)
        let effectiveEnd = (end > start && units[end - 1] == 0x0A) ? end - 1 : end
        let blockEnd = findLineEnd(in: units, from: effectiveEnd)

        let block = stringFromUTF16(units, start: blockStart, end: blockEnd)
        let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
        var resultLines: [String] = []
        resultLines.reserveCapacity(lines.count)

        var firstLineRemoved = 0
        var totalRemoved = 0

        for (idx, rawLine) in lines.enumerated() {
            let line = String(rawLine)
            var removed = 0
            if line.hasPrefix("\t") {
                removed = 1
                resultLines.append(String(line.dropFirst()))
            } else {
                var spaces = 0
                for ch in line {
                    if ch == " " && spaces < indentWidth {
                        spaces += 1
                    } else {
                        break
                    }
                }
                removed = spaces
                resultLines.append(String(line.dropFirst(spaces)))
            }
            if idx == 0 { firstLineRemoved = removed }
            totalRemoved += removed
        }

        guard totalRemoved > 0 else { return nil }

        let replacement = resultLines.joined(separator: "\n")
        if selectedRange.length == 0 {
            let newCaret = max(blockStart, start - firstLineRemoved)
            return EditorIndentEdit(
                replacementRange: NSRange(location: blockStart, length: blockEnd - blockStart),
                insertedText: replacement,
                caretUTF16Offset: newCaret
            )
        } else {
            let newStart = max(blockStart, start - firstLineRemoved)
            let newEnd = max(newStart, end - totalRemoved)
            return EditorIndentEdit(
                replacementRange: NSRange(location: blockStart, length: blockEnd - blockStart),
                insertedText: replacement,
                selectedRange: NSRange(location: newStart, length: newEnd - newStart)
            )
        }
    }

    // MARK: Compound statement rules (Spyder `autoinsert_colons`)

    static func shouldAutoInsertColon(forStatement statement: String) -> Bool {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasSuffix(":") || trimmed.hasSuffix(";") || trimmed.hasSuffix("\\") || trimmed.hasSuffix(",") {
            return false
        }

        // Bare block keywords that take no expression.
        if trimmed == "else" || trimmed == "try" || trimmed == "finally" || trimmed == "except" {
            return true
        }

        // `def` / `async def`: requires identifier + balanced `(...)` (with optional `-> ReturnType`).
        if let afterDef = dropLeadingKeyword(trimmed, keywords: ["async def", "def"]) {
            return isValidDefHeader(afterDef)
        }

        // `class`: requires identifier (with optional `(...)`).
        if let afterClass = dropLeadingKeyword(trimmed, keywords: ["class"]) {
            return isValidClassHeader(afterClass)
        }

        // `for` / `async for`: requires `<target> in <iterable>`.
        if let afterFor = dropLeadingKeyword(trimmed, keywords: ["async for", "for"]) {
            return hasValidForInClause(afterFor)
        }

        // `except* <exc>` / `except <exc>` (including `except(A, B)`).
        if let afterExceptStar = dropLeadingKeyword(trimmed, keywords: ["except*"], allowParen: true) {
            return !afterExceptStar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let afterExcept = dropLeadingKeyword(trimmed, keywords: ["except"], allowParen: true) {
            return !afterExcept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // Header keywords requiring a non-empty condition / expression / pattern.
        if let rest = dropLeadingKeyword(
            trimmed,
            keywords: ["async with", "if", "elif", "while", "with", "match", "case"],
            allowParen: true
        ) {
            return !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        return false
    }

    private static func dropLeadingKeyword(
        _ text: String,
        keywords: [String],
        allowParen: Bool = false
    ) -> String? {
        for kw in keywords {
            guard text.hasPrefix(kw) else { continue }
            let rest = text.dropFirst(kw.count)
            guard let first = rest.first else { continue }
            if first.isWhitespace {
                return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if allowParen && (first == "(" || first == "[" || first == "{") {
                return String(rest)
            }
        }
        return nil
    }

    private static func isValidDefHeader(_ afterDef: String) -> Bool {
        // Must begin with a valid Python identifier followed by `(...)`.
        let name = String(afterDef.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
        guard let first = name.first, first.isLetter || first == "_" else { return false }

        let afterName = afterDef.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
        guard afterName.hasPrefix("(") else { return false }

        // Find matching `)` for the parameter list.
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false
        var closeIndex: String.Index?

        var idx = afterName.startIndex
        while idx < afterName.endIndex {
            let ch = afterName[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && (inSingle || inDouble) {
                escaped = true
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if !inSingle && !inDouble {
                if ch == "(" { depth += 1 }
                else if ch == ")" {
                    depth -= 1
                    if depth == 0 {
                        closeIndex = idx
                        break
                    }
                }
            }
            idx = afterName.index(after: idx)
        }

        guard let closeIdx = closeIndex else { return false }
        let trailing = afterName[afterName.index(after: closeIdx)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trailing.isEmpty { return true }
        // Optional return annotation `-> ReturnType`
        if trailing.hasPrefix("->") {
            let returnType = trailing.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
            return !returnType.isEmpty
        }
        return false
    }

    private static func isValidClassHeader(_ afterClass: String) -> Bool {
        let name = String(afterClass.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        let rest = afterClass.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty { return true }
        return rest.hasPrefix("(") && rest.hasSuffix(")")
    }

    private static func hasValidForInClause(_ afterFor: String) -> Bool {
        // Find top-level `in` token outside strings and brackets, with non-empty target & iterable.
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(afterFor)
        let n = chars.count
        var i = 0

        while i < n {
            let ch = chars[i]
            if escaped {
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && (inSingle || inDouble) {
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble { inSingle.toggle(); i += 1; continue }
            if ch == "\"" && !inSingle { inDouble.toggle(); i += 1; continue }
            if !inSingle && !inDouble {
                if ch == "(" || ch == "[" || ch == "{" { depth += 1 }
                else if ch == ")" || ch == "]" || ch == "}" { depth = max(0, depth - 1) }
                else if depth == 0,
                        i + 1 < n,
                        chars[i] == "i", chars[i + 1] == "n" {
                    let prevIsBoundary = i > 0 && !isIdentifierChar(chars[i - 1])
                    let nextIsBoundary = (i + 2 < n) && !isIdentifierChar(chars[i + 2])
                    if prevIsBoundary && nextIsBoundary {
                        let target = String(chars[0..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let iterable = String(chars[(i + 2)..<n]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !target.isEmpty && !iterable.isEmpty {
                            return true
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    private static func isDedentingStatement(_ statement: String) -> Bool {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for kw in ["return", "pass", "break", "continue", "raise"] {
            if trimmed == kw { return true }
            if trimmed.hasPrefix(kw) {
                let next = trimmed[trimmed.index(trimmed.startIndex, offsetBy: kw.count)]
                if !isIdentifierChar(next) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: Block-opener matching for `else`/`elif`/`except`/`finally`/`case`

    private static func dedentIndentForCompoundHeader(
        trimmedLine: String,
        currentIndent: Int,
        units: [UTF16.CodeUnit],
        currentLineStart: Int,
        indentWidth: Int
    ) -> Int? {
        guard currentIndent > 0, let headerKind = dedentHeaderKind(trimmedLine) else { return nil }

        // Scan preceding non-blank, non-comment lines upwards.
        var scanPos = currentLineStart
        var minSeenIndent = currentIndent

        while scanPos > 0 {
            let prevEnd = scanPos - 1 // position of '\n'
            let prevStart = findLineStart(in: units, from: prevEnd)
            let lineStr = stringFromUTF16(units, start: prevStart, end: prevEnd)
            let code = stripCommentFromSingleLine(lineStr).trimmingCharacters(in: .whitespaces)

            if !code.isEmpty {
                let lineIndent = leadingIndentWidth(of: lineStr, tabWidth: indentWidth)
                if lineIndent <= minSeenIndent {
                    let lineOpener = leadingBlockOpener(of: code)
                    if let lineOpener {
                        switch headerKind {
                        case .elseOrElif:
                            if ["if", "elif", "for", "async for", "while", "try"].contains(lineOpener) {
                                return lineIndent < currentIndent ? lineIndent : nil
                            }
                        case .exceptOrFinally:
                            if ["try", "except", "except*"].contains(lineOpener) {
                                return lineIndent < currentIndent ? lineIndent : nil
                            }
                        case .caseClause:
                            if lineOpener == "case" {
                                return lineIndent < currentIndent ? lineIndent : nil
                            }
                            if lineOpener == "match" {
                                let desired = lineIndent + indentWidth
                                return desired < currentIndent ? desired : nil
                            }
                        }
                    }
                    minSeenIndent = min(minSeenIndent, lineIndent)
                }
            }

            scanPos = prevStart
        }

        return nil
    }

    private enum DedentHeaderKind {
        case elseOrElif
        case exceptOrFinally
        case caseClause
    }

    private static func dedentHeaderKind(_ trimmedLine: String) -> DedentHeaderKind? {
        if trimmedLine == "else" { return .elseOrElif }
        if dropLeadingKeyword(trimmedLine, keywords: ["elif"], allowParen: true) != nil { return .elseOrElif }
        if trimmedLine == "except" || trimmedLine == "finally" { return .exceptOrFinally }
        if dropLeadingKeyword(trimmedLine, keywords: ["except*", "except"], allowParen: true) != nil {
            return .exceptOrFinally
        }
        if dropLeadingKeyword(trimmedLine, keywords: ["case"], allowParen: true) != nil {
            return .caseClause
        }
        return nil
    }

    private static func leadingBlockOpener(of trimmedCode: String) -> String? {
        let multiWord = ["async def", "async for", "async with"]
        for kw in multiWord {
            if trimmedCode.hasPrefix(kw) {
                let rest = trimmedCode.dropFirst(kw.count)
                if rest.first?.isWhitespace == true { return kw }
            }
        }
        if trimmedCode.hasPrefix("except*") {
            let rest = trimmedCode.dropFirst(7)
            if rest.isEmpty || rest.first?.isWhitespace == true || rest.first == "(" || rest.first == ":" {
                return "except*"
            }
        }
        let word = String(trimmedCode.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
        switch word {
        case "if", "elif", "else", "for", "while", "try", "except", "finally", "with", "def", "class", "match", "case":
            return word
        default:
            return nil
        }
    }

    // MARK: Lexical state scanner (strings, comments, open brackets)

    private struct OpenBracket {
        let char: UTF16.CodeUnit
        let lineStart: Int
        let column: Int
        let lineIndent: Int
        var hasContentAfterOnSameLine: Bool
    }

    private struct LexicalState {
        let inString: Bool
        let inComment: Bool
        let openBrackets: [OpenBracket]
        /// If the current line closed a multi-line bracket group (returning depth to 0),
        /// holds the UTF-16 `lineStart` of the line that opened that outermost bracket.
        let lastClosedBracketLineStart: Int?
    }

    private static func scanLexicalState(
        units: [UTF16.CodeUnit],
        upTo limit: Int,
        tabWidth: Int
    ) -> LexicalState {
        let end = min(limit, units.count)
        let currentLineStart = findLineStart(in: units, from: end)

        var stack: [OpenBracket] = []
        var lastClosedOnCurrentLineStart: Int?

        var i = 0
        var lineStart = 0
        var lineIndent = 0
        var inLeadingWhitespace = true
        var inComment = false
        var inString = false
        var stringQuote: UTF16.CodeUnit = 0
        var isTripleString = false

        while i < end {
            let ch = units[i]

            if ch == 0x0A { // '\n'
                inComment = false
                if inString && !isTripleString {
                    inString = false
                }
                i += 1
                lineStart = i
                lineIndent = 0
                inLeadingWhitespace = true
                continue
            }

            if inComment {
                i += 1
                continue
            }

            if inString {
                if ch == 0x5C { // '\'
                    i += (i + 1 < end) ? 2 : 1
                    continue
                }
                if isTripleString {
                    if ch == stringQuote && i + 2 < end
                        && units[i + 1] == stringQuote && units[i + 2] == stringQuote {
                        inString = false
                        i += 3
                        continue
                    }
                } else if ch == stringQuote {
                    inString = false
                    i += 1
                    continue
                }
                i += 1
                continue
            }

            // Outside string & comment:
            if inLeadingWhitespace {
                if ch == 0x20 {
                    lineIndent += 1
                    i += 1
                    continue
                }
                if ch == 0x09 {
                    lineIndent += tabWidth
                    i += 1
                    continue
                }
                inLeadingWhitespace = false
            }

            if ch == 0x23 { // '#'
                inComment = true
                i += 1
                continue
            }

            // Mark top bracket on this same line as having trailing content if a real token appears after it.
            if ch != 0x20 && ch != 0x09 && ch != 0x0D {
                if let lastIdx = stack.indices.last, stack[lastIdx].lineStart == lineStart {
                    stack[lastIdx].hasContentAfterOnSameLine = true
                }
            }

            if ch == 0x22 || ch == 0x27 { // '"' or '\''
                stringQuote = ch
                if i + 2 < end && units[i + 1] == ch && units[i + 2] == ch {
                    isTripleString = true
                    inString = true
                    i += 3
                } else {
                    isTripleString = false
                    inString = true
                    i += 1
                }
                continue
            }

            if ch == 0x28 || ch == 0x5B || ch == 0x7B { // '(', '[', '{'
                let col = visualColumn(units: units, lineStart: lineStart, offset: i, tabWidth: tabWidth)
                stack.append(OpenBracket(
                    char: ch,
                    lineStart: lineStart,
                    column: col,
                    lineIndent: lineIndent,
                    hasContentAfterOnSameLine: false
                ))
                i += 1
                continue
            }

            if ch == 0x29 || ch == 0x5D || ch == 0x7D { // ')', ']', '}'
                if let last = stack.last, matchingCloser(for: last.char) == ch {
                    let popped = stack.removeLast()
                    if stack.isEmpty && lineStart == currentLineStart && popped.lineStart < currentLineStart {
                        lastClosedOnCurrentLineStart = popped.lineStart
                    }
                }
                i += 1
                continue
            }

            i += 1
        }

        return LexicalState(
            inString: inString,
            inComment: inComment,
            openBrackets: stack,
            lastClosedBracketLineStart: lastClosedOnCurrentLineStart
        )
    }

    private struct LogicalStatementInfo {
        let code: String
        let baseIndent: Int
    }

    private static func logicalStatementInfo(
        units: [UTF16.CodeUnit],
        currentLineStart: Int,
        caretOffset: Int,
        closingLineStart: Int?,
        tabWidth: Int
    ) -> LogicalStatementInfo {
        let startLine = closingLineStart ?? currentLineStart
        let raw = stringFromUTF16(units, start: startLine, end: caretOffset)
        let firstLineEnd = findLineEnd(in: units, from: startLine)
        let firstLine = stringFromUTF16(units, start: startLine, end: min(firstLineEnd, caretOffset))
        let baseIndent = leadingIndentWidth(of: firstLine, tabWidth: tabWidth)

        // Strip `# comments` per line while preserving strings.
        let cleaned = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { stripCommentFromSingleLine(String($0)) }
            .joined(separator: "\n")
        return LogicalStatementInfo(code: cleaned, baseIndent: baseIndent)
    }

    // MARK: Low-level UTF-16 helpers

    private static func utf16Units(of text: NSString) -> [UTF16.CodeUnit] {
        let count = text.length
        guard count > 0 else { return [] }
        var buffer = [UTF16.CodeUnit](repeating: 0, count: count)
        text.getCharacters(&buffer, range: NSRange(location: 0, length: count))
        return buffer
    }

    private static func findLineStart(in units: [UTF16.CodeUnit], from offset: Int) -> Int {
        var idx = min(max(offset, 0), units.count)
        while idx > 0 && units[idx - 1] != 0x0A {
            idx -= 1
        }
        return idx
    }

    private static func findLineEnd(in units: [UTF16.CodeUnit], from offset: Int) -> Int {
        var idx = min(max(offset, 0), units.count)
        while idx < units.count && units[idx] != 0x0A {
            idx += 1
        }
        return idx
    }

    private static func trimTrailingHorizontalWhitespace(in units: [UTF16.CodeUnit], start: Int, end: Int) -> Int {
        var idx = end
        while idx > start && (units[idx - 1] == 0x20 || units[idx - 1] == 0x09) {
            idx -= 1
        }
        return idx
    }

    private static func firstNonWhitespaceOffset(in units: [UTF16.CodeUnit], from start: Int, limit: Int) -> Int {
        var idx = start
        while idx < limit && (units[idx] == 0x20 || units[idx] == 0x09) {
            idx += 1
        }
        return idx
    }

    private static func leadingIndentWidth(of line: String, tabWidth: Int) -> Int {
        var width = 0
        for ch in line {
            if ch == " " { width += 1 }
            else if ch == "\t" { width += tabWidth }
            else { break }
        }
        return width
    }

    private static func visualColumn(
        units: [UTF16.CodeUnit],
        lineStart: Int,
        offset: Int,
        tabWidth: Int
    ) -> Int {
        var col = 0
        for idx in lineStart..<offset {
            col += (units[idx] == 0x09) ? tabWidth : 1
        }
        return col
    }

    private static func stripCommentFromSingleLine(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && (inSingle || inDouble) {
                escaped = true
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                return String(line[..<idx])
            }
            idx = line.index(after: idx)
        }
        return line
    }

    /// Returns `true` if the last non-whitespace, non-comment character on
    /// `line` is an unquoted `:`.
    private static func endsWithUnquotedColon(_ line: String) -> Bool {
        let withoutComment = stripCommentFromSingleLine(line)
        var inSingle = false
        var inDouble = false
        var escaped = false
        var lastSignificantWasUnquotedColon = false

        for ch in withoutComment {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && (inSingle || inDouble) {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                lastSignificantWasUnquotedColon = false
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                lastSignificantWasUnquotedColon = false
                continue
            }
            if !inSingle && !inDouble && !ch.isWhitespace {
                lastSignificantWasUnquotedColon = (ch == ":")
            }
        }
        return lastSignificantWasUnquotedColon
    }

    private static func previousLineEndedWithBackslash(units: [UTF16.CodeUnit], beforeLineStart: Int) -> Bool {
        guard beforeLineStart > 0 else { return false }
        let prevEnd = beforeLineStart - 1
        let prevStart = findLineStart(in: units, from: prevEnd)
        let prevLine = stringFromUTF16(units, start: prevStart, end: prevEnd)
        return stripCommentFromSingleLine(prevLine).trimmingCharacters(in: .whitespaces).hasSuffix("\\")
    }

    private static func matchingCloser(for opener: UTF16.CodeUnit) -> UTF16.CodeUnit {
        switch opener {
        case 0x28: return 0x29 // '(' -> ')'
        case 0x5B: return 0x5D // '[' -> ']'
        case 0x7B: return 0x7D // '{' -> '}'
        default: return 0
        }
    }

    private static func isIdentifierChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func stringFromUTF16(_ units: [UTF16.CodeUnit], start: Int, end: Int) -> String {
        guard end > start else { return "" }
        return String(utf16CodeUnits: Array(units[start..<end]), count: end - start)
    }
}
