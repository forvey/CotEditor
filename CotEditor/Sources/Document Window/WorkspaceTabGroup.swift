// SPDX-License-Identifier: Apache-2.0
import AppKit

/// A physical window owns an ordered set of tabs. Only its selected document is
/// registered with AppKit as the window controller's document.
@MainActor final class WorkspaceTabGroup: NSObject {
    let controller = DocumentWindowController(document: nil)
    private(set) var documents: [Document] = []
    var selected: Document? { self.controller.fileDocument as? Document }
    private lazy var tabBar = WorkspaceTabBar(group: self)
    private var content: WindowContentViewController { self.controller.contentViewController as! WindowContentViewController }

    override init() {

        super.init()
        self.controller.window?.tabbingMode = .disallowed
        self.controller.window?.isRestorable = false
        self.controller.window?.addTitlebarAccessoryViewController(self.tabBar)
    }

    func insert(_ document: Document, at index: Int? = nil, editor: DocumentViewController? = nil) {

        if let editor { self.content[document] = editor }
        self.documents.insert(document, at: index ?? self.documents.endIndex)
        self.select(document)
    }

    @discardableResult func remove(_ document: Document) -> DocumentViewController? {

        let editor = self.content[document]
        self.documents.removeAll { $0 === document }
        if self.selected === document {
            if let next = self.documents.last {
                self.select(next)
            } else {
                document.textViews.forEach { ($0 as? EditorTextView)?.sqlCompanion.clear() }
                document.removeWindowController(self.controller)
                self.controller.fileDocument = nil
            }
        }
        document.windowController = nil
        self.content[document] = nil
        self.reloadTabs()
        return editor
    }

    func select(_ document: Document) {

        if self.selected !== document {
            if let previous = self.selected {
                previous.textViews.forEach { ($0 as? EditorTextView)?.sqlCompanion.clear() }
                previous.removeWindowController(self.controller)
                previous.windowController = self.controller
            }
            document.addWindowController(self.controller)
            self.controller.fileDocument = document
            self.controller.synchronizeWindowTitleWithDocumentName()
            self.controller.setDocumentEdited(document.isDocumentEdited)
            if let textView = document.textView { self.controller.window?.makeFirstResponder(textView) }
        }
        self.reloadTabs()
        DraftWorkspace.shared.scheduleSave()
    }

    func reorder(_ document: Document, to insertionIndex: Int) {

        guard let old = self.documents.firstIndex(of: document) else { return }
        self.documents.remove(at: old)
        self.documents.insert(document, at: insertionIndex > old ? insertionIndex - 1 : insertionIndex)
        self.select(document)
    }

    func reloadTabs() {

        self.tabBar.reload()
    }

    func selectTab(at index: Int) {

        guard !self.documents.isEmpty else { return }
        self.select(self.documents[min(index, self.documents.count - 1)])
    }

    func stepTab(_ delta: Int) {

        guard let selected, let index = self.documents.firstIndex(of: selected) else { return }
        self.selectTab(at: (index + delta + self.documents.count) % self.documents.count)
    }

    @objc func newTab(_ sender: Any?) {

        self.controller.window?.makeKeyAndOrderFront(sender)
        NSDocumentController.shared.newDocument(sender)
    }

    func insertionIndex(at point: NSPoint, in window: NSWindow) -> Int? {

        guard window === self.controller.window || window === self.tabBar.view.window else { return nil }
        return self.tabBar.insertionIndex(at: point)
    }

    func position(near point: NSPoint) {

        guard let window = self.controller.window, !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frame
        frame.origin = NSPoint(x: point.x - 80, y: point.y + 52 - frame.height)
        let screen = NSScreen.screens.first { $0.frame.contains(point) }
        window.setFrame(window.constrainFrameRect(frame, to: screen), display: true)
    }

    func restoreFrame(_ frame: NSRect) {

        guard let window = self.controller.window, !frame.isEmpty else { return }
        let screen = NSScreen.screens.first { $0.visibleFrame.intersects(frame) } ?? NSScreen.main
        window.setFrame(window.constrainFrameRect(frame, to: screen), display: false)
    }
}

@MainActor private final class WorkspaceTabBar: NSTitlebarAccessoryViewController {
    private weak var group: WorkspaceTabGroup?
    private let strip: WorkspaceTabStrip

    init(group: WorkspaceTabGroup) {

        self.group = group
        let plus = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: String(localized: "New Tab", table: "Fork"))!, target: group, action: #selector(WorkspaceTabGroup.newTab))
        plus.isBordered = false
        plus.toolTip = String(localized: "New Tab", table: "Fork") + " (⌘N)"
        self.strip = WorkspaceTabStrip(plus: plus)
        super.init(nibName: nil, bundle: nil)
        self.layoutAttribute = .bottom
        self.view = self.strip
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func reload() {

        guard let group else { return }
        let stack = self.strip.stack
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for document in group.documents {
            let title = (document.isDocumentEdited ? "• " : "") + (document.displayName ?? "Untitled")
            let button = WorkspaceTabButton(title: title, target: self, action: #selector(self.selectTab))
            button.isBordered = false
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.cell?.lineBreakMode = .byTruncatingMiddle
            button.toolTip = document.fileURL?.path ?? document.displayName
            let close = WorkspaceTabButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: String(localized: "Close Tab", table: "Fork"))!, target: self, action: #selector(self.closeTab))
            close.isBordered = false
            let tab = WorkspaceTabItem(title: button, close: close, document: document, selected: document === group.selected)
            stack.addArrangedSubview(tab)
            tab.heightAnchor.constraint(equalTo: stack.heightAnchor).isActive = true
        }
        self.strip.needsLayout = true
    }

    @objc private func selectTab(_ sender: NSButton) {

        if let document = (sender.superview as? WorkspaceTabItem)?.document { self.group?.select(document) }
    }

    @objc private func closeTab(_ sender: NSButton) {

        (sender.superview as? WorkspaceTabItem)?.document?.close()
    }

    func insertionIndex(at screenPoint: NSPoint) -> Int? {

        guard let window = self.strip.window else { return nil }
        let point = self.strip.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        guard self.strip.bounds.contains(point) else { return nil }
        let stack = self.strip.stack
        let x = stack.convert(point, from: self.strip).x
        return stack.arrangedSubviews.firstIndex { x < $0.frame.midX } ?? stack.arrangedSubviews.count
    }
}

/// Fill the titlebar with tabs while reserving a permanent trailing new-tab button.
@MainActor private final class WorkspaceTabStrip: NSView {
    let stack = NSStackView()
    private let scroll = NSScrollView()
    private let plus: NSButton

    init(plus: NSButton) {

        self.plus = plus
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 32))
        self.autoresizingMask = [.width]
        self.stack.orientation = .horizontal
        self.stack.distribution = .fillEqually
        self.stack.spacing = 0
        self.scroll.drawsBackground = false
        self.scroll.hasHorizontalScroller = false
        self.scroll.documentView = self.stack
        self.addSubview(self.scroll)
        self.addSubview(plus)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {

        super.layout()
        let width = max(0, self.bounds.width - 36)
        self.scroll.frame = NSRect(x: 0, y: 0, width: width, height: self.bounds.height)
        self.plus.frame = NSRect(x: width + 2, y: 0, width: 32, height: self.bounds.height)
        self.stack.frame = NSRect(x: 0, y: 0, width: max(width, CGFloat(self.stack.arrangedSubviews.count) * 140), height: self.bounds.height)
    }
}

/// The close control belongs inside the tab, on its leading edge, as in AppKit tabs.
@MainActor private final class WorkspaceTabItem: NSView {
    private let title: NSButton
    private let close: NSButton
    private let selected: Bool
    private(set) weak var document: Document?
    private var tracking: NSTrackingArea?

    init(title: NSButton, close: NSButton, document: Document, selected: Bool) {

        self.title = title
        self.close = close
        self.selected = selected
        self.document = document
        super.init(frame: .zero)
        self.addSubview(title)
        self.addSubview(close)
        self.close.isHidden = !selected
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {

        super.layout()
        self.title.frame = self.bounds.insetBy(dx: 28, dy: 0)
        self.close.frame = NSRect(x: 5, y: (self.bounds.height - 22) / 2, width: 22, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {

        (self.selected ? NSColor.controlBackgroundColor : NSColor.quaternaryLabelColor.withAlphaComponent(0.08)).setFill()
        self.bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: self.bounds.maxX - 1, y: 0, width: 1, height: self.bounds.height).fill()
        NSRect(x: 0, y: 0, width: self.bounds.width, height: 1).fill()
    }

    override func updateTrackingAreas() {

        super.updateTrackingAreas()
        if let tracking { self.removeTrackingArea(tracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        self.addTrackingArea(tracking)
        self.tracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { self.close.isHidden = false }
    override func mouseExited(with event: NSEvent) { self.close.isHidden = !self.selected }

    override func menu(for event: NSEvent) -> NSMenu? {

        self.document.map { ForkMenus.shared.tabMenu(for: $0) }
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {

        let hit = super.hitTest(point)
        return hit === self.title ? self : hit
    }

    override func mouseDown(with event: NSEvent) {

        guard let window = self.window, let document else { return }
        let start = window.convertPoint(toScreen: event.locationInWindow)
        var preview: NSPanel?
        defer { preview?.close() }

        // Keep the document in its original window until the button is released,
        // so an Escape or an ordinary click never changes its window.
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
            if next.type == .keyDown {
                if next.keyCode == 53 { return }  // Escape
                continue
            }
            let point = (next.window ?? window).convertPoint(toScreen: next.locationInWindow)
            if next.type == .leftMouseUp {
                if preview != nil {
                    DraftWorkspace.shared.drop(document, at: point)
                } else {
                    DraftWorkspace.shared.select(document)
                }
                return
            }
            guard preview != nil || hypot(point.x - start.x, point.y - start.y) >= 5 else { continue }
            if preview == nil { preview = self.makeDragPreview() }
            preview?.setFrameTopLeftPoint(NSPoint(x: point.x + 12, y: point.y - 8))
            preview?.orderFront(nil)
        }
    }

    private func makeDragPreview() -> NSPanel {

        let label = NSTextField(labelWithString: self.title.title)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.sizeToFit()
        let size = NSSize(width: min(240, max(100, label.frame.width + 24)), height: 28)
        let preview = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        preview.isReleasedWhenClosed = false
        preview.ignoresMouseEvents = true
        preview.hasShadow = true
        preview.level = .popUpMenu
        preview.collectionBehavior = [.transient, .fullScreenAuxiliary]
        label.frame = NSRect(x: 8, y: (size.height - label.frame.height) / 2, width: size.width - 16, height: label.frame.height)
        preview.contentView?.addSubview(label)
        return preview
    }
}

@MainActor private final class WorkspaceTabButton: NSButton {
    override func menu(for event: NSEvent) -> NSMenu? {

        self.superview?.menu(for: event)
    }
}
