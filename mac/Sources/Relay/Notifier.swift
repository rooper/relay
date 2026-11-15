import AppKit
import RelayCore
@preconcurrency import UserNotifications

/// Posts Notification Center banners for new incoming messages and routes
/// clicks and replies back to the app. Dev builds and lab runs only record
/// what they would post (`recorded`); they never touch Notification Center.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    weak var controller: AppController?
    let recordOnly: Bool
    private let lab: AppLabRecorder?
    private(set) var authorizationError: String?
    /// "Title: body" of everything a record-only notifier would have posted.
    private(set) var recorded: [String] = []
    private var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    init(recordOnly: Bool, lab: AppLabRecorder?) {
        self.recordOnly = recordOnly
        self.lab = lab
        super.init()
    }

    func setUp() {
        if recordOnly {
            authorizationError = "Development build: notifications are recorded, not shown."
            return
        }
        guard available else {
            authorizationError = "Notifications need the app bundle (run build/Relay.app, not the bare binary)."
            return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let read = UNNotificationAction(identifier: "markRead", title: "Mark as Read", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "message", actions: [reply, read], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "reaction", actions: [reply], intentIdentifiers: [], options: []),
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            Task { @MainActor in
                if let error { self.authorizationError = "Notifications unavailable: \(error.localizedDescription)" }
                else if !granted { self.authorizationError = "Notifications are turned off for Relay in System Settings." }
            }
        }
    }

    private func record(_ title: String, _ body: String) {
        let line = "\(title): \(body)"
        recorded.append(line)
        lab?.recordNotification(line)
    }

    func post(message m: Message, conversation: Conversation?) {
        let (title, body) = Self.messageText(m, conversation)
        if recordOnly { record(title, body); return }
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = m.conversationId
        content.categoryIdentifier = "message"
        content.userInfo = ["conversation_id": m.conversationId, "message_id": m.id]
        let req = UNNotificationRequest(identifier: "msg-\(m.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// "Avery reacted ❤️ to “see you at 8”".
    func postReaction(who: String, emoji: String, to m: Message, in c: Conversation) {
        let body = Self.reactionBody(who: who, emoji: emoji, to: m)
        if recordOnly { record(c.displayName, body); return }
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = c.displayName
        content.body = body
        content.sound = .default
        content.threadIdentifier = c.id
        content.categoryIdentifier = "reaction"
        content.userInfo = ["conversation_id": c.id, "message_id": m.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "react-\(m.id)-\(emoji)-\(who)", content: content, trigger: nil))
    }

    /// Group chats: the group as the title and "Sender: text" as the body
    /// (like Messages on Android/iOS), so the banner can't read as a DM.
    static func messageText(_ m: Message, _ c: Conversation?) -> (title: String, body: String) {
        let what: String
        if !m.text.isEmpty { what = m.text }
        else if let a = m.attachments.first { what = Attachment.label(kind: a.kind, name: a.name) }
        else { what = "New message" }
        let participant = c?.participant(id: m.senderId)
        let sender = !m.senderName.isEmpty ? m.senderName : (participant?.displayName ?? "")
        if c?.isGroup == true {
            return (c?.displayName ?? "Group message", sender.isEmpty ? what : "\(sender): \(what)")
        }
        return (!sender.isEmpty ? sender : (c?.displayName ?? "New message"), what)
    }

    static func reactionBody(who: String, emoji: String, to m: Message) -> String {
        let what: String
        if !m.text.isEmpty {
            let t = m.text.count > 60 ? String(m.text.prefix(60)) + "…" : m.text
            what = "“\(t)”"
        } else if let a = m.attachments.first {
            what = Attachment.label(kind: a.kind, name: a.name)
        } else {
            what = "your message"
        }
        return "\(who) reacted \(emoji) to \(what)"
    }

    /// Removes banners for a conversation once it's been read.
    func clear(conversationId: String) {
        guard !recordOnly, available else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let ids = list.filter { $0.request.content.threadIdentifier == conversationId }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// Tells the user something went wrong while the app may be in the background.
    func postProblem(title: String, body: String) {
        if recordOnly { record(title, body); return }
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let cid = info["conversation_id"] as? String
        let action = response.actionIdentifier
        let typed = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor in
            defer { completionHandler() }
            guard let app = self.controller else { return }
            if action == "reply", let cid, let typed {
                app.replyFromNotification(conversationId: cid, text: typed)
            } else if action == "markRead", let cid {
                app.markReadFromNotification(conversationId: cid)
            } else {
                app.openFromNotification(conversationId: cid)
            }
        }
    }
}
