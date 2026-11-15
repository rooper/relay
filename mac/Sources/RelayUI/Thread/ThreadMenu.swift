import AppKit
import RelayCore

/// The bubble right-click menu, built fresh each time it opens (v1 BubbleRow.menu).
@MainActor
enum ThreadMenu {
    /// Title of the palette row's host item (the palette shows the emoji inline).
    static let tapbackRowTitle = "Tapback"

    static func menu(for m: Message, actions: RelayActions) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items(for: m, actions: actions) { menu.addItem(item) }
        return menu
    }

    static func items(for m: Message, actions: RelayActions) -> [NSMenuItem] {
        var out: [NSMenuItem] = []
        if !m.isPending {
            out.append(tapbackRow(for: m, actions: actions))
            out.append(ActionMenuItem("Reply") { [weak actions] in actions?.reply(to: m) })
        }
        if !m.attachments.isEmpty && !m.isPending {
            for a in m.attachments {
                let what = m.attachments.count > 1 ? " \(a.index + 1)" : ""
                let noun = a.kind == "image" ? " Photo" : " Attachment"
                out.append(ActionMenuItem("Save\(noun)\(what) to Downloads") { [weak actions] in actions?.saveAttachment(m, a) })
                out.append(ActionMenuItem("Copy\(noun)\(what)") { [weak actions] in actions?.copyAttachment(m, a) })
            }
            out.append(.separator())
        }
        if !m.text.isEmpty {
            let text = m.text
            out.append(ActionMenuItem("Copy") { [weak actions] in actions?.copyText(text) })
        }
        if m.isFailed && m.isPending {
            out.append(ActionMenuItem("Try Again") { [weak actions] in actions?.retry(m) })
        }
        out.append(ActionMenuItem(m.isPending ? "Remove" : "Delete…") { [weak actions] in actions?.deleteMessage(m) })
        if m.isFailed && !m.statusText.isEmpty {
            let err = m.statusText
            out.append(ActionMenuItem("Copy Error") { [weak actions] in actions?.copyText(err) })
        }
        return out
    }

    /// The 7 tapbacks inline in one row (a palette submenu, macOS 14+).
    private static func tapbackRow(for m: Message, actions: RelayActions) -> NSMenuItem {
        let palette = NSMenu(title: tapbackRowTitle)
        palette.presentationStyle = .palette
        palette.autoenablesItems = false
        let mine = m.reactions.first(where: \.fromMe)?.emoji
        for e in Tapbacks.all {
            let item = ActionMenuItem(e) { [weak actions] in actions?.react(to: m, emoji: e) }
            item.image = emojiImage(e)
            item.state = e == mine ? .on : .off
            item.toolTip = e == mine ? "Remove your \(e)" : "React \(e)"
            palette.addItem(item)
        }
        let host = NSMenuItem(title: tapbackRowTitle, action: nil, keyEquivalent: "")
        host.submenu = palette
        return host
    }

    private static func emojiImage(_ e: String) -> NSImage {
        NSImage(size: CGSize(width: 24, height: 24), flipped: false) { rect in
            let attr = NSAttributedString(string: e, attributes: [.font: NSFont.systemFont(ofSize: 18)])
            let b = attr.size()
            attr.draw(at: CGPoint(x: rect.midX - b.width / 2, y: rect.midY - b.height / 2))
            return true
        }
    }
}
