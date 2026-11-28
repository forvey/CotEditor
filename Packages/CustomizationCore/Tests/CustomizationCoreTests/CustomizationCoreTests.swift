// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import CustomizationCore

@Test func jsonPreservesExactValuesAndFormatsMessyMultilineFirst() async throws {

    let source = #"{"id":123456789012345678901234567890,"x":1.2300e+99,"id":"\u0041","emoji":"🙂"}"#
    let formatted = try await ContentLayout.toggle(source, language: .json)
    #expect(formatted.contains("\n"))
    #expect(try await ContentLayout.toggle(formatted, language: .json) == source)

    // Messy multiline JSON must format cleanly first before compacting on the next toggle.
    let messy = "{\n\"a\":1,\n\"b\": [true,false,null]}"
    let prettified = try await ContentLayout.toggle(messy, language: .json)
    #expect(prettified == "{\n  \"a\": 1,\n  \"b\": [\n    true,\n    false,\n    null\n  ]\n}")
    #expect(try await ContentLayout.toggle(prettified, language: .json) == #"{"a":1,"b":[true,false,null]}"#)
    await #expect(throws: (any Error).self) { try await ContentLayout.toggle("{\"a\":}", language: .json) }
}

@Test func largeJSONLexingStaysLinearWithoutSubstringBlowup() throws {

    let item = #"{"ok":true,"fail":false,"missing":null,"n":1}"#
    let big = "[" + Array(repeating: item, count: 2500).joined(separator: ",") + "]"
    let tokens = try JSONLayout.tokens(big)
    #expect(tokens.count == 2500 * 18 - 1 + 2)
}

@Test func postgresRoundTripAndCompactSpacing() async throws {

    let source = "insert into demo (id, payload) values (1, jsonb_build_object('a', ARRAY[1,2]));\nselect round(1.23, 1), MixedCase::text, M.id from demo M where id >= 1;"
    let formatted = try await ContentLayout.toggle(source, language: .postgresql)
    #expect(formatted.contains("MixedCase"))
    #expect(!formatted.contains("SELECT"))
    let compact = try await ContentLayout.toggle(formatted, language: .postgresql)
    #expect(compact.components(separatedBy: "\n").count == 2)
    #expect(compact.contains("M.id"))
    #expect(!compact.contains("M . id"))
    #expect(compact.contains("MixedCase::text"))
    #expect(!compact.contains("MixedCase :: text"))
    #expect(compact.contains("round(1.23, 1)"))
    #expect(!compact.contains("round ("))
    #expect(compact.contains("jsonb_build_object('a', ARRAY[1, 2])"))
    #expect(try SQLLexer.hasSameTokens(source, compact))
}

@Test func stringsAndCommentsAreNeverRewritten() async throws {

    let source = "SELECT\n E'a\\'b', $$hello;\nworld$$, 'x--y' /* outer /* nested */ end */;\n-- next\nSELECT\n 2;"
    let pretty = try await ContentLayout.toggle(source, language: .postgresql)
    #expect(pretty.contains("SELECT\n"))
    let compact = try await ContentLayout.toggle(pretty, language: .postgresql)
    #expect(compact.contains("-- next\nSELECT"))
    #expect(try SQLLexer.hasSameTokens(source, compact))
    await #expect(throws: (any Error).self) { try await ContentLayout.toggle("SELECT\n 'a'\n'b';", language: .postgresql) }
    #expect(throws: (any Error).self) { try SQLLexer.tokens(in: "SELECT $q$unfinished") }
}

@Test func sqlTemplateParametersSurviveLayoutRoundTrip() async throws {

    let source = "SELECT M.id, CAST(NULL AS VARCHAR) AS status, CASE WHEN M.kind = 'A' THEN R.user_id ELSE M.user_id END AS user_id, ${SystemFields} FROM demo M LEFT JOIN detail R ON R.id = M.detail_id AND R.is_deleted = FALSE WHERE M.id = $1 AND M.kind IN ('A', 'B') AND COALESCE(R.id, M.id) IS NOT NULL AND M.id = ${record_id};"
    let formatted = try await ContentLayout.toggle(source, language: .postgresql)
    #expect(formatted.contains("\n"))
    #expect(formatted.contains("${SystemFields}"))
    #expect(formatted.contains("${record_id}"))
    #expect(formatted.contains("$1"))
    let compact = try await ContentLayout.toggle(formatted, language: .postgresql)
    #expect(!compact.contains("\n"))
    #expect(compact.contains("${SystemFields}"))
    #expect(compact.contains("${record_id}"))
    #expect(compact.contains("M.id"))
    #expect(compact.contains("COALESCE(R.id, M.id)"))
    #expect(try SQLLexer.hasSameTokens(source, compact))
    #expect(try await ContentLayout.toggle(compact, language: .postgresql) == formatted)
}

@Test func sqlTemplateParametersRespectQuotedContent() async throws {

    let source = #"SELECT '${ text }', "${ column }", $$${ dollar }$$, $tag$${ tagged }$tag$, ${field_1} /* ${ comment } */ FROM demo; -- ${ line }"#
    let formatted = try await ContentLayout.toggle(source, language: .postgresql)
    let compact = try await ContentLayout.toggle(formatted, language: .postgresql)
    for literal in ["'${ text }'", #""${ column }""#, "$$${ dollar }$$", "$tag$${ tagged }$tag$", "/* ${ comment } */", "-- ${ line }"] {
        #expect(formatted.contains(literal))
        #expect(compact.contains(literal))
    }
    #expect(compact.contains("${field_1}"))
    #expect(try SQLLexer.hasSameTokens(source, compact))
    #expect(try !SQLLexer.hasSameTokens("SELECT ${field_1}", "SELECT $ { field_1 }"))
    for bad in ["SELECT ${unfinished", "SELECT\n ${}", "SELECT\n ${ outer ${inner} }"] {
        await #expect(throws: (any Error).self) { try await ContentLayout.toggle(bad, language: .postgresql) }
    }
}

@Test func sqlJoinConditionsAreGroupedUnderEachJoin() async throws {

    let source = "SELECT M.id FROM demo M LEFT JOIN detail R ON R.id = M.id AND R.active = TRUE INNER JOIN other C ON C.id = M.id OR C.fallback = TRUE WHERE M.id = ${record_id};"
    let formatted = try await ContentLayout.toggle(source, language: .postgresql)
    #expect(formatted == """
        SELECT
            M.id
        FROM
            demo M
            LEFT JOIN detail R
                ON R.id = M.id
                AND R.active = TRUE
            INNER JOIN other C
                ON C.id = M.id
                OR C.fallback = TRUE
        WHERE
            M.id = ${record_id};
        """)
    let compact = try await ContentLayout.toggle(formatted, language: .postgresql)
    #expect(try SQLLexer.hasSameTokens(source, compact))
    #expect(try await ContentLayout.toggle(compact, language: .postgresql) == formatted)
}

@Test func sqlJoinIndentationRespectsNestedQueriesAndLiterals() async throws {

    let source = "SELECT * FROM demo M LEFT JOIN (SELECT R.id FROM detail R LEFT JOIN other C ON C.id = R.id AND C.active = TRUE WHERE R.id > 0) X ON X.id = M.id AND EXISTS (SELECT 1 FROM flags F LEFT JOIN labels L ON L.id = F.id AND L.active = TRUE WHERE F.id = M.id) AND M.label = 'LEFT JOIN\nON keep this' /* ON unchanged */ WHERE M.id > 0;"
    let formatted = try await ContentLayout.prettySQL(source)
    #expect(formatted.contains("            LEFT JOIN other C\n                ON C.id = R.id\n                AND C.active = TRUE\n        WHERE"))
    #expect(formatted.contains("    ) X\n        ON X.id = M.id\n        AND EXISTS ("))
    #expect(formatted.contains("                LEFT JOIN labels L\n                    ON L.id = F.id\n                    AND L.active = TRUE\n            WHERE"))
    #expect(formatted.contains("'LEFT JOIN\nON keep this'"))
    #expect(formatted.contains("/* ON unchanged */\nWHERE"))
    #expect(try SQLLexer.hasSameTokens(source, formatted))
    #expect(try await ContentLayout.prettySQL(formatted) == formatted)
}

@Test func cursorIsPreservedByTokenAcrossLayoutToggle() async throws {

    let source = "SELECT M.id, M.name FROM demo M WHERE M.active = TRUE;"
    let whereOffset = (source as NSString).range(of: "WHERE").location + 2
    let pretty = try await ContentLayout.toggleLayout(source, language: .postgresql, cursorUTF16Offset: whereOffset)
    let prettyNS = pretty.text as NSString
    let mappedWhere = prettyNS.range(of: "WHERE").location
    #expect(pretty.cursorUTF16Offset == mappedWhere + 2)

    let back = try await ContentLayout.toggleLayout(pretty.text, language: .postgresql, cursorUTF16Offset: pretty.cursorUTF16Offset)
    let backWhere = (back.text as NSString).range(of: "WHERE").location
    #expect(back.cursorUTF16Offset == backWhere + 2)
}

@Test func prefixSnifferDetectsJSONAndSQLWithoutEnglishOrPythonFalsePositives() {

    #expect(ContentLayout.sniffLanguage(prefixOf: #"{"a": 1, "b": [true, false]}"#) == .json)
    let hugeJSON = #"{"items":["# + String(repeating: #"{"x":1},"#, count: 1000) + "]}"
    #expect(ContentLayout.sniffLanguage(prefixOf: hugeJSON) == .json)
    #expect(ContentLayout.sniffLanguage(prefixOf: "-- header\nSELECT id, name FROM users WHERE active = TRUE;") == .postgresql)
    #expect(ContentLayout.sniffLanguage(prefixOf: "WITH cte AS (SELECT 1) SELECT * FROM cte;") == .postgresql)
    #expect(ContentLayout.sniffLanguage(prefixOf: "INSERT INTO t (a) VALUES (1);") == .postgresql)

    // Must not misclassify Python or English prose.
    #expect(ContentLayout.sniffLanguage(prefixOf: "with open('file.txt') as f:\n    print(f.read())") == nil)
    #expect(ContentLayout.sniffLanguage(prefixOf: "Select the best option from the dropdown menu below.") == nil)
    #expect(ContentLayout.sniffLanguage(prefixOf: "Update your profile before continuing.") == nil)
    #expect(ContentLayout.sniffLanguage(prefixOf: "{foo: bar}") == nil)
    #expect(ContentLayout.sniffLanguage(prefixOf: "[ -f /tmp/a ]") == nil)
}

@Test func insertMatchingHandlesUTF16SingleCharAndMismatchedCounts() throws {

    let source = "-- 🙂\nINSERT INTO demo (\"姓名\", amount, payload) VALUES ('甲,乙', round(1.23, 1), ARRAY[1,2]), ('丙', 42, $$a;b$$); INSERT INTO demo (id) VALUES (3);"
    let inserts = try SQLInsertParser.inserts(in: source)
    #expect(inserts.count == 2)
    let first = try #require(inserts.first)
    #expect(first.rows.count == 2)
    #expect(first.rows[0][1].text == "round(1.23, 1)")
    #expect(first.counterparts(at: first.columns[0].range.location) == [first.rows[0][0].range, first.rows[1][0].range])
    #expect(first.counterparts(at: first.rows[1][2].range.location) == [first.columns[2].range])
    for row in first.rows { for value in row { #expect((source as NSString).substring(with: value.range) == value.text) } }

    // Mismatched counts align min(columns, values) and report missing/extra columns cleanly.
    let missingValues = try #require(try SQLInsertParser.inserts(in: "INSERT INTO t (a, b, c) VALUES (1, 2);").first)
    let matchA = try #require(missingValues.match(at: missingValues.columns[0].range.location))
    #expect(matchA.rows[0].text == "1")
    #expect(matchA.rows[0].missingColumnNames == ["c"])
    let matchC = try #require(missingValues.match(at: missingValues.columns[2].range.location))
    #expect(matchC.rows[0].text == nil)
    #expect(matchC.highlightRanges.isEmpty)

    let extraValues = try #require(try SQLInsertParser.inserts(in: "INSERT INTO t (a) VALUES (1, 2);").first)
    let matchExtra = try #require(extraValues.match(at: extraValues.rows[0][1].range.location))
    #expect(matchExtra.rows[0].text == nil)
    #expect(matchExtra.rows[0].columnCount == 1)
    #expect(matchExtra.rows[0].valueCount == 2)

    #expect(try SQLInsertParser.inserts(in: "INSERT INTO t (a) SELECT x FROM s;").isEmpty)
}

@Test func sessionRecoveryAndIncrementalDraftPermissions() throws {

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DraftStore(directory: directory)
    let dirtyDraft = Draft(text: "unsaved 🙂", title: "Untitled", selection: NSRange(location: 8, length: 2))
    let cleanURL = URL(fileURLWithPath: "/tmp/secret.env")
    let cleanFile = Draft(text: "SECRET_KEY=topsecret", title: "secret.env", fileURL: cleanURL, isEdited: false, selection: NSRange(location: 0, length: 0))
    let first = DraftSession(drafts: [dirtyDraft, cleanFile], selected: dirtyDraft.id)
    try store.save(first)

    // Unmodified on-disk files must never have their plaintext copied into Application Support.
    let draftFiles = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("drafts"), includingPropertiesForKeys: nil)
    #expect(draftFiles.count == 1)
    #expect(draftFiles.first?.lastPathComponent.hasPrefix(dirtyDraft.id.uuidString) == true)

    let loaded = try #require(try store.load())
    #expect(loaded.drafts.count == 2)
    #expect(loaded.drafts[0].text == "unsaved 🙂")
    #expect(loaded.drafts[1].text.isEmpty)

    var second = first
    second.drafts[0].text = "changed draft"
    try store.save(second)
    try Data("corrupt".utf8).write(to: directory.appendingPathComponent("manifest.json"))
    #expect(try store.load()?.drafts[0].text == "unsaved 🙂")

    try store.save(second)
    #expect(try store.load()?.drafts[0].text == "changed draft")
    let permissions = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("manifest.json").path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)

    var invalid = first
    invalid.drafts[0].selection = NSRange(location: Int.max, length: 2)
    #expect(throws: (any Error).self) { try store.save(invalid) }
    #expect(try store.load()?.drafts[0].text == "changed draft")
}

@Test func legacyV1SessionIsMigratedCleanly() throws {

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let draft = Draft(text: "legacy v1 draft", title: "Untitled")
    let legacy = DraftSession(drafts: [draft], selected: draft.id)
    try JSONEncoder().encode(legacy).write(to: directory.appendingPathComponent("session.json"))

    let store = DraftStore(directory: directory)
    let loaded = try store.load()
    #expect(loaded == legacy)
}

@Test func windowLayoutPreservesEachTabExactlyOnceAndReadsOldSessions() throws {

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DraftStore(directory: directory)
    let a = Draft(text: "left", title: "A")
    let b = Draft(text: "right", title: "B")
    let c = Draft(text: "notes", title: "C")
    var session = DraftSession(drafts: [a, b, c], selected: b.id)
    try store.save(session)
    #expect(try store.load()?.windowLayout == [.init(tabs: [a.id, b.id, c.id], selected: b.id)])

    let left = DraftSession.Window(tabs: [c.id, a.id], selected: c.id, frame: CGRect(x: 30, y: 40, width: 560, height: 500))
    let right = DraftSession.Window(tabs: [b.id], selected: b.id)
    session.windows = [left, right]
    try store.save(session)
    #expect(try store.load() == session)

    for invalid in [[left], [left, .init(tabs: [a.id], selected: a.id)], [left, .init(tabs: [b.id], selected: a.id)]] {
        var broken = session
        broken.windows = invalid
        #expect(throws: (any Error).self) { try store.save(broken) }
        #expect(try store.load() == session)
    }
}

@Test func favoritesArePersistentAndDeduplicated() throws {

    var favorites = FavoriteFiles()
    let file = FavoriteFile(url: URL(fileURLWithPath: "/tmp/example.sql"), bookmark: Data([1, 2]))
    favorites.add(file)
    favorites.add(FavoriteFile(url: file.url, bookmark: Data([3])))
    #expect(favorites.files.count == 1)
    #expect(favorites.files.first?.id == file.id)
    #expect(favorites.files.first?.bookmark == Data([3]))
    let restored = try JSONDecoder().decode(FavoriteFiles.self, from: JSONEncoder().encode(favorites))
    #expect(restored == favorites)
    favorites.remove(id: file.id)
    #expect(favorites.files.isEmpty)
}

@Test func unsafeSQLAndInvalidJSONAreRejected() async throws {

    #expect(try !SQLLexer.hasSameTokens("SELECT a @@@ b;", "SELECT a @ @ @ b;"))
    #expect(try SQLLexer.hasSameTokens("SELECT a+-b;", "SELECT a + - b;"))

    for source in ["SELECT\n ARRAY[1,2);", "SELECT\n 'unterminated;", "SELECT\n (1;"] {
        await #expect(throws: (any Error).self) { try await ContentLayout.toggle(source, language: .postgresql) }
    }
    for source in ["{\"a\":1,}", "[01]", "{\"a\":NaN}", "true false", "[1,]", #"{"a":"\z"}"#] {
        await #expect(throws: (any Error).self) { try await ContentLayout.toggle(source, language: .json) }
    }
}

@Test func failedSessionWritesLeavePreviousSessionIntact() throws {

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DraftStore(directory: directory)
    let draft = Draft(text: "draft", title: "Untitled")
    let session = DraftSession(drafts: [draft], selected: draft.id, windows: [.init(tabs: [draft.id], selected: draft.id)])
    try store.save(session)
    // A filesystem failure while creating the last-good backup must abort before replacing the primary.
    try FileManager.default.createDirectory(at: directory.appendingPathComponent("manifest.previous.json"), withIntermediateDirectories: true)
    var changed = session
    changed.drafts[0].text = "changed"
    #expect(throws: (any Error).self) { try store.save(changed) }
    #expect(try store.load() == session)
}
