import AppKit
import RelayCore
import RelayUI

/// RelayActions: v1 AppModel's actions. Every network or database call runs
/// in a Task (database work detached from main); failures show as an alert
/// with v1's wording; optimistic changes are undone when the hub refuses.
extension AppController: RelayActions {
    private var notConnected: String { configError?.message ?? "Not connected to a hub" }

    // MARK: Selection & navigation

    func select(conversationId: String?) {
        setSelection(conversationId, updateSidebar: false)
    }

    func startNewMessage() {
        showMainWindow()
        guard !composing else {
            (windowController?.content.newMessage)?.focusRecipients()
            return
        }
        composingStarted()
    }

    func cancelNewMessage() {
        guard composing else { return }
        composingEnded()
    }

    func open(searchHit hit: LocalStore.SearchHit) {
        setSelection(hit.conversation.id, updateSidebar: false)
        pane(for: hit.conversation.id)?.thread.highlight(messageId: hit.message.id)
    }

    // MARK: Conversation actions

    func toggleUnread(_ c: Conversation) {
        if c.unread {
            markRead(c)
        } else {
            if selectedConversationId == c.id { suppressAutoRead = c.id }
            conversationAction(c, "mark_unread", label: "mark as unread")
        }
    }

    func togglePin(_ c: Conversation) {
        conversationAction(c, c.pinned ? "unpin" : "pin", label: c.pinned ? "unpin" : "pin")
    }

    func toggleMute(_ c: Conversation) {
        conversationAction(c, c.muted ? "unmute" : "mute", label: c.muted ? "show alerts" : "hide alerts")
    }

    func toggleArchive(_ c: Conversation) {
        let archiving = !c.isArchived
        if archiving && selectedConversationId == c.id { selectNeighbor(of: c.id) }
        conversationAction(c, archiving ? "archive" : "unarchive", label: archiving ? "archive" : "move to Inbox")
    }

    func delete(_ c: Conversation) {
        alerts.confirm(title: "Delete the conversation with \(c.displayName)?",
                       message: "It's deleted on your phone and all your Macs. This can't be undone.",
                       actionTitle: "Delete") { [weak self] in
            guard let self else { return }
            if self.selectedConversationId == c.id { self.selectNeighbor(of: c.id) }
            self.conversationAction(c, "delete", label: "delete the conversation")
        }
    }

    func block(_ c: Conversation) {
        alerts.confirm(title: "Block \(c.displayName)?",
                       message: "Your phone blocks this number: you won't get their messages or calls, and the conversation moves to Blocked on your phone.",
                       actionTitle: "Block") { [weak self] in
            guard let self else { return }
            if self.selectedConversationId == c.id { self.selectNeighbor(of: c.id) }
            self.conversationAction(c, "block", label: "block")
        }
    }

    func addToContacts(number: String, suggestedName: String) {
        presenter.close()
        let vc = ContactsAddContactViewController(number: number, suggestedName: suggestedName, service: contacts)
        presentSheet(vc)
    }

    /// Shows the result at once and undoes it if the hub or phone refuses.
    /// Local writes run off main: they can queue behind a sync page.
    func conversationAction(_ c: Conversation, _ action: String, label: String) {
        guard let api else { alerts.error(notConnected); return }
        let store = self.store
        let id = c.id
        Task { [weak self] in
            let old = try? await Task.detached(priority: .userInitiated) {
                try store?.updateConversationLocally(id: id) { c in
                    switch action {
                    case "mark_unread": c.unread = true; c.markedUnread = true
                    case "pin": c.pinned = true
                    case "unpin": c.pinned = false
                    case "mute": c.muted = true
                    case "unmute": c.muted = false
                    case "archive": c.status = "archived"
                    case "unarchive": c.status = "active"
                    case "delete": c.deleted = true
                    case "block": c.status = "blocked"
                    default: break
                    }
                }
            }.value
            do {
                try await api.conversationAction(id: id, action: action)
            } catch {
                if let old { _ = try? await Task.detached { try store?.restoreConversation(old) }.value }
                self?.alerts.error("Couldn't \(label): \(error.localizedDescription)", cause: error)
            }
        }
    }

    // MARK: Mark read (v1 rules)

    func markReadIfNeeded(conversationId: String) {
        guard let api, let store, env.isActive(), suppressAutoRead != conversationId else { return }
        // While Google isn't connected the banner already says so; retry when it reconnects.
        guard engine?.link == .live, engine?.hubStatus?.state == "connected" else { return }
        Task { [weak self] in
            let found = try? await Task.detached(priority: .userInitiated) {
                try store.latestIncomingMessageId(conversationId: conversationId)
            }.value
            guard let self, let latest = found ?? nil else { return }
            guard self.suppressAutoRead != conversationId, self.env.isActive() else { return }
            if self.conversation(id: conversationId)?.unread != true {
                // Google already has it as read: remember the baseline, only act on newer messages.
                if self.markedRead[conversationId] == nil { self.markedRead[conversationId] = latest; return }
                if self.markedRead[conversationId] == latest { return }
            }
            guard self.markReadInFlight[conversationId] != latest else { return }
            self.markedRead[conversationId] = latest
            await self.sendMarkRead(api: api, store: store, conversationId: conversationId, messageId: latest)
        }
    }

    private func sendMarkRead(api: APIClient, store: LocalStore, conversationId: String, messageId: String) async {
        markReadInFlight[conversationId] = messageId
        do {
            try await api.markRead(conversationId: conversationId, messageId: messageId)
            markReadInFlight[conversationId] = nil
            markReadFailures[conversationId] = nil
            notifier.clear(conversationId: conversationId)
            try? await Task.detached { try store.markReadLocally(conversationId: conversationId) }.value
        } catch {
            markReadInFlight[conversationId] = nil
            // Background bookkeeping: retry quietly (a dead connection after
            // sleep or a VPN switch usually recovers); only a persistent
            // failure is worth interrupting for.
            markedRead[conversationId] = nil
            let n = (markReadFailures[conversationId] ?? 0) + 1
            markReadFailures[conversationId] = n
            if n >= 4 {
                markReadFailures[conversationId] = nil
                Incidents.shared.report("Marking as read keeps failing", Incidents.code(error))
            } else {
                try? await Task.sleep(nanoseconds: UInt64(n) * 10_000_000_000)
                markReadIfNeeded(conversationId: conversationId)
            }
        }
    }

    /// Mark as Read from the menu or a notification (always, not just when needed).
    func markRead(_ c: Conversation) {
        guard let api, let store else { return }
        let id = c.id
        Task { [weak self] in
            let latest = await Task.detached(priority: .userInitiated) { () -> String? in
                (try? store.latestIncomingMessageId(conversationId: id)) ?? (try? store.latestMessageId(conversationId: id)) ?? nil
            }.value
            guard let self, let latest else { return }
            self.markedRead[id] = latest
            do {
                try await api.markRead(conversationId: id, messageId: latest)
                self.notifier.clear(conversationId: id)
                try? await Task.detached { try store.markReadLocally(conversationId: id) }.value
            } catch {
                self.markedRead[id] = nil
                self.alerts.error("Couldn't mark as read: \(error.localizedDescription)", cause: error)
            }
        }
    }

    // MARK: Message actions

    func react(to message: Message, emoji: String) {
        guard let api else { return }
        let me = conversation(id: message.conversationId)?.participants.first(where: \.isMe)?.id
            ?? (message.fromMe ? message.senderId : "me")
        let (action, result) = Reactions.toggle(emoji, in: message.reactions, me: me)
        let store = self.store
        let id = message.id
        Task { [weak self] in
            let old = try? await Task.detached(priority: .userInitiated) { try store?.setReactionsLocally(messageId: id, result) }.value
            do {
                try await api.react(messageId: id, emoji: emoji, action: action)
            } catch {
                if let old { _ = try? await Task.detached { try store?.setReactionsLocally(messageId: id, old) }.value }
                self?.alerts.error("Couldn't react: \(error.localizedDescription)", cause: error)
            }
        }
    }

    func reply(to message: Message) {
        guard let pane = pane(for: message.conversationId) else { return }
        pane.composer?.setReply(message, in: pane.thread.conversation ?? conversation(id: message.conversationId))
    }

    func retry(_ message: Message) {
        guard let api else { return }
        Task { [weak self] in
            do { try await api.retryMessage(id: message.id) }
            catch { self?.alerts.error("Couldn't resend: \(error.localizedDescription)", cause: error) }
        }
    }

    func deleteMessage(_ message: Message) {
        guard let api else { return }
        let run = { [weak self] in
            Task {
                do { try await api.deleteMessage(id: message.id) }
                catch { self?.alerts.error("Couldn't delete the message: \(error.localizedDescription)", cause: error) }
            }
            return
        }
        if message.isPending { run(); return }   // never reached the phone
        alerts.confirm(title: "Delete this message?",
                       message: "It's deleted from your phone and all your Macs. The other person keeps their copy.",
                       actionTitle: "Delete", action: run)
    }

    // MARK: Attachments

    /// Downloads the full attachment (once) and returns a file for it.
    func attachmentFile(_ message: Message, _ a: Attachment) async -> URL? {
        guard let mediaCache else { alerts.error(notConnected); return nil }
        do {
            guard let url = try await mediaCache.fileURL(path: APIClient.mediaPath(messageId: message.id, index: a.index),
                                                         fileName: a.name, mime: a.mime) else {
                // The hub's answer, not a fault: the phone or Google has no full file.
                alerts.notice("That attachment isn't available. If it's a photo sent from your phone, Google may only have a preview.")
                return nil
            }
            return url
        } catch {
            alerts.error("Couldn't get the attachment: \(error.localizedDescription)", cause: error)
            return nil
        }
    }

    /// Downloads (dev runs: the dev folder's Downloads, so they stay hermetic).
    static var downloadsDirectory: URL? {
        if let dev = DevEnv.dir { return dev.appendingPathComponent("Downloads", isDirectory: true) }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    func saveAttachment(_ message: Message, _ a: Attachment) {
        Task { [weak self] in
            guard let self, let src = await self.attachmentFile(message, a) else { return }
            guard let downloads = Self.downloadsDirectory else {
                self.alerts.error("Couldn't save to Downloads: the Downloads folder wasn't found.")
                return
            }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                Result {
                    try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
                    var dst = downloads.appendingPathComponent(src.lastPathComponent)
                    var n = 1
                    while FileManager.default.fileExists(atPath: dst.path) {
                        n += 1
                        let base = src.deletingPathExtension().lastPathComponent
                        dst = downloads.appendingPathComponent("\(base) \(n)").appendingPathExtension(src.pathExtension)
                    }
                    try FileManager.default.copyItem(at: src, to: dst)
                    return dst
                }
            }.value
            switch result {
            case .success(let dst): self.reveal(dst)
            case .failure(let error): self.alerts.error("Couldn't save to Downloads: \(error.localizedDescription)", cause: error)
            }
        }
    }

    func copyAttachment(_ message: Message, _ a: Attachment) {
        Task { [weak self] in
            guard let self, let src = await self.attachmentFile(message, a) else { return }
            let pb = self.pasteboard
            pb.clearContents()
            if a.kind == "image", let img = NSImage(contentsOf: src) {
                pb.writeObjects([img])
            } else {
                pb.writeObjects([src as NSURL])
            }
        }
    }

    func openAttachment(_ message: Message, _ a: Attachment) {
        Task { [weak self] in
            guard let self, let url = await self.attachmentFile(message, a) else { return }
            if let lab = self.env.lab {
                lab.recordOpened("quicklook \(url.lastPathComponent)")
                return
            }
            self.quickLook.show(url, from: self.windowController?.window)
        }
    }

    func copyText(_ text: String) {
        let pb = pasteboard
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// The general pasteboard; a private one in lab runs (never the user's clipboard).
    var pasteboard: NSPasteboard {
        env.lab == nil ? .general : NSPasteboard(name: NSPasteboard.Name("\(DevEnv.appIdentifier).lab"))
    }

    // MARK: Composer

    func send(text: String, conversationId: String, replyToId: String?) async -> Bool {
        guard let api else { alerts.error(notConnected); return false }
        do {
            _ = try await api.send(conversationId: conversationId, text: text, replyToId: replyToId)
            drafts.setDraft("", for: conversationId)
            if composing { setSelection(conversationId, updateSidebar: true) }
            return true
        } catch {
            alerts.error("Couldn't send: \(error.localizedDescription)", cause: error)
            return false
        }
    }

    func sendFiles(_ urls: [URL], conversationId: String, caption: String?) {
        guard let api else { alerts.error(notConnected); return }
        if composing { setSelection(conversationId, updateSidebar: true) }
        Task { [weak self] in
            for (i, url) in urls.enumerated() {
                do {
                    _ = try await api.sendMedia(conversationId: conversationId, fileURL: url, caption: i == 0 ? caption : nil)
                } catch {
                    self?.alerts.error("Couldn't send \(url.lastPathComponent): \(error.localizedDescription)", cause: error)
                }
            }
        }
    }

    /// Sends the first message of a conversation that doesn't exist yet: the
    /// phone finds or creates it, then the text and files go there and the
    /// pane switches to that conversation.
    func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool {
        guard let api else { alerts.error(notConnected); return false }
        guard !recipients.isEmpty else { return false }
        let id: String
        do {
            id = try await api.createConversation(numbers: recipients.map(\.number), name: recipients.count > 1 ? groupName : "")
        } catch {
            alerts.error("Couldn't start the conversation: \(error.localizedDescription)", cause: error)
            return false
        }
        if !text.isEmpty && files.isEmpty {
            do {
                _ = try await api.send(conversationId: id, text: text, replyToId: nil)
            } catch {
                setSelection(id, updateSidebar: true)
                alerts.error("Conversation started, but the message couldn't be sent: \(error.localizedDescription)", cause: error)
                return true
            }
        }
        setSelection(id, updateSidebar: true)
        if !files.isEmpty { sendFiles(files, conversationId: id, caption: text.isEmpty ? nil : text) }
        return true
    }

    func typingPing(conversationId: String) {
        guard let api else { return }
        let now = Date()
        if let last = lastTypingPing[conversationId], now.timeIntervalSince(last) < 5 { return }
        lastTypingPing[conversationId] = now
        Task { try? await api.typing(conversationId: conversationId) }   // best-effort indicator only
    }

    func stageFiles(_ urls: [URL], conversationId: String) {
        pane(for: conversationId)?.stage(urls)
    }

    // MARK: Hub / session

    func openSettings() { showSettings() }

    /// Opens the pairing sheet without starting anything.
    func openPairing() {
        pairing.error = nil
        presentPairing()
    }

    func reclaim() { hubAction("Use Relay here") { try await $0.reclaim() } }
    func resync() { hubAction("Resync") { try await $0.resync() } }
    func unpair() { hubAction("Unpair") { try await $0.unpair() } }

    func hubAction(_ name: String, _ body: @escaping (APIClient) async throws -> Void) {
        guard let api else { alerts.error(notConnected); return }
        Task { [weak self] in
            do {
                try await body(api)
                await self?.engine?.refreshStatus()
            } catch {
                self?.alerts.error("\(name) failed: \(error.localizedDescription)", cause: error)
            }
        }
    }
}
