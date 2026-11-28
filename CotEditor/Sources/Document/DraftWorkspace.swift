// SPDX-License-Identifier: Apache-2.0
import AppKit
import Combine
import CustomizationCore
import Defaults
import FileEncoding
import LineEnding

/// Tracks native NSWindowTabGroup windows/tabs and persists dirty drafts incrementally off the main thread.
@MainActor final class DraftWorkspace: NSObject {
    @MainActor private final class Entry {
        let document: Document
        let id: UUID
        let createdOrder: UInt64
        var knownURL: URL?
        var bookmark: Data?
        var modificationDate: Date?
        var payloadDirtyGeneration: UInt64
        var savedPayloadGeneration: UInt64
        var committedRevision: Int?
        var scope: URL?
        var observer: AnyCancellable?

        init(
            document: Document,
            id: UUID,
            createdOrder: UInt64,
            knownURL: URL?,
            bookmark: Data?,
            modificationDate: Date?,
            payloadDirtyGeneration: UInt64,
            savedPayloadGeneration: UInt64,
            committedRevision: Int?,
            scope: URL?
        ) {

            self.document = document
            self.id = id
            self.createdOrder = createdOrder
            self.knownURL = knownURL
            self.bookmark = bookmark
            self.modificationDate = modificationDate
            self.payloadDirtyGeneration = payloadDirtyGeneration
            self.savedPayloadGeneration = savedPayloadGeneration
            self.committedRevision = committedRevision
            self.scope = scope
        }
    }

    private struct ClosedEntry {
        var metadata: DraftMetadata
        var text: String?
        var isCommitted: Bool
    }

    private struct SaveBatch {
        let sequence: UInt64
        let manifest: DraftManifest
        let dirtyPayloads: [DraftPayloadKey: String]
        let trackedRevisions: [UUID: (revision: Int?, generation: UInt64)]
        let committedClosedKeys: [DraftPayloadKey]
    }

    static let shared = DraftWorkspace()

    var selected: Document? {

        if let mainDoc = NSApp.mainWindow?.windowController?.document as? Document,
           self.entries[ObjectIdentifier(mainDoc)] != nil
        {
            return mainDoc
        }
        return self.orderedEditorWindows.lazy
            .compactMap { ($0.tabGroup?.selectedWindow ?? $0).windowController?.document as? Document }
            .first { self.entries[ObjectIdentifier($0)] != nil }
    }

    private(set) var isRestoring = false
    private(set) var isTerminating = false

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var closingScopes: [ObjectIdentifier: URL] = [:]
    private var closed: [ClosedEntry] = []
    private var maxRevisions: [UUID: Int] = [:]
    private var nextCreatedOrder: UInt64 = 0
    private var nextSaveSequence: UInt64 = 0
    private var lastCommittedSequence: UInt64 = 0
    private var saveTask: Task<Void, Never>?
    private var didRestore = false
    private var backupErrorShown = false
    private var recoveryError: (any Error)?
    private let store: DraftStore

    private override init() {

        let environment = ProcessInfo.processInfo.environment
        let directory: URL
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CotEditor-TestWorkspace-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            directory = support.appendingPathComponent("com.forvey.CotEditor/Workspace", isDirectory: true)
        }
        self.store = DraftStore(directory: directory)
        super.init()
    }

    func register(_ document: Document) {

        if !self.isRestoring && !self.didRestore {
            self.restoreIfNeeded()
        }
        let key = ObjectIdentifier(document)
        document.isTransient = false

        if let existing = self.entries[key] {
            self.attachObserver(to: existing)
            self.assignDraftName(to: document)
            return
        }

        if document.detachedDraftNotice == nil {
            self.assignDraftName(to: document)
        }
        self.nextCreatedOrder &+= 1
        let needsInitialPayload = document.isDocumentEdited || document.fileURL == nil
        let entry = Entry(
            document: document,
            id: UUID(),
            createdOrder: self.nextCreatedOrder,
            knownURL: document.fileURL,
            bookmark: nil,
            modificationDate: document.fileModificationDate ?? document.fileURL.flatMap { self.modificationDate(at: $0) },
            payloadDirtyGeneration: needsInitialPayload ? 1 : 0,
            savedPayloadGeneration: 0,
            committedRevision: nil,
            scope: nil
        )
        self.entries[key] = entry
        self.attachObserver(to: entry)
        if !self.isRestoring {
            self.scheduleSave()
        }
    }

    func isTracking(_ document: Document) -> Bool {

        self.entries[ObjectIdentifier(document)] != nil
    }

    func adoptSecurityScope(_ url: URL, for document: Document) -> Bool {

        let key = ObjectIdentifier(document)
        guard let entry = self.entries[key] else { return false }
        if entry.scope?.standardizedFileURL == url.standardizedFileURL {
            return false
        }
        entry.scope?.stopAccessingSecurityScopedResource()
        entry.scope = url
        return true
    }

    func attachWindowToActiveTabGroupIfNeeded(_ window: NSWindow?) {

        guard
            !self.isRestoring,
            let window = window as? DocumentWindow,
            window.tabbingMode != .disallowed,
            (window.tabGroup?.windows.count ?? 1) == 1,
            let target = self.frontmostEditorWindow(excluding: window),
            target.tabGroup?.windows.contains(window) != true
        else { return }

        let appendAnchor = target.tabGroup?.windows.last ?? target
        appendAnchor.addTabbedWindow(window, ordered: .above)
        target.tabGroup?.selectedWindow = window
        window.ensureTabBarVisible()
        target.ensureTabBarVisible()
        self.scheduleLayoutSave()
    }

    func scheduleLayoutSave() {

        guard !self.isRestoring, !self.isTerminating else { return }
        self.scheduleSave()
    }

    func documentDidChange(_ document: Document, fileURLChanged: Bool = false) {

        let key = ObjectIdentifier(document)
        guard let entry = self.entries[key] else { return }

        if fileURLChanged, entry.knownURL != document.fileURL {
            entry.bookmark = nil
            entry.knownURL = document.fileURL
            entry.modificationDate = document.fileModificationDate ?? document.fileURL.flatMap { self.modificationDate(at: $0) }
            entry.scope?.stopAccessingSecurityScopedResource()
            entry.scope = nil
            if document.fileURL != nil {
                entry.committedRevision = nil
                document.detachedDraftNotice = nil
            }
            entry.payloadDirtyGeneration &+= 1
        }

        if !document.isDocumentEdited, let url = document.fileURL {
            entry.modificationDate = self.modificationDate(at: url)
        } else {
            entry.payloadDirtyGeneration &+= 1
        }
        self.scheduleSave()
    }

    func prepareToClose(_ document: Document) -> Bool {

        self.prepareToClose(documents: [document])
    }

    func closeOtherTabs(keeping window: DocumentWindow, in tabGroup: NSWindowTabGroup?) {

        let tabs = (tabGroup ?? window.tabGroup)?.windows ?? [window]
        let targets = tabs.filter { $0 !== window }
        self.closeTabWindows(targets, keeping: window)
    }

    func closeTabsToRight(of window: DocumentWindow, in tabGroup: NSWindowTabGroup?) {

        let tabs = (tabGroup ?? window.tabGroup)?.windows ?? [window]
        guard let index = tabs.firstIndex(of: window), index + 1 < tabs.count else { return }
        let targets = Array(tabs[(index + 1)...])
        self.closeTabWindows(targets, keeping: window)
    }

    func didClose(_ document: Document) {

        let key = ObjectIdentifier(document)
        if let entry = self.entries.removeValue(forKey: key) {
            entry.observer?.cancel()
            entry.scope?.stopAccessingSecurityScopedResource()
        }
        self.closingScopes.removeValue(forKey: key)?.stopAccessingSecurityScopedResource()
        if !self.isTerminating {
            self.scheduleSave()
        }
    }

    @objc func reopenTab(_ sender: Any?) {

        guard let closedEntry = self.closed.last else { return }
        let targetWindow = self.frontmostEditorWindow(excluding: nil)

        if let rawURL = closedEntry.metadata.fileURL {
            var resolvedURL = rawURL
            var scopedURL: URL?
            if let bookmark = closedEntry.metadata.bookmark {
                var stale = false
                if let resolved = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) {
                    resolvedURL = resolved
                    if resolved.startAccessingSecurityScopedResource() {
                        scopedURL = resolved
                    }
                }
            }
            defer { scopedURL?.stopAccessingSecurityScopedResource() }

            if let existing = self.openDocument(at: resolvedURL.standardizedFileURL) {
                if !closedEntry.metadata.isEdited {
                    self.focusDocument(existing)
                    self.closed.removeLast()
                    self.scheduleSave()
                    return
                }
                self.isRestoring = true
                defer { self.isRestoring = false }
                var draft = self.materializeDraft(from: closedEntry)
                draft.fileURL = nil
                draft.bookmark = nil
                draft.fileModificationDate = nil
                if let document = self.restore(
                    draft,
                    revision: nil,
                    forcedDetachReason: (resolvedURL, .alreadyOpen),
                    showWindow: false
                ) {
                    self.closed.removeLast()
                    self.attachRestoredWindow(document.windowController?.window, to: targetWindow)
                }
                self.scheduleSave()
                return
            }
        }

        self.isRestoring = true
        defer { self.isRestoring = false }
        let draft = self.materializeDraft(from: closedEntry)
        if let document = self.restore(draft, revision: closedEntry.metadata.payloadRevision, forcedDetachReason: nil, showWindow: false) {
            self.closed.removeLast()
            self.attachRestoredWindow(document.windowController?.window, to: targetWindow)
        }
        self.scheduleSave()
    }

    func prepareToTerminate() -> Bool {

        if self.isTerminating { return true }
        do {
            try self.flushSync()
            self.saveTask?.cancel()
            self.saveTask = nil
            self.isTerminating = true
            return true
        } catch {
            self.isTerminating = false
            NSApp.presentError(error)
            return false
        }
    }

    func cancelTermination() {

        self.isTerminating = false
    }

    @discardableResult func restoreIfNeeded() -> Bool {

        guard !self.didRestore else { return !self.entries.isEmpty }
        self.didRestore = true
        self.isRestoring = true
        defer { self.isRestoring = false }

        do {
            guard let loaded = try self.store.loadState() else { return false }
            let session = loaded.session
            for (id, rev) in loaded.revisions {
                self.maxRevisions[id] = max(self.maxRevisions[id] ?? 0, rev)
            }
            self.closed = session.closed.map { draft in
                let rev = loaded.revisions[draft.id]
                let needsPayload = draft.isEdited || draft.fileURL == nil
                return ClosedEntry(
                    metadata: self.makeMetadata(from: draft, revision: needsPayload ? rev : nil),
                    text: needsPayload ? draft.text : nil,
                    isCommitted: !needsPayload || rev != nil
                )
            }

            let draftsByID = Dictionary(uniqueKeysWithValues: session.drafts.map { ($0.id, $0) })
            var claimedURLs: Set<URL> = []
            var selectedOverallWindow: NSWindow?
            var allRestoredWindows: [DocumentWindow] = []

            for layout in session.windowLayout {
                let outcome = self.restoreWindowGroup(
                    layout,
                    draftsByID: draftsByID,
                    revisions: loaded.revisions,
                    selectedSessionID: session.selected,
                    claimedURLs: &claimedURLs
                )
                allRestoredWindows.append(contentsOf: outcome.restoredWindows)
                if let picked = outcome.selectedOverallWindow {
                    selectedOverallWindow = picked
                }
            }

            if let target = selectedOverallWindow ?? allRestoredWindows.last {
                target.tabGroup?.selectedWindow = target
                target.makeKeyAndOrderFront(nil)
                (target as? DocumentWindow)?.ensureTabBarVisible()
            }
            return !self.entries.isEmpty
        } catch {
            // Do not overwrite an unreadable session with a newly created empty tab.
            self.recoveryError = error
            NSApp.presentError(error)
            return false
        }
    }

    private func restoreWindowGroup(
        _ layout: DraftSession.Window,
        draftsByID: [UUID: Draft],
        revisions: [UUID: Int],
        selectedSessionID: UUID?,
        claimedURLs: inout Set<URL>
    ) -> (restoredWindows: [DocumentWindow], selectedOverallWindow: NSWindow?) {

        var groupFirstWindow: DocumentWindow?
        var lastAttachedWindow: DocumentWindow?
        var layoutSelectionWindow: DocumentWindow?
        var selectedOverallWindow: NSWindow?
        var restoredWindows: [DocumentWindow] = []

        for tabID in layout.tabs {
            guard let draft = draftsByID[tabID] else { continue }
            let standardized = draft.fileURL?.standardizedFileURL
            let alreadyClaimed = standardized.map { claimedURLs.contains($0) } == true
            if let standardized, !alreadyClaimed, draft.isEdited || draft.fileURL != nil {
                claimedURLs.insert(standardized)
            }
            let detachReason: (URL, Document.DetachedDraftNotice.Reason)? = if alreadyClaimed, let url = draft.fileURL {
                (url, .alreadyOpen)
            } else {
                nil
            }
            guard let document = self.restore(
                draft,
                revision: revisions[draft.id],
                forcedDetachReason: detachReason,
                showWindow: false
            ), let window = document.windowController?.window as? DocumentWindow else { continue }

            if let actualURL = document.fileURL?.standardizedFileURL {
                claimedURLs.insert(actualURL)
            }

            if groupFirstWindow == nil {
                groupFirstWindow = window
                if var frame = layout.frame {
                    if frame.size.width < 320 { frame.size.width = 640 }
                    if frame.size.height < 200 { frame.size.height = 720 }
                    window.setFrame(frame, display: false)
                }
                document.showWindows()
            } else if let anchor = lastAttachedWindow ?? groupFirstWindow {
                if let frame = groupFirstWindow?.frame {
                    window.setFrame(frame, display: false)
                }
                anchor.addTabbedWindow(window, ordered: .above)
            }
            lastAttachedWindow = window
            restoredWindows.append(window)

            if tabID == layout.selected {
                layoutSelectionWindow = window
            }
            if tabID == selectedSessionID {
                selectedOverallWindow = window
            }
        }

        if let groupFirstWindow {
            let chosen = layoutSelectionWindow ?? groupFirstWindow
            groupFirstWindow.tabGroup?.selectedWindow = chosen
            chosen.ensureTabBarVisible()
            (chosen.windowController as? DocumentWindowController)?.ensureWindowChromeConsistent()
        }

        return (restoredWindows, selectedOverallWindow)
    }

    // MARK: Private Helpers

    private func closeTabWindows(_ windows: [NSWindow], keeping keeper: DocumentWindow) {

        let documents = windows.compactMap { $0.windowController?.document as? Document }
        guard !documents.isEmpty, self.prepareToClose(documents: documents) else { return }
        for document in documents {
            document.close()
        }
        keeper.ensureTabBarVisible()
        keeper.tabGroup?.selectedWindow = keeper
    }

    private func prepareToClose(documents targets: [Document]) -> Bool {

        let activeTargets = targets.filter { self.entries[ObjectIdentifier($0)] != nil }
        guard !activeTargets.isEmpty, !self.isTerminating else { return true }

        let targetKeys = Set(activeTargets.map(ObjectIdentifier.init))
        let remaining = self.entries.filter { !targetKeys.contains($0.key) }

        var replacementBlank: Document?
        var replacementWindow: DocumentWindow?
        if remaining.isEmpty, let hostWindow = activeTargets.last?.windowController?.window as? DocumentWindow {
            let blank = self.makeBlankReplacement(ignoringKeys: targetKeys)
            if let blankWindow = blank.windowController?.window as? DocumentWindow {
                blankWindow.setFrame(hostWindow.frame, display: false)
                if hostWindow !== blankWindow {
                    hostWindow.addTabbedWindow(blankWindow, ordered: .above)
                    hostWindow.tabGroup?.selectedWindow = blankWindow
                }
                blankWindow.ensureTabBarVisible()
                replacementWindow = blankWindow
            }
            replacementBlank = blank
        }

        let oldClosed = self.closed
        let oldMaxRevisions = self.maxRevisions
        let closedAdditions = activeTargets.compactMap { document -> ClosedEntry? in
            guard let entry = self.entries[ObjectIdentifier(document)] else { return nil }
            return self.makeClosedEntry(from: entry)
        }
        self.closed.append(contentsOf: closedAdditions)
        self.closed = Array(self.closed.suffix(20))

        do {
            try self.flushSync(excluding: targetKeys)
        } catch {
            self.closed = oldClosed
            self.maxRevisions = oldMaxRevisions
            if let replacementBlank {
                let blankKey = ObjectIdentifier(replacementBlank)
                self.entries.removeValue(forKey: blankKey)?.observer?.cancel()
                replacementWindow?.close()
                NSDocumentController.shared.removeDocument(replacementBlank)
            }
            NSApp.presentError(error)
            return false
        }

        for key in targetKeys {
            guard let entry = self.entries.removeValue(forKey: key) else { continue }
            entry.observer?.cancel()
            if let scope = entry.scope {
                self.closingScopes[key] = scope
            }
        }
        return true
    }

    private func makeBlankReplacement(ignoringKeys: Set<ObjectIdentifier>) -> Document {

        let blank: Document
        if let doc = try? NSDocumentController.shared.openUntitledDocumentAndDisplay(false) as? Document {
            blank = doc
        } else {
            let doc = Document()
            doc.setSyntax(name: UserDefaults.standard[.syntax])
            NSDocumentController.shared.addDocument(doc)
            blank = doc
        }
        self.assignDraftName(to: blank, ignoring: ignoringKeys)
        let savedRestoring = self.isRestoring
        self.isRestoring = true
        blank.makeWindowControllers()
        self.isRestoring = savedRestoring
        self.assignDraftName(to: blank, ignoring: ignoringKeys)
        return blank
    }

    private func scheduleSave() {

        guard !self.isRestoring, !self.isTerminating, self.saveTask == nil else { return }
        self.saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self else { return }
            self.saveTask = nil
            guard !self.isRestoring, !self.isTerminating else { return }
            do {
                try await self.performBackgroundSave()
                self.backupErrorShown = false
            } catch {
                if !self.backupErrorShown {
                    self.backupErrorShown = true
                    NSApp.presentError(error)
                }
            }
        }
    }

    private func performBackgroundSave() async throws {

        if let recoveryError = self.recoveryError { throw recoveryError }
        let batch = self.buildSaveBatch(excluding: [])
        try await Task.detached(priority: .utility) { [store = self.store] in
            try store.saveIncremental(manifest: batch.manifest, dirtyPayloads: batch.dirtyPayloads, sequence: batch.sequence)
        }.value
        self.markCommitted(batch)
    }

    private func flushSync(excluding excluded: Set<ObjectIdentifier> = []) throws {

        if let recoveryError = self.recoveryError { throw recoveryError }
        let batch = self.buildSaveBatch(excluding: excluded)
        try self.store.saveIncremental(manifest: batch.manifest, dirtyPayloads: batch.dirtyPayloads, sequence: batch.sequence)
        self.markCommitted(batch)
    }

    private func buildSaveBatch(excluding excluded: Set<ObjectIdentifier>) -> SaveBatch {

        self.nextSaveSequence &+= 1
        let sequence = self.nextSaveSequence
        var dirtyPayloads: [DraftPayloadKey: String] = [:]
        var trackedRevisions: [UUID: (revision: Int?, generation: UInt64)] = [:]
        var metadataByID: [UUID: DraftMetadata] = [:]

        let activeEntries = self.entries.values
            .filter { !excluded.contains(ObjectIdentifier($0.document)) }
            .sorted { $0.createdOrder < $1.createdOrder }

        for entry in activeEntries {
            let document = entry.document
            let url = document.fileURL
            if let url {
                if !document.isDocumentEdited, entry.modificationDate == nil {
                    entry.modificationDate = self.modificationDate(at: url)
                }
                if entry.bookmark == nil {
                    entry.bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                }
            }

            let needsPayload = document.isDocumentEdited || url == nil
            let revision: Int?
            if needsPayload {
                if let committed = entry.committedRevision, entry.savedPayloadGeneration == entry.payloadDirtyGeneration {
                    revision = committed
                } else {
                    let nextRev = max(self.maxRevisions[entry.id] ?? 0, entry.committedRevision ?? 0) + 1
                    self.maxRevisions[entry.id] = nextRev
                    let text = NSString(string: document.textStorage.string) as String
                    dirtyPayloads[DraftPayloadKey(id: entry.id, revision: nextRev)] = text
                    revision = nextRev
                }
            } else {
                revision = nil
            }

            trackedRevisions[entry.id] = (revision: revision, generation: entry.payloadDirtyGeneration)

            let selection = document.textView?.selectedRange() ?? NSRange(location: 0, length: 0)
            var metadata = DraftMetadata(
                id: entry.id,
                title: document.displayName ?? "Untitled",
                workspaceDraftName: url == nil ? document.workspaceDraftName : nil,
                fileURL: url,
                bookmark: entry.bookmark,
                fileModificationDate: entry.modificationDate,
                encoding: document.fileEncoding.encoding.rawValue,
                utf8BOM: document.fileEncoding.withUTF8BOM,
                lineEnding: document.lineEnding.string,
                syntax: document.syntaxName,
                isEdited: document.isDocumentEdited,
                selection: selection,
                payloadRevision: revision
            )
            metadata.fileModificationDate = entry.modificationDate
            metadataByID[entry.id] = metadata
        }

        let (windows, activeSelectedID) = self.buildWindowLayouts(activeEntries: activeEntries, excluded: excluded)
        var committedClosedKeys: [DraftPayloadKey] = []
        for closedEntry in self.closed where !closedEntry.isCommitted {
            if let revision = closedEntry.metadata.payloadRevision, let text = closedEntry.text {
                let key = DraftPayloadKey(id: closedEntry.metadata.id, revision: revision)
                dirtyPayloads[key] = text
                committedClosedKeys.append(key)
            }
        }
        let closedMetadata = self.closed.map(\.metadata)
        let documents = activeEntries.compactMap { metadataByID[$0.id] }
        let manifest = DraftManifest(
            documents: documents,
            selected: activeSelectedID ?? windows.last?.selected,
            closed: closedMetadata,
            windows: windows
        )
        return SaveBatch(
            sequence: sequence,
            manifest: manifest,
            dirtyPayloads: dirtyPayloads,
            trackedRevisions: trackedRevisions,
            committedClosedKeys: committedClosedKeys
        )
    }

    private func markCommitted(_ batch: SaveBatch) {

        guard batch.sequence >= self.lastCommittedSequence else { return }
        self.lastCommittedSequence = batch.sequence
        for entry in self.entries.values {
            guard let info = batch.trackedRevisions[entry.id] else { continue }
            entry.committedRevision = info.revision
            entry.savedPayloadGeneration = max(entry.savedPayloadGeneration, info.generation)
        }
        let committedSet = Set(batch.committedClosedKeys)
        for index in self.closed.indices {
            if let revision = self.closed[index].metadata.payloadRevision,
               committedSet.contains(DraftPayloadKey(id: self.closed[index].metadata.id, revision: revision))
            {
                self.closed[index].isCommitted = true
            }
        }
    }

    private func buildWindowLayouts(activeEntries: [Entry], excluded: Set<ObjectIdentifier>) -> ([DraftSession.Window], UUID?) {

        var windowsLayout: [DraftSession.Window] = []
        var representedIDs: Set<UUID> = []
        var activeSelectedID: UUID?
        var seenGroups: Set<ObjectIdentifier> = []
        let mainWindow = NSApp.mainWindow

        let orderedGroups: [NSWindowTabGroup] = (NSApp.orderedWindows + activeEntries.compactMap { $0.document.windowController?.window })
            .compactMap { win -> NSWindowTabGroup? in
                guard win.tabbingMode != .disallowed else { return nil }
                return win.tabGroup
            }
            .filter { group in
                seenGroups.insert(ObjectIdentifier(group)).inserted
            }

        for group in orderedGroups {
            let tabDocs = group.windows.compactMap { win -> Document? in
                guard let doc = win.windowController?.document as? Document,
                      !excluded.contains(ObjectIdentifier(doc)),
                      self.entries[ObjectIdentifier(doc)] != nil
                else { return nil }
                return doc
            }
            let tabIDs = tabDocs.compactMap { self.entries[ObjectIdentifier($0)]?.id }.filter { id in
                !representedIDs.contains(id)
            }
            guard !tabIDs.isEmpty else { continue }
            tabIDs.forEach { representedIDs.insert($0) }

            let selectedDoc = (group.selectedWindow?.windowController?.document as? Document)
                .flatMap { doc in tabDocs.contains(where: { $0 === doc }) ? doc : nil }
                ?? tabDocs.last!
            let selectedID = self.entries[ObjectIdentifier(selectedDoc)]!.id
            let groupWindow = group.selectedWindow ?? group.windows.first
            let frame = groupWindow?.styleMask.contains(.fullScreen) == false ? groupWindow?.frame : nil

            if activeSelectedID == nil,
               let mainWindow,
               group.windows.contains(mainWindow)
            {
                activeSelectedID = selectedID
            }
            windowsLayout.append(DraftSession.Window(tabs: tabIDs, selected: selectedID, frame: frame))
        }

        // Include any active entries whose window doesn't yet have a tabGroup.
        for entry in activeEntries where !representedIDs.contains(entry.id) {
            let win = entry.document.windowController?.window
            let frame = win?.styleMask.contains(.fullScreen) == false ? win?.frame : nil
            representedIDs.insert(entry.id)
            if activeSelectedID == nil, win === mainWindow {
                activeSelectedID = entry.id
            }
            windowsLayout.append(DraftSession.Window(tabs: [entry.id], selected: entry.id, frame: frame))
        }

        return (windowsLayout, activeSelectedID)
    }

    private func makeClosedEntry(from entry: Entry) -> ClosedEntry {

        let document = entry.document
        let url = document.fileURL
        if let url, !document.isDocumentEdited {
            entry.modificationDate = self.modificationDate(at: url)
        }
        if let url, entry.bookmark == nil {
            entry.bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        let needsPayload = document.isDocumentEdited || url == nil
        let revision: Int?
        let text: String?
        let isCommitted: Bool
        if needsPayload {
            if let committed = entry.committedRevision, entry.savedPayloadGeneration == entry.payloadDirtyGeneration {
                revision = committed
                text = nil
                isCommitted = true
            } else {
                let nextRev = max(self.maxRevisions[entry.id] ?? 0, entry.committedRevision ?? 0) + 1
                self.maxRevisions[entry.id] = nextRev
                revision = nextRev
                text = NSString(string: document.textStorage.string) as String
                isCommitted = false
            }
        } else {
            revision = nil
            text = nil
            isCommitted = true
        }

        var metadata = DraftMetadata(
            id: entry.id,
            title: document.displayName ?? "Untitled",
            workspaceDraftName: url == nil ? document.workspaceDraftName : nil,
            fileURL: url,
            bookmark: entry.bookmark,
            fileModificationDate: entry.modificationDate,
            encoding: document.fileEncoding.encoding.rawValue,
            utf8BOM: document.fileEncoding.withUTF8BOM,
            lineEnding: document.lineEnding.string,
            syntax: document.syntaxName,
            isEdited: document.isDocumentEdited,
            selection: document.textView?.selectedRange() ?? NSRange(location: 0, length: 0),
            payloadRevision: revision
        )
        metadata.fileModificationDate = entry.modificationDate
        return ClosedEntry(metadata: metadata, text: text, isCommitted: isCommitted)
    }

    private func makeMetadata(from draft: Draft, revision: Int?) -> DraftMetadata {

        var metadata = DraftMetadata(
            id: draft.id,
            title: draft.title,
            workspaceDraftName: draft.workspaceDraftName,
            fileURL: draft.fileURL,
            bookmark: draft.bookmark,
            fileModificationDate: draft.fileModificationDate,
            encoding: draft.encoding,
            utf8BOM: draft.utf8BOM,
            lineEnding: draft.lineEnding,
            syntax: draft.syntax,
            isEdited: draft.isEdited,
            selection: draft.selection,
            payloadRevision: revision
        )
        metadata.fileModificationDate = draft.fileModificationDate
        return metadata
    }

    private func materializeDraft(from closedEntry: ClosedEntry) -> Draft {

        let metadata = closedEntry.metadata
        let text: String
        if let cached = closedEntry.text {
            text = cached
        } else if metadata.payloadRevision != nil,
                  let loaded = try? self.store.loadState()?.session.closed.first(where: { $0.id == metadata.id && !$0.text.isEmpty })?.text
        {
            text = loaded
        } else {
            text = ""
        }
        var draft = Draft(
            id: metadata.id,
            text: text,
            title: metadata.title,
            fileURL: metadata.fileURL,
            bookmark: metadata.bookmark,
            encoding: metadata.encoding,
            utf8BOM: metadata.utf8BOM,
            lineEnding: metadata.lineEnding,
            syntax: metadata.syntax,
            isEdited: metadata.isEdited,
            selection: metadata.selection
        )
        draft.fileModificationDate = metadata.fileModificationDate
        draft.workspaceDraftName = metadata.workspaceDraftName
        return draft
    }

    private func restore(
        _ draft: Draft,
        revision: Int?,
        forcedDetachReason: (URL, Document.DetachedDraftNotice.Reason)?,
        showWindow: Bool
    ) -> Document? {

        var url = forcedDetachReason == nil ? draft.fileURL : nil
        var bookmark = url != nil ? draft.bookmark : nil
        var scopedURL: URL?

        if forcedDetachReason == nil, let rawBookmark = bookmark {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: rawBookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) {
                url = resolved
                if resolved.startAccessingSecurityScopedResource() {
                    scopedURL = resolved
                }
                if stale, let refreshed = try? resolved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    bookmark = refreshed
                }
            }
        }

        let modified = url.flatMap { self.modificationDate(at: $0) }
        let unchanged = modified != nil && draft.fileModificationDate == modified
        let canReloadOriginal = !draft.isEdited || unchanged
        let document: Document
        var detachedNotice: Document.DetachedDraftNotice?
        var committedRevision: Int?
        var dirtyGen: UInt64 = (draft.isEdited || url == nil) ? 1 : 0
        var savedGen: UInt64 = 0

        if let (originalURL, reason) = forcedDetachReason {
            detachedNotice = Document.DetachedDraftNotice(originalURL: originalURL, reason: reason)
            document = self.makeDetachedDocument(from: draft)
        } else if let url, canReloadOriginal,
                  let type = try? NSDocumentController.shared.typeForContents(of: url),
                  let loaded = try? NSDocumentController.shared.makeDocument(withContentsOf: url, ofType: type) as? Document
        {
            document = loaded
            if draft.isEdited {
                document.restoreDraft(draft)
                committedRevision = revision
                savedGen = dirtyGen
            } else {
                document.setSyntax(name: draft.syntax)
                committedRevision = nil
                dirtyGen = 0
                savedGen = 0
            }
        } else if let url {
            if !draft.isEdited && draft.text.isEmpty {
                scopedURL?.stopAccessingSecurityScopedResource()
                return nil
            }
            let reason: Document.DetachedDraftNotice.Reason = (modified == nil) ? .fileUnavailable : .externallyModified
            detachedNotice = Document.DetachedDraftNotice(originalURL: url, reason: reason)
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
            bookmark = nil
            document = self.makeDetachedDocument(from: draft)
        } else {
            document = self.makeDetachedDocument(from: draft)
            committedRevision = revision
            if revision != nil {
                savedGen = dirtyGen
            }
        }

        document.detachedDraftNotice = detachedNotice

        self.nextCreatedOrder &+= 1
        let key = ObjectIdentifier(document)
        let entry = Entry(
            document: document,
            id: draft.id,
            createdOrder: self.nextCreatedOrder,
            knownURL: document.fileURL,
            bookmark: bookmark,
            modificationDate: modified ?? (document.fileURL != nil ? draft.fileModificationDate : nil),
            payloadDirtyGeneration: dirtyGen,
            savedPayloadGeneration: savedGen,
            committedRevision: committedRevision,
            scope: scopedURL
        )
        self.entries[key] = entry
        if !NSDocumentController.shared.documents.contains(document) {
            NSDocumentController.shared.addDocument(document)
        }
        document.makeWindowControllers()
        if showWindow {
            document.showWindows()
        }

        let length = document.textStorage.length
        if draft.selection.location <= length, draft.selection.length <= length - draft.selection.location {
            document.textView?.setSelectedRange(draft.selection)
            document.textView?.scrollRangeToVisible(draft.selection)
        }
        return document
    }

    private func makeDetachedDocument(from draft: Draft) -> Document {

        let document = Document()
        document.fileType = "public.plain-text"
        if let name = draft.workspaceDraftName {
            document.workspaceDraftName = name
        } else if draft.fileURL != nil {
            document.displayName = draft.title
        } else {
            document.displayName = draft.title
            self.assignDraftName(to: document)
        }
        document.restoreDraft(draft)
        return document
    }

    private func attachRestoredWindow(_ window: NSWindow?, to target: DocumentWindow?) {

        guard let window = window as? DocumentWindow else { return }
        if let target {
            window.setFrame(target.frame, display: false)
            let anchor = target.tabGroup?.windows.last ?? target
            anchor.addTabbedWindow(window, ordered: .above)
            target.tabGroup?.selectedWindow = window
            window.ensureTabBarVisible()
        } else {
            (window.windowController?.document as? NSDocument)?.showWindows()
            window.ensureTabBarVisible()
        }
        (window.windowController as? DocumentWindowController)?.ensureWindowChromeConsistent()
    }

    private func attachObserver(to entry: Entry) {

        guard entry.observer == nil else { return }
        let document = entry.document
        entry.observer = NotificationCenter.default.publisher(for: NSTextStorage.didProcessEditingNotification, object: document.textStorage)
            .filter { ($0.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true }
            .sink { [weak self, weak entry] _ in
                entry?.payloadDirtyGeneration &+= 1
                self?.scheduleSave()
            }
    }

    private func assignDraftName(to document: Document, ignoring ignoredKeys: Set<ObjectIdentifier> = []) {

        guard document.fileURL == nil else { return }
        let base = document.defaultDraftName()
        let title = document.displayName ?? base
        // Migrate legacy system-incremented default names; preserve explicit titles and detached filenames.
        let isDefault = [base, "Untitled", "未命名"].contains { prefix in
            guard title.hasPrefix(prefix) else { return false }
            let suffix = title.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return suffix.isEmpty || suffix.allSatisfy(\.isNumber)
        }
        guard document.workspaceDraftName != nil || isDefault else { return }

        let occupied = Set(
            self.entries
                .filter { !ignoredKeys.contains($0.key) && $0.value.document !== document && $0.value.document.fileURL == nil }
                .compactMap { $0.value.document.displayName }
        )
        if let saved = document.workspaceDraftName, !occupied.contains(saved) { return }
        var number = 1
        var name = base
        while occupied.contains(name) {
            number += 1
            name = "\(base) \(number)"
        }
        document.workspaceDraftName = name
    }

    private func openDocument(at standardizedURL: URL) -> Document? {

        if let tracked = self.entries.values.map(\.document).first(where: { $0.fileURL?.standardizedFileURL == standardizedURL }) {
            return tracked
        }
        return NSDocumentController.shared.documents
            .compactMap { $0 as? Document }
            .first { $0.fileURL?.standardizedFileURL == standardizedURL }
    }

    private func focusDocument(_ document: Document) {

        guard let window = document.windowController?.window else {
            document.showWindows()
            return
        }
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        (window as? DocumentWindow)?.ensureTabBarVisible()
    }

    private var orderedEditorWindows: [DocumentWindow] {

        NSApp.orderedWindows.compactMap { $0 as? DocumentWindow }.filter { $0.tabbingMode != .disallowed }
    }

    private func frontmostEditorWindow(excluding excluded: DocumentWindow?) -> DocumentWindow? {

        if let main = NSApp.mainWindow as? DocumentWindow,
           main !== excluded,
           main.tabbingMode != .disallowed,
           main.windowController?.document is Document
        {
            return main
        }
        if let ordered = self.orderedEditorWindows.first(where: {
            $0 !== excluded && ($0.isVisible || $0.tabGroup != nil) && $0.windowController?.document is Document
        }) {
            return ordered
        }
        return self.entries.values
            .sorted { $0.createdOrder > $1.createdOrder }
            .compactMap { $0.document.windowController?.window as? DocumentWindow }
            .first { $0 !== excluded && $0.tabbingMode != .disallowed }
    }

    private func modificationDate(at url: URL) -> Date? {

        var url = url
        url.removeCachedResourceValue(forKey: .contentModificationDateKey)
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
