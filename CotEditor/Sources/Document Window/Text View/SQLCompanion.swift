// SPDX-License-Identifier: Apache-2.0
import AppKit
import CustomizationCore
import SwiftUI

/// A native, transient popover. No text replacement, global mouse hook or accessibility API.
@MainActor final class SQLCompanion: NSObject, NSPopoverDelegate {
    private weak var textView: EditorTextView?
    private var popover: NSPopover?
    private var ranges: [NSRange] = []
    private var query: Task<Void, Never>?

    init(textView: EditorTextView) {

        self.textView = textView
        super.init()
    }

    func clear() {

        self.query?.cancel()
        self.popover?.close()
        self.popover = nil
        self.ranges = []
        self.textView?.needsDisplay = true
    }

    func popoverDidClose(_ notification: Notification) {

        self.ranges = []
        self.textView?.needsDisplay = true
    }

    func doubleClick(at position: Int) {

        self.clear()
        guard let textView = self.textView, textView.supportsSQLInsertCompanion else { return }
        let source = NSString(string: textView.string) as String
        self.query = Task { [weak self] in
            let match = await Task.detached(priority: .userInitiated) { () -> SQLInsert.Match? in
                guard let insert = try? SQLInsertParser.inserts(in: source).first(where: { NSLocationInRange(position, $0.range) }) else {
                    return nil
                }
                return insert.match(at: position)
            }.value
            guard !Task.isCancelled, let self, let textView = self.textView, textView.string == source,
                  let match else { return }
            self.ranges = match.highlightRanges
            textView.needsDisplay = true
            let content = Self.formatPopoverContent(match: match)
            self.show(content, at: NSRange(location: min(position, source.utf16.count), length: 1))
        }
    }

    func show(_ message: String, at range: NSRange) {

        guard let textView = self.textView, let container = textView.textContainer, let layout = textView.layoutManager,
              let window = textView.window, window.isVisible else { return }
        self.popover?.close()
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let maximumWidth = min(500, max(100, textView.visibleRect.width - 32))
        let naturalWidth = message.components(separatedBy: "\n").map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let width = min(maximumWidth, max(64, ceil(naturalWidth) + 24))
        let textBounds = (message as NSString).boundingRect(
            with: NSSize(width: width - 24, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let height = min(260, max(40, ceil(textBounds.height) + 24))
        let controller = NSHostingController(rootView: ScrollView {
            Text(message)
                .font(.system(size: NSFont.systemFontSize, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }.frame(width: width, height: height))
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = false
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: width, height: height)
        self.popover = popover
        let safeRange = NSRange(location: min(range.location, textView.string.utf16.count), length: range.location < textView.string.utf16.count ? min(range.length, 1) : 0)
        let glyphs = layout.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
        var anchor = layout.boundingRect(forGlyphRange: glyphs, in: container)
        anchor.origin.x += textView.textContainerOrigin.x
        anchor.origin.y += textView.textContainerOrigin.y
        anchor.size.width = max(anchor.width, 2)
        anchor.size.height = max(anchor.height, textView.font?.pointSize ?? 14)
        let selections = textView.selectedRanges
        popover.show(relativeTo: anchor, of: textView, preferredEdge: .maxY)
        // Keep typing, selection and keyboard shortcuts in the editor.
        window.makeFirstResponder(textView)
        textView.selectedRanges = selections
    }

    func draw(in dirtyRect: NSRect) {

        guard let textView = self.textView, let container = textView.textContainer, let layout = textView.layoutManager else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
        for range in self.ranges where NSMaxRange(range) <= textView.string.utf16.count {
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                let rect = rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
                if rect.intersects(dirtyRect) { NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill() }
            }
        }
    }

    private static func formatPopoverContent(match: SQLInsert.Match) -> String {

        switch match.target {
            case .column(_, let columnName):
                let multiple = match.rows.count > 1
                var lines = match.rows.map { row in
                    let valueText = row.text ?? String(localized: "(missing value for “\(columnName)”)", table: "Fork")
                    let mismatchTag = if row.columnCount != row.valueCount {
                        "  " + String(localized: "[cols \(row.columnCount) / vals \(row.valueCount)]", table: "Fork")
                    } else {
                        ""
                    }
                    let prefix = multiple ? "\(row.rowIndex + 1). " : ""
                    return "\(prefix)\(valueText)\(mismatchTag)"
                }
                if !multiple, let row = match.rows.first, row.columnCount != row.valueCount {
                    lines.append(self.mismatchSummary(for: row))
                }
                return lines.joined(separator: "\n\n")

            case .value(_, let valueIndex, _):
                guard let row = match.rows.first else { return "" }
                if let columnName = row.text {
                    if row.columnCount == row.valueCount {
                        return columnName
                    }
                    return columnName + "\n\n" + self.mismatchSummary(for: row)
                } else {
                    return String(localized: "(extra value #\(valueIndex + 1); only \(row.columnCount) columns declared)", table: "Fork")
                }
        }
    }

    private static func mismatchSummary(for row: SQLInsert.Match.RowAlignment) -> String {

        var notes = [String(localized: "⚠ Column count (\(row.columnCount)) differs from value count (\(row.valueCount)).", table: "Fork")]
        if !row.missingColumnNames.isEmpty {
            let names = row.missingColumnNames.joined(separator: ", ")
            notes.append(String(localized: "Missing values for: \(names)", table: "Fork"))
        } else if row.valueCount > row.columnCount {
            let extra = row.valueCount - row.columnCount
            notes.append(String(localized: "Extra unmapped values: \(extra)", table: "Fork"))
        }
        return notes.joined(separator: "\n")
    }
}

extension EditorTextView {
    var structuredLanguage: ContentLayout.Language? {

        let syntax = self.structuredSyntax?().lowercased() ?? ""
        if syntax == "json" { return .json }
        if syntax == "sql" || syntax.contains("postgres") { return .postgresql }
        return ContentLayout.sniffLanguage(prefixOf: self.string)
    }

    var supportsSQLInsertCompanion: Bool {

        let syntax = self.structuredSyntax?().lowercased() ?? ""
        if syntax == "sql" || syntax.contains("postgres") { return true }
        let isPlain = syntax.isEmpty || syntax == "none" || syntax == "plain text"
        guard isPlain else { return false }
        return ContentLayout.mightContainSQLInsert(inPrefixOf: self.string)
    }

    /// Resolves click coordinates using glyphs rather than caret insertion so clicking the right half of a single-character token still hits its character range.
    func characterIndexForSQLCompanion(at point: NSPoint) -> Int {

        guard
            let layoutManager = self.layoutManager,
            let textContainer = self.textContainer
        else { return self.characterIndexForInsertion(at: point) }

        let pointInContainer = NSPoint(
            x: point.x - self.textContainerOrigin.x,
            y: point.y - self.textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: pointInContainer,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else {
            return self.characterIndexForInsertion(at: point)
        }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        if glyphRect.insetBy(dx: -1, dy: -1).contains(pointInContainer) {
            return layoutManager.characterIndexForGlyph(at: glyphIndex)
        }
        return self.characterIndexForInsertion(at: point)
    }

    func sniffAndApplyStructuredSyntaxIfNeeded() {

        guard let language = ContentLayout.sniffLanguage(prefixOf: self.string) else { return }
        let syntaxName = switch language {
            case .json: SyntaxName.json
            case .postgresql: "SQL"
        }
        self.setStructuredSyntax?(syntaxName)
    }

    @IBAction func toggleStructuredLayout(_ sender: Any?) {

        guard self.isEditable else { return }

        let fullSource = NSString(string: self.string) as String
        let selection = self.selectedRange()
        let hasSelection = selection.length > 0 && NSMaxRange(selection) <= fullSource.utf16.count
        let targetRange = hasSelection ? selection : NSRange(location: 0, length: fullSource.utf16.count)
        let targetSlice = (fullSource as NSString).substring(with: targetRange)
        let syntax = self.structuredSyntax?() ?? ""
        let lowerSyntax = syntax.lowercased()

        let language: ContentLayout.Language?
        if lowerSyntax == "json" {
            language = .json
        } else if lowerSyntax == "sql" || lowerSyntax.contains("postgres") {
            language = .postgresql
        } else if hasSelection {
            language = ContentLayout.sniffLanguage(prefixOf: targetSlice)
        } else {
            language = self.structuredLanguage
        }

        guard let language else {
            self.sqlCompanion.show(String(localized: "Choose JSON or SQL syntax before formatting.", table: "Fork"), at: selection)
            return
        }

        let localCursor = hasSelection ? 0 : selection.location
        self.structuredLayoutTask?.cancel()
        self.structuredLayoutTask = Task { [weak self] in
            let result: Result<ContentLayout.ToggleResult, any Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try await ContentLayout.toggleLayout(targetSlice, language: language, cursorUTF16Offset: localCursor))
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.string == fullSource,
                  (self.structuredSyntax?() ?? "") == syntax,
                  self.selectedRange() == selection
            else { return }
            do {
                let converted = try result.get()
                let isPlain = lowerSyntax.isEmpty || lowerSyntax == SyntaxName.none.lowercased() || lowerSyntax == "plain text"
                if (!hasSelection || targetRange.length == fullSource.utf16.count) && isPlain {
                    let syntaxName = switch language {
                        case .json: SyntaxName.json
                        case .postgresql: "SQL"
                    }
                    self.setStructuredSyntax?(syntaxName)
                }
                guard converted.text != targetSlice else { return }
                self.sqlCompanion.clear()
                self.breakUndoCoalescing()
                let undoManager = self.undoManager
                undoManager?.beginUndoGrouping()
                defer { undoManager?.endUndoGrouping(); self.breakUndoCoalescing() }

                let nextSelection = if hasSelection {
                    NSRange(location: targetRange.location, length: converted.text.utf16.count)
                } else {
                    NSRange(location: min(converted.cursorUTF16Offset, converted.text.utf16.count), length: 0)
                }
                self.replace(
                    with: converted.text,
                    range: targetRange,
                    selectedRange: nextSelection,
                    actionName: String(localized: "Format / Minify JSON or SQL", table: "Fork")
                )
            } catch {
                self.sqlCompanion.show(error.localizedDescription, at: selection)
            }
        }
    }
}
