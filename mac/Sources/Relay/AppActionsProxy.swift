import AppKit
import RelayCore
import RelayUI

/// What UI components hold instead of the AppController: it forwards every
/// action to a weakly held target, so views never keep the controller (and
/// with it the store, engine and feeds) alive after it shuts down.
@MainActor
final class AppActionsProxy: RelayActions {
    weak var target: RelayActions?

    init(_ target: RelayActions) { self.target = target }

    func select(conversationId: String?) { target?.select(conversationId: conversationId) }
    func startNewMessage() { target?.startNewMessage() }
    func cancelNewMessage() { target?.cancelNewMessage() }
    func open(searchHit: LocalStore.SearchHit) { target?.open(searchHit: searchHit) }

    func toggleUnread(_ c: Conversation) { target?.toggleUnread(c) }
    func togglePin(_ c: Conversation) { target?.togglePin(c) }
    func toggleMute(_ c: Conversation) { target?.toggleMute(c) }
    func toggleArchive(_ c: Conversation) { target?.toggleArchive(c) }
    func delete(_ c: Conversation) { target?.delete(c) }
    func block(_ c: Conversation) { target?.block(c) }
    func markReadIfNeeded(conversationId: String) { target?.markReadIfNeeded(conversationId: conversationId) }
    func addToContacts(number: String, suggestedName: String) { target?.addToContacts(number: number, suggestedName: suggestedName) }

    func react(to message: Message, emoji: String) { target?.react(to: message, emoji: emoji) }
    func reply(to message: Message) { target?.reply(to: message) }
    func retry(_ message: Message) { target?.retry(message) }
    func deleteMessage(_ message: Message) { target?.deleteMessage(message) }
    func saveAttachment(_ message: Message, _ attachment: Attachment) { target?.saveAttachment(message, attachment) }
    func copyAttachment(_ message: Message, _ attachment: Attachment) { target?.copyAttachment(message, attachment) }
    func openAttachment(_ message: Message, _ attachment: Attachment) { target?.openAttachment(message, attachment) }
    func copyText(_ text: String) { target?.copyText(text) }

    func send(text: String, conversationId: String, replyToId: String?) async -> Bool {
        guard let target else { return false }
        return await target.send(text: text, conversationId: conversationId, replyToId: replyToId)
    }

    func sendFiles(_ urls: [URL], conversationId: String, caption: String?) {
        target?.sendFiles(urls, conversationId: conversationId, caption: caption)
    }

    func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool {
        guard let target else { return false }
        return await target.sendNew(to: recipients, groupName: groupName, text: text, files: files)
    }

    func typingPing(conversationId: String) { target?.typingPing(conversationId: conversationId) }
    func stageFiles(_ urls: [URL], conversationId: String) { target?.stageFiles(urls, conversationId: conversationId) }

    func openSettings() { target?.openSettings() }
    func openPairing() { target?.openPairing() }
    func reclaim() { target?.reclaim() }
    func resync() { target?.resync() }
}
