// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct SQLInsert: Sendable {
    public struct Item: Equatable, Sendable {
        public let text: String
        public let range: NSRange
    }

    public struct Match: Equatable, Sendable {
        public enum Target: Equatable, Sendable {
            case column(index: Int, name: String)
            case value(rowIndex: Int, index: Int, text: String)
        }

        public struct RowAlignment: Equatable, Sendable {
            public let rowIndex: Int
            public let range: NSRange?
            public let text: String?
            public let columnCount: Int
            public let valueCount: Int
            public let missingColumnNames: [String]
        }

        public let target: Target
        public let highlightRanges: [NSRange]
        public let rows: [RowAlignment]
        public let columns: [String]
    }

    public let range: NSRange
    public let columns: [Item]
    public let rows: [[Item]]

    /// Maps columns to VALUES rows (and vice versa), aligning up to min(columns, values) when mismatched.
    public func match(at position: Int) -> Match? {

        let columnNames = self.columns.map(\.text)
        if let columnIndex = self.columns.firstIndex(where: { NSLocationInRange(position, $0.range) }) {
            var highlightRanges: [NSRange] = []
            var alignedRows: [Match.RowAlignment] = []
            for (rowIndex, row) in self.rows.enumerated() {
                let alignedCount = min(self.columns.count, row.count)
                let missingColumns = row.count < self.columns.count ? Array(columnNames[row.count...]) : []
                if columnIndex < alignedCount {
                    let item = row[columnIndex]
                    highlightRanges.append(item.range)
                    alignedRows.append(Match.RowAlignment(
                        rowIndex: rowIndex,
                        range: item.range,
                        text: item.text,
                        columnCount: self.columns.count,
                        valueCount: row.count,
                        missingColumnNames: missingColumns
                    ))
                } else {
                    alignedRows.append(Match.RowAlignment(
                        rowIndex: rowIndex,
                        range: nil,
                        text: nil,
                        columnCount: self.columns.count,
                        valueCount: row.count,
                        missingColumnNames: missingColumns
                    ))
                }
            }
            return Match(
                target: .column(index: columnIndex, name: self.columns[columnIndex].text),
                highlightRanges: highlightRanges,
                rows: alignedRows,
                columns: columnNames
            )
        }

        for (rowIndex, row) in self.rows.enumerated() {
            guard let valueIndex = row.firstIndex(where: { NSLocationInRange(position, $0.range) }) else { continue }
            let alignedCount = min(self.columns.count, row.count)
            let missingColumns = row.count < self.columns.count ? Array(columnNames[row.count...]) : []
            if valueIndex < alignedCount {
                let col = self.columns[valueIndex]
                return Match(
                    target: .value(rowIndex: rowIndex, index: valueIndex, text: row[valueIndex].text),
                    highlightRanges: [col.range],
                    rows: [Match.RowAlignment(
                        rowIndex: rowIndex,
                        range: col.range,
                        text: col.text,
                        columnCount: self.columns.count,
                        valueCount: row.count,
                        missingColumnNames: missingColumns
                    )],
                    columns: columnNames
                )
            } else {
                return Match(
                    target: .value(rowIndex: rowIndex, index: valueIndex, text: row[valueIndex].text),
                    highlightRanges: [],
                    rows: [Match.RowAlignment(
                        rowIndex: rowIndex,
                        range: nil,
                        text: nil,
                        columnCount: self.columns.count,
                        valueCount: row.count,
                        missingColumnNames: missingColumns
                    )],
                    columns: columnNames
                )
            }
        }
        return nil
    }

    /// A column maps to each VALUES row; a value maps to its column. All offsets are UTF-16.
    public func counterparts(at position: Int) -> [NSRange] {

        self.match(at: position)?.highlightRanges ?? []
    }
}

public enum SQLInsertParser {
    /// Supports explicit INSERT column lists and VALUES, including multi-row expressions.
    /// INSERT SELECT and omitted column lists deliberately have no guessed mapping.
    public static func inserts(in source: String) throws -> [SQLInsert] {

        let tokens = try SQLLexer.tokens(in: source).filter { $0.kind != .comment && $0.kind != .lineComment }
        let string = source as NSString
        var result: [SQLInsert] = []
        var start = 0
        var depth = 0
        for index in 0...tokens.count {
            if index < tokens.count, tokens[index].kind == .symbol {
                if ["(", "["].contains(tokens[index].text) { depth += 1 }
                if [")", "]"].contains(tokens[index].text) { depth -= 1 }
            }
            guard index == tokens.count || (tokens[index].text == ";" && depth == 0) else { continue }
            let statement = Array(tokens[start..<index])
            start = index + 1
            guard statement.first?.isWord("insert") == true,
                  let into = statement.firstIndex(where: { $0.isWord("into") }),
                  let open = statement.indices.dropFirst(into + 1).first(where: { statement[$0].text == "(" }),
                  let fields = self.list(statement, opening: open),
                  fields.end + 1 < statement.count
            else { continue }
            var cursor = fields.end + 1
            if statement[cursor].isWord("overriding") {
                cursor += 3  // OVERRIDING { SYSTEM | USER } VALUE
            }
            guard cursor < statement.count, statement[cursor].isWord("values") else { continue }
            cursor += 1
            var rows: [[SQLInsert.Item]] = []
            while cursor < statement.count, statement[cursor].text == "(", let row = self.list(statement, opening: cursor) {
                rows.append(self.items(row.items, source: string))
                cursor = row.end + 1
                if cursor < statement.count, statement[cursor].text == "," { cursor += 1 }
                else { break }
            }
            guard !rows.isEmpty, let first = statement.first, let last = statement.last else { continue }
            result.append(SQLInsert(range: NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location),
                                    columns: self.items(fields.items, source: string), rows: rows))
        }
        return result
    }

    private static func items(_ groups: [[SQLToken]], source: NSString) -> [SQLInsert.Item] {

        groups.map {
            let range = NSRange(location: $0.first!.range.location, length: NSMaxRange($0.last!.range) - $0.first!.range.location)
            return SQLInsert.Item(text: source.substring(with: range), range: range)
        }
    }

    private static func list(_ tokens: [SQLToken], opening: Int) -> (items: [[SQLToken]], end: Int)? {

        var stack = ["("]
        var groups: [[SQLToken]] = []
        var start = opening + 1
        for index in (opening + 1)..<tokens.count {
            let token = tokens[index]
            if token.kind == .symbol {
                if ["(", "["].contains(token.text) { stack.append(token.text) }
                if [")", "]"].contains(token.text) {
                    guard stack.last == (token.text == ")" ? "(" : "[") else { return nil }
                    stack.removeLast()
                    if stack.isEmpty {
                        guard index > start else { return nil }
                        groups.append(Array(tokens[start..<index]))
                        return (groups, index)
                    }
                }
                if token.text == ",", stack.count == 1 {
                    guard index > start else { return nil }
                    groups.append(Array(tokens[start..<index]))
                    start = index + 1
                }
            }
        }
        return nil
    }
}
