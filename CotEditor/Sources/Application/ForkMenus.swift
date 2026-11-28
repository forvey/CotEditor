// SPDX-License-Identifier: Apache-2.0
import AppKit
import CustomizationCore

@MainActor final class ForkMenus: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private final class TabMenuContext {
        weak var window: DocumentWindow?
        weak var tabGroup: NSWindowTabGroup?

        init(window: DocumentWindow, tabGroup: NSWindowTabGroup?) {

            self.window = window
            self.tabGroup = tabGroup
        }
    }

    static let shared = ForkMenus()
    private var favorites = FavoriteFiles()
    private var favoritesMenu: NSMenu?
    private var decodingError: (any Error)?
    private let defaultsKey = "ForveyFavoriteFiles.v1"

    func install() {

        guard self.favoritesMenu == nil, let main = NSApp.mainMenu else { return }
        if let data = UserDefaults.standard.data(forKey: self.defaultsKey) {
            do {
                self.favorites = try JSONDecoder().decode(FavoriteFiles.self, from: data)
            } catch {
                self.decodingError = error
            }
        }

        let file = main.items.compactMap(\.submenu).first { menu in
            menu.items.contains { $0.action == #selector(NSDocumentController.openDocument(_:)) }
        }
        let redundantFileItems = file?.items.filter {
            $0.action == #selector(DocumentController.newDocumentAsWindow(_:))
                || $0.action == #selector(DocumentController.newDocumentAsTab(_:))
        } ?? []
        redundantFileItems.forEach { file?.removeItem($0) }
        if let newItem = file?.items.first(where: { $0.action == #selector(NSDocumentController.newDocument(_:)) }) {
            newItem.title = String(localized: "New Tab", table: "Fork")
        }

        let view = main.items.compactMap(\.submenu).first { menu in
            menu.items.contains { $0.action == #selector(NSWindow.toggleToolbarShown(_:)) }
                || menu.items.contains { $0.action == #selector(NSWindow.toggleTabBar(_:)) }
        }
        let redundantViewItems = view?.items.filter {
            $0.action == #selector(NSWindow.toggleTabBar(_:))
        } ?? []
        redundantViewItems.forEach { view?.removeItem($0) }

        let edit = main.items.compactMap(\.submenu).first { menu in
            menu.items.contains { $0.action == Selector(("undo:")) }
        }
        let format = NSMenuItem(
            title: String(localized: "Format / Minify JSON or SQL", table: "Fork"),
            action: #selector(EditorTextView.toggleStructuredLayout(_:)),
            keyEquivalent: "l"
        )
        format.keyEquivalentModifierMask = [.command, .option]
        (edit ?? file)?.addItem(.separator())
        (edit ?? file)?.addItem(format)

        let favoritesMenu = NSMenu(title: String(localized: "Favorite Files", table: "Fork"))
        favoritesMenu.delegate = self
        self.favoritesMenu = favoritesMenu
        let item = NSMenuItem(title: favoritesMenu.title, action: nil, keyEquivalent: "")
        item.submenu = favoritesMenu
        file?.addItem(.separator())
        file?.addItem(item)

        let reopen = NSMenuItem(
            title: String(localized: "Reopen Closed Tab", table: "Fork"),
            action: #selector(DraftWorkspace.reopenTab(_:)),
            keyEquivalent: "t"
        )
        reopen.keyEquivalentModifierMask = [.command, .shift]
        reopen.target = DraftWorkspace.shared
        file?.addItem(reopen)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {

        switch menuItem.action {
            case #selector(self.toggleFavorite(_:)):
                return self.favoriteDocument(for: menuItem)?.fileURL != nil && self.decodingError == nil

            case #selector(self.closeTab(_:)):
                return (menuItem.representedObject as? TabMenuContext)?.window != nil

            case #selector(self.closeOtherTabs(_:)):
                guard let context = menuItem.representedObject as? TabMenuContext,
                      let window = context.window
                else { return false }
                let windows = context.tabGroup?.windows ?? window.tabGroup?.windows ?? []
                return windows.count > 1

            case #selector(self.closeTabsToRight(_:)):
                guard let context = menuItem.representedObject as? TabMenuContext,
                      let window = context.window
                else { return false }
                let windows = context.tabGroup?.windows ?? window.tabGroup?.windows ?? []
                guard let index = windows.firstIndex(of: window) else { return false }
                return index + 1 < windows.count

            case #selector(self.moveTabToNewWindowAction(_:)):
                guard let context = menuItem.representedObject as? TabMenuContext,
                      let window = context.window
                else { return false }
                let windows = context.tabGroup?.windows ?? window.tabGroup?.windows ?? []
                return windows.count > 1

            case #selector(self.copyTabPath(_:)),
                 #selector(self.showTabInFinder(_:)):
                guard let context = menuItem.representedObject as? TabMenuContext,
                      let document = context.window?.windowController?.document as? Document
                else { return false }
                return document.fileURL != nil

            default:
                return self.decodingError == nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {

        guard menu === self.favoritesMenu else { return }
        menu.removeAllItems()
        menu.addItem(self.favoriteItem(for: nil))
        menu.addItem(.separator())
        if self.favorites.files.isEmpty {
            let empty = NSMenuItem(title: String(localized: "No Favorite Files", table: "Fork"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        let removeMenu = NSMenu(title: String(localized: "Remove Favorite", table: "Fork"))
        for favorite in self.favorites.files {
            let item = NSMenuItem(title: favorite.url.lastPathComponent, action: #selector(self.openFavorite(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = favorite.id
            item.toolTip = favorite.url.path(percentEncoded: false)
            menu.addItem(item)

            let remove = NSMenuItem(title: favorite.url.lastPathComponent, action: #selector(self.removeFavorite(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = favorite.id
            remove.toolTip = favorite.url.path(percentEncoded: false)
            removeMenu.addItem(remove)
        }
        if !removeMenu.items.isEmpty {
            menu.addItem(.separator())
            let item = NSMenuItem(title: removeMenu.title, action: nil, keyEquivalent: "")
            item.submenu = removeMenu
            menu.addItem(item)
        }
    }

    func tabMenu(for window: DocumentWindow, in tabGroup: NSWindowTabGroup?) -> NSMenu {

        let menu = NSMenu()
        let document = window.windowController?.document as? Document
        let context = TabMenuContext(window: window, tabGroup: tabGroup ?? window.tabGroup)

        menu.addItem(self.favoriteItem(for: document))
        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: String(localized: "Close Tab", table: "Fork"), action: #selector(self.closeTab(_:)), keyEquivalent: "")
        closeItem.target = self
        closeItem.representedObject = context
        menu.addItem(closeItem)

        let closeOthersItem = NSMenuItem(title: String(localized: "Close Other Tabs", table: "Fork"), action: #selector(self.closeOtherTabs(_:)), keyEquivalent: "")
        closeOthersItem.target = self
        closeOthersItem.representedObject = context
        menu.addItem(closeOthersItem)

        let closeRightItem = NSMenuItem(title: String(localized: "Close Tabs to the Right", table: "Fork"), action: #selector(self.closeTabsToRight(_:)), keyEquivalent: "")
        closeRightItem.target = self
        closeRightItem.representedObject = context
        menu.addItem(closeRightItem)

        let moveItem = NSMenuItem(title: String(localized: "Move Tab to New Window", table: "Fork"), action: #selector(self.moveTabToNewWindowAction(_:)), keyEquivalent: "")
        moveItem.target = self
        moveItem.representedObject = context
        menu.addItem(moveItem)

        menu.addItem(.separator())

        let copyPathItem = NSMenuItem(title: String(localized: "Copy Path", table: "Fork"), action: #selector(self.copyTabPath(_:)), keyEquivalent: "")
        copyPathItem.target = self
        copyPathItem.representedObject = context
        menu.addItem(copyPathItem)

        let revealItem = NSMenuItem(title: String(localized: "Show in Finder", table: "Fork"), action: #selector(self.showTabInFinder(_:)), keyEquivalent: "")
        revealItem.target = self
        revealItem.representedObject = context
        menu.addItem(revealItem)

        return menu
    }

    private func favoriteItem(for document: Document?) -> NSMenuItem {

        let url = (document ?? DraftWorkspace.shared.selected)?.fileURL?.standardizedFileURL
        let isFavorite = self.favorites.files.contains { $0.url == url }
        let title: String
        if document != nil {
            title = if url == nil {
                String(localized: "Save the file before adding to Favorites", table: "Fork")
            } else if isFavorite {
                String(localized: "Remove from Favorites", table: "Fork")
            } else {
                String(localized: "Add to Favorites", table: "Fork")
            }
        } else {
            title = isFavorite
                ? String(localized: "Remove Current File from Favorites", table: "Fork")
                : String(localized: "Add Current File to Favorites", table: "Fork")
        }
        let item = NSMenuItem(title: title, action: #selector(self.toggleFavorite(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = document
        item.isEnabled = url != nil && self.decodingError == nil
        return item
    }

    private func favoriteDocument(for item: NSMenuItem) -> Document? {

        (item.representedObject as? Document) ?? DraftWorkspace.shared.selected
    }

    @objc private func toggleFavorite(_ sender: NSMenuItem) {

        guard self.decodingError == nil, let url = self.favoriteDocument(for: sender)?.fileURL?.standardizedFileURL else { return }
        if let file = self.favorites.files.first(where: { $0.url == url }) {
            self.favorites.remove(id: file.id)
        } else {
            let bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            self.favorites.add(FavoriteFile(url: url, bookmark: bookmark))
        }
        self.persist()
    }

    @objc private func removeFavorite(_ sender: NSMenuItem) {

        guard let id = sender.representedObject as? UUID else { return }
        self.favorites.remove(id: id)
        self.persist()
    }

    @objc private func openFavorite(_ sender: NSMenuItem) {

        guard let id = sender.representedObject as? UUID,
              let favorite = self.favorites.files.first(where: { $0.id == id })
        else { return }

        var url = favorite.url
        var scopedURL: URL?
        if let bookmark = favorite.bookmark {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) {
                url = resolved
                if resolved.startAccessingSecurityScopedResource() {
                    scopedURL = resolved
                }
                if stale, let refreshed = try? resolved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    self.favorites.add(FavoriteFile(id: favorite.id, url: resolved.standardizedFileURL, bookmark: refreshed))
                    self.persist()
                }
            }
        }

        Task { @MainActor in
            var activeScope = scopedURL
            defer { activeScope?.stopAccessingSecurityScopedResource() }
            do {
                let (opened, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
                if let document = opened as? Document,
                   let scope = activeScope,
                   DraftWorkspace.shared.adoptSecurityScope(scope, for: document)
                {
                    activeScope = nil
                }
            } catch {
                NSApp.presentError(error)
            }
        }
    }

    @objc private func closeTab(_ sender: NSMenuItem) {

        guard let window = (sender.representedObject as? TabMenuContext)?.window else { return }
        window.performClose(nil)
    }

    @objc private func closeOtherTabs(_ sender: NSMenuItem) {

        guard let context = sender.representedObject as? TabMenuContext,
              let window = context.window
        else { return }
        DraftWorkspace.shared.closeOtherTabs(keeping: window, in: context.tabGroup ?? window.tabGroup)
    }

    @objc private func closeTabsToRight(_ sender: NSMenuItem) {

        guard let context = sender.representedObject as? TabMenuContext,
              let window = context.window
        else { return }
        DraftWorkspace.shared.closeTabsToRight(of: window, in: context.tabGroup ?? window.tabGroup)
    }

    @objc private func moveTabToNewWindowAction(_ sender: NSMenuItem) {

        guard let window = (sender.representedObject as? TabMenuContext)?.window else { return }
        window.moveTabToNewWindow(nil)
    }

    @objc private func copyTabPath(_ sender: NSMenuItem) {

        guard let url = ((sender.representedObject as? TabMenuContext)?.window?.windowController?.document as? Document)?.fileURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path(percentEncoded: false), forType: .string)
    }

    @objc private func showTabInFinder(_ sender: NSMenuItem) {

        guard let url = ((sender.representedObject as? TabMenuContext)?.window?.windowController?.document as? Document)?.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func persist() {

        guard self.decodingError == nil else { return }
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(self.favorites), forKey: self.defaultsKey)
        } catch {
            NSApp.presentError(error)
        }
    }
}
