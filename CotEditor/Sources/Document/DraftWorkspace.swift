// SPDX-License-Identifier: Apache-2.0
import AppKit
import Combine
import CustomizationCore
import FileEncoding
import LineEnding

/// Owns the editor windows and backs up all of their documents as one session.
@MainActor final class DraftWorkspace: NSObject {
    static let shared = DraftWorkspace()

    private var groups: [WorkspaceTabGroup] = []
    private var documents: [Document] { self.groups.flatMap(\.documents) }
    private var frontGroup: WorkspaceTabGroup? {
        self.group(for: NSApp.mainWindow) ?? NSApp.orderedWindows.lazy.compactMap { self.group(for: $0) }.first ?? self.groups.last
    }
    var selected: Document? { self.frontGroup?.selected }
    private var identities: [ObjectIdentifier: UUID] = [:]
    private var modificationDates: [ObjectIdentifier: Date] = [:]
    private var knownURLs: [ObjectIdentifier: URL] = [:]
    private var bookmarks: [ObjectIdentifier: Data] = [:]
    private var scopes: [ObjectIdentifier: URL] = [:]
    private var observers: [ObjectIdentifier: AnyCancellable] = [:]
    private var closed: [Draft] = []
    private var saveTask: Task<Void, Never>?
    private var didRestore = false
    private var isRestoring = false
    private(set) var isTerminating = false
    private var backupErrorShown = false
    private var recoveryError: (any Error)?
    private let store: DraftStore

    private override init() {

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.store = DraftStore(directory: support.appendingPathComponent("com.forvey.CotEditor/Workspace", isDirectory: true))
        super.init()
    }

    func group(for window: NSWindow?) -> WorkspaceTabGroup? {

        self.groups.first { $0.controller.window === window }
    }

    private func makeGroup() -> WorkspaceTabGroup {

        let group = WorkspaceTabGroup()
        self.groups.append(group)
        return group
    }

    func attach(_ document: Document, to target: WorkspaceTabGroup? = nil) {

        self.restoreIfNeeded()
        if let group = self.group(for: document.windowController?.window) {
            group.select(document)
            return
        }
        self.assignDraftName(to: document)
        let key = ObjectIdentifier(document)
        self.identities[key] = self.identities[key] ?? UUID()
        document.isTransient = false
        self.knownURLs[key] = document.fileURL
        self.modificationDates[key] = document.fileModificationDate ?? document.fileURL.flatMap { self.modificationDate(at: $0) }
        self.observers[key] = NotificationCenter.default.publisher(for: NSTextStorage.didProcessEditingNotification, object: document.textStorage)
            .filter { ($0.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true }
            .sink { [weak self] _ in self?.scheduleSave() }
        let group = target ?? self.frontGroup ?? self.makeGroup()
        group.insert(document)
    }

    func select(_ document: Document) {

        if let group = self.group(for: document.windowController?.window) {
            group.select(document)
        } else {
            self.attach(document)
        }
    }

    func move(_ document: Document, to target: WorkspaceTabGroup?, at index: Int? = nil, near point: NSPoint? = nil) {

        guard let source = self.group(for: document.windowController?.window) else { return }
        if let target, target === source {
            if let index { source.reorder(document, to: index) }
            return
        }
        if target == nil, source.documents.count == 1 {
            if let point { source.position(near: point) }
            return
        }
        let destination = target ?? self.makeGroup()
        let editor = source.remove(document)
        destination.insert(document, at: index, editor: editor)
        if source.documents.isEmpty { self.closeEmptyWindow(source) }
        if let point, target == nil { destination.position(near: point) }
        destination.controller.showWindow(nil)
    }

    private func closeEmptyWindow(_ group: WorkspaceTabGroup) {

        self.groups.removeAll { $0 === group }
        group.controller.close()
    }

    func drop(_ document: Document, at point: NSPoint) {

        // Resolve this app's own drag against its windows in front-to-back order.
        if let hitWindow = NSApp.orderedWindows.first(where: {
            $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace && !$0.ignoresMouseEvents && $0.frame.contains(point)
        }) {
            for group in self.groups {
                guard let index = group.insertionIndex(at: point, in: hitWindow) else { continue }
                self.move(document, to: group, at: index)
                return
            }
        }
        self.move(document, to: nil, near: point)
    }

    @objc func reopenTab(_ sender: Any?) {

        guard let draft = self.closed.last else { return }
        self.isRestoring = true
        let document = self.restore(draft, in: self.frontGroup ?? self.makeGroup())
        document.windowController?.showWindow(nil)
        self.closed.removeLast()
        self.isRestoring = false
        self.scheduleSave()
    }

    func documentDidChange(_ document: Document, fileURLChanged: Bool = false) {

        guard self.documents.contains(document) else { return }
        let key = ObjectIdentifier(document)
        if fileURLChanged, self.knownURLs[key] != document.fileURL {
            self.bookmarks[key] = nil
            self.knownURLs[key] = document.fileURL
            self.modificationDates[key] = document.fileModificationDate
        }
        if !document.isDocumentEdited {
            self.modificationDates[key] = document.fileURL.flatMap { self.modificationDate(at: $0) }
        }
        self.scheduleSave()
    }

    /// Called even for scripted closes, so removing a tab cannot silently discard its contents.
    func prepareToClose(_ document: Document) -> Bool {

        guard let group = self.group(for: document.windowController?.window), !self.isTerminating else { return true }
        let oldClosed = self.closed
        self.closed.append(self.snapshot(document))
        self.closed = Array(self.closed.suffix(20))
        do { try self.save(excluding: document) }
        catch { self.closed = oldClosed; NSApp.presentError(error); return false }
        group.remove(document)
        if group.documents.isEmpty {
            if self.groups.count == 1 {
                group.newTab(nil)
            } else {
                self.closeEmptyWindow(group)
            }
        }
        let key = ObjectIdentifier(document)
        self.observers.removeValue(forKey: key)
        self.identities.removeValue(forKey: key)
        self.modificationDates.removeValue(forKey: key)
        self.knownURLs.removeValue(forKey: key)
        self.bookmarks.removeValue(forKey: key)
        self.scopes.removeValue(forKey: key)?.stopAccessingSecurityScopedResource()
        return true
    }

    func scheduleSave() {

        guard !self.isRestoring, !self.isTerminating, self.saveTask == nil else { return }
        self.saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self else { return }
            self.saveTask = nil
            do { try self.save(); self.backupErrorShown = false }
            catch {
                if !self.backupErrorShown { self.backupErrorShown = true; NSApp.presentError(error) }
            }
        }
    }

    func save(excluding excluded: Document? = nil) throws {

        guard !self.isRestoring, !self.isTerminating else { return }
        if let recoveryError = self.recoveryError { throw recoveryError }
        let drafts = self.documents.filter { $0 !== excluded }.map { self.snapshot($0) }
        let front = self.frontGroup
        var activeID: UUID?
        let windows = self.groups.compactMap { group -> DraftSession.Window? in
            let documents = group.documents.filter { $0 !== excluded }
            guard let selected = documents.first(where: { $0 === group.selected }) ?? documents.last else { return nil }
            let window = group.controller.window
            let selectedID = self.identities[ObjectIdentifier(selected)]!
            if group === front { activeID = selectedID }
            return DraftSession.Window(tabs: documents.map { self.identities[ObjectIdentifier($0)]! }, selected: selectedID,
                                       frame: window?.styleMask.contains(.fullScreen) == false ? window?.frame : nil)
        }
        try self.store.save(DraftSession(drafts: drafts, selected: activeID ?? windows.last?.selected, closed: self.closed, windows: windows))
        self.groups.forEach { $0.reloadTabs() }
    }

    func prepareToTerminate() -> Bool {

        do {
            try self.save()
            self.isTerminating = true
            self.saveTask?.cancel()
            return true
        } catch { NSApp.presentError(error); return false }
    }

    @discardableResult func restoreIfNeeded() -> Bool {

        guard !self.didRestore else { return !self.documents.isEmpty }
        self.didRestore = true
        self.isRestoring = true
        defer { self.isRestoring = false }
        do {
            guard let session = try self.store.load() else { return false }
            self.closed = session.closed
            let drafts = Dictionary(uniqueKeysWithValues: session.drafts.map { ($0.id, $0) })
            var activeGroup: WorkspaceTabGroup?
            for layout in session.windowLayout {
                let group = self.makeGroup()
                var selection: Document?
                for id in layout.tabs {
                    let document = self.restore(drafts[id]!, in: group)
                    if id == layout.selected { selection = document }
                }
                if let selection { group.select(selection) }
                if let frame = layout.frame { group.restoreFrame(frame) }
                group.controller.showWindow(nil)
                if layout.tabs.contains(where: { $0 == session.selected }) { activeGroup = group }
            }
            activeGroup?.controller.showWindow(nil)
            return !self.documents.isEmpty
        } catch {
            // Do not overwrite an unreadable session with a newly created empty tab.
            self.recoveryError = error
            NSApp.presentError(error)
            return false
        }
    }

    private func snapshot(_ document: Document) -> Draft {

        let key = ObjectIdentifier(document)
        let url = document.fileURL
        if let url, !document.isDocumentEdited {
            self.modificationDates[key] = self.modificationDate(at: url)
        }
        if let url {
            self.bookmarks[key] = (try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)) ?? self.bookmarks[key]
        }
        var draft = Draft(id: self.identities[key] ?? UUID(), text: NSString(string: document.textStorage.string) as String,
                          title: document.displayName ?? "Untitled", fileURL: url, bookmark: self.bookmarks[key],
                          encoding: document.fileEncoding.encoding.rawValue, utf8BOM: document.fileEncoding.withUTF8BOM,
                          lineEnding: document.lineEnding.string, syntax: document.syntaxName,
                          isEdited: document.isDocumentEdited, selection: document.textView?.selectedRange() ?? NSRange(location: 0, length: 0))
        draft.fileModificationDate = self.modificationDates[key]
        draft.workspaceDraftName = document.fileURL == nil ? document.workspaceDraftName : nil
        return draft
    }

    private func assignDraftName(to document: Document) {

        guard document.fileURL == nil else { return }
        let base = document.defaultDraftName()
        let title = document.displayName ?? base
        // Older sessions used AppKit's increasing counter. Migrate only default
        // draft titles; preserve custom names and recovered file names.
        let isDefault = [base, "Untitled", "未命名"].contains { prefix in
            guard title.hasPrefix(prefix) else { return false }
            let suffix = title.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return suffix.isEmpty || (!suffix.isEmpty && suffix.allSatisfy(\.isNumber))
        }
        guard document.workspaceDraftName != nil || isDefault else { return }
        let occupied = Set(self.documents.filter { $0.fileURL == nil }.compactMap(\.displayName))
        if let saved = document.workspaceDraftName, !occupied.contains(saved) { return }
        var number = 1
        var name = base
        while occupied.contains(name) {
            number += 1
            name = "\(base) \(number)"
        }
        document.workspaceDraftName = name
    }

    private func restore(_ draft: Draft, in group: WorkspaceTabGroup) -> Document {

        var url = draft.fileURL
        var scopedURL: URL?
        if let bookmark = draft.bookmark {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale),
               resolved.startAccessingSecurityScopedResource() {
                url = resolved
                scopedURL = resolved
            }
        }
        let modified = url.flatMap { self.modificationDate(at: $0) }
        let unchanged = modified != nil && draft.fileModificationDate == modified
        let document: Document
        if let url, (!draft.isEdited || unchanged),
           let type = try? NSDocumentController.shared.typeForContents(of: url),
           let loaded = try? NSDocumentController.shared.makeDocument(withContentsOf: url, ofType: type) as? Document {
            document = loaded
            if draft.isEdited { document.restoreDraft(draft) }
            else { document.setSyntax(name: draft.syntax) }
        } else {
            document = Document()
            document.fileType = "public.plain-text"
            if let name = draft.workspaceDraftName {
                document.workspaceDraftName = name
            } else {
                document.displayName = draft.title
            }
            document.restoreDraft(draft)
        }
        let key = ObjectIdentifier(document)
        self.identities[key] = draft.id
        self.bookmarks[key] = draft.bookmark
        self.scopes[key] = scopedURL
        NSDocumentController.shared.addDocument(document)
        document.makeWindowControllers(in: group)
        let length = document.textStorage.length
        if draft.selection.location <= length, draft.selection.length <= length - draft.selection.location {
            document.textView?.setSelectedRange(draft.selection)
            document.textView?.scrollRangeToVisible(draft.selection)
        }
        return document
    }

    private func modificationDate(at url: URL) -> Date? {

        var url = url
        url.removeCachedResourceValue(forKey: .contentModificationDateKey)
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
