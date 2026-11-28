// SPDX-License-Identifier: Apache-2.0
import Foundation
import JavaScriptCore

private actor SQLFormatterEngine {
    static let shared = SQLFormatterEngine()

    private var context: JSContext?
    private var sqlFormatter: JSValue?

    func format(_ source: String) throws -> String {

        let formatter = try self.loadFormatter()
        let context = self.context!
        context.exception = nil
        let options: [String: Any] = [
            "language": "postgresql",
            "tabWidth": 4,
            "useTabs": false,
            "keywordCase": "preserve",
            "dataTypeCase": "preserve",
            "functionCase": "preserve",
            "identifierCase": "preserve",
            "logicalOperatorNewline": "before",
            "expressionWidth": 70,
            "linesBetweenQueries": 2,
            "denseOperators": false,
            "newlineBeforeSemicolon": false,
            "paramTypes": ["custom": [["regex": SQLLexer.templateParameterPattern]]],
        ]
        let result = formatter.invokeMethod("format", withArguments: [source, options])
        let exception = context.exception
        context.exception = nil
        guard exception == nil, let output = result?.toString(), !output.isEmpty else {
            throw ContentError.invalid("SQL 无法解析，请检查语句、引号和括号。")
        }
        return output
    }

    private func loadFormatter() throws -> JSValue {

        if let sqlFormatter { return sqlFormatter }
        guard let url = Bundle.module.url(forResource: "sql-formatter", withExtension: "js"),
              let context = JSContext()
        else { throw ContentError.invalid("无法加载内置 SQL 格式化引擎。") }
        let script = try String(contentsOf: url, encoding: .utf8)
        context.evaluateScript(script)
        guard context.exception == nil,
              let formatter = context.objectForKeyedSubscript("sqlFormatter"),
              !formatter.isUndefined
        else {
            context.exception = nil
            throw ContentError.invalid("内置 SQL 格式化引擎加载失败。")
        }
        self.context = context
        self.sqlFormatter = formatter
        return formatter
    }
}

public enum ContentLayout {
    public enum Language: Sendable { case json, postgresql }

    public struct ToggleResult: Equatable, Sendable {
        public let text: String
        public let cursorUTF16Offset: Int
    }

    private static let clauseKeywordsBeforeOpenParen: Set<String> = [
        "select", "from", "where", "and", "or", "not", "in", "exists", "values", "on", "using", "as",
        "having", "case", "when", "then", "else", "over", "with", "returning", "into", "set", "by",
        "union", "intersect", "except", "distinct", "lateral", "only", "check", "references",
        "unique", "primary", "foreign", "key", "between", "filter", "within",
    ]
    private static let sqlStarters: Set<String> = [
        "select", "insert", "update", "delete", "with", "create", "alter", "drop",
        "begin", "explain", "truncate", "merge", "grant", "revoke",
    ]
    private static let ddlObjectKeywords: Set<String> = [
        "table", "temp", "temporary", "unlogged", "view", "materialized", "index", "unique",
        "schema", "database", "extension", "function", "procedure", "trigger", "type", "domain",
        "sequence", "policy", "role", "user", "or", "if", "only",
    ]

    public static func toggle(_ source: String, language: Language) async throws -> String {

        try await self.toggleLayout(source, language: language, cursorUTF16Offset: 0).text
    }

    /// Formats canonical layout first; compacts only when already canonical, preserving cursor by token index.
    public static func toggleLayout(_ source: String, language: Language, cursorUTF16Offset: Int) async throws -> ToggleResult {

        switch language {
            case .json:
                let oldEntries = try JSONLayout.tokenEntries(source)
                let pretty = JSONLayout.pretty(from: oldEntries.map(\.text))
                let formatted = source == pretty ? oldEntries.map(\.text).joined() : pretty
                guard formatted != source else {
                    return ToggleResult(text: source, cursorUTF16Offset: min(max(0, cursorUTF16Offset), source.utf16.count))
                }
                let newEntries = try JSONLayout.tokenEntries(formatted)
                let mappedCursor = self.mapCursor(cursorUTF16Offset, from: oldEntries.map(\.range), to: newEntries.map(\.range), totalLength: formatted.utf16.count)
                return ToggleResult(text: formatted, cursorUTF16Offset: mappedCursor)

            case .postgresql:
                let sourceTokens = try SQLLexer.tokens(in: source)
                guard !sourceTokens.isEmpty else {
                    return ToggleResult(text: source, cursorUTF16Offset: min(max(0, cursorUTF16Offset), source.utf16.count))
                }
                let (pretty, prettyTokens) = try await self.prettySQLWithTokens(source, sourceTokens: sourceTokens)
                let output: String
                let outputTokens: [SQLToken]
                if source != pretty {
                    output = pretty
                    outputTokens = prettyTokens
                } else {
                    output = try self.compactSQL(source, tokens: sourceTokens)
                    outputTokens = try SQLLexer.tokens(in: output)
                    guard SQLLexer.hasSameTokens(source, sourceTokens, output, outputTokens) else {
                        throw ContentError.invalid("排版结果改变了 SQL 内容，已取消操作。")
                    }
                }
                let mappedCursor = self.mapCursor(cursorUTF16Offset, from: sourceTokens.map(\.range), to: outputTokens.map(\.range), totalLength: output.utf16.count)
                return ToggleResult(text: output, cursorUTF16Offset: mappedCursor)
        }
    }

    public static func prettySQL(_ source: String, sourceTokens: [SQLToken]? = nil) async throws -> String {

        try await self.prettySQLWithTokens(source, sourceTokens: sourceTokens).text
    }

    private static func prettySQLWithTokens(_ source: String, sourceTokens: [SQLToken]? = nil) async throws -> (text: String, tokens: [SQLToken]) {

        let tokens = try sourceTokens ?? SQLLexer.tokens(in: source)
        let output = try await SQLFormatterEngine.shared.format(source)
        let formatted = try self.indentSQLJoinConditions(output.trimmingCharacters(in: .whitespacesAndNewlines))
        let formattedTokens = try SQLLexer.tokens(in: formatted)
        guard SQLLexer.hasSameTokens(source, tokens, formatted, formattedTokens) else {
            throw ContentError.invalid("排版结果改变了 SQL 内容，已取消操作。")
        }
        return (formatted, formattedTokens)
    }

    /// O(1)-bounded prefix sniffer inspecting at most the leading 4 KB.
    public static func sniffLanguage(prefixOf source: String, maxUTF16Units: Int = 4096) -> Language? {

        let nsString = source as NSString
        let totalLength = nsString.length
        guard totalLength > 0 else { return nil }
        let isTruncated = totalLength > maxUTF16Units
        let sliceRange = nsString.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: min(totalLength, maxUTF16Units)))
        let prefix = nsString.substring(with: sliceRange)

        if JSONLayout.looksLikeJSON(prefix: prefix, isTruncated: isTruncated) {
            return .json
        }
        if self.looksLikeSQL(prefix: prefix) {
            return .postgresql
        }
        return nil
    }

    /// Fast O(1)-bounded check used to gate double-click INSERT lookups on plain text files.
    public static func mightContainSQLInsert(inPrefixOf source: String, maxUTF16Units: Int = 8192) -> Bool {

        let nsString = source as NSString
        guard nsString.length > 0 else { return false }
        let prefixRange = NSRange(location: 0, length: min(nsString.length, maxUTF16Units))
        return nsString.range(of: "insert", options: [.caseInsensitive], range: prefixRange).location != NSNotFound
    }

    /// Maps a UTF-16 cursor offset from the old token list to the corresponding token in the new layout.
    static func mapCursor(_ offset: Int, from oldRanges: [NSRange], to newRanges: [NSRange], totalLength: Int) -> Int {

        let clamped = max(0, offset)
        guard !oldRanges.isEmpty, oldRanges.count == newRanges.count else {
            return min(clamped, totalLength)
        }
        if clamped <= oldRanges[0].location {
            return min(clamped, newRanges[0].location)
        }
        for index in oldRanges.indices {
            let old = oldRanges[index]
            let new = newRanges[index]
            if clamped >= old.location && clamped <= NSMaxRange(old) {
                let intra = clamped - old.location
                return min(totalLength, new.location + min(intra, new.length))
            }
            if index + 1 < oldRanges.count && clamped < oldRanges[index + 1].location {
                return newRanges[index + 1].location
            }
        }
        return totalLength
    }

    private static func looksLikeSQL(prefix: String) -> Bool {

        let tokens = SQLLexer.prefixTokens(in: prefix).filter { $0.kind != .comment && $0.kind != .lineComment }
        guard let first = tokens.first, first.kind == .word else { return false }
        let starter = first.text.lowercased()
        guard self.sqlStarters.contains(starter) else { return false }
        let rest = Array(tokens.dropFirst())
        switch starter {
            case "insert":
                return rest.first?.isWord("into") == true
            case "delete":
                return rest.first?.isWord("from") == true || (rest.first?.isWord("only") == true && rest.dropFirst().first?.isWord("from") == true)
            case "update":
                return rest.contains(where: { $0.isWord("set") })
            case "merge":
                return rest.first?.isWord("into") == true
            case "create", "alter", "drop", "truncate":
                return rest.first.map { $0.kind == .word && self.ddlObjectKeywords.contains($0.text.lowercased()) } == true
            case "explain":
                let explainKeywords: Set<String> = ["analyze", "analyse", "verbose", "costs", "buffers", "format", "select", "insert", "update", "delete", "with"]
                return rest.first.map { $0.text == "(" || ($0.kind == .word && explainKeywords.contains($0.text.lowercased())) } == true
            case "begin":
                return rest.isEmpty || rest.first?.text == ";" || rest.first?.isWord("transaction") == true || rest.first?.isWord("work") == true
            case "grant", "revoke":
                return rest.contains(where: { $0.isWord("on") }) && rest.contains(where: { $0.isWord("to") || $0.isWord("from") })
            case "with":
                for idx in rest.indices where rest[idx].isWord("as") {
                    if idx + 1 < rest.count, rest[idx + 1].text == "(" { return true }
                }
                return false
            case "select":
                if rest.contains(where: { $0.isWord("from") || $0.isWord("into") }) {
                    // Reject English prose such as "Select the best item from the list".
                    var bareWordRun = 0
                    var maxBareWordRun = 0
                    for token in rest {
                        if token.isWord("from") || token.isWord("into") { break }
                        if token.kind == .word && !token.isWord("as") && !token.isWord("distinct") && !token.isWord("all") {
                            bareWordRun += 1
                            maxBareWordRun = max(maxBareWordRun, bareWordRun)
                        } else {
                            bareWordRun = 0
                        }
                    }
                    return maxBareWordRun <= 2
                }
                guard let next = rest.first else { return false }
                let hasTerminatorOrParen = rest.contains(where: { $0.text == ";" || $0.text == "::" })
                if next.text == "*" || next.kind == .number || next.kind == .string || next.text == "(" { return true }
                if hasTerminatorOrParen && (next.kind == .word || next.text.hasPrefix("$")) { return true }
                return false
            default:
                return false
        }
    }

    /// The bundled formatter puts ON inline and AND alongside JOIN. Change only token gaps so
    /// each ON condition sits below its JOIN, including conditions containing nested queries.
    private static func indentSQLJoinConditions(_ source: String) throws -> String {

        struct Scope {
            var joinIndent: String?
            var hasCondition = false
        }
        let tokens = try SQLLexer.tokens(in: source)
        let string = source as NSString
        let joinModifiers: Set<String> = ["left", "right", "full", "inner", "outer", "cross", "natural"]
        let clauses: Set<String> = ["where", "having", "limit", "offset", "fetch", "window", "union", "except", "intersect", "returning", "for"]
        var scopes = [Scope()]
        var output = ""
        var end = 0
        for (index, token) in tokens.enumerated() {
            var gap = string.substring(with: NSRange(location: end, length: token.range.location - end))
            if token.kind == .symbol, [")", "]"].contains(token.text), scopes.count > 1 { scopes.removeLast() }
            let depth = scopes.count - 1
            let word = token.kind == .word ? token.text.lowercased() : ""
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil

            if gap.contains(where: \.isNewline), word == "join" || joinModifiers.contains(word) {
                var cursor = index
                while cursor < tokens.count, tokens[cursor].kind == .word,
                      joinModifiers.contains(tokens[cursor].text.lowercased()) { cursor += 1 }
                if cursor < tokens.count, tokens[cursor].isWord("join") {
                    scopes[depth] = Scope(joinIndent: String(gap.reversed().prefix(while: { $0 == " " || $0 == "\t" }).reversed()))
                }
            }
            let isClause = clauses.contains(word)
                || (["group", "order"].contains(word) && next?.isWord("by") == true)
                || (word == "on" && next?.isWord("conflict") == true)
            if (isClause && (index == 0 || tokens[index - 1].text != ".")) || [",", ";"].contains(token.text) {
                scopes[depth] = Scope()
            }

            if word == "on", let indent = scopes[depth].joinIndent {
                scopes[depth].joinIndent = nil
                scopes[depth].hasCondition = true
                gap = "\n" + indent
            }
            if gap.contains(where: \.isNewline) {
                gap += String(repeating: "    ", count: scopes.filter(\.hasCondition).count)
            }
            output += gap + token.text
            end = NSMaxRange(token.range)
            if token.kind == .symbol, ["(", "["].contains(token.text) { scopes.append(Scope()) }
        }
        return output + string.substring(from: end)
    }

    private static func compactSQL(_ source: String, tokens: [SQLToken]) throws -> String {

        var output = ""
        var stack: [String] = []
        for index in tokens.indices {
            let token = tokens[index]
            let previous = index > 0 ? tokens[index - 1] : nil
            let twoBefore = index > 1 ? tokens[index - 2] : nil
            if !output.isEmpty && !output.hasSuffix("\n"), let previous {
                if previous.kind == .lineComment {
                    output += "\n"
                } else if self.needsSpace(between: previous, and: token, twoBefore: twoBefore) {
                    output += " "
                }
            }
            output += token.text
            if token.kind == .symbol {
                if ["(", "["].contains(token.text) { stack.append(token.text) }
                if [")", "]"].contains(token.text) {
                    guard stack.last == (token.text == ")" ? "(" : "[") else { throw ContentError.invalid("SQL 括号不匹配。") }
                    stack.removeLast()
                }
                if token.text == ";" && stack.isEmpty { output += "\n" }
            }
        }
        guard stack.isEmpty else { throw ContentError.invalid("SQL 括号没有闭合。") }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func needsSpace(between previous: SQLToken, and current: SQLToken, twoBefore: SQLToken?) -> Bool {

        if [")", "]", ",", ";", ".", "::"].contains(current.text) { return false }
        if ["(", "[", ".", "::"].contains(previous.text) { return false }

        if current.text == "(" {
            if previous.kind == .identifier { return false }
            if previous.kind == .word {
                if self.clauseKeywordsBeforeOpenParen.contains(previous.text.lowercased()) { return true }
                // Keep space in `INSERT INTO table (col1, col2)`.
                if twoBefore?.isWord("into") == true { return true }
                return false
            }
            return true
        }
        if current.text == "[" {
            if [.word, .identifier].contains(previous.kind) || [")", "]"].contains(previous.text) {
                return false
            }
        }
        return true
    }
}
