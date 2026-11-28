//
//  DocumentWindow.swift
//
//  CotEditor
//  https://coteditor.com
//
//  Created by 1024jp on 2014-10-31.
//
//  ---------------------------------------------------------------------------
//
//  © 2014-2026 1024jp
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import AppKit
import Defaults
import Shortcut
import ControlUI

final class DocumentWindow: NSWindow {
    
    // MARK: Public Properties
    
    var contentBackgroundColor: NSColor = .controlBackgroundColor {
        
        didSet {
            guard
                !self.isOpaque,
                contentBackgroundColor != oldValue
            else { return }
            
            self.applyBackgroundOpacity()
        }
    }
    
    @objc dynamic var backgroundAlpha: Double = 1.0 {
        
        didSet {
            backgroundAlpha.clamp(to: 0.2...1.0)
            
            guard
                !self.styleMask.contains(.fullScreen),
                backgroundAlpha != oldValue
            else { return }
            
            self.applyBackgroundOpacity()
        }
    }
    
    
    // MARK: Private Properties
    
    private static var needsPostDragChromeSync = false
    
    private var isPerformingTabClose = false
    private var isHoveringSingleTab = false
    private var isTabChromeSyncScheduled = false
    private var didRevealSingleTabCloseButton = false
    private weak var trackingSingleTabCloseButton: NSButton?
    
    
    // MARK: Public Methods
    
    /// Applies the current background opacity to the window.
    func applyBackgroundOpacity() {
        
        let shouldBeOpaque = (self.backgroundAlpha == 1.0)
        
        if self.isOpaque != shouldBeOpaque {
            self.isOpaque = shouldBeOpaque
        }
        self.backgroundColor = shouldBeOpaque ? nil : self.contentBackgroundColor.withAlphaComponent(self.backgroundAlpha)
        
        self.invalidateShadow()
        self.contentView?.needsDisplay = true
    }
    
    
    // MARK: Window Methods
    
    override static var restorableStateKeyPaths: [String] {
        
        super.restorableStateKeyPaths + [#keyPath(backgroundAlpha), #keyPath(level)]
    }
    
    
    override static func allowedClasses(forRestorableStateKeyPath keyPath: String) -> [AnyClass] {
        
        switch keyPath {
            case #keyPath(backgroundAlpha), #keyPath(level):
                [NSNumber.self]
            default:
                super.allowedClasses(forRestorableStateKeyPath: keyPath)
        }
    }
    
    
    override var isOpaque: Bool {
        
        willSet { self.willChangeValue(for: \.isOpaque) }
        didSet { self.didChangeValue(for: \.isOpaque) }
    }
    
    
    @IBAction override func newWindowForTab(_ sender: Any?) {
        
        self.makeKeyAndOrderFront(sender)
        NSDocumentController.shared.newDocument(sender)
    }
    
    
    /// Ensures the native tab bar stays visible whenever this window is in a tab group.
    func ensureTabBarVisible() {
        
        guard self.tabbingMode != .disallowed, NSEvent.pressedMouseButtons == 0 else {
            Self.needsPostDragChromeSync = true
            return
        }
        if let tabGroup = self.tabGroup, !tabGroup.isTabBarVisible {
            super.toggleTabBar(nil)
        }
        self.syncSingleTabCloseButton()
    }
    
    
    /// Schedules tab chrome reconciliation on the next idle run-loop tick, never mutating NSTabBar synchronously during KVO or drags.
    func scheduleTabChromeSync() {
        
        guard self.tabbingMode != .disallowed else { return }
        guard NSEvent.pressedMouseButtons == 0 else {
            Self.needsPostDragChromeSync = true
            return
        }
        guard !self.isTabChromeSyncScheduled else { return }
        self.isTabChromeSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isTabChromeSyncScheduled = false
            guard NSEvent.pressedMouseButtons == 0 else {
                Self.needsPostDragChromeSync = true
                return
            }
            self.ensureTabBarVisible()
            (self.windowController as? DocumentWindowController)?.ensureRedCloseButtonAction()
        }
    }
    
    
    /// Flushes deferred tab chrome sync across all editor windows once mouse tracking / tab dragging completes.
    private static func flushPostDragChromeSyncIfIdle() {
        
        guard NSEvent.pressedMouseButtons == 0 else { return }
        self.needsPostDragChromeSync = false
        DispatchQueue.main.async {
            guard NSEvent.pressedMouseButtons == 0 else {
                self.needsPostDragChromeSync = true
                return
            }
            for window in NSApp.windows.compactMap({ $0 as? DocumentWindow }) where window.tabbingMode != .disallowed && window.isVisible {
                window.ensureTabBarVisible()
                (window.windowController as? DocumentWindowController)?.ensureRedCloseButtonAction()
            }
        }
    }
    
    
    /// Reveals AppKit's native left-side tab close button when a window has only one tab, without attaching KVO to private views.
    func syncSingleTabCloseButton(allowDeferredRetry: Bool = true) {
        
        guard self.tabbingMode != .disallowed, NSEvent.pressedMouseButtons == 0 else { return }
        
        if !self.isSingleTab {
            if self.didRevealSingleTabCloseButton {
                self.didRevealSingleTabCloseButton = false
                self.isHoveringSingleTab = false
                if let (_, closeButton) = self.nativeSingleTabCloseButton() {
                    closeButton.alphaValue = 0
                }
            }
            return
        }
        
        guard let (_, closeButton) = self.nativeSingleTabCloseButton() else {
            if allowDeferredRetry {
                DispatchQueue.main.async { [weak self] in
                    self?.syncSingleTabCloseButton(allowDeferredRetry: false)
                }
            }
            return
        }
        
        self.didRevealSingleTabCloseButton = true
        closeButton.isHidden = false
        closeButton.alphaValue = self.isHoveringSingleTab ? 1.0 : 0.75
    }
    
    
    /// Closes only this tab (never terminating the whole application).
    func closeTabOnly() {
        
        if self.delegate?.windowShouldClose?(self) ?? true {
            self.close()
        }
    }
    
    
    @objc func closeWindowButtonClicked(_ sender: Any?) {
        
        if self.isPerformingTabClose {
            self.closeTabOnly()
            return
        }
        NSApp.terminate(sender)
    }
    
    
    override func performClose(_ sender: Any?) {
        
        if self.tabbingMode != .disallowed,
           let button = sender as? NSView,
           button === self.standardWindowButton(.closeButton)
        {
            NSApp.terminate(sender)
            return
        }
        self.isPerformingTabClose = true
        defer { self.isPerformingTabClose = false }
        super.performClose(sender)
    }
    
    
    override func moveTabToNewWindow(_ sender: Any?) {
        
        super.moveTabToNewWindow(sender)
        self.scheduleTabChromeSync()
        DraftWorkspace.shared.scheduleLayoutSave()
    }
    
    
    override func toggleTabBar(_ sender: Any?) { }
    
    
    override func sendEvent(_ event: NSEvent) {
        
        let isContextClick = (event.type == .rightMouseDown)
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        if isContextClick,
           self.tabbingMode != .disallowed,
           let (targetWindow, anchorView) = self.tabContextTarget(for: event)
        {
            let menu = ForkMenus.shared.tabMenu(for: targetWindow, in: self.tabGroup)
            NSMenu.popUpContextMenu(menu, with: event, for: anchorView)
            return
        }
        
        if self.tabbingMode != .disallowed {
            switch event.type {
                case .mouseMoved, .mouseEntered, .mouseExited:
                    if self.isSingleTab,
                       NSEvent.pressedMouseButtons == 0,
                       event.locationInWindow.y >= self.contentLayoutRect.maxY - 48,
                       let (tabButton, closeButton) = self.nativeSingleTabCloseButton()
                    {
                        let point = tabButton.convert(event.locationInWindow, from: nil)
                        let hovering = tabButton.bounds.contains(point)
                        self.isHoveringSingleTab = hovering
                        closeButton.isHidden = false
                        closeButton.alphaValue = hovering ? 1.0 : 0.75
                    } else if self.isHoveringSingleTab, self.isSingleTab, NSEvent.pressedMouseButtons == 0 {
                        self.isHoveringSingleTab = false
                        if let (_, closeButton) = self.nativeSingleTabCloseButton() {
                            closeButton.isHidden = false
                            closeButton.alphaValue = 0.75
                        }
                    }
                    
                case .leftMouseDown:
                    if self.isSingleTab,
                       let (_, closeButton) = self.nativeSingleTabCloseButton(),
                       self.isPoint(event.locationInWindow, insideCloseButton: closeButton, slop: 3)
                    {
                        self.trackingSingleTabCloseButton = closeButton
                        closeButton.highlight(true)
                        return
                    }
                    super.sendEvent(event)
                    if Self.needsPostDragChromeSync || self.isSingleTab {
                        Self.flushPostDragChromeSyncIfIdle()
                    }
                    return
                    
                case .leftMouseDragged:
                    if let closeButton = self.trackingSingleTabCloseButton {
                        closeButton.highlight(self.isPoint(event.locationInWindow, insideCloseButton: closeButton, slop: 5))
                        return
                    }
                    super.sendEvent(event)
                    return
                    
                case .leftMouseUp:
                    if let closeButton = self.trackingSingleTabCloseButton {
                        self.trackingSingleTabCloseButton = nil
                        closeButton.highlight(false)
                        if self.isSingleTab, self.isPoint(event.locationInWindow, insideCloseButton: closeButton, slop: 5) {
                            self.closeTabOnly()
                        }
                        if Self.needsPostDragChromeSync || self.isSingleTab {
                            Self.flushPostDragChromeSyncIfIdle()
                        }
                        return
                    }
                    super.sendEvent(event)
                    if Self.needsPostDragChromeSync || self.isSingleTab {
                        Self.flushPostDragChromeSyncIfIdle()
                    }
                    return
                    
                default:
                    break
            }
        }
        
        super.sendEvent(event)
    }
    
    
    private func isPoint(_ windowPoint: NSPoint, insideCloseButton closeButton: NSButton, slop: CGFloat) -> Bool {
        
        guard closeButton.window === self else { return false }
        let localPoint = closeButton.convert(windowPoint, from: nil)
        return closeButton.bounds.insetBy(dx: -slop, dy: -slop).contains(localPoint)
    }
    
    
    // MARK: Actions
    
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        
        switch item.action {
            case #selector(toggleTabBar(_:)):
                return false
                
            case #selector(toggleKeepOnTop):
                (item as? any StatableItem)?.state = self.isFloating ? .on : .off
                
            default:
                break
        }
        
        return super.validateUserInterfaceItem(item)
    }
    
    
    /// Toggle the window level between normal and floating.
    @IBAction func toggleKeepOnTop(_ sender: Any?) {
        
        self.isFloating.toggle()
    }
    
    
    // MARK: Private Methods
    
    /// Whether the window level is floating.
    private var isFloating: Bool {
        
        get { self.level == .floating }
        set { self.level = newValue ? .floating : .normal }
    }
    
    
    private var isSingleTab: Bool {
        
        (self.tabGroup?.windows.count ?? 1) <= 1
    }
    
    
    /// Locates AppKit's native left-side tab close button inside the single-tab `NSTabButton`.
    func nativeSingleTabCloseButton() -> (tabButton: NSView, closeButton: NSButton)? {
        
        guard let themeFrame = self.contentView?.superview else { return nil }
        let closeSelector = NSSelectorFromString("_closeButtonClicked:")
        func find(in view: NSView, insideTabButton tabButton: NSView?) -> (NSView, NSButton)? {
            let currentTab = (NSStringFromClass(type(of: view)) == "NSTabButton") ? view : tabButton
            if let currentTab,
               let button = view as? NSButton,
               button.action == closeSelector
            {
                return (currentTab, button)
            }
            for subview in view.subviews {
                if let found = find(in: subview, insideTabButton: currentTab) {
                    return found
                }
            }
            return nil
        }
        return find(in: themeFrame, insideTabButton: nil)
    }
    
    
    /// Resolves the tab window under a context-click in the native tab bar without calling private KVC.
    private func tabContextTarget(for event: NSEvent) -> (DocumentWindow, NSView)? {
        
        guard
            let themeFrame = self.contentView?.superview,
            let hitView = themeFrame.hitTest(event.locationInWindow)
        else { return nil }
        if let contentView = self.contentView, hitView.isDescendant(of: contentView) {
            return nil
        }
        
        var insideTabButton = false
        for ancestor in sequence(first: hitView, next: \.superview) {
            let className = NSStringFromClass(type(of: ancestor))
            if className.contains("NewTabButton") { return nil }
            if className == "NSTabButton" {
                insideTabButton = true
                if let nativeMenu = ancestor.menu(for: event),
                   let target = nativeMenu.items.compactMap({ $0.target as? DocumentWindow }).first
                {
                    return (target, hitView)
                }
            }
            if ancestor === themeFrame { break }
        }
        
        if insideTabButton, (self.tabGroup?.windows.count ?? 0) <= 1 {
            return (self, hitView)
        }
        return nil
    }
}


// MARK: Window Tabbing

extension DocumentWindow {
    
    /// The temporal tabbing preference (remember to set it to `nil` after use).
    static var tabbingPreference: NSWindow.UserTabbingPreference?
    
    
    // MARK: Window Methods
    
    override class var userTabbingPreference: NSWindow.UserTabbingPreference {
        
        self.tabbingPreference ?? .always
    }
    
    
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == [.command, .option],
           event.charactersIgnoringModifiers?.lowercased() == "l",
           let textView = self.firstResponder as? EditorTextView
        {
            textView.toggleStructuredLayout(nil)
            return true
        }
        if modifiers == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "t",
           self.tabbingMode != .disallowed
        {
            DraftWorkspace.shared.reopenTab(self)
            return true
        }
        if modifiers == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "t",
           self.tabbingMode != .disallowed
        {
            self.newWindowForTab(self)
            return true
        }
        
        guard !super.performKeyEquivalent(with: event) else { return true }
        
        // select tabbed window with `⌘-number` (`⌘9` for the last tab)
        if
            self.tabbingMode != .disallowed,
            let shortcut = Shortcut(keyDownEvent: event),
            shortcut.modifiers == [.command],
            shortcut.keyEquivalent.count == 1,
            let number = Int(shortcut.keyEquivalent), number > 0,
            let group = self.tabGroup,
            let window = (number == 9) ? group.windows.last : group.windows[safe: number - 1]  // 1-based to 0-based
        {
            // prefer existing shortcut that user might define
            guard NSApp.mainMenu?.performKeyEquivalent(with: event) != true else { return true }
            
            group.selectedWindow = window
            return true
        }
        
        return false
    }
}
