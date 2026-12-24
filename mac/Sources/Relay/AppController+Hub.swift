import AppKit
import RelayCore
import RelayUI

/// Notifications for new messages and reactions, replies from banners, and
/// pairing (v1 AppModel).
extension AppController {
    // MARK: New messages

    func handleInserted(_ msgs: [Message]) {
        let cutoff = Int64(Date().addingTimeInterval(-5 * 60).timeIntervalSince1970 * 1_000_000)
        let fresh = msgs.filter { !$0.fromMe && !$0.isInfo && !$0.deleted && !$0.isPending && $0.ts >= cutoff }
        guard !fresh.isEmpty else { return }
        let active = env.isActive()
        let names = self.names.current
        let pending = fresh.filter { !(active && selectedConversationId == $0.conversationId) }
        if !pending.isEmpty {
            // Conversations from the inbox snapshot (names resolved); ones it
            // doesn't have yet are read off main.
            let known = conversations(for: Set(pending.map(\.conversationId)))
            let store = self.store
            Task { [weak self] in
                var byId = known
                let missing = Set(pending.map(\.conversationId)).subtracting(byId.keys)
                if !missing.isEmpty, let store {
                    let fetched = await Task.detached(priority: .utility) { () -> [String: Conversation] in
                        var out: [String: Conversation] = [:]
                        for id in missing {
                            if let c = try? store.writer.read({ db in try LocalStore.fetchConversation(db, id: id) }) {
                                out[id] = FeedNames.apply(c, names)
                            }
                        }
                        return out
                    }.value
                    byId.merge(fetched) { a, _ in a }
                }
                guard let self else { return }
                for m in pending {
                    let conv = byId[m.conversationId]
                    if conv?.muted == true { continue }
                    self.notifier.post(message: FeedNames.apply(m, names), conversation: conv)
                }
            }
        }
        // The open conversation got new messages while we're looking at it: mark read.
        if let sel = selectedConversationId, active, fresh.contains(where: { $0.conversationId == sel }) {
            markReadIfNeeded(conversationId: sel)
        }
    }

    /// Conversations by id from the newest inbox snapshot.
    private func conversations(for ids: Set<String>) -> [String: Conversation] {
        var out: [String: Conversation] = [:]
        let s = inboxFeed.current
        for row in s.inbox where ids.contains(row.id) { out[row.id] = row.conversation }
        for row in s.archive where ids.contains(row.id) { out[row.id] = row.conversation }
        return out
    }

    func handleReactions(_ events: [LocalStore.ReactionEvent]) {
        // Not during a big catch-up (after launch or a long disconnect).
        guard Date().timeIntervalSince(launchedAt) > 20, events.count <= 5 else { return }
        let active = env.isActive()
        for e in events {
            let isOpen = active && selectedConversationId == e.message.conversationId
            guard !isOpen, let c = conversation(id: e.message.conversationId), !c.muted else { continue }
            let who = c.participant(id: e.participantId)?.displayName ?? "Someone"
            notifier.postReaction(who: who, emoji: e.emoji, to: e.message, in: c)
        }
    }

    // MARK: From notifications

    func replyFromNotification(conversationId: String, text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, !body.isEmpty else { return }
        Task { [weak self] in
            do {
                _ = try await api.send(conversationId: conversationId, text: body, replyToId: nil)
                if let self, let c = self.conversation(id: conversationId), c.unread { self.markRead(c) }
            } catch {
                guard let self else { return }
                let name = self.conversation(id: conversationId)?.displayName ?? "the conversation"
                self.notifier.postProblem(title: "Reply to \(name) not sent", body: error.localizedDescription)
                self.alerts.error("Your reply to \(name) wasn't sent: \(error.localizedDescription)", cause: error)
            }
        }
    }

    func markReadFromNotification(conversationId: String) {
        if let c = conversation(id: conversationId) { markRead(c) }
    }

    /// A banner was clicked: show that conversation.
    func openFromNotification(conversationId: String?) {
        NSApp.activate(ignoringOtherApps: true)
        showMainWindow()
        guard let cid = conversationId else { return }
        windowController?.sidebar.searchText = ""
        setSelection(cid, updateSidebar: true)
    }

    // MARK: Pairing

    /// QR pairing (older phones / if Google still offers it).
    func startPairing() {
        pairing.error = nil
        presentPairing()
        hubAction("Pairing") { try await $0.pairStart() }
    }

    /// Google-account pairing: sign in to Google in a private window, hand the
    /// cookies to the hub, then the phone asks to confirm with an emoji.
    func startGooglePairing() {
        guard let api else { pairing.error = configError?.message ?? "Not connected to a hub"; return }
        guard env.lab == nil else { return }
        pairing.error = nil
        presentPairing()
        pairing.busy = "Sign in to Google in the window that opened…"
        let signIn = GoogleSignInController()
        googleSignInController = signIn
        signIn.begin { [weak self] result in
            guard let self else { return }
            self.googleSignInController = nil
            switch result {
            case .failure(let err):
                self.pairing.busy = nil
                self.pairing.error = err.localizedDescription
            case .success(let cookies):
                self.pairing.busy = "Signed in. Asking your phone to confirm…"
                Task {
                    do {
                        _ = try await api.pairGoogle(cookies: cookies)
                        self.pairing.busy = nil
                        await self.engine?.refreshStatus()
                    } catch {
                        self.pairing.busy = nil
                        self.pairing.error = error.localizedDescription
                        await self.engine?.refreshStatus()
                    }
                }
            }
        }
    }

    func cancelPairing() {
        dismissPairing()
        hubAction("Cancel pairing") { try await $0.pairCancel() }
    }

    func closePairing() {
        dismissPairing()
    }
}
