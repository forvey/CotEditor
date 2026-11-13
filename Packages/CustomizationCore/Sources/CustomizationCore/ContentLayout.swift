// SPDX-License-Identifier: Apache-2.0
import Foundation
import JavaScriptCore

public enum ContentLayout {
    public enum Language: Sendable { case json, postgresql }

    public static func toggle(_ source: String, language: Language) throws -> String {

        switch language {
            case .json: return try JSONLayout.toggle(source)
            case .postgresql:
                let tokens = try SQLLexer.tokens(in: source)
                guard !tokens.isEmpty else { return source }
                var previous: SQLToken?
                var multiline = false
                let string = source as NSString
                for token in tokens {
                    if let previous, previous.text != ";", previous.kind != .lineComment {
                        let gap = NSRange(location: NSMaxRange(previous.range), length: token.range.location - NSMaxRange(previous.range))
                        if string.substring(with: gap).contains(where: \.isNewline) { multiline = true }
                    }
                    previous = token
                }
                let result = try multiline ? self.compactSQL(tokens) : self.prettySQL(source)
                guard try SQLLexer.hasSameTokens(source, result) else { throw ContentError.invalid("排版结果改变了 SQL 内容，已取消操作。") }
                return result
        }
    }

    public static func prettySQL(_ source: String) throws -> String {

        guard let url = Bundle.module.url(forResource: "sql-formatter", withExtension: "js"),
              let context = JSContext()
        else { throw ContentError.invalid("无法加载内置 SQL 格式化引擎。") }
        let script = try String(contentsOf: url, encoding: .utf8)
        context.evaluateScript(script)
        guard context.exception == nil else { throw ContentError.invalid("内置 SQL 格式化引擎加载失败。") }
        let options: [String: Any] = ["language": "postgresql", "tabWidth": 4, "useTabs": false,
            "keywordCase": "preserve", "dataTypeCase": "preserve", "functionCase": "preserve",
            "identifierCase": "preserve", "logicalOperatorNewline": "before", "expressionWidth": 70,
            "linesBetweenQueries": 2, "denseOperators": false, "newlineBeforeSemicolon": false,
            "paramTypes": ["custom": [["regex": SQLLexer.templateParameterPattern]]]]
        let result = context.objectForKeyedSubscript("sqlFormatter")?.invokeMethod("format", withArguments: [source, options])
        guard context.exception == nil, let output = result?.toString(), !output.isEmpty else {
            throw ContentError.invalid("SQL 无法解析，请检查语句、引号和括号。")
        }
        let formatted = try self.indentSQLJoinConditions(output.trimmingCharacters(in: .whitespacesAndNewlines))
        guard try SQLLexer.hasSameTokens(source, formatted) else { throw ContentError.invalid("排版结果改变了 SQL 内容，已取消操作。") }
        return formatted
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

            // JOIN phrases begin a line in sql-formatter's standard layout.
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

    private static func compactSQL(_ tokens: [SQLToken]) throws -> String {

        var output = "", previous: SQLToken?
        var stack: [String] = []
        for token in tokens {
            if !output.isEmpty && !output.hasSuffix("\n") {
                if previous?.kind == .lineComment { output += "\n" }
                else if ![")", "]", ",", ";"].contains(token.text) && !["(", "["].contains(previous?.text ?? "") { output += " " }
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
            previous = token
        }
        guard stack.isEmpty else { throw ContentError.invalid("SQL 括号没有闭合。") }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
