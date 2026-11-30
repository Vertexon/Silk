import Foundation

#if canImport(UIKit)
import UIKit
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
#elseif canImport(AppKit)
import AppKit
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
#endif

// MARK: - Platform-independent single-pass Python tokenizer

nonisolated enum PythonTokenKind: Equatable, Hashable, Sendable {
    case keyword
    case constant
    case builtin
    case selfKeyword
    case functionName
    case className
    case magic
    case number
    case decorator
    case string
    case comment
}

nonisolated struct PythonToken: Equatable, Sendable {
    let range: NSRange
    let kind: PythonTokenKind
}

/// Fast single-pass UTF-16 Python lexer. Scans left-to-right in O(n) time so
/// strings and `#` comments never interfere with each other, and emits exact
/// UTF-16 `NSRange`s ready for `NSTextStorage`.
nonisolated enum PythonTokenizer {
    private static let keywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break",
        "class", "continue", "def", "del", "elif", "else", "except", "finally",
        "for", "from", "global", "if", "import", "in", "is", "lambda", "match",
        "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with",
        "yield", "case",
    ]

    private static let constants: Set<String> = [
        "True", "False", "None",
    ]

    private static let selfKeywords: Set<String> = [
        "self", "cls",
    ]

    private static let builtins: Set<String> = [
        "abs", "all", "any", "bool", "bytes", "dict", "enumerate", "filter", "float",
        "format", "input", "int", "isinstance", "len", "list", "map", "max", "min",
        "open", "print", "range", "repr", "reversed", "round", "set", "sorted",
        "str", "sum", "super", "tuple", "type", "zip",
    ]

    static func tokenize(_ text: String) -> [PythonToken] {
        let units = Array(text.utf16)
        let count = units.count
        guard count > 0 else { return [] }

        var tokens: [PythonToken] = []
        tokens.reserveCapacity(count / 8)

        var index = 0
        var atLineStart = true
        var expectedNameKind: PythonTokenKind?

        while index < count {
            let unit = units[index]

            // Newline
            if unit == 0x0A { // '\n'
                index += 1
                atLineStart = true
                expectedNameKind = nil
                continue
            }

            // Horizontal whitespace
            if unit == 0x20 || unit == 0x09 || unit == 0x0D { // ' ', '\t', '\r'
                index += 1
                continue
            }

            // Comment: `#` through end of line
            if unit == 0x23 { // '#'
                let start = index
                index += 1
                while index < count && units[index] != 0x0A {
                    index += 1
                }
                tokens.append(PythonToken(
                    range: NSRange(location: start, length: index - start),
                    kind: .comment
                ))
                atLineStart = false
                expectedNameKind = nil
                continue
            }

            // Decorator at start of line (only whitespace preceded `@`)
            if unit == 0x40 && atLineStart { // '@'
                if index + 1 < count && isIdentStart(units[index + 1]) {
                    let start = index
                    index += 2
                    while index < count && (isIdentPart(units[index]) || units[index] == 0x2E) {
                        index += 1
                    }
                    tokens.append(PythonToken(
                        range: NSRange(location: start, length: index - start),
                        kind: .decorator
                    ))
                    atLineStart = false
                    expectedNameKind = nil
                    continue
                }
            }

            // String literal (including optional 1-2 char Python string prefix)
            if let quoteIndex = stringQuoteStart(in: units, from: index) {
                let start = index
                let quote = units[quoteIndex]
                let isTriple = quoteIndex + 2 < count
                    && units[quoteIndex + 1] == quote
                    && units[quoteIndex + 2] == quote

                index = quoteIndex + (isTriple ? 3 : 1)
                while index < count {
                    let ch = units[index]
                    if ch == 0x5C { // '\\'
                        index += (index + 1 < count) ? 2 : 1
                        continue
                    }
                    if isTriple {
                        if ch == quote
                            && index + 2 < count
                            && units[index + 1] == quote
                            && units[index + 2] == quote {
                            index += 3
                            break
                        }
                    } else {
                        if ch == quote {
                            index += 1
                            break
                        }
                        if ch == 0x0A {
                            // Unterminated single-line string ends before newline.
                            break
                        }
                    }
                    index += 1
                }

                tokens.append(PythonToken(
                    range: NSRange(location: start, length: index - start),
                    kind: .string
                ))
                atLineStart = false
                expectedNameKind = nil
                continue
            }

            // Number literal
            if isDigit(unit) {
                let prevIsDot = index > 0 && units[index - 1] == 0x2E
                if !prevIsDot {
                    let start = index
                    index = scanNumber(in: units, from: start)
                    tokens.append(PythonToken(
                        range: NSRange(location: start, length: index - start),
                        kind: .number
                    ))
                    atLineStart = false
                    expectedNameKind = nil
                    continue
                }
            }

            // Identifier / keyword / builtin / function or class name / magic dunder
            if isIdentStart(unit) {
                let start = index
                index += 1
                while index < count && isIdentPart(units[index]) {
                    index += 1
                }

                let word = String(decoding: units[start..<index], as: UTF16.self)
                let range = NSRange(location: start, length: index - start)
                let pending = expectedNameKind
                expectedNameKind = nil

                if isMagicIdentifier(units, start: start, end: index) {
                    tokens.append(PythonToken(range: range, kind: .magic))
                } else if let pending {
                    tokens.append(PythonToken(range: range, kind: pending))
                } else if constants.contains(word) {
                    tokens.append(PythonToken(range: range, kind: .constant))
                } else if keywords.contains(word) {
                    tokens.append(PythonToken(range: range, kind: .keyword))
                    if word == "def" {
                        expectedNameKind = .functionName
                    } else if word == "class" {
                        expectedNameKind = .className
                    }
                } else if selfKeywords.contains(word) {
                    tokens.append(PythonToken(range: range, kind: .selfKeyword))
                } else if builtins.contains(word) {
                    tokens.append(PythonToken(range: range, kind: .builtin))
                }

                atLineStart = false
                continue
            }

            // Punctuation / operator / other character
            index += 1
            atLineStart = false
            expectedNameKind = nil
        }

        return tokens
    }

    // MARK: Character helpers

    private static func isDigit(_ u: UInt16) -> Bool {
        u >= 0x30 && u <= 0x39
    }

    private static func isHexDigit(_ u: UInt16) -> Bool {
        isDigit(u) || (u >= 0x41 && u <= 0x46) || (u >= 0x61 && u <= 0x66)
    }

    private static func isIdentStart(_ u: UInt16) -> Bool {
        (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) || u == 0x5F
    }

    private static func isIdentPart(_ u: UInt16) -> Bool {
        isIdentStart(u) || isDigit(u)
    }

    private static func isQuote(_ u: UInt16) -> Bool {
        u == 0x22 || u == 0x27 // '"' or '\''
    }

    private static func isMagicIdentifier(_ units: [UInt16], start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 5 else { return false }
        return units[start] == 0x5F
            && units[start + 1] == 0x5F
            && units[end - 2] == 0x5F
            && units[end - 1] == 0x5F
    }

    /// Returns the index of the opening quote if `units[from...]` begins a Python
    /// string literal (bare or with a valid 1-2 character prefix such as `f`, `r`, `rb`, `fr`).
    private static func stringQuoteStart(in units: [UInt16], from index: Int) -> Int? {
        let count = units.count
        if isQuote(units[index]) {
            return index
        }
        // Single-char prefix: r, u, b, f (case-insensitive)
        if index + 1 < count, isSingleStringPrefix(units[index]), isQuote(units[index + 1]) {
            return index + 1
        }
        // Two-char prefix: rb, br, rf, fr (case-insensitive)
        if index + 2 < count, isQuote(units[index + 2]),
           isDoubleStringPrefix(units[index], units[index + 1]) {
            return index + 2
        }
        return nil
    }

    private static func lowerASCII(_ u: UInt16) -> UInt16 {
        (u >= 0x41 && u <= 0x5A) ? (u + 32) : u
    }

    private static func isSingleStringPrefix(_ u: UInt16) -> Bool {
        let c = lowerASCII(u)
        return c == 0x72 || c == 0x75 || c == 0x62 || c == 0x66 // r, u, b, f
    }

    private static func isDoubleStringPrefix(_ u1: UInt16, _ u2: UInt16) -> Bool {
        let a = lowerASCII(u1)
        let b = lowerASCII(u2)
        return (a == 0x72 && (b == 0x62 || b == 0x66))
            || (b == 0x72 && (a == 0x62 || a == 0x66))
    }

    private static func scanNumber(in units: [UInt16], from start: Int) -> Int {
        let count = units.count
        var i = start

        // Hex / Binary / Octal
        if units[i] == 0x30 && i + 1 < count {
            let next = lowerASCII(units[i + 1])
            if next == 0x78 { // 0x
                i += 2
                while i < count && (isHexDigit(units[i]) || units[i] == 0x5F) { i += 1 }
                return i
            } else if next == 0x62 { // 0b
                i += 2
                while i < count && (units[i] == 0x30 || units[i] == 0x31 || units[i] == 0x5F) { i += 1 }
                return i
            } else if next == 0x6F { // 0o
                i += 2
                while i < count && ((units[i] >= 0x30 && units[i] <= 0x37) || units[i] == 0x5F) { i += 1 }
                return i
            }
        }

        // Integer part
        while i < count && (isDigit(units[i]) || units[i] == 0x5F) { i += 1 }

        // Fractional part
        if i + 1 < count && units[i] == 0x2E && isDigit(units[i + 1]) {
            i += 1
            while i < count && (isDigit(units[i]) || units[i] == 0x5F) { i += 1 }
        }

        // Scientific notation exponent
        if i < count && (units[i] == 0x65 || units[i] == 0x45) {
            var exp = i + 1
            if exp < count && (units[exp] == 0x2B || units[exp] == 0x2D) { exp += 1 }
            if exp < count && isDigit(units[exp]) {
                i = exp + 1
                while i < count && (isDigit(units[i]) || units[i] == 0x5F) { i += 1 }
            }
        }

        // Imaginary suffix
        if i < count && (units[i] == 0x6A || units[i] == 0x4A) {
            i += 1
        }

        return i
    }
}

// MARK: - Editor theme & NSTextStorage styling (iOS + macOS)

#if canImport(UIKit) || canImport(AppKit)

enum EditorTheme {
    static let background = PlatformColor(red: 0.075, green: 0.082, blue: 0.098, alpha: 1)
    static let text = PlatformColor(red: 0.90, green: 0.91, blue: 0.93, alpha: 1)
    static let keyword = PlatformColor(red: 1.00, green: 0.45, blue: 0.69, alpha: 1)
    static let builtin = PlatformColor(red: 0.46, green: 0.82, blue: 1.00, alpha: 1)
    static let string = PlatformColor(red: 0.56, green: 0.89, blue: 0.59, alpha: 1)
    static let comment = PlatformColor(white: 0.46, alpha: 1)
    static let number = PlatformColor(red: 1.00, green: 0.71, blue: 0.42, alpha: 1)
    static let decorator = PlatformColor(red: 0.80, green: 0.61, blue: 1.00, alpha: 1)
    static let functionName = PlatformColor(red: 0.98, green: 0.84, blue: 0.45, alpha: 1)
    static let className = PlatformColor(red: 0.45, green: 0.90, blue: 0.86, alpha: 1)
    static let constant = PlatformColor(red: 0.62, green: 0.78, blue: 1.00, alpha: 1)
    static let selfKeyword = PlatformColor(red: 0.98, green: 0.62, blue: 0.45, alpha: 1)
    static let magic = PlatformColor(red: 0.74, green: 0.62, blue: 1.00, alpha: 1)
    static let caret = PlatformColor(red: 0.36, green: 0.78, blue: 0.98, alpha: 1)
    static let error = PlatformColor(red: 1.00, green: 0.36, blue: 0.38, alpha: 1)
    static let errorBackground = PlatformColor(red: 1.00, green: 0.30, blue: 0.32, alpha: 0.16)

    static let gutterBackground = PlatformColor(red: 0.090, green: 0.098, blue: 0.115, alpha: 1)
    static let gutterSeparator = PlatformColor(white: 1, alpha: 0.06)
    static let gutterText = PlatformColor(white: 0.42, alpha: 1)

    static let font: PlatformFont = {
        #if canImport(UIKit)
        UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        #elseif canImport(AppKit)
        NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        #endif
    }()

    static let gutterFont: PlatformFont = {
        #if canImport(UIKit)
        UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        #elseif canImport(AppKit)
        NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        #endif
    }()

    static let italicFont: PlatformFont = {
        #if canImport(UIKit)
        let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic)
        return descriptor.map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
        #elseif canImport(AppKit)
        let descriptor = font.fontDescriptor.withSymbolicTraits(.italic)
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        #endif
    }()

    static let gutterDigitWidth: CGFloat = {
        ("0" as NSString).size(withAttributes: [.font: gutterFont]).width
    }()
}

/// Applies `PythonTokenizer` tokens to an `NSTextStorage` using cached
/// attribute dictionaries so typing stays fast and preserves undo/selection.
enum PythonSyntaxHighlighter {
    static let baseAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5
        paragraph.paragraphSpacing = 3
        paragraph.defaultTabInterval = 28
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 28)]
        return [
            .font: EditorTheme.font,
            .foregroundColor: EditorTheme.text,
            .paragraphStyle: paragraph,
            .ligature: 0,
        ]
    }()

    private static let tokenAttributes: [PythonTokenKind: [NSAttributedString.Key: Any]] = [
        .keyword: [.foregroundColor: EditorTheme.keyword],
        .constant: [.foregroundColor: EditorTheme.constant],
        .builtin: [.foregroundColor: EditorTheme.builtin],
        .selfKeyword: [.foregroundColor: EditorTheme.selfKeyword],
        .functionName: [.foregroundColor: EditorTheme.functionName],
        .className: [.foregroundColor: EditorTheme.className],
        .magic: [.foregroundColor: EditorTheme.magic],
        .number: [.foregroundColor: EditorTheme.number],
        .decorator: [.foregroundColor: EditorTheme.decorator],
        .string: [.foregroundColor: EditorTheme.string],
        .comment: [.foregroundColor: EditorTheme.comment, .font: EditorTheme.italicFont],
    ]

    static func apply(to storage: NSTextStorage, text: String) {
        let storageLength = storage.length
        guard storageLength > 0 else { return }

        let tokens = PythonTokenizer.tokenize(text)
        for token in tokens {
            guard NSMaxRange(token.range) <= storageLength,
                  let attributes = tokenAttributes[token.kind]
            else { continue }
            storage.addAttributes(attributes, range: token.range)
        }
    }
}

#endif
