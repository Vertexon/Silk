import Foundation
import SwiftUI

// MARK: - Completion models

/// Semantic category for a Python completion candidate, mirroring Spyder's
/// completion item badges and color coding.
nonisolated enum CompletionKind: String, Codable, Hashable, Sendable, CaseIterable {
    case function
    case method
    case `class`
    case module
    case variable
    case parameter
    case property
    case keyword
    case constant
    case builtin
    case text

    init(bridgeValue: String?) {
        switch (bridgeValue ?? "").lowercased() {
        case "function", "func":
            self = .function
        case "method":
            self = .method
        case "class", "type":
            self = .class
        case "module", "package":
            self = .module
        case "param", "parameter", "keyword_arg":
            self = .parameter
        case "property", "descriptor":
            self = .property
        case "keyword":
            self = .keyword
        case "constant", "const":
            self = .constant
        case "builtin":
            self = .builtin
        case "text", "fallback":
            self = .text
        default:
            self = .variable
        }
    }

    /// Single-letter Spyder-style badge shown on the leading side of each row.
    var badgeLetter: String {
        switch self {
        case .function: return "f"
        case .method: return "m"
        case .class: return "C"
        case .module: return "M"
        case .variable: return "v"
        case .parameter: return "p"
        case .property: return "P"
        case .keyword: return "k"
        case .constant: return "c"
        case .builtin: return "b"
        case .text: return "t"
        }
    }

    var displayLabel: String {
        switch self {
        case .function: return "function"
        case .method: return "method"
        case .class: return "class"
        case .module: return "module"
        case .variable: return "variable"
        case .parameter: return "param"
        case .property: return "property"
        case .keyword: return "keyword"
        case .constant: return "constant"
        case .builtin: return "builtin"
        case .text: return "text"
        }
    }

    var tintColor: Color {
        switch self {
        case .function, .method:
            return Color(red: 0.42, green: 0.80, blue: 0.98)
        case .class:
            return Color(red: 0.38, green: 0.84, blue: 0.80)
        case .module:
            return Color(red: 0.74, green: 0.58, blue: 0.99)
        case .variable:
            return Color(red: 0.55, green: 0.78, blue: 1.00)
        case .parameter:
            return Color(red: 0.98, green: 0.72, blue: 0.36)
        case .property:
            return Color(red: 0.55, green: 0.88, blue: 0.58)
        case .keyword:
            return Color(red: 0.96, green: 0.55, blue: 0.68)
        case .constant:
            return Color(red: 0.98, green: 0.66, blue: 0.44)
        case .builtin:
            return Color(red: 0.48, green: 0.84, blue: 0.76)
        case .text:
            return Color(white: 0.62)
        }
    }
}

/// One candidate shown in the code-completion dropdown.
nonisolated struct CompletionItem: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let insertText: String
    let kind: CompletionKind
    let detail: String
    let signature: String
    let documentation: String
    /// Lower values rank higher when match tiers tie:
    /// 0 = call keyword argument, 1 = live runtime / member, 2 = local AST/import,
    /// 3 = builtin, 4 = keyword, 5 = document text fallback.
    let sourcePriority: Int

    init(
        label: String,
        insertText: String? = nil,
        kind: CompletionKind,
        detail: String? = nil,
        signature: String = "",
        documentation: String = "",
        sourcePriority: Int = 2
    ) {
        let inserted = insertText ?? label
        self.id = "\(inserted)|\(kind.rawValue)"
        self.label = label
        self.insertText = inserted
        self.kind = kind
        self.detail = (detail?.isEmpty == false ? detail! : kind.displayLabel)
        self.signature = signature
        self.documentation = documentation
        self.sourcePriority = sourcePriority
    }

    init?(payload: CompletionItemPayload) {
        guard let label = payload.label, !label.isEmpty else { return nil }
        let kind = CompletionKind(bridgeValue: payload.kind)
        self.init(
            label: label,
            insertText: payload.insertText ?? label,
            kind: kind,
            detail: payload.detail,
            signature: payload.signature ?? "",
            documentation: payload.doc ?? "",
            sourcePriority: payload.priority ?? 1
        )
    }

    var hasCalltip: Bool {
        !signature.isEmpty || !documentation.isEmpty
    }
}

// MARK: - Context & Edit

/// Syntactic context at the caret used to decide whether/what to complete.
nonisolated struct CompletionContext: Equatable, Sendable {
    enum TriggerKind: Equatable, Sendable {
        /// Member access after `.` (e.g. `np.`, `df.col.`, `"abc".`).
        case attribute(expression: String)
        /// Module name in `import <prefix>` or `import matplotlib.<prefix>` or `from <prefix>`.
        case importModule(parentModule: String?)
        /// Imported symbol in `from <module> import <prefix>`.
        case fromImport(module: String)
        /// Argument position inside `callable(..., <prefix>)`.
        case callArgument(callableExpression: String, usedKeywords: Set<String>)
        /// General identifier in an expression or statement.
        case identifier
    }

    let trigger: TriggerKind
    let prefix: String
    /// UTF-16 range of `prefix` in the document that will be replaced on accept.
    let replacementRange: NSRange
    /// UTF-16 offset where the popup anchors horizontally (start of `prefix`).
    let anchorUTF16Offset: Int
    let isInStringOrComment: Bool
    /// `true` right after `def ` or `class ` where the user is naming a brand-new symbol.
    let isDefinitionSite: Bool

    /// Wire key passed to `bootstrap.js` `_silk_runtime.complete(...)`.
    var bridgeTriggerKind: String {
        switch trigger {
        case .attribute: return "attribute"
        case .importModule: return "importModule"
        case .fromImport: return "fromImport"
        case .callArgument: return "callArgument"
        case .identifier: return "identifier"
        }
    }

    /// Target expression/module passed to `bootstrap.js`.
    var bridgeExpression: String {
        switch trigger {
        case .attribute(let expression): return expression
        case .importModule(let parent): return parent ?? ""
        case .fromImport(let module): return module
        case .callArgument(let callable, _): return callable
        case .identifier: return ""
        }
    }

    /// Spyder's automatic popup eligibility rules:
    /// - Never auto-trigger inside comments or string literals.
    /// - Never auto-trigger when naming a new `def`/`class`.
    /// - Always trigger immediately after `.` (even with 0-char prefix).
    /// - Trigger on identifiers / imports / call args once prefix meets `minimumChars`.
    func isAutomaticEligible(minimumChars: Int = 1) -> Bool {
        guard !isInStringOrComment, !isDefinitionSite else { return false }
        switch trigger {
        case .attribute:
            return true
        case .importModule(let parent):
            return parent != nil || prefix.count >= max(1, minimumChars)
        case .fromImport:
            return prefix.count >= max(1, minimumChars)
        case .callArgument, .identifier:
            return prefix.count >= max(1, minimumChars)
        }
    }

    /// Whether pressing `Tab` while the popup is closed should invoke completion
    /// instead of inserting 4 indentation spaces (e.g. immediately after `np.`).
    var allowsTabTriggerWhenClosed: Bool {
        guard !isInStringOrComment else { return false }
        if case .attribute = trigger { return true }
        return false
    }
}

nonisolated struct CompletionInsertionEdit: Equatable, Sendable {
    let replacementRange: NSRange
    let insertedText: String
    let caretUTF16Offset: Int
}

// MARK: - Spyder-style Analyzer, Static Extractor & Ranker

nonisolated enum CompletionAnalyzer {
    // MARK: Python language tables

    static let pythonKeywords: [String] = [
        "False", "None", "True",
        "and", "as", "assert", "async", "await",
        "break", "case", "class", "continue",
        "def", "del", "elif", "else", "except",
        "finally", "for", "from", "global",
        "if", "import", "in", "is", "lambda",
        "match", "nonlocal", "not", "or", "pass",
        "raise", "return", "try", "while", "with", "yield",
    ]

    static let pythonBuiltins: [(name: String, kind: CompletionKind, signature: String, doc: String)] = [
        ("abs", .builtin, "abs(x)", "Return the absolute value of a number."),
        ("all", .builtin, "all(iterable)", "Return True if bool(x) is True for all values x in the iterable."),
        ("any", .builtin, "any(iterable)", "Return True if bool(x) is True for any x in the iterable."),
        ("bool", .class, "bool(x=False)", "Returns True when the argument x is true, False otherwise."),
        ("bytes", .class, "bytes(source, encoding, errors)", "Construct an immutable array of bytes."),
        ("callable", .builtin, "callable(obj)", "Return whether the object is callable."),
        ("chr", .builtin, "chr(i)", "Return a Unicode string of one character with ordinal i."),
        ("classmethod", .class, "classmethod(function)", "Convert a function to be a class method."),
        ("complex", .class, "complex(real=0, imag=0)", "Create a complex number from real and imaginary parts."),
        ("dict", .class, "dict(**kwargs)", "Create a new dictionary."),
        ("dir", .builtin, "dir([object])", "Return a list of valid attributes for that object."),
        ("divmod", .builtin, "divmod(x, y)", "Return the tuple (x//y, x%y)."),
        ("enumerate", .class, "enumerate(iterable, start=0)", "Return an enumerate object yielding (index, item) pairs."),
        ("filter", .class, "filter(function, iterable)", "Construct an iterator from elements for which function returns true."),
        ("float", .class, "float(x=0.0)", "Convert a string or number to a floating-point number."),
        ("format", .builtin, "format(value, format_spec='')", "Return value.__format__(format_spec)."),
        ("frozenset", .class, "frozenset([iterable])", "Build an immutable unordered collection of unique elements."),
        ("getattr", .builtin, "getattr(object, name[, default])", "Get a named attribute from an object."),
        ("hasattr", .builtin, "hasattr(obj, name)", "Return whether the object has an attribute with the given name."),
        ("hash", .builtin, "hash(obj)", "Return the hash value for the given object."),
        ("help", .builtin, "help([object])", "Invoke the built-in help system."),
        ("hex", .builtin, "hex(number)", "Return the hexadecimal representation of an integer."),
        ("id", .builtin, "id(obj)", "Return the identity of an object."),
        ("input", .builtin, "input(prompt='')", "Read a string from standard input."),
        ("int", .class, "int(x=0, base=10)", "Convert a number or string to an integer."),
        ("isinstance", .builtin, "isinstance(obj, class_or_tuple)", "Return whether an object is an instance of a class or subclass."),
        ("issubclass", .builtin, "issubclass(cls, class_or_tuple)", "Return whether cls is a subclass of a class."),
        ("iter", .builtin, "iter(iterable)", "Get an iterator from an object."),
        ("len", .builtin, "len(obj)", "Return the number of items in a container."),
        ("list", .class, "list(iterable=())", "Built-in mutable sequence."),
        ("map", .class, "map(func, *iterables)", "Make an iterator that computes func using arguments from each iterable."),
        ("max", .builtin, "max(iterable, *, key=None, default=...)", "Return the largest item in an iterable or arguments."),
        ("min", .builtin, "min(iterable, *, key=None, default=...)", "Return the smallest item in an iterable or arguments."),
        ("next", .builtin, "next(iterator[, default])", "Return the next item from the iterator."),
        ("object", .class, "object()", "The base class of the class hierarchy."),
        ("open", .builtin, "open(file, mode='r', encoding=None)", "Open file and return a corresponding stream."),
        ("ord", .builtin, "ord(c)", "Return the Unicode code point for a one-character string."),
        ("pow", .builtin, "pow(base, exp, mod=None)", "Equivalent to base**exp with optional modulus."),
        ("print", .builtin, "print(*objects, sep=' ', end='\\n', file=None, flush=False)", "Print objects to the text stream."),
        ("property", .class, "property(fget=None, fset=None, fdel=None, doc=None)", "Property attribute descriptor."),
        ("range", .class, "range(stop) / range(start, stop[, step])", "Return an object that produces a sequence of integers."),
        ("repr", .builtin, "repr(obj)", "Return the canonical string representation of the object."),
        ("reversed", .class, "reversed(sequence)", "Return a reverse iterator over the values of the sequence."),
        ("round", .builtin, "round(number, ndigits=None)", "Round a number to a given precision in decimal digits."),
        ("set", .class, "set([iterable])", "Build an unordered collection of unique elements."),
        ("setattr", .builtin, "setattr(obj, name, value)", "Sets the named attribute on the given object to the specified value."),
        ("slice", .class, "slice(start, stop[, step])", "Create a slice object."),
        ("sorted", .builtin, "sorted(iterable, /, *, key=None, reverse=False)", "Return a new list containing all items in ascending order."),
        ("staticmethod", .class, "staticmethod(function)", "Convert a function to be a static method."),
        ("str", .class, "str(object='')", "Create a new string object from the given object."),
        ("sum", .builtin, "sum(iterable, /, start=0)", "Return the sum of a 'start' value plus an iterable of numbers."),
        ("super", .class, "super([type[, object-or-type]])", "Return a proxy object that delegates method calls to a parent class."),
        ("tuple", .class, "tuple(iterable=())", "Built-in immutable sequence."),
        ("type", .class, "type(object)", "Return the type of an object."),
        ("vars", .builtin, "vars([object])", "Return the __dict__ attribute for a module, class, or instance."),
        ("zip", .class, "zip(*iterables, strict=False)", "Iterate over several iterables in parallel, producing tuples."),
        ("Exception", .class, "Exception(*args)", "Common base class for all non-exit exceptions."),
        ("ValueError", .class, "ValueError(*args)", "Inappropriate argument value (of correct type)."),
        ("TypeError", .class, "TypeError(*args)", "Inappropriate argument type."),
        ("KeyError", .class, "KeyError(*args)", "Mapping key not found."),
        ("IndexError", .class, "IndexError(*args)", "Sequence index out of range."),
        ("AttributeError", .class, "AttributeError(*args)", "Attribute not found."),
        ("RuntimeError", .class, "RuntimeError(*args)", "Unspecified run-time error."),
        ("FileNotFoundError", .class, "FileNotFoundError(*args)", "File not found."),
        ("ZeroDivisionError", .class, "ZeroDivisionError(*args)", "Second argument to a division or modulo operation was zero."),
        ("StopIteration", .class, "StopIteration(*args)", "Signal the end from iterator.__next__()."),
        ("NotImplementedError", .class, "NotImplementedError(*args)", "Method or function hasn't been implemented yet."),
    ]

    static let commonModules: [String] = [
        "numpy", "matplotlib", "scipy", "pandas", "sympy",
        "math", "cmath", "random", "statistics",
        "os", "sys", "json", "re", "csv", "io",
        "time", "datetime", "pathlib", "collections",
        "itertools", "functools", "typing", "dataclasses",
        "enum", "copy", "decimal", "fractions",
        "hashlib", "base64", "struct", "glob", "shutil",
        "tempfile", "warnings", "traceback", "inspect",
        "ast", "builtins", "keyword", "logging", "unittest",
        "urllib", "sqlite3", "heapq", "bisect", "array",
        "operator", "string", "textwrap", "pprint", "pickle",
    ]

    private static let commonSubmodules: [String: [String]] = [
        "matplotlib": ["pyplot", "colors", "patches", "ticker", "gridspec", "animation", "cm", "style", "figure", "axes"],
        "numpy": ["linalg", "random", "fft", "polynomial", "testing", "ma", "typing", "lib"],
        "scipy": ["optimize", "stats", "integrate", "interpolate", "linalg", "signal", "sparse", "spatial", "special", "fft", "ndimage"],
        "os": ["path"],
        "urllib": ["parse", "request", "error"],
        "collections": ["abc"],
        "importlib": ["util", "metadata", "resources"],
    ]

    private static let builtinTypeMembers: [String: [(String, CompletionKind, String)]] = [
        "str": [
            ("split", .method, "split(sep=None, maxsplit=-1)"),
            ("splitlines", .method, "splitlines(keepends=False)"),
            ("strip", .method, "strip(chars=None)"),
            ("lstrip", .method, "lstrip(chars=None)"),
            ("rstrip", .method, "rstrip(chars=None)"),
            ("join", .method, "join(iterable)"),
            ("replace", .method, "replace(old, new, count=-1)"),
            ("format", .method, "format(*args, **kwargs)"),
            ("startswith", .method, "startswith(prefix)"),
            ("endswith", .method, "endswith(suffix)"),
            ("lower", .method, "lower()"),
            ("upper", .method, "upper()"),
            ("title", .method, "title()"),
            ("capitalize", .method, "capitalize()"),
            ("find", .method, "find(sub[, start[, end]])"),
            ("index", .method, "index(sub[, start[, end]])"),
            ("count", .method, "count(sub[, start[, end]])"),
            ("encode", .method, "encode(encoding='utf-8')"),
            ("isdigit", .method, "isdigit()"),
            ("isalpha", .method, "isalpha()"),
            ("isalnum", .method, "isalnum()"),
            ("isspace", .method, "isspace()"),
            ("removeprefix", .method, "removeprefix(prefix)"),
            ("removesuffix", .method, "removesuffix(suffix)"),
        ],
        "list": [
            ("append", .method, "append(object)"),
            ("extend", .method, "extend(iterable)"),
            ("insert", .method, "insert(index, object)"),
            ("pop", .method, "pop(index=-1)"),
            ("remove", .method, "remove(value)"),
            ("clear", .method, "clear()"),
            ("copy", .method, "copy()"),
            ("count", .method, "count(value)"),
            ("index", .method, "index(value[, start[, stop]])"),
            ("reverse", .method, "reverse()"),
            ("sort", .method, "sort(*, key=None, reverse=False)"),
        ],
        "dict": [
            ("get", .method, "get(key, default=None)"),
            ("keys", .method, "keys()"),
            ("values", .method, "values()"),
            ("items", .method, "items()"),
            ("update", .method, "update([other])"),
            ("pop", .method, "pop(key[, default])"),
            ("popitem", .method, "popitem()"),
            ("setdefault", .method, "setdefault(key, default=None)"),
            ("clear", .method, "clear()"),
            ("copy", .method, "copy()"),
            ("fromkeys", .method, "fromkeys(iterable, value=None)"),
        ],
        "set": [
            ("add", .method, "add(elem)"),
            ("remove", .method, "remove(elem)"),
            ("discard", .method, "discard(elem)"),
            ("pop", .method, "pop()"),
            ("clear", .method, "clear()"),
            ("copy", .method, "copy()"),
            ("union", .method, "union(*others)"),
            ("intersection", .method, "intersection(*others)"),
            ("difference", .method, "difference(*others)"),
            ("symmetric_difference", .method, "symmetric_difference(other)"),
            ("issubset", .method, "issubset(other)"),
            ("issuperset", .method, "issuperset(other)"),
            ("update", .method, "update(*others)"),
        ],
        "tuple": [
            ("count", .method, "count(value)"),
            ("index", .method, "index(value[, start[, stop]])"),
        ],
    ]

    // MARK: Context analysis

    /// Analyzes the Python source at `utf16Offset` and returns the completion
    /// context (member access, import, call keyword argument, or identifier).
    static func context(in source: String, atUTF16Offset utf16Offset: Int) -> CompletionContext? {
        let units = Array(source.utf16)
        let count = units.count
        let clampedOffset = min(max(utf16Offset, 0), count)

        let inStringOrComment = isOffsetInsideStringOrComment(units: units, offset: clampedOffset)

        // Find start of current logical line.
        var lineStart = clampedOffset
        while lineStart > 0 && units[lineStart - 1] != 0x0A {
            lineStart -= 1
        }

        // Scan backwards over the partial identifier immediately before the caret.
        var tokenStart = clampedOffset
        while tokenStart > lineStart && isIdentPart(units[tokenStart - 1]) {
            tokenStart -= 1
        }
        // A numeric literal like `123` is not an identifier prefix.
        if tokenStart < clampedOffset && isDigit(units[tokenStart]) {
            // Check if this is part of a float like `3.` -> handled below, otherwise no identifier.
            return nil
        }

        let prefix = stringFromUTF16(units, start: tokenStart, end: clampedOffset)
        let replacementRange = NSRange(location: tokenStart, length: clampedOffset - tokenStart)
        let lineBeforeToken = stringFromUTF16(units, start: lineStart, end: tokenStart)
        let trimmedBeforeToken = lineBeforeToken.trimmingCharacters(in: .whitespaces)

        if inStringOrComment {
            return CompletionContext(
                trigger: .identifier,
                prefix: prefix,
                replacementRange: replacementRange,
                anchorUTF16Offset: tokenStart,
                isInStringOrComment: true,
                isDefinitionSite: false
            )
        }

        // 1. Check `from <module> import ... <prefix>`
        if let fromModule = parseFromImportModule(rawLineBeforeToken: lineBeforeToken) {
            return CompletionContext(
                trigger: .fromImport(module: fromModule),
                prefix: prefix,
                replacementRange: replacementRange,
                anchorUTF16Offset: tokenStart,
                isInStringOrComment: false,
                isDefinitionSite: false
            )
        }

        // 2. Check `import <prefix>` / `import a, <prefix>` / `import pkg.<prefix>` / `from <prefix>`
        if let importParent = parseImportModuleParent(lineBeforeToken: trimmedBeforeToken) {
            return CompletionContext(
                trigger: .importModule(parentModule: importParent.parent),
                prefix: prefix,
                replacementRange: replacementRange,
                anchorUTF16Offset: tokenStart,
                isInStringOrComment: false,
                isDefinitionSite: false
            )
        }

        // 3. Check `def <prefix>` or `class <prefix>` (definition site)
        let isDefSite = isDefinitionPrefix(trimmedBeforeToken)

        // 4. Check attribute access: `<expr>.<prefix>`
        if tokenStart > lineStart && units[tokenStart - 1] == 0x2E { // '.'
            // Reject `..` / `...` ellipsis
            if tokenStart - 2 >= lineStart && units[tokenStart - 2] == 0x2E {
                return nil
            }
            if let receiver = extractAttributeReceiver(units: units, dotIndex: tokenStart - 1, lineStart: lineStart) {
                return CompletionContext(
                    trigger: .attribute(expression: receiver),
                    prefix: prefix,
                    replacementRange: replacementRange,
                    anchorUTF16Offset: tokenStart,
                    isInStringOrComment: false,
                    isDefinitionSite: false
                )
            }
            // Receiver was invalid (e.g. float literal `3.` or leading `.`).
            return nil
        }

        // 5. Check call keyword-argument context: `func(a, <prefix>)`
        if !isDefSite, let callInfo = enclosingCallContext(units: units, tokenStart: tokenStart) {
            return CompletionContext(
                trigger: .callArgument(
                    callableExpression: callInfo.callable,
                    usedKeywords: callInfo.usedKeywords
                ),
                prefix: prefix,
                replacementRange: replacementRange,
                anchorUTF16Offset: tokenStart,
                isInStringOrComment: false,
                isDefinitionSite: false
            )
        }

        // 6. General identifier
        return CompletionContext(
            trigger: .identifier,
            prefix: prefix,
            replacementRange: replacementRange,
            anchorUTF16Offset: tokenStart,
            isInStringOrComment: false,
            isDefinitionSite: isDefSite
        )
    }

    // MARK: Local static completions (instant, 0ms latency)

    /// Produces instant local completions from the current editor buffer,
    /// known workspace variables, Python builtins, and keywords so the dropdown
    /// responds immediately even before (or without) a Pyodide round-trip.
    static func localCompletions(
        in source: String,
        context: CompletionContext,
        workspaceVariables: [PythonVariable] = []
    ) -> [CompletionItem] {
        switch context.trigger {
        case .importModule(let parent):
            return localImportModuleCompletions(parent: parent, prefix: context.prefix)

        case .fromImport(let module):
            return localFromImportCompletions(module: module, prefix: context.prefix)

        case .attribute(let expression):
            return localAttributeCompletions(
                in: source,
                expression: expression,
                prefix: context.prefix,
                caretOffset: context.anchorUTF16Offset,
                workspaceVariables: workspaceVariables
            )

        case .callArgument(let callable, let usedKeywords):
            var items = localCallArgumentCompletions(
                in: source,
                callable: callable,
                usedKeywords: usedKeywords
            )
            items.append(contentsOf: localIdentifierCompletions(
                in: source,
                workspaceVariables: workspaceVariables,
                caretOffset: context.anchorUTF16Offset
            ))
            return filterAndRank(items, prefix: context.prefix)

        case .identifier:
            let items = localIdentifierCompletions(
                in: source,
                workspaceVariables: workspaceVariables,
                caretOffset: context.anchorUTF16Offset
            )
            return filterAndRank(items, prefix: context.prefix)
        }
    }

    // MARK: Spyder filtering, deduplication & ranking

    /// Filters, deduplicates, and ranks completion candidates following Spyder's
    /// matching rules:
    /// - Private (`_x`) and dunder (`__x__`) names are hidden unless the user types `_`/`__`.
    /// - Exact-case prefix > case-insensitive prefix > word-boundary/subsequence > substring.
    /// - Context priority breaks ties, then public-before-private, then shorter/alphabetical.
    static func filterAndRank(
        _ items: [CompletionItem],
        prefix: String,
        limit: Int = 80
    ) -> [CompletionItem] {
        let showPrivate = prefix.hasPrefix("_")
        let showDunder = prefix.hasPrefix("__")
        let lowerPrefix = prefix.lowercased()

        // Deduplicate by insertText, keeping the richest / highest-priority item.
        var bestByInsert: [String: CompletionItem] = [:]
        bestByInsert.reserveCapacity(min(items.count, 128))

        for item in items {
            let name = item.label
            let isDunder = name.hasPrefix("__")
            let isPrivate = !isDunder && name.hasPrefix("_")

            if isDunder && !showDunder {
                // In Spyder, typing a single `_` can still surface dunders only if no prefix
                // mismatch; keep dunders hidden until `__` unless explicitly matched with `_`.
                if !showPrivate { continue }
            } else if isPrivate && !showPrivate {
                continue
            }

            if let existing = bestByInsert[item.insertText] {
                if isRicher(item, than: existing) {
                    bestByInsert[item.insertText] = item
                }
            } else {
                bestByInsert[item.insertText] = item
            }
        }

        struct Scored {
            let item: CompletionItem
            let tier: Int
            let underscoreRank: Int
            let lowerLabel: String
        }

        var scored: [Scored] = []
        scored.reserveCapacity(bestByInsert.count)

        for item in bestByInsert.values {
            let lowerLabel = item.label.lowercased()
            // Typing `_` or `__` specifically requests private/dunder symbols rather
            // than fuzzy-matching underscores inside public `snake_case` names.
            if showDunder && !item.label.hasPrefix("__") { continue }
            if showPrivate && !item.label.hasPrefix("_") { continue }

            let tier: Int
            if prefix.isEmpty {
                tier = 0
            } else if item.label.hasPrefix(prefix) {
                tier = 0
            } else if lowerLabel.hasPrefix(lowerPrefix) {
                tier = 1
            } else if isSubsequenceMatch(pattern: lowerPrefix, in: lowerLabel) {
                tier = 2
            } else if lowerLabel.contains(lowerPrefix) {
                tier = 3
            } else {
                continue
            }

            let underscoreRank: Int
            if item.label.hasPrefix("__") {
                underscoreRank = 2
            } else if item.label.hasPrefix("_") {
                underscoreRank = 1
            } else {
                underscoreRank = 0
            }

            scored.append(Scored(
                item: item,
                tier: tier,
                underscoreRank: underscoreRank,
                lowerLabel: lowerLabel
            ))
        }

        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.item.sourcePriority != rhs.item.sourcePriority {
                return lhs.item.sourcePriority < rhs.item.sourcePriority
            }
            if lhs.underscoreRank != rhs.underscoreRank {
                return lhs.underscoreRank < rhs.underscoreRank
            }
            if lhs.item.label.count != rhs.item.label.count {
                return lhs.item.label.count < rhs.item.label.count
            }
            if lhs.lowerLabel != rhs.lowerLabel {
                return lhs.lowerLabel < rhs.lowerLabel
            }
            return lhs.item.label < rhs.item.label
        }

        return Array(scored.prefix(limit).map(\.item))
    }

    // MARK: Smart Spyder insertion

    /// Computes the exact UTF-16 replacement range and new caret offset when
    /// accepting `item`. Avoids duplicating trailing identifier text when the
    /// caret sits inside an existing word (e.g. `np.lin|space` -> `np.linspace|`).
    static func insertionEdit(
        for item: CompletionItem,
        context: CompletionContext,
        in text: NSString
    ) -> CompletionInsertionEdit {
        let start = min(max(context.replacementRange.location, 0), text.length)
        let caret = min(max(NSMaxRange(context.replacementRange), start), text.length)

        // Check trailing identifier characters right after the caret.
        var trailingEnd = caret
        while trailingEnd < text.length && isIdentPart(text.character(at: trailingEnd)) {
            trailingEnd += 1
        }

        var replaceEnd = caret
        if trailingEnd > caret {
            let trailing = text.substring(with: NSRange(location: caret, length: trailingEnd - caret))
            let inserted = item.insertText
            let insertedWithoutEquals = inserted.hasSuffix("=") ? String(inserted.dropLast()) : inserted
            if insertedWithoutEquals.hasPrefix(context.prefix) {
                let remaining = String(insertedWithoutEquals.dropFirst(context.prefix.count))
                if !trailing.isEmpty && remaining.lowercased() == trailing.lowercased() {
                    replaceEnd = trailingEnd
                }
            }
        }

        let range = NSRange(location: start, length: replaceEnd - start)
        let insertedUTF16Length = (item.insertText as NSString).length
        return CompletionInsertionEdit(
            replacementRange: range,
            insertedText: item.insertText,
            caretUTF16Offset: start + insertedUTF16Length
        )
    }

    /// Returns character ranges (in Swift String indices) of `label` that match
    /// `prefix` so the dropdown can highlight matched letters like Spyder.
    static func matchedCharacterIndices(in label: String, prefix: String) -> Set<Int> {
        guard !prefix.isEmpty else { return [] }
        let labelChars = Array(label.lowercased())
        let prefixChars = Array(prefix.lowercased())

        // Prefix match
        if labelChars.count >= prefixChars.count,
           Array(labelChars.prefix(prefixChars.count)) == prefixChars {
            return Set(0..<prefixChars.count)
        }

        // Subsequence match
        var matched: Set<Int> = []
        var pi = 0
        for (li, ch) in labelChars.enumerated() where pi < prefixChars.count {
            if ch == prefixChars[pi] {
                matched.insert(li)
                pi += 1
            }
        }
        return pi == prefixChars.count ? matched : []
    }

    // MARK: Private local extractors

    private static func localImportModuleCompletions(parent: String?, prefix: String) -> [CompletionItem] {
        let names: [String]
        if let parent, !parent.isEmpty {
            names = commonSubmodules[parent] ?? []
        } else {
            names = commonModules
        }
        let items = names.map { name in
            CompletionItem(
                label: name,
                kind: .module,
                detail: "module",
                sourcePriority: 2
            )
        }
        return filterAndRank(items, prefix: prefix)
    }

    private static func localFromImportCompletions(module: String, prefix: String) -> [CompletionItem] {
        var items: [CompletionItem] = []
        if let subs = commonSubmodules[module] {
            for sub in subs {
                items.append(CompletionItem(label: sub, kind: .module, detail: "module", sourcePriority: 2))
            }
        }
        return filterAndRank(items, prefix: prefix)
    }

    private static func localAttributeCompletions(
        in source: String,
        expression: String,
        prefix: String,
        caretOffset: Int,
        workspaceVariables: [PythonVariable]
    ) -> [CompletionItem] {
        var items: [CompletionItem] = []

        // 1. Literal receiver (`"abc".`, `[1].`, `{}.`, `(1,).`)
        if let literalType = inferLiteralType(expression) {
            items.append(contentsOf: builtinMembers(forType: literalType))
        }

        // 2. `self.` inside a class definition in the current file
        if expression == "self" {
            items.append(contentsOf: extractClassSelfMembers(in: source, caretOffset: caretOffset))
        }

        // 3. Local static type inference from simple assignments / annotations / workspace variables
        if items.isEmpty {
            if let variable = workspaceVariables.first(where: { $0.name == expression }) {
                let mappedType = mapWorkspaceKindToBuiltinType(variable.kind)
                if let mappedType {
                    items.append(contentsOf: builtinMembers(forType: mappedType))
                }
            }
            if let inferredType = inferLocalVariableType(named: expression, in: source) {
                items.append(contentsOf: builtinMembers(forType: inferredType))
            }
        }

        return filterAndRank(items, prefix: prefix)
    }

    private static func localCallArgumentCompletions(
        in source: String,
        callable: String,
        usedKeywords: Set<String>
    ) -> [CompletionItem] {
        let baseName = callable.split(separator: ".").last.map(String.init) ?? callable
        var items: [CompletionItem] = []

        // Extract parameters from matching `def <baseName>(...):` in the buffer.
        for def in extractFunctionDefs(in: source) where def.name == baseName {
            for param in def.parameters where !usedKeywords.contains(param.name) {
                guard param.name != "self", param.name != "cls" else { continue }
                let detail = param.defaultValue.map { "default=\($0)" } ?? "param"
                items.append(CompletionItem(
                    label: "\(param.name)=",
                    insertText: "\(param.name)=",
                    kind: .parameter,
                    detail: detail,
                    signature: def.signature,
                    sourcePriority: 0
                ))
            }
        }

        return items
    }

    private static func localIdentifierCompletions(
        in source: String,
        workspaceVariables: [PythonVariable],
        caretOffset: Int
    ) -> [CompletionItem] {
        var items: [CompletionItem] = []
        items.reserveCapacity(128)

        // 1. Live workspace variables already mirrored in Swift
        for variable in workspaceVariables {
            let kind: CompletionKind = variable.kind == .function ? .function : .variable
            let detail = (variable.shape == "-" || variable.shape == "—")
                ? variable.displayType
                : "\(variable.displayType) (\(variable.shape))"
            items.append(CompletionItem(
                label: variable.name,
                kind: kind,
                detail: detail,
                documentation: variable.summary,
                sourcePriority: 1
            ))
        }

        // 2. Local definitions, imports, parameters, and assignments in the file
        items.append(contentsOf: extractLocalSymbols(in: source, caretOffset: caretOffset))

        // 3. Python builtins
        for builtin in pythonBuiltins {
            items.append(CompletionItem(
                label: builtin.name,
                kind: builtin.kind,
                detail: builtin.kind == .class ? "type" : "builtin",
                signature: builtin.signature,
                documentation: builtin.doc,
                sourcePriority: 3
            ))
        }

        // 4. Python keywords
        for kw in pythonKeywords {
            let kind: CompletionKind = (kw == "True" || kw == "False" || kw == "None") ? .constant : .keyword
            items.append(CompletionItem(
                label: kw,
                kind: kind,
                detail: kind.displayLabel,
                sourcePriority: 4
            ))
        }

        return items
    }

    private static func builtinMembers(forType typeName: String) -> [CompletionItem] {
        (builtinTypeMembers[typeName] ?? []).map { entry in
            CompletionItem(
                label: entry.0,
                kind: entry.1,
                detail: typeName,
                signature: "\(typeName).\(entry.2)",
                sourcePriority: 2
            )
        }
    }

    private static func mapWorkspaceKindToBuiltinType(_ kind: WorkspaceVariableKind) -> String? {
        switch kind {
        case .string: return "str"
        case .list: return "list"
        case .dictionary: return "dict"
        default: return nil
        }
    }

    private static func inferLiteralType(_ expression: String) -> String? {
        let trimmed = expression.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'")
            || trimmed.hasPrefix("f\"") || trimmed.hasPrefix("f'")
            || trimmed.hasPrefix("r\"") || trimmed.hasPrefix("r'") {
            return "str"
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { return "list" }
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") { return "dict" }
        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") { return "tuple" }
        return nil
    }

    private static func inferLocalVariableType(named name: String, in source: String) -> String? {
        // Scan lines backwards so the latest assignment wins.
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        for rawLine in lines.reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(name) else { continue }
            let afterName = line.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
            // Type annotation `name: list = ...` or `name: dict`
            if afterName.hasPrefix(":") {
                let rest = afterName.dropFirst().trimmingCharacters(in: .whitespaces)
                for candidate in ["str", "list", "dict", "set", "tuple"] where rest.hasPrefix(candidate) {
                    return candidate
                }
            }
            guard afterName.hasPrefix("="), !afterName.hasPrefix("==") else { continue }
            let rhs = afterName.dropFirst().trimmingCharacters(in: .whitespaces)
            if rhs.hasPrefix("\"") || rhs.hasPrefix("'") || rhs.hasPrefix("f\"") || rhs.hasPrefix("f'") || rhs.hasPrefix("str(") {
                return "str"
            }
            if rhs.hasPrefix("[") || rhs.hasPrefix("list(") {
                return "list"
            }
            if rhs.hasPrefix("{") || rhs.hasPrefix("dict(") {
                return "dict"
            }
            if rhs.hasPrefix("set(") {
                return "set"
            }
            if rhs.hasPrefix("tuple(") {
                return "tuple"
            }
        }
        return nil
    }

    // MARK: Fast local symbol scanner (works even with incomplete syntax)

    private struct LocalParam {
        let name: String
        let defaultValue: String?
    }

    private struct LocalFuncDef {
        let name: String
        let signature: String
        let parameters: [LocalParam]
        let lineIndex: Int
        let indent: Int
    }

    private static func extractFunctionDefs(in source: String) -> [LocalFuncDef] {
        var defs: [LocalFuncDef] = []
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        for (lineIdx, rawLine) in lines.enumerated() {
            let lineStr = String(rawLine)
            let indent = lineStr.prefix(while: { $0 == " " || $0 == "\t" }).count
            var trimmed = lineStr.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("async def ") {
                trimmed = String(trimmed.dropFirst(6))
            }
            guard trimmed.hasPrefix("def ") else { continue }
            let afterDef = trimmed.dropFirst(4)
            guard let openParen = afterDef.firstIndex(of: "(") else { continue }
            let name = String(afterDef[..<openParen]).trimmingCharacters(in: .whitespaces)
            guard isValidIdentifier(name) else { continue }
            let rest = afterDef[afterDef.index(after: openParen)...]
            let paramsChunk: String
            if let closeParen = rest.lastIndex(of: ")") {
                paramsChunk = String(rest[..<closeParen])
            } else {
                paramsChunk = String(rest)
            }
            let params = parseParameterList(paramsChunk)
            let sig = "\(name)(\(paramsChunk.trimmingCharacters(in: .whitespaces)))"
            defs.append(LocalFuncDef(name: name, signature: sig, parameters: params, lineIndex: lineIdx, indent: indent))
        }
        return defs
    }

    private static func parseParameterList(_ raw: String) -> [LocalParam] {
        var result: [LocalParam] = []
        var depth = 0
        var current = ""
        var parts: [String] = []
        for ch in raw {
            if ch == "(" || ch == "[" || ch == "{" { depth += 1 }
            else if ch == ")" || ch == "]" || ch == "}" { depth = max(0, depth - 1) }
            if ch == "," && depth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }

        for part in parts {
            var item = part.trimmingCharacters(in: .whitespaces)
            if item.isEmpty || item == "/" || item == "*" { continue }
            while item.hasPrefix("*") { item.removeFirst() }

            var defaultVal: String?
            if let eqIdx = item.firstIndex(of: "=") {
                defaultVal = String(item[item.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                item = String(item[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            }
            if let colonIdx = item.firstIndex(of: ":") {
                item = String(item[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            }
            if isValidIdentifier(item) {
                result.append(LocalParam(name: item, defaultValue: defaultVal))
            }
        }
        return result
    }

    private static func extractClassSelfMembers(in source: String, caretOffset: Int) -> [CompletionItem] {
        let lineIndex = LineIndex(text: source)
        let caretLine = lineIndex.line(atUTF16Offset: caretOffset) - 1 // 0-based
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard caretLine >= 0, caretLine < lines.count else { return [] }

        // Walk upwards to find enclosing `class Name:`
        var classLine: Int?
        var classIndent = Int.max
        let caretIndent = lines[caretLine].prefix(while: { $0 == " " || $0 == "\t" }).count
        for idx in stride(from: caretLine, through: 0, by: -1) {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = lines[idx].prefix(while: { $0 == " " || $0 == "\t" }).count
            if trimmed.hasPrefix("class "), indent < caretIndent || (idx == caretLine && indent == 0) {
                classLine = idx
                classIndent = indent
                break
            }
        }
        guard let startLine = classLine else { return [] }

        var items: [CompletionItem] = []
        for idx in (startLine + 1)..<lines.count {
            let raw = lines[idx]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = raw.prefix(while: { $0 == " " || $0 == "\t" }).count
            if indent <= classIndent { break }

            // Method definitions
            var defCandidate = trimmed
            if defCandidate.hasPrefix("async def ") { defCandidate = String(defCandidate.dropFirst(6)) }
            if defCandidate.hasPrefix("def "), let paren = defCandidate.firstIndex(of: "(") {
                let name = String(defCandidate[defCandidate.index(defCandidate.startIndex, offsetBy: 4)..<paren])
                    .trimmingCharacters(in: .whitespaces)
                if isValidIdentifier(name) {
                    let sig = String(defCandidate.dropFirst(4).prefix(while: { $0 != ":" }))
                    items.append(CompletionItem(label: name, kind: .method, detail: "method", signature: sig, sourcePriority: 1))
                }
            }

            // `self.<attr> = ...`
            if trimmed.hasPrefix("self.") {
                let afterSelf = trimmed.dropFirst(5)
                let attr = String(afterSelf.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
                let rest = afterSelf.dropFirst(attr.count).trimmingCharacters(in: .whitespaces)
                if isValidIdentifier(attr), (rest.hasPrefix("=") && !rest.hasPrefix("==")) || rest.hasPrefix(":") {
                    items.append(CompletionItem(label: attr, kind: .property, detail: "attribute", sourcePriority: 1))
                }
            }
        }
        return items
    }

    private static func extractLocalSymbols(in source: String, caretOffset: Int) -> [CompletionItem] {
        var items: [CompletionItem] = []
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lineIndex = LineIndex(text: source)
        let caretLine = lineIndex.line(atUTF16Offset: caretOffset) - 1

        // Functions & parameters of the enclosing function
        let funcDefs = extractFunctionDefs(in: source)
        for def in funcDefs {
            items.append(CompletionItem(
                label: def.name,
                kind: .function,
                detail: "function",
                signature: def.signature,
                sourcePriority: 2
            ))
        }
        if let enclosing = funcDefs.last(where: { $0.lineIndex <= caretLine }) {
            for param in enclosing.parameters {
                items.append(CompletionItem(
                    label: param.name,
                    kind: .parameter,
                    detail: param.defaultValue.map { "param = \($0)" } ?? "param",
                    sourcePriority: 1
                ))
            }
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // `class Name:`
            if trimmed.hasPrefix("class ") {
                let rest = trimmed.dropFirst(6)
                let name = String(rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
                if isValidIdentifier(name) {
                    items.append(CompletionItem(label: name, kind: .class, detail: "class", sourcePriority: 2))
                }
                continue
            }

            // `import a as b, c`
            if trimmed.hasPrefix("import ") {
                let body = String(trimmed.dropFirst(7).prefix(while: { $0 != "#" }))
                for clause in body.split(separator: ",") {
                    let tokens = clause.split(whereSeparator: { $0.isWhitespace })
                    if tokens.count >= 3 && tokens[1] == "as" {
                        let alias = String(tokens[2])
                        if isValidIdentifier(alias) {
                            items.append(CompletionItem(label: alias, kind: .module, detail: "module (\(tokens[0]))", sourcePriority: 2))
                        }
                    } else if let first = tokens.first {
                        let root = String(first.split(separator: ".").first ?? first)
                        if isValidIdentifier(root) {
                            items.append(CompletionItem(label: root, kind: .module, detail: "module", sourcePriority: 2))
                        }
                    }
                }
                continue
            }

            // `from mod import a as b, c`
            if trimmed.hasPrefix("from "), let importRange = trimmed.range(of: " import ") {
                let modName = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<importRange.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let body = String(trimmed[importRange.upperBound...].prefix(while: { $0 != "#" }))
                    .replacingOccurrences(of: "(", with: "")
                    .replacingOccurrences(of: ")", with: "")
                for clause in body.split(separator: ",") {
                    let tokens = clause.split(whereSeparator: { $0.isWhitespace })
                    if tokens.count >= 3 && tokens[1] == "as" {
                        let alias = String(tokens[2])
                        if isValidIdentifier(alias) {
                            items.append(CompletionItem(label: alias, kind: .variable, detail: "from \(modName)", sourcePriority: 2))
                        }
                    } else if let first = tokens.first {
                        let sym = String(first)
                        if isValidIdentifier(sym) {
                            items.append(CompletionItem(label: sym, kind: .variable, detail: "from \(modName)", sourcePriority: 2))
                        }
                    }
                }
                continue
            }

            // `for x, y in ...:`
            if trimmed.hasPrefix("for "), let inRange = trimmed.range(of: " in ") {
                let targets = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)..<inRange.lowerBound]
                for target in targets.split(separator: ",") {
                    let name = target.trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
                    if isValidIdentifier(name) {
                        items.append(CompletionItem(label: name, kind: .variable, detail: "variable", sourcePriority: 2))
                    }
                }
                continue
            }

            // `with ... as name:` / `except E as name:`
            if (trimmed.hasPrefix("with ") || trimmed.hasPrefix("except ")),
               let asRange = trimmed.range(of: " as ") {
                let afterAs = trimmed[asRange.upperBound...]
                let name = String(afterAs.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
                if isValidIdentifier(name) {
                    items.append(CompletionItem(label: name, kind: .variable, detail: "variable", sourcePriority: 2))
                }
            }

            // Simple assignments: `x = ...`, `a, b = ...`, `x: int = ...`
            if let eqIndex = findTopLevelAssignmentEquals(in: trimmed) {
                let lhs = String(trimmed[..<eqIndex])
                for part in lhs.split(separator: ",") {
                    var target = part.trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
                    if let colon = target.firstIndex(of: ":") {
                        target = String(target[..<colon]).trimmingCharacters(in: .whitespaces)
                    }
                    if isValidIdentifier(target) {
                        items.append(CompletionItem(label: target, kind: .variable, detail: "variable", sourcePriority: 2))
                    }
                }
            }
        }

        // Spyder fallback provider: collect identifier words from the document
        // (lowest priority = 5) so identifiers from incomplete statements still complete.
        var seenWords: Set<String> = []
        let units = Array(source.utf16)
        var i = 0
        while i < units.count {
            if isIdentStart(units[i]) {
                let start = i
                i += 1
                while i < units.count && isIdentPart(units[i]) { i += 1 }
                let len = i - start
                if len >= 2 && !(caretOffset >= start && caretOffset <= i) {
                    let word = stringFromUTF16(units, start: start, end: i)
                    if seenWords.insert(word).inserted {
                        items.append(CompletionItem(label: word, kind: .text, detail: "text", sourcePriority: 5))
                    }
                }
            } else {
                i += 1
            }
        }

        return items
    }

    // MARK: Context helper parsers

    private static func isOffsetInsideStringOrComment(units: [UTF16.CodeUnit], offset: Int) -> Bool {
        let count = min(offset, units.count)
        var index = 0
        while index < count {
            let unit = units[index]

            // Comment
            if unit == 0x23 { // '#'
                while index < count && units[index] != 0x0A {
                    index += 1
                }
                if index == count {
                    // Reached caret before newline -> caret is inside comment.
                    return true
                }
                index += 1
                continue
            }

            // String literal (with optional 1-2 char prefix)
            if let quoteIdx = stringQuoteStart(units: units, from: index, limit: units.count) {
                let quote = units[quoteIdx]
                let isTriple = quoteIdx + 2 < units.count
                    && units[quoteIdx + 1] == quote
                    && units[quoteIdx + 2] == quote
                let bodyStart = quoteIdx + (isTriple ? 3 : 1)
                if count <= quoteIdx { return false }
                if count < bodyStart { return true }

                var cursor = bodyStart
                var closed = false
                while cursor < units.count {
                    let ch = units[cursor]
                    if ch == 0x5C { // '\'
                        let nextCursor = cursor + (cursor + 1 < units.count ? 2 : 1)
                        if count > cursor && count <= nextCursor { return true }
                        cursor = nextCursor
                        continue
                    }
                    if isTriple {
                        if ch == quote && cursor + 2 < units.count
                            && units[cursor + 1] == quote && units[cursor + 2] == quote {
                            let closeEnd = cursor + 3
                            if count >= bodyStart && count <= cursor { return true }
                            cursor = closeEnd
                            closed = true
                            break
                        }
                    } else {
                        if ch == quote {
                            if count >= bodyStart && count <= cursor { return true }
                            cursor += 1
                            closed = true
                            break
                        }
                        if ch == 0x0A {
                            if count >= bodyStart && count <= cursor { return true }
                            cursor += 1
                            closed = true
                            break
                        }
                    }
                    cursor += 1
                }
                if !closed {
                    // Unterminated string reaches caret
                    return count >= bodyStart
                }
                index = cursor
                continue
            }

            index += 1
        }
        return false
    }

    private static func stringQuoteStart(units: [UTF16.CodeUnit], from index: Int, limit: Int) -> Int? {
        let u0 = units[index]
        if u0 == 0x22 || u0 == 0x27 { return index }
        guard isStringPrefixChar(u0) else { return nil }
        if index + 1 < limit {
            let u1 = units[index + 1]
            if u1 == 0x22 || u1 == 0x27 { return index + 1 }
            if isStringPrefixChar(u1), index + 2 < limit {
                let u2 = units[index + 2]
                if u2 == 0x22 || u2 == 0x27 { return index + 2 }
            }
        }
        return nil
    }

    private static func isStringPrefixChar(_ unit: UTF16.CodeUnit) -> Bool {
        switch unit {
        case 0x66, 0x46, 0x72, 0x52, 0x62, 0x42, 0x75, 0x55: // f, F, r, R, b, B, u, U
            return true
        default:
            return false
        }
    }

    /// Matches `from <module> import ` or `from <module> import a, `.
    private static func parseFromImportModule(rawLineBeforeToken: String) -> String? {
        let leadingTrimmed = String(rawLineBeforeToken.drop(while: { $0.isWhitespace }))
        guard leadingTrimmed.hasPrefix("from ") else { return nil }
        guard let importRange = leadingTrimmed.range(of: " import") else { return nil }
        let afterImport = leadingTrimmed[importRange.upperBound...]
        // Must have whitespace or `(` after `import` (so `from foo import_bar` is rejected).
        guard let firstAfter = afterImport.first, firstAfter.isWhitespace || firstAfter == "(" else {
            return nil
        }
        let trimmedAfter = afterImport.trimmingCharacters(in: .whitespaces)
        // Don't trigger inside `as <alias>`
        if trimmedAfter.hasSuffix(" as") || trimmedAfter == "as" { return nil }
        let module = leadingTrimmed[leadingTrimmed.index(leadingTrimmed.startIndex, offsetBy: 5)..<importRange.lowerBound]
            .trimmingCharacters(in: .whitespaces)
        guard !module.isEmpty else { return nil }
        return module
    }

    private struct ImportParentResult {
        let parent: String?
    }

    /// Matches `import `, `import a, `, `import pkg.`, `from `, `from pkg.`.
    private static func parseImportModuleParent(lineBeforeToken: String) -> ImportParentResult? {
        let keyword: String
        if lineBeforeToken == "import" || lineBeforeToken.hasPrefix("import ") {
            keyword = "import"
        } else if lineBeforeToken == "from" || lineBeforeToken.hasPrefix("from ") {
            guard !lineBeforeToken.contains(" import") else { return nil }
            keyword = "from"
        } else {
            return nil
        }

        let afterKeyword = lineBeforeToken.dropFirst(keyword.count)
        guard !afterKeyword.isEmpty else { return ImportParentResult(parent: nil) }
        let trimmed = afterKeyword.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return ImportParentResult(parent: nil) }
        if trimmed.hasSuffix(" as") || trimmed == "as" { return nil }

        // Last comma-separated segment
        let segment = String(trimmed.split(separator: ",", omittingEmptySubsequences: false).last ?? "")
            .trimmingCharacters(in: .whitespaces)
        if segment.isEmpty {
            return ImportParentResult(parent: nil)
        }
        if segment.hasSuffix(".") {
            let parent = String(segment.dropLast())
            if !parent.isEmpty && isDottedIdentifier(parent) {
                return ImportParentResult(parent: parent)
            }
            return nil
        }
        return nil
    }

    private static func isDefinitionPrefix(_ trimmedBeforeToken: String) -> Bool {
        trimmedBeforeToken == "def"
            || trimmedBeforeToken == "async def"
            || trimmedBeforeToken == "class"
    }

    /// Extracts the receiver expression immediately preceding `.` at `dotIndex`.
    /// Rejects numeric literals (`3.`) and invalid syntax.
    private static func extractAttributeReceiver(
        units: [UTF16.CodeUnit],
        dotIndex: Int,
        lineStart: Int
    ) -> String? {
        var i = dotIndex - 1
        while i >= lineStart && (units[i] == 0x20 || units[i] == 0x09) {
            i -= 1
        }
        guard i >= lineStart else { return nil }

        let end = i + 1
        var depthParen = 0
        var depthBracket = 0
        var depthBrace = 0

        // Handle literal string receiver ending with `"` or `'`
        if units[i] == 0x22 || units[i] == 0x27 {
            let quote = units[i]
            var start = i - 1
            while start >= lineStart {
                if units[start] == quote && (start == lineStart || units[start - 1] != 0x5C) {
                    return stringFromUTF16(units, start: start, end: end)
                }
                start -= 1
            }
            return nil
        }

        // Walk left across balanced `(...)`, `[...]`, `{...}`, identifiers, and `.`
        while i >= lineStart {
            let ch = units[i]
            if ch == 0x29 { depthParen += 1; i -= 1; continue }      // ')'
            if ch == 0x5D { depthBracket += 1; i -= 1; continue }    // ']'
            if ch == 0x7D { depthBrace += 1; i -= 1; continue }      // '}'
            if ch == 0x28 {                                           // '('
                if depthParen == 0 { break }
                depthParen -= 1
                i -= 1
                continue
            }
            if ch == 0x5B {                                           // '['
                if depthBracket == 0 { break }
                depthBracket -= 1
                i -= 1
                continue
            }
            if ch == 0x7B {                                           // '{'
                if depthBrace == 0 { break }
                depthBrace -= 1
                i -= 1
                continue
            }

            if depthParen > 0 || depthBracket > 0 || depthBrace > 0 {
                i -= 1
                continue
            }

            if isIdentPart(ch) || ch == 0x2E {
                i -= 1
                continue
            }
            break
        }

        guard depthParen == 0 && depthBracket == 0 && depthBrace == 0 else { return nil }
        let start = i + 1
        guard start < end else { return nil }

        let receiver = stringFromUTF16(units, start: start, end: end)
            .trimmingCharacters(in: .whitespaces)
        guard !receiver.isEmpty else { return nil }

        // Reject pure numbers (`3.`, `12_000.`, `0xFF.`)
        if let first = receiver.utf16.first, isDigit(first) {
            return nil
        }
        return receiver
    }

    private struct EnclosingCallInfo {
        let callable: String
        let usedKeywords: Set<String>
    }

    /// Detects if `tokenStart` sits at an argument-name position inside `func(..., <prefix>)`.
    private static func enclosingCallContext(
        units: [UTF16.CodeUnit],
        tokenStart: Int
    ) -> EnclosingCallInfo? {
        // Must be directly after `(` or `,` (ignoring whitespace/newlines).
        var prev = tokenStart - 1
        while prev >= 0 && (units[prev] == 0x20 || units[prev] == 0x09 || units[prev] == 0x0A || units[prev] == 0x0D) {
            prev -= 1
        }
        guard prev >= 0 && (units[prev] == 0x28 || units[prev] == 0x2C) else {
            return nil
        }

        // Scan backwards up to 2,000 code units to locate the unmatched `(`.
        let scanLimit = max(0, tokenStart - 2_000)
        var depthParen = 0
        var depthBracket = 0
        var depthBrace = 0
        var openParenIndex: Int?
        var i = tokenStart - 1

        while i >= scanLimit {
            let ch = units[i]
            if ch == 0x29 { depthParen += 1 }
            else if ch == 0x5D { depthBracket += 1 }
            else if ch == 0x7D { depthBrace += 1 }
            else if ch == 0x28 {
                if depthParen == 0 && depthBracket == 0 && depthBrace == 0 {
                    openParenIndex = i
                    break
                }
                depthParen = max(0, depthParen - 1)
            } else if ch == 0x5B {
                if depthBracket == 0 { return nil }
                depthBracket -= 1
            } else if ch == 0x7B {
                if depthBrace == 0 { return nil }
                depthBrace -= 1
            }
            i -= 1
        }

        guard let openIdx = openParenIndex else { return nil }

        // Extract callable expression immediately before `(`
        var cEnd = openIdx
        while cEnd > scanLimit && (units[cEnd - 1] == 0x20 || units[cEnd - 1] == 0x09) {
            cEnd -= 1
        }
        var cStart = cEnd
        while cStart > scanLimit && (isIdentPart(units[cStart - 1]) || units[cStart - 1] == 0x2E) {
            cStart -= 1
        }
        guard cStart < cEnd else { return nil }

        let callable = stringFromUTF16(units, start: cStart, end: cEnd)
        guard isDottedIdentifier(callable) else { return nil }
        // Exclude keywords like `if (...)`, `while (...)`, `def foo(...)`, `class Foo(...)`, `return (...)`
        if pythonKeywords.contains(callable) { return nil }

        // Exclude `def name(...)` and `class Name(...)`
        var beforeCall = cStart - 1
        while beforeCall >= scanLimit && (units[beforeCall] == 0x20 || units[beforeCall] == 0x09) {
            beforeCall -= 1
        }
        var kwStart = beforeCall + 1
        while kwStart > scanLimit && isIdentPart(units[kwStart - 1]) {
            kwStart -= 1
        }
        if kwStart <= beforeCall {
            let precedingWord = stringFromUTF16(units, start: kwStart, end: beforeCall + 1)
            if precedingWord == "def" || precedingWord == "class" {
                return nil
            }
        }

        // Collect already-used keyword arguments inside this call
        let argsText = stringFromUTF16(units, start: openIdx + 1, end: tokenStart)
        let used = extractUsedKeywords(in: argsText)
        return EnclosingCallInfo(callable: callable, usedKeywords: used)
    }

    private static func extractUsedKeywords(in argsText: String) -> Set<String> {
        var used: Set<String> = []
        var depth = 0
        var part = ""
        var parts: [String] = []
        for ch in argsText {
            if ch == "(" || ch == "[" || ch == "{" { depth += 1 }
            else if ch == ")" || ch == "]" || ch == "}" { depth = max(0, depth - 1) }
            if ch == "," && depth == 0 {
                parts.append(part)
                part = ""
            } else {
                part.append(ch)
            }
        }
        if !part.isEmpty { parts.append(part) }

        for raw in parts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let eq = trimmed.firstIndex(of: "=") {
                let next = trimmed.index(after: eq)
                if next < trimmed.endIndex && trimmed[next] == "=" { continue }
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
                if isValidIdentifier(key) {
                    used.insert(key)
                }
            }
        }
        return used
    }

    private static func findTopLevelAssignmentEquals(in line: String) -> String.Index? {
        var depth = 0
        var inSingle = false
        var inDouble = false
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if !inSingle && !inDouble {
                if ch == "#" { return nil }
                if ch == "(" || ch == "[" || ch == "{" { depth += 1 }
                else if ch == ")" || ch == "]" || ch == "}" { depth = max(0, depth - 1) }
                else if ch == "=" && depth == 0 {
                    let prev = idx > line.startIndex ? line[line.index(before: idx)] : nil
                    let nextIdx = line.index(after: idx)
                    let next = nextIdx < line.endIndex ? line[nextIdx] : nil
                    if next == "=" {
                        idx = line.index(after: nextIdx)
                        continue
                    }
                    if let prev, ["!", "<", ">", "+", "-", "*", "/", "%", "&", "|", "^", ":"].contains(prev) {
                        return nil
                    }
                    return idx
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    // MARK: Ranking & string utilities

    private static func isRicher(_ candidate: CompletionItem, than existing: CompletionItem) -> Bool {
        if candidate.sourcePriority != existing.sourcePriority {
            return candidate.sourcePriority < existing.sourcePriority
        }
        let candidateScore = (candidate.signature.isEmpty ? 0 : 2) + (candidate.documentation.isEmpty ? 0 : 1)
        let existingScore = (existing.signature.isEmpty ? 0 : 2) + (existing.documentation.isEmpty ? 0 : 1)
        return candidateScore > existingScore
    }

    private static func isSubsequenceMatch(pattern: String, in text: String) -> Bool {
        guard !pattern.isEmpty else { return true }
        var pIdx = pattern.startIndex
        for ch in text {
            if ch == pattern[pIdx] {
                pIdx = pattern.index(after: pIdx)
                if pIdx == pattern.endIndex { return true }
            }
        }
        return false
    }

    private static func isIdentStart(_ unit: UTF16.CodeUnit) -> Bool {
        (unit >= 0x41 && unit <= 0x5A)
            || (unit >= 0x61 && unit <= 0x7A)
            || unit == 0x5F
    }

    private static func isIdentPart(_ unit: UTF16.CodeUnit) -> Bool {
        isIdentStart(unit) || isDigit(unit)
    }

    private static func isDigit(_ unit: UTF16.CodeUnit) -> Bool {
        unit >= 0x30 && unit <= 0x39
    }

    private static func isValidIdentifier(_ text: String) -> Bool {
        let units = Array(text.utf16)
        guard let first = units.first, isIdentStart(first) else { return false }
        return units.allSatisfy(isIdentPart)
    }

    private static func isDottedIdentifier(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { isValidIdentifier(String($0)) }
    }

    private static func stringFromUTF16(_ units: [UTF16.CodeUnit], start: Int, end: Int) -> String {
        guard end > start else { return "" }
        return String(utf16CodeUnits: Array(units[start..<end]), count: end - start)
    }
}
