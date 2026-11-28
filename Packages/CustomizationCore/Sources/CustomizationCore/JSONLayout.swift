// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct JSONToken: Equatable, Sendable {
    public let text: String
    public let range: NSRange

    public init(text: String, range: NSRange) {
        self.text = text
        self.range = range
    }
}

public enum JSONLayout {
    private static let numberRegex = try! NSRegularExpression(pattern: #"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?"#)
    private static let literalBytes: [(String, [UInt16])] = [
        ("true", [116, 114, 117, 101]),
        ("false", [102, 97, 108, 115, 101]),
        ("null", [110, 117, 108, 108]),
    ]

    /// Lex and validate without decoding numbers, escapes, or duplicate object keys.
    public static func tokens(_ source: String) throws -> [String] {

        try self.tokenEntries(source).map(\.text)
    }

    /// Lex and validate while preserving each token's UTF-16 range.
    public static func tokenEntries(_ source: String) throws -> [JSONToken] {

        let text = source as NSString
        let units = Array(source.utf16)
        var position = 0
        var entries: [JSONToken] = []
        while position < units.count {
            if [9, 10, 13, 32].contains(units[position]) { position += 1; continue }
            let start = position
            let unit = units[position]
            if unit == 34 {
                position += 1
                var closed = false
                while position < units.count {
                    let value = units[position]
                    guard value >= 32 else { throw ContentError.invalid("JSON 字符串中含有未转义的控制字符。") }
                    position += 1
                    if value == 34 { closed = true; break }
                    if value == 92 {
                        guard position < units.count else { break }
                        let escaped = units[position]; position += 1
                        if escaped == 117 {
                            guard position + 4 <= units.count,
                                  units[position..<(position + 4)].allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
                            else { throw ContentError.invalid("JSON Unicode 转义必须有四位十六进制数字。") }
                            position += 4
                        } else if ![34, 92, 47, 98, 102, 110, 114, 116].contains(escaped) {
                            throw ContentError.invalid("JSON 转义字符无效。")
                        }
                    }
                }
                guard closed else { throw ContentError.invalid("JSON 字符串没有闭合。") }
            } else if [123, 125, 91, 93, 44, 58].contains(unit) {
                position += 1
            } else if unit == 45 || (48...57).contains(unit) {
                guard let match = self.numberRegex.firstMatch(in: source, options: .anchored, range: NSRange(location: position, length: units.count - position)) else {
                    throw ContentError.invalid("JSON 数字无效。")
                }
                position = NSMaxRange(match.range)
            } else {
                guard let match = self.matchLiteral(units, at: position) else {
                    throw ContentError.invalid("JSON 中出现了无效内容。")
                }
                position += match.1.count
            }
            let range = NSRange(location: start, length: position - start)
            entries.append(JSONToken(text: text.substring(with: range), range: range))
        }
        var cursor = 0
        func take(_ token: String) -> Bool {
            guard cursor < entries.count, entries[cursor].text == token else { return false }
            cursor += 1
            return true
        }
        func value(depth: Int) throws {
            guard depth < 512, cursor < entries.count else { throw ContentError.invalid("JSON 不完整，或嵌套层级过深。") }
            if take("{") {
                if take("}") { return }
                repeat {
                    guard cursor < entries.count, entries[cursor].text.hasPrefix("\"") else {
                        throw ContentError.invalid("JSON 对象的字段名必须使用双引号。")
                    }
                    cursor += 1
                    guard take(":") else { throw ContentError.invalid("JSON 字段名后缺少冒号。") }
                    try value(depth: depth + 1)
                    if take("}") { return }
                } while take(",")
                throw ContentError.invalid("JSON 对象缺少逗号或右花括号。")
            } else if take("[") {
                if take("]") { return }
                repeat {
                    try value(depth: depth + 1)
                    if take("]") { return }
                } while take(",")
                throw ContentError.invalid("JSON 数组缺少逗号或右方括号。")
            } else {
                let token = entries[cursor].text
                guard token.hasPrefix("\"") || token.first?.isNumber == true || token.hasPrefix("-") || ["true", "false", "null"].contains(token) else {
                    throw ContentError.invalid("JSON 值无效。")
                }
                cursor += 1
            }
        }
        try value(depth: 0)
        guard cursor == entries.count else { throw ContentError.invalid("JSON 根节点后还有多余内容。") }
        return entries
    }

    /// Formats canonical 2-space JSON; minifies only when the input is already canonical pretty JSON.
    public static func toggle(_ source: String) throws -> String {

        let tokens = try self.tokens(source)
        let pretty = self.pretty(from: tokens)
        return source == pretty ? tokens.joined() : pretty
    }

    public static func pretty(from tokens: [String]) -> String {

        var result = ""
        var depth = 0
        for (index, token) in tokens.enumerated() {
            let previous = index > 0 ? tokens[index - 1] : ""
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            switch token {
                case "{", "[":
                    result += token
                    if !["}", "]"].contains(next) {
                        depth += 1
                        result += "\n" + String(repeating: "  ", count: depth)
                    }
                case "}", "]":
                    if !["{", "["].contains(previous) {
                        depth -= 1
                        result += "\n" + String(repeating: "  ", count: depth)
                    }
                    result += token
                case ",":
                    result += ",\n" + String(repeating: "  ", count: depth)
                case ":":
                    result += ": "
                default:
                    result += token
            }
        }
        return result
    }

    /// Fast O(1)-bounded check on a prefix slice (<= ~4 KB) for object/array JSON syntax sniffing.
    public static func looksLikeJSON(prefix: String, isTruncated: Bool = false) -> Bool {

        let units = Array(prefix.utf16)
        var position = 0
        if units.first == 0xFEFF { position += 1 }
        while position < units.count, [9, 10, 13, 32].contains(units[position]) { position += 1 }
        guard position < units.count else { return false }
        let opening = units[position]
        guard opening == 123 || opening == 91 else { return false }  // `{` or `[`

        // If the entire input fits inside the prefix, validate full JSON root object/array structure.
        if !isTruncated {
            return (try? self.tokens(position == 0 ? prefix : String(decoding: units[position...], as: UTF16.self))) != nil
        }

        // For truncated large pastes, inspect the prefix tokens structurally.
        enum Container { case objectKey, objectColon, objectValue, objectComma, arrayValue, arrayComma }
        var stack: [Container] = []
        var sawStructure = false
        var pos = position
        while pos < units.count {
            if [9, 10, 13, 32].contains(units[pos]) { pos += 1; continue }
            let unit = units[pos]
            if let top = stack.last {
                switch top {
                    case .objectKey:
                        if unit == 125 { _ = stack.popLast(); sawStructure = true; pos += 1; continue }  // `}`
                        guard unit == 34 else { return false }
                        guard let next = self.scanPrefixString(units, from: pos) else { return sawStructure || pos > position }
                        pos = next
                        stack[stack.count - 1] = .objectColon
                        continue
                    case .objectColon:
                        guard unit == 58 else { return false }  // `:`
                        sawStructure = true
                        stack[stack.count - 1] = .objectValue
                        pos += 1
                        continue
                    case .objectComma, .arrayComma:
                        if (top == .objectComma && unit == 125) || (top == .arrayComma && unit == 93) {
                            _ = stack.popLast(); sawStructure = true; pos += 1; continue
                        }
                        guard unit == 44 else { return false }  // `,`
                        stack[stack.count - 1] = (top == .objectComma) ? .objectKey : .arrayValue
                        pos += 1
                        continue
                    case .objectValue, .arrayValue:
                        if top == .arrayValue && unit == 93 { _ = stack.popLast(); sawStructure = true; pos += 1; continue }
                }
            }
            if unit == 123 {  // `{`
                if let top = stack.last { stack[stack.count - 1] = (top == .objectValue) ? .objectComma : .arrayComma }
                stack.append(.objectKey)
                pos += 1
            } else if unit == 91 {  // `[`
                if let top = stack.last { stack[stack.count - 1] = (top == .objectValue) ? .objectComma : .arrayComma }
                stack.append(.arrayValue)
                pos += 1
            } else if unit == 34 {  // `"`
                guard let next = self.scanPrefixString(units, from: pos) else { return sawStructure }
                if let top = stack.last { stack[stack.count - 1] = (top == .objectValue) ? .objectComma : .arrayComma }
                sawStructure = true
                pos = next
            } else if unit == 45 || (48...57).contains(unit) {
                guard let match = self.numberRegex.firstMatch(in: prefix, options: .anchored, range: NSRange(location: pos, length: units.count - pos)) else {
                    return false
                }
                if let top = stack.last { stack[stack.count - 1] = (top == .objectValue) ? .objectComma : .arrayComma }
                sawStructure = true
                pos = NSMaxRange(match.range)
            } else if let match = self.matchLiteral(units, at: pos) {
                if let top = stack.last { stack[stack.count - 1] = (top == .objectValue) ? .objectComma : .arrayComma }
                sawStructure = true
                pos += match.1.count
            } else {
                // Allow a literal/number truncated right at the end of the 4 KB buffer.
                return sawStructure && pos + 6 >= units.count
            }
        }
        return sawStructure
    }

    private static func matchLiteral(_ units: [UInt16], at position: Int) -> (String, [UInt16])? {

        for entry in self.literalBytes {
            let pattern = entry.1
            guard position + pattern.count <= units.count else { continue }
            var matched = true
            for index in 0..<pattern.count where units[position + index] != pattern[index] {
                matched = false
                break
            }
            if matched { return entry }
        }
        return nil
    }

    private static func scanPrefixString(_ units: [UInt16], from start: Int) -> Int? {

        var pos = start + 1
        while pos < units.count {
            let value = units[pos]
            guard value >= 32 else { return nil }
            pos += 1
            if value == 34 { return pos }
            if value == 92 {
                guard pos < units.count else { return nil }
                let escaped = units[pos]; pos += 1
                if escaped == 117 {
                    guard pos + 4 <= units.count else { return nil }
                    pos += 4
                }
            }
        }
        return nil
    }
}
