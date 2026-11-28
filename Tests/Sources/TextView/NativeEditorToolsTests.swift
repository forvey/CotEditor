// SPDX-License-Identifier: Apache-2.0
import AppKit
import CustomizationCore
import Testing
@testable import CotEditor

@Suite(.serialized)
@MainActor struct NativeEditorToolsTests {
    @Test func formattingIsOneUndoableEdit() async throws {

        let source = #"{"id":123456789012345678901234567890,"name":"示例"}"#
        let document = Document()
        document.textStorage.replaceCharacters(in: NSRange(), with: source)
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        let textView = delegate.textView
        let undo = try #require(document.undoManager)
        undo.groupsByEvent = false
        textView.toggleStructuredLayout(nil)
        await textView.structuredLayoutTask?.value
        #expect(textView.string.contains("\n"))
        #expect(document.syntaxName == "JSON")
        #expect(undo.canUndo)
        undo.undo()
        #expect(textView.string == source)
        #expect(!undo.canUndo)
        undo.redo()
        #expect(textView.string.contains("\n"))
        withExtendedLifetime(delegate) { }
    }

    @Test func interveningEditsCancelFormatting() async {

        let document = Document()
        document.textStorage.replaceCharacters(in: NSRange(), with: #"{"id":1}"#)
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        let textView = delegate.textView
        let originalSyntax = document.syntaxName
        textView.toggleStructuredLayout(nil)
        // The main actor cannot apply the asynchronous result until after this edit.
        document.textStorage.replaceCharacters(in: NSRange(location: 0, length: document.textStorage.length), with: "new content")
        await textView.structuredLayoutTask?.value
        #expect(textView.string == "new content")
        #expect(document.syntaxName == originalSyntax)
        withExtendedLifetime(delegate) { }
    }

    @Test(arguments: [("SELECT id, ${columns} FROM demo;", "SQL"), ("{}", "JSON")])
    func formattingSelectsDetectedSyntax(source: String, syntax: String) async {

        let document = Document()
        document.textStorage.replaceCharacters(in: NSRange(), with: source)
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        delegate.textView.toggleStructuredLayout(nil)
        await delegate.textView.structuredLayoutTask?.value
        #expect(document.syntaxName == syntax)
        withExtendedLifetime(delegate) { }
    }

    @Test func invalidContentKeepsCurrentSyntax() async {

        let source = "SELECT ("
        let document = Document()
        document.textStorage.replaceCharacters(in: NSRange(), with: source)
        let originalSyntax = document.syntaxName
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        delegate.textView.toggleStructuredLayout(nil)
        await delegate.textView.structuredLayoutTask?.value
        #expect(document.syntaxName == originalSyntax)
        #expect(delegate.textView.string == source)
        withExtendedLifetime(delegate) { }
    }

    @Test func interveningSyntaxChoiceCancelsFormatting() async {

        let source = "SELECT id FROM demo;"
        let document = Document()
        document.textStorage.replaceCharacters(in: NSRange(), with: source)
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        delegate.textView.toggleStructuredLayout(nil)
        document.setSyntax(name: "JSON")
        await delegate.textView.structuredLayoutTask?.value
        #expect(document.syntaxName == "JSON")
        #expect(delegate.textView.string == source)
        withExtendedLifetime(delegate) { }
    }

    @Test func messyMultilineJSONPrettifiesBeforeCompactingAndPreservesCursor() async {

        let messy = "{\n\"alpha\":  1,\n\t\"beta\": 2\n}"
        let document = Document()
        document.setSyntax(name: SyntaxName.json)
        document.textStorage.replaceCharacters(in: NSRange(), with: messy)
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        let textView = delegate.textView
        let betaLocation = (messy as NSString).range(of: "\"beta\"").location + 2
        textView.setSelectedRange(NSRange(location: betaLocation, length: 0))

        textView.toggleStructuredLayout(nil)
        await textView.structuredLayoutTask?.value
        let pretty = textView.string
        #expect(pretty == "{\n  \"alpha\": 1,\n  \"beta\": 2\n}")
        let expectedCursor = (pretty as NSString).range(of: "\"beta\"").location + 2
        #expect(textView.selectedRange() == NSRange(location: expectedCursor, length: 0))

        textView.toggleStructuredLayout(nil)
        await textView.structuredLayoutTask?.value
        #expect(textView.string == "{\"alpha\":1,\"beta\":2}")
        withExtendedLifetime(delegate) { }
    }

    @Test func selectionFormattingOnlyModifiesSelectedRange() async {

        let source = "Header notes:\n{\"id\":1,\"name\":\"ok\"}\nFooter notes"
        let document = Document()
        document.textStorage.replaceCharacters(in: NSRange(), with: source)
        let delegate = EditorTextViewController(document: document)
        _ = delegate.view
        let textView = delegate.textView
        let jsonRange = (source as NSString).range(of: #"{"id":1,"name":"ok"}"#)
        textView.setSelectedRange(jsonRange)

        textView.toggleStructuredLayout(nil)
        await textView.structuredLayoutTask?.value
        #expect(textView.string.hasPrefix("Header notes:\n{\n"))
        #expect(textView.string.hasSuffix("\nFooter notes"))
        #expect(document.syntaxName == SyntaxName.none)
        withExtendedLifetime(delegate) { }
    }

    @Test func pasteIntoEmptyPlainTextSniffsJSONAndSQLAndIgnoresProse() {

        let pasteboard = NSPasteboard(name: .general)
        let previous = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let previous {
                pasteboard.setString(previous, forType: .string)
            }
        }

        let jsonDoc = Document()
        let jsonController = EditorTextViewController(document: jsonDoc)
        _ = jsonController.view
        pasteboard.clearContents()
        pasteboard.setString(#"{"hello": [1, 2, 3]}"#, forType: .string)
        jsonController.textView.paste(nil)
        #expect(jsonDoc.syntaxName == SyntaxName.json)

        let sqlDoc = Document()
        let sqlController = EditorTextViewController(document: sqlDoc)
        _ = sqlController.view
        pasteboard.clearContents()
        pasteboard.setString("SELECT id FROM orders;", forType: .string)
        sqlController.textView.paste(nil)
        #expect(sqlDoc.syntaxName == "SQL")

        let proseDoc = Document()
        let proseController = EditorTextViewController(document: proseDoc)
        _ = proseController.view
        pasteboard.clearContents()
        pasteboard.setString("Select the best item from the list", forType: .string)
        proseController.textView.paste(nil)
        #expect(proseDoc.syntaxName == SyntaxName.none)

        withExtendedLifetime((jsonController, sqlController, proseController)) { }
    }

    @Test func sqlCompanionGatesNonSQLAndHitsSingleCharRightHalf() throws {

        let nonSQLDoc = Document()
        nonSQLDoc.setSyntax(name: "Python")
        nonSQLDoc.textStorage.replaceCharacters(in: NSRange(), with: "INSERT INTO t (a) VALUES (1);")
        let pythonView = EditorTextViewController(document: nonSQLDoc)
        _ = pythonView.view
        #expect(!pythonView.textView.supportsSQLInsertCompanion)

        let sqlDoc = Document()
        sqlDoc.setSyntax(name: "SQL")
        let sql = "INSERT INTO t (a, b) VALUES (1, 'ok');"
        sqlDoc.textStorage.replaceCharacters(in: NSRange(), with: sql)
        let controller = EditorTextViewController(document: sqlDoc)
        _ = controller.view
        let textView = controller.textView
        textView.setFrameSize(NSSize(width: 600, height: 200))
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        #expect(textView.supportsSQLInsertCompanion)

        let valueRange = (sql as NSString).range(of: "1")
        let glyphRange = try #require(textView.layoutManager?.glyphRange(forCharacterRange: valueRange, actualCharacterRange: nil))
        let bounds = try #require(textView.layoutManager?.boundingRect(forGlyphRange: glyphRange, in: textView.textContainer!))
        let rightHalfPoint = NSPoint(
            x: textView.textContainerOrigin.x + bounds.maxX - 0.5,
            y: textView.textContainerOrigin.y + bounds.midY
        )
        let resolvedIndex = textView.characterIndexForSQLCompanion(at: rightHalfPoint)
        #expect(NSLocationInRange(resolvedIndex, valueRange))

        let insert = try #require(try SQLInsertParser.inserts(in: sql).first)
        #expect(insert.match(at: resolvedIndex)?.rows.first?.text == "a")
        withExtendedLifetime((pythonView, controller)) { }
    }

    @Test func nativeTabGroupPreservesViewStateUndoAndDetachesCleanly() throws {

        let first = Document()
        let second = Document()
        first.textStorage.replaceCharacters(in: NSRange(), with: "first line\nsecond line")
        second.textStorage.replaceCharacters(in: NSRange(), with: "other tab")

        first.makeWindowControllers()
        second.makeWindowControllers()
        let firstWindow = try #require(first.windowController?.window as? DocumentWindow)
        let secondWindow = try #require(second.windowController?.window as? DocumentWindow)
        defer {
            first.close()
            second.close()
        }

        firstWindow.addTabbedWindow(secondWindow, ordered: .above)
        let group = try #require(firstWindow.tabGroup)
        #expect(group.windows.count == 2)

        let firstEditorVC = try #require(first.viewController)
        firstEditorVC.wrapsLines = false
        firstEditorVC.showsLineNumber = false
        let firstTextView = try #require(first.textView as? EditorTextView)
        let undo = try #require(first.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        firstTextView.replace(with: "edited line", range: NSRange(location: 0, length: 10), selectedRange: NSRange(location: 3, length: 0))
        undo.endUndoGrouping()

        group.selectedWindow = secondWindow
        group.selectedWindow = firstWindow
        #expect(first.viewController === firstEditorVC)
        #expect(firstEditorVC.wrapsLines == false)
        #expect(firstEditorVC.showsLineNumber == false)
        #expect(firstTextView.selectedRange() == NSRange(location: 3, length: 0))

        firstWindow.moveTabToNewWindow(nil)
        #expect(first.viewController === firstEditorVC)
        #expect(firstTextView.selectedRange() == NSRange(location: 3, length: 0))
        undo.undo()
        #expect(firstTextView.string == "first line\nsecond line")
    }

    @Test func cancelTerminationRestoresSavingAndReopenPreventsDuplicates() throws {

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CotEditor-Test-\(UUID().uuidString).txt")
        try "hello".write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let doc1 = try Document(contentsOf: tempURL, ofType: "public.plain-text")
        NSDocumentController.shared.addDocument(doc1)
        doc1.makeWindowControllers()
        defer { doc1.close() }

        #expect(DraftWorkspace.shared.prepareToTerminate())
        #expect(DraftWorkspace.shared.isTerminating)
        DraftWorkspace.shared.cancelTermination()
        #expect(!DraftWorkspace.shared.isTerminating)

        #expect(DraftWorkspace.shared.prepareToClose(doc1))
        let doc2 = try Document(contentsOf: tempURL, ofType: "public.plain-text")
        NSDocumentController.shared.addDocument(doc2)
        doc2.makeWindowControllers()
        defer { doc2.close() }

        let countBefore = NSDocumentController.shared.documents.count
        DraftWorkspace.shared.reopenTab(nil)
        #expect(NSDocumentController.shared.documents.count == countBefore)
    }

    @Test func forkMenusAndCloseWidgetMatchHardConstraints() throws {

        ForkMenus.shared.install()
        if let mainMenu = NSApp.mainMenu {
            let fileItems = mainMenu.items.compactMap(\.submenu).flatMap(\.items)
            #expect(!fileItems.contains { $0.action == #selector(DocumentController.newDocumentAsWindow(_:)) })
            #expect(!fileItems.contains { $0.action == #selector(DocumentController.newDocumentAsTab(_:)) })
            #expect(!fileItems.contains { $0.action == #selector(NSWindow.toggleTabBar(_:)) })
        }

        let first = Document()
        let second = Document()
        first.makeWindowControllers()
        second.makeWindowControllers()
        defer {
            second.close()
            first.close()
        }

        let firstWindow = try #require(first.windowController?.window as? DocumentWindow)
        let secondWindow = try #require(second.windowController?.window as? DocumentWindow)
        firstWindow.addTabbedWindow(secondWindow, ordered: .above)

        let closeButton = try #require(firstWindow.standardWindowButton(.closeButton))
        #expect(closeButton.target === firstWindow)
        #expect(closeButton.action == #selector(DocumentWindow.closeWindowButtonClicked(_:)))

        let menu = ForkMenus.shared.tabMenu(for: firstWindow, in: firstWindow.tabGroup)
        let actions = Set(menu.items.compactMap(\.action))
        #expect(actions.count >= 6)
        for item in menu.items where item.action != nil {
            let enabled = ForkMenus.shared.validateMenuItem(item)
            let title = item.title
            if title == String(localized: "Copy Path", table: "Fork")
                || title == String(localized: "Show in Finder", table: "Fork")
            {
                #expect(!enabled)
            }
            if title == String(localized: "Close Other Tabs", table: "Fork")
                || title == String(localized: "Close Tabs to the Right", table: "Fork")
                || title == String(localized: "Move Tab to New Window", table: "Fork")
            {
                #expect(enabled)
            }
        }
    }

    @Test func documentWindowCanResizeFreelyWithAndWithoutDetachedBanner() async throws {

        let document = Document()
        document.makeWindowControllers()
        defer { document.close() }

        let window = try #require(document.windowController?.window as? DocumentWindow)
        window.orderFront(nil)
        window.layoutIfNeeded()
        window.setFrame(NSRect(x: 120, y: 120, width: 880, height: 640), display: true)
        #expect(window.frame.width == 880)

        document.detachedDraftNotice = Document.DetachedDraftNotice(
            originalURL: URL(fileURLWithPath: "/tmp/example.sql"),
            reason: .externallyModified
        )
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        window.setFrame(NSRect(x: 120, y: 120, width: 960, height: 640), display: true)
        #expect(window.frame.width == 960)
        window.setFrame(NSRect(x: 120, y: 120, width: 520, height: 640), display: true)
        #expect(window.frame.width == 520)

        document.detachedDraftNotice = nil
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        window.setFrame(NSRect(x: 120, y: 120, width: 820, height: 640), display: true)
        #expect(window.frame.width == 820)
    }

    @Test func singleTabRevealsNativeLeftCloseButtonAndPerformCloseDoesNotQuit() async throws {

        let first = Document()
        first.makeWindowControllers()
        defer { first.close() }

        let firstWindow = try #require(first.windowController?.window as? DocumentWindow)
        firstWindow.orderFront(nil)
        firstWindow.ensureTabBarVisible()
        try await Task.sleep(for: .milliseconds(100))
        firstWindow.syncSingleTabCloseButton()

        // No extra close button after the title in tab.accessoryView.
        #expect(firstWindow.tab.accessoryView == nil)

        let nativeClose = try #require(firstWindow.nativeSingleTabCloseButton())
        #expect(!nativeClose.closeButton.isHidden)
        #expect(nativeClose.closeButton.alphaValue >= 0.7)
        #expect(nativeClose.closeButton.frame.minX < 20)

        let second = Document()
        second.makeWindowControllers()
        defer { second.close() }
        let secondWindow = try #require(second.windowController?.window as? DocumentWindow)
        firstWindow.addTabbedWindow(secondWindow, ordered: .above)
        try await Task.sleep(for: .milliseconds(50))

        // PerformClose (Cmd-W) on a tab closes only that tab and must not terminate the app.
        let closeMenuItem = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        secondWindow.performClose(closeMenuItem)
        #expect(!DraftWorkspace.shared.isTerminating)
        #expect(!secondWindow.isVisible)

        try await Task.sleep(for: .milliseconds(50))
        firstWindow.syncSingleTabCloseButton()
        let restoredNativeClose = try #require(firstWindow.nativeSingleTabCloseButton())
        #expect(restoredNativeClose.closeButton.alphaValue >= 0.7)

        // Clicking the native left close button on a detached single-tab window closes only that window.
        let detached = Document()
        detached.makeWindowControllers()
        defer { detached.close() }
        let detachedWindow = try #require(detached.windowController?.window as? DocumentWindow)
        detachedWindow.orderFront(nil)
        if (detachedWindow.tabGroup?.windows.count ?? 1) > 1 {
            detachedWindow.moveTabToNewWindow(nil)
        }
        detachedWindow.ensureTabBarVisible()
        try await Task.sleep(for: .milliseconds(100))
        detachedWindow.syncSingleTabCloseButton()
        #expect((detachedWindow.tabGroup?.windows.count ?? 1) == 1)

        let detachedClose = try #require(detachedWindow.nativeSingleTabCloseButton())
        let clickPoint = detachedClose.closeButton.convert(
            NSPoint(x: detachedClose.closeButton.bounds.midX, y: detachedClose.closeButton.bounds.midY),
            to: nil
        )
        let downEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: detachedWindow.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let upEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0.05,
            windowNumber: detachedWindow.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))
        detachedWindow.sendEvent(downEvent)
        detachedWindow.sendEvent(upEvent)

        #expect(!DraftWorkspace.shared.isTerminating)
        #expect(!detachedWindow.isVisible)
        #expect(firstWindow.isVisible)
    }
}
