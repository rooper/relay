import AppKit
import RelayCore
import RelayUI

/// The menu bar, built in code: App, File, Edit (+ Search Messages), the v1
/// Conversation menu (every item, shortcut and enable/title rule), Window, Help.
/// Titles and enabled states are refreshed in `menuNeedsUpdate` (menu opens)
/// and `validateMenuItem` (also before key equivalents).
@MainActor
final class MainMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    enum Tag: Int, CaseIterable {
        case newMessage = 1, searchMessages
        case toggleUnread, togglePin, toggleMute, toggleArchive, delete, block, addToContacts
        case reactToLatest, showDetails, next, previous, unreadOnly, showArchive, pairPhone, resync
        case settings
    }

    private weak var app: AppController?
    let menu = NSMenu(title: "Main Menu")
    private(set) var conversationMenu = NSMenu(title: "Conversation")

    init(app: AppController) {
        self.app = app
        super.init()
        build()
    }

    private var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Relay"
    }

    private func item(_ title: String, _ tag: Tag, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(performItem(_:)), keyEquivalent: key)
        i.keyEquivalentModifierMask = key.isEmpty ? [] : mods
        i.target = self
        i.tag = tag.rawValue
        return i
    }

    private func std(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = key.isEmpty ? [] : mods
        return i
    }

    private func submenu(_ m: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: m.title, action: nil, keyEquivalent: "")
        i.submenu = m
        return i
    }

    private func build() {
        // App
        let appMenu = NSMenu(title: appName)
        let about = std("About \(appName)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        appMenu.addItem(about)
        appMenu.addItem(.separator())
        appMenu.addItem(item("Settings…", .settings, ","))
        appMenu.addItem(.separator())
        let services = NSMenu(title: "Services")
        appMenu.addItem(submenu(services))
        NSApp?.servicesMenu = services
        appMenu.addItem(.separator())
        appMenu.addItem(std("Hide \(appName)", #selector(NSApplication.hide(_:)), "h"))
        appMenu.addItem(std("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        appMenu.addItem(std("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        appMenu.addItem(.separator())
        appMenu.addItem(std("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q"))
        menu.addItem(submenu(appMenu))

        // File
        let file = NSMenu(title: "File")
        file.addItem(item("New Message", .newMessage, "n"))
        file.addItem(.separator())
        file.addItem(std("Close", #selector(NSWindow.performClose(_:)), "w"))
        menu.addItem(submenu(file))

        // Edit (v1 replaced the text-editing group with Search Messages ⌘F)
        let edit = NSMenu(title: "Edit")
        edit.addItem(std("Undo", Selector(("undo:")), "z"))
        edit.addItem(std("Redo", Selector(("redo:")), "z", [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(std("Cut", #selector(NSText.cut(_:)), "x"))
        edit.addItem(std("Copy", #selector(NSText.copy(_:)), "c"))
        edit.addItem(std("Paste", #selector(NSText.paste(_:)), "v"))
        edit.addItem(std("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]))
        edit.addItem(std("Delete", #selector(NSText.delete(_:))))
        edit.addItem(std("Select All", #selector(NSText.selectAll(_:)), "a"))
        edit.addItem(.separator())
        edit.addItem(item("Search Messages", .searchMessages, "f"))
        menu.addItem(submenu(edit))

        // Conversation (v1 CommandMenu("Conversation"), plus Add to Contacts…)
        let conv = conversationMenu
        conv.delegate = self
        conv.addItem(item("Mark as Unread", .toggleUnread, "u", [.command, .shift]))
        conv.addItem(item("Pin", .togglePin))
        conv.addItem(item("Hide Alerts", .toggleMute))
        conv.addItem(.separator())
        conv.addItem(item("Archive", .toggleArchive, "a", [.command, .control]))
        conv.addItem(item("Delete Conversation…", .delete))
        conv.addItem(item("Block…", .block))
        conv.addItem(item("Add to Contacts…", .addToContacts))
        conv.addItem(.separator())
        conv.addItem(item("React to Last Message", .reactToLatest, "t"))
        conv.addItem(item("Show Details", .showDetails, "i"))
        conv.addItem(item("Next Conversation", .next, "\t", .control))
        // ⇧Tab arrives as the back-tab character (NSBackTabCharacter).
        conv.addItem(item("Previous Conversation", .previous, "\u{19}", [.control, .shift]))
        conv.addItem(.separator())
        conv.addItem(item("Show Unread Only", .unreadOnly, "u", [.command, .option]))
        conv.addItem(item("Show Archive", .showArchive, "0", [.command, .shift]))
        conv.addItem(.separator())
        conv.addItem(item("Pair Phone…", .pairPhone))
        conv.addItem(item("Resync with Hub", .resync))
        menu.addItem(submenu(conv))

        // Window
        let window = NSMenu(title: "Window")
        window.addItem(std("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        window.addItem(std("Zoom", #selector(NSWindow.performZoom(_:))))
        window.addItem(.separator())
        window.addItem(std("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        menu.addItem(submenu(window))
        NSApp?.windowsMenu = window

        // Help (the system adds its search field)
        let help = NSMenu(title: "Help")
        menu.addItem(submenu(help))
        NSApp?.helpMenu = help
    }

    // MARK: State

    func menuNeedsUpdate(_ menu: NSMenu) {
        for i in menu.items where i.target === self {
            i.isEnabled = refresh(i)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        refresh(menuItem)
    }

    /// Sets the item's title/state for the current selection; returns whether it's enabled.
    @discardableResult
    func refresh(_ i: NSMenuItem) -> Bool {
        guard let tag = Tag(rawValue: i.tag), let app else { return false }
        let c = app.composing ? nil : app.selectedConversation
        switch tag {
        case .newMessage, .searchMessages, .settings, .next, .previous, .pairPhone, .resync:
            return true
        case .toggleUnread:
            i.title = c?.unread == true ? "Mark as Read" : "Mark as Unread"
            return c != nil
        case .togglePin:
            i.title = c?.pinned == true ? "Unpin" : "Pin"
            return c != nil
        case .toggleMute:
            i.title = c?.muted == true ? "Show Alerts" : "Hide Alerts"
            return c != nil
        case .toggleArchive:
            i.title = c?.isArchived == true ? "Move to Inbox" : "Archive"
            return c != nil
        case .delete, .reactToLatest, .showDetails:
            return c != nil
        case .block:
            guard let c else { return false }
            return !c.isGroup && c.otherParticipants.count == 1
        case .addToContacts:
            guard let c else { return false }
            return ConversationMenu.canAddContact(c)
        case .unreadOnly:
            i.state = app.unreadOnly ? .on : .off
            return true
        case .showArchive:
            i.title = app.showingArchive ? "Show Inbox" : "Show Archive"
            return true
        }
    }

    @objc private func performItem(_ sender: NSMenuItem) {
        guard let tag = Tag(rawValue: sender.tag), let app else { return }
        let c = app.composing ? nil : app.selectedConversation
        switch tag {
        case .newMessage: app.startNewMessage()
        case .searchMessages: app.focusSearch()
        case .settings: app.openSettings()
        case .toggleUnread: if let c { app.toggleUnread(c) }
        case .togglePin: if let c { app.togglePin(c) }
        case .toggleMute: if let c { app.toggleMute(c) }
        case .toggleArchive: if let c { app.toggleArchive(c) }
        case .delete: if let c { app.delete(c) }
        case .block: if let c, ConversationMenu.canBlock(c) { app.block(c) }
        case .addToContacts:
            if let c, ConversationMenu.canAddContact(c), let n = ConversationMenu.number(of: c) {
                app.addToContacts(number: n, suggestedName: "")
            }
        case .reactToLatest: app.reactToLatest()
        case .showDetails: app.showDetails()
        case .next: app.selectAdjacent(1)
        case .previous: app.selectAdjacent(-1)
        case .unreadOnly: app.setUnreadOnly(!app.unreadOnly)
        case .showArchive: app.setShowingArchive(!app.showingArchive)
        case .pairPhone: app.openPairing()
        case .resync: app.resync()
        }
    }

    /// Every item with a title, key equivalent and enabled state, after a refresh (lab checks).
    func snapshot() -> [(menu: String, title: String, key: String, mods: NSEvent.ModifierFlags, enabled: Bool, state: NSControl.StateValue)] {
        var out: [(String, String, String, NSEvent.ModifierFlags, Bool, NSControl.StateValue)] = []
        for top in menu.items {
            guard let sub = top.submenu else { continue }
            menuNeedsUpdate(sub)
            for i in sub.items where !i.isSeparatorItem {
                let enabled = i.target === self ? refresh(i) : true
                out.append((sub.title, i.title, i.keyEquivalent, i.keyEquivalentModifierMask, enabled, i.state))
            }
        }
        return out
    }
}
