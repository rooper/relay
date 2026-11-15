import AppKit
import RelayCore

/// New Message, the way Messages does it (v1 NewMessageView, in AppKit): a
/// "To:" line that finds people by name or number as you type, and below it
/// either the conversation you already have with them (from `embedThread`)
/// or an empty area whose composer sends the first message (`sendNew`).
///
/// People search and the existing-conversation lookup run off main through
/// PeopleProviding; results for anything but the latest input are dropped.
@MainActor
public final class NewMessageViewController: NSViewController, NSTextFieldDelegate {
    static let debounceNanos: UInt64 = 80_000_000
    static let groupRowHeight: CGFloat = 34

    private let people: PeopleProviding
    private let actions: RelayActions
    private let media: MediaProviding
    private let embedThread: @MainActor (Conversation?) -> NSViewController?

    /// People in the To: line, in order.
    public private(set) var recipients: [Person] = []
    /// What the suggestion list shows (search results + the typed number).
    public private(set) var suggestions: [Person] = []
    public private(set) var highlightedSuggestion = 0
    /// The existing conversation with exactly `recipients`, once looked up.
    public private(set) var matchedConversation: Conversation?
    /// What `embedThread` returned for `matchedConversation` (nil: empty area).
    public private(set) var embeddedController: NSViewController?
    /// How many times `embedThread` was called (the lab checks swaps).
    public private(set) var embedCount = 0
    /// "Existing conversation · RCS" / "New group" / "" (v1 navigation subtitle).
    public private(set) var subtitle = ""
    public var onSubtitleChange: ((String) -> Void)?
    /// A visible error from sending ("Add someone in the To: line first.").
    public private(set) var sendError: String?

    private let root = ComposeLayoutView()
    private let recipientsView = ComposeRecipientsView()
    private let divider1 = NSBox()
    private let divider2 = NSBox()
    private let composerDivider = NSBox()
    private let groupRow = ComposeLayoutView()
    private let groupLabel = ComposeStyle.label("Group name:", size: 13, color: .secondaryLabelColor)
    private let groupField = NSTextField()
    private let emptyHint = ComposeStyle.label("", size: 12, color: .secondaryLabelColor)
    private let emptyLoading = ComposeStyle.label("Loading contacts…", size: 11, color: .tertiaryLabelColor)
    private let contactsErrorLabel = NSTextField(wrappingLabelWithString: "")
    private let sendErrorLabel = ComposeStyle.label("", size: 11, color: .systemRed)
    private let suggestionList: ComposeSuggestionList
    private var contactsErrorSize = NSSize.zero

    private var query = ""
    private var toFocused = false
    private var found: [Person] = []
    /// The query `found` belongs to; differs from `query` while a search is in flight.
    private var resultsQuery = ""
    private var pendingCommit = false
    private var searchTask: Task<Void, Never>?
    private var searchGen = 0
    private var lookupTask: Task<Void, Never>?
    private var lookupGen = 0
    private var embedResolved = false
    private var peopleSub: FeedSubscription?
    private var peopleState = PeopleSnapshot.empty
    private var pendingFocus = false

    /// The composer at the bottom (New Message mode → `actions.sendNew`).
    public private(set) lazy var composer: ComposerViewController = {
        let c = ComposerViewController(mode: .newMessage(onSend: { [weak self] text, files in
            guard let self else { return false }
            return await self.sendNew(text: text, files: files)
        }), actions: actions, drafts: nil)
        c.escapeHandler = { [weak self] in self?.actions.cancelNewMessage() }
        return c
    }()

    /// The To: text field (focus, and typing in the lab).
    public var recipientField: NSTextField { recipientsView.field }
    public var groupName: String { groupField.stringValue }
    public var isGroupNameVisible: Bool { recipients.count > 1 && matchedConversation == nil }
    public var areSuggestionsVisible: Bool { !suggestionList.isHidden }
    /// The chip selected by a click (Delete removes it).
    public var selectedRecipientIndex: Int? { recipientsView.selectedIndex }

    public init(people: PeopleProviding, actions: RelayActions, media: MediaProviding,
                embedThread: @escaping @MainActor (Conversation?) -> NSViewController?) {
        self.people = people
        self.actions = actions
        self.media = media
        self.embedThread = embedThread
        suggestionList = ComposeSuggestionList(media: media)
        super.init(nibName: nil, bundle: nil)
        title = "New Message"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: View

    public override func loadView() {
        root.onLayout = { [weak self] in self?.layoutContent() }
        root.wantsLayer = true
        view = root

        recipientsView.field.delegate = self
        recipientsView.field.onFocus = { [weak self] in self?.setToFocused(true) }
        recipientsView.onSelectChip = { [weak self] i in self?.selectChip(i) }
        recipientsView.onRemoveChip = { [weak self] i in
            guard let self, self.recipients.indices.contains(i) else { return }
            self.remove(self.recipients[i])
        }
        recipientsView.onDeleteSelected = { [weak self] in
            guard let self, let i = self.recipientsView.selectedIndex, self.recipients.indices.contains(i) else { return }
            self.remove(self.recipients[i])
        }
        recipientsView.onLeaveChips = { [weak self] typed in
            guard let self else { return }
            self.recipientsView.selectedIndex = nil
            self.focusRecipients()
            if let typed { self.recipientsView.field.currentEditor()?.insertText(typed) }
        }

        for d in [divider1, divider2, composerDivider] { d.boxType = .separator }

        groupField.isBordered = false
        groupField.drawsBackground = false
        groupField.focusRingType = .none
        groupField.font = .systemFont(ofSize: 13)
        groupField.placeholderString = "Optional"
        groupField.cell?.usesSingleLineMode = true
        groupField.cell?.isScrollable = true
        groupField.delegate = self
        groupField.identifier = NSUserInterfaceItemIdentifier("compose.groupName")
        groupField.setAccessibilityLabel("Group name")
        groupRow.addSubview(groupLabel)
        groupRow.addSubview(groupField)
        let groupLabelWidth = ceil(groupLabel.fittingSize.width)
        groupRow.onLayout = { [weak self] in
            guard let self else { return }
            let h = self.groupRow.bounds.height
            self.groupLabel.frame = NSRect(x: 14, y: (h - 17) / 2, width: groupLabelWidth, height: 17)
            let x = 14 + groupLabelWidth + 6
            self.groupField.frame = NSRect(x: x, y: (h - 18) / 2, width: max(0, self.groupRow.bounds.width - x - 14), height: 18)
        }

        emptyHint.alignment = .center
        emptyLoading.alignment = .center
        contactsErrorLabel.font = .systemFont(ofSize: 11)
        contactsErrorLabel.textColor = .systemOrange
        contactsErrorLabel.alignment = .center
        contactsErrorLabel.isSelectable = true
        contactsErrorLabel.identifier = NSUserInterfaceItemIdentifier("compose.contactsError")
        sendErrorLabel.isSelectable = true
        sendErrorLabel.identifier = NSUserInterfaceItemIdentifier("compose.sendError")

        suggestionList.onPick = { [weak self] i in
            guard let self, self.suggestions.indices.contains(i) else { return }
            self.add(self.suggestions[i])
        }
        suggestionList.onHover = { [weak self] i in
            guard let self, i != self.highlightedSuggestion else { return }
            self.highlightedSuggestion = i
            self.refreshSuggestions()
        }
        suggestionList.isHidden = true

        addChild(composer)
        composer.onPreferredHeightChange = { [weak self] _ in self?.root.needsLayout = true }

        for v in [recipientsView, divider1, groupRow, divider2, emptyHint, emptyLoading, contactsErrorLabel,
                  composerDivider, sendErrorLabel, composer.view, suggestionList] as [NSView] {
            root.addSubview(v)
        }

        peopleState = people.current
        peopleSub = people.subscribe { [weak self] snap in self?.peopleChanged(snap) }
        applyMatch(nil)
        refreshChrome()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        people.refresh()
        pendingFocus = false
        focusRecipients()
    }

    public override func cancelOperation(_ sender: Any?) {
        actions.cancelNewMessage()
    }

    private var composerVisible: Bool { matchedConversation == nil }

    private func layoutContent() {
        let w = root.bounds.width, h = root.bounds.height
        guard w > 0 else { return }
        let toH = recipientsView.height(forWidth: w)
        recipientsView.frame = NSRect(x: 0, y: 0, width: w, height: toH)
        var y = toH
        divider1.frame = NSRect(x: 0, y: y, width: w, height: 1)
        y += 1
        groupRow.isHidden = !isGroupNameVisible
        divider2.isHidden = groupRow.isHidden
        if !groupRow.isHidden {
            groupRow.frame = NSRect(x: 0, y: y, width: w, height: Self.groupRowHeight)
            y += Self.groupRowHeight
            divider2.frame = NSRect(x: 0, y: y, width: w, height: 1)
            y += 1
        }
        let bodyTop = y
        var bottom = h
        composer.view.isHidden = !composerVisible
        composerDivider.isHidden = !composerVisible
        sendErrorLabel.isHidden = !composerVisible || sendError == nil
        if composerVisible {
            let ch = composer.preferredHeight
            composer.view.frame = NSRect(x: 0, y: h - ch, width: w, height: ch)
            composerDivider.frame = NSRect(x: 0, y: h - ch - 1, width: w, height: 1)
            bottom = h - ch - 1
            if !sendErrorLabel.isHidden {
                sendErrorLabel.frame = NSRect(x: 18, y: bottom - 20, width: max(0, w - 36), height: 16)
                bottom -= 22
            }
        }
        let body = NSRect(x: 0, y: bodyTop, width: w, height: max(0, bottom - bodyTop))
        if let e = embeddedController { e.view.frame = body }
        // Empty state, centred in the body (sizes were measured when the text changed).
        let showEmpty = embeddedController == nil
        emptyHint.isHidden = !showEmpty
        emptyLoading.isHidden = !showEmpty || !peopleState.loading
        contactsErrorLabel.isHidden = !showEmpty || peopleState.error == nil
        if showEmpty {
            let errW = min(contactsErrorSize.width, max(0, w - 40))
            var stackH: CGFloat = 17
            if !emptyLoading.isHidden { stackH += 6 + 15 }
            if !contactsErrorLabel.isHidden { stackH += 8 + contactsErrorSize.height }
            var sy = body.midY - stackH / 2
            emptyHint.frame = NSRect(x: 20, y: sy, width: max(0, w - 40), height: 17)
            sy += 17
            if !emptyLoading.isHidden {
                emptyLoading.frame = NSRect(x: 20, y: sy + 6, width: max(0, w - 40), height: 15)
                sy += 21
            }
            if !contactsErrorLabel.isHidden {
                contactsErrorLabel.frame = NSRect(x: (w - errW) / 2, y: sy + 8, width: errW, height: contactsErrorSize.height)
            }
        }
        if !suggestionList.isHidden {
            let lw = min(ComposeSuggestionList.width, max(0, w - 54))
            suggestionList.frame = NSRect(x: 40, y: toH + 2, width: lw, height: suggestionList.preferredHeight)
        }
    }

    // MARK: Focus

    /// Puts the caret at the end of the To: field.
    public func focusRecipients() {
        guard let w = view.window else {
            pendingFocus = true
            return
        }
        recipientsView.selectedIndex = nil
        let f = recipientsView.field
        if f.currentEditor() == nil { w.makeFirstResponder(f) }
        if let ed = f.currentEditor() {
            ed.selectedRange = NSRange(location: (f.stringValue as NSString).length, length: 0)
        }
    }

    private func setToFocused(_ on: Bool) {
        guard toFocused != on else { return }
        toFocused = on
        if on { recipientsView.selectedIndex = nil }
        refreshSuggestions()
    }

    private func selectChip(_ i: Int) {
        guard recipients.indices.contains(i) else { return }
        recipientsView.selectedIndex = i
        view.window?.makeFirstResponder(recipientsView)
        // makeFirstResponder ends the field's editing; keep the selection.
        recipientsView.selectedIndex = i
    }

    // MARK: Recipients

    /// Replaces the To: line (e.g. "New Message to this person").
    public func setRecipients(_ list: [Person]) {
        var seen = Set<String>()
        recipients = list.filter { seen.insert($0.id).inserted }
        recipientsChanged()
    }

    /// Adds someone to the To: line (no duplicates) and clears the typed text.
    public func addRecipient(_ person: Person) { add(person) }

    private func add(_ person: Person) {
        if !recipients.contains(where: { $0.id == person.id }) { recipients.append(person) }
        resetQuery()
        recipientsChanged()
        focusRecipients()
    }

    private func remove(_ person: Person) {
        recipients.removeAll { $0.id == person.id }
        recipientsChanged()
        focusRecipients()
    }

    private func resetQuery() {
        query = ""
        recipientsView.field.stringValue = ""
        highlightedSuggestion = 0
        found = []
        resultsQuery = ""
        pendingCommit = false
        searchTask?.cancel()
        searchGen &+= 1
    }

    private func recipientsChanged() {
        guard isViewLoaded else { return }
        recipientsView.setRecipients(recipients)
        recipientsView.field.placeholderString = recipients.isEmpty ? "Name or phone number" : ""
        if !recipients.isEmpty, sendError != nil { sendError = nil }
        lookupMatch()
        refreshSuggestions()
        refreshChrome()
    }

    // MARK: Search (off main, debounced, latest wins)

    private func setQuery(_ s: String) {
        guard s != query else { return }
        query = s
        highlightedSuggestion = 0
        pendingCommit = false
        runSearch(debounce: true)
        refreshSuggestions()
    }

    private func runSearch(debounce: Bool) {
        searchGen &+= 1
        let gen = searchGen
        searchTask?.cancel()
        let q = query
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else {
            found = []
            resultsQuery = q
            refreshSuggestions()
            return
        }
        let excluding = Set(recipients.map(\.id))
        let people = self.people
        searchTask = Task { [weak self] in
            if debounce { try? await Task.sleep(nanoseconds: Self.debounceNanos) }
            if Task.isCancelled { return }
            let result = await people.search(q, excluding: excluding)
            guard let self, gen == self.searchGen else { return }   // stale
            self.found = result
            self.resultsQuery = q
            self.refreshSuggestions()
            if self.pendingCommit {
                self.pendingCommit = false
                _ = self.commitQuery()
            }
        }
    }

    private var resultsAreCurrent: Bool { resultsQuery == query }

    private func computeSuggestions() -> [Person] {
        var list = found.filter { p in !recipients.contains { $0.id == p.id } }
        if PhoneNumber.looksLikeNumber(query) {
            let typed = Person(name: "", number: PhoneNumber.cleaned(query),
                               formattedNumber: query.trimmingCharacters(in: .whitespaces))
            if !list.contains(where: { $0.id == typed.id }) && !recipients.contains(where: { $0.id == typed.id }) {
                list.append(typed)
            }
        }
        return list
    }

    private func refreshSuggestions() {
        guard isViewLoaded else { return }
        suggestions = computeSuggestions()
        if highlightedSuggestion >= suggestions.count { highlightedSuggestion = max(0, suggestions.count - 1) }
        let hasQuery = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let show = toFocused && hasQuery && (!suggestions.isEmpty || resultsAreCurrent)
        if show {
            let empty = peopleState.loading ? "Loading contacts…"
                : "No one matches “\(query)”. Type a phone number to text it."
            suggestionList.set(people: suggestions, highlighted: highlightedSuggestion, emptyText: empty)
        }
        if suggestionList.isHidden == show { suggestionList.isHidden = !show }
        root.needsLayout = true
    }

    /// Adds the highlighted suggestion (or the typed number). False if there's nothing to add.
    private func commitQuery() -> Bool {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if !resultsAreCurrent {
            // The search for this text is still running: commit when it lands.
            pendingCommit = true
            runSearch(debounce: false)
            return true
        }
        let list = suggestions
        guard !list.isEmpty else { return false }
        add(list[min(highlightedSuggestion, list.count - 1)])
        return true
    }

    // MARK: NSTextFieldDelegate

    public func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === recipientsView.field else { return }
        let f = recipientsView.field
        var s = f.stringValue
        if s.hasSuffix(",") || s.hasSuffix(";") {
            s.removeLast()
            f.stringValue = s
            setQuery(s)
            _ = commitQuery()
            return
        }
        setQuery(s)
    }

    public func controlTextDidBeginEditing(_ obj: Notification) {
        if (obj.object as? NSTextField) === recipientsView.field { setToFocused(true) }
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        if (obj.object as? NSTextField) === recipientsView.field { setToFocused(false) }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if control === groupField {
            switch sel {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                composer.focus()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                actions.cancelNewMessage()
                return true
            default:
                return false
            }
        }
        guard control === recipientsView.field else { return false }
        switch sel {
        case #selector(NSResponder.moveDown(_:)):
            guard areSuggestionsVisible, !suggestions.isEmpty else { return false }
            highlightedSuggestion = min(highlightedSuggestion + 1, suggestions.count - 1)
            refreshSuggestions()
            return true
        case #selector(NSResponder.moveUp(_:)):
            guard areSuggestionsVisible, !suggestions.isEmpty else { return false }
            highlightedSuggestion = max(highlightedSuggestion - 1, 0)
            refreshSuggestions()
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            if commitQuery() { return true }
            // Nothing typed: Return/Tab moves on to the message.
            if query.trimmingCharacters(in: .whitespaces).isEmpty && !recipients.isEmpty {
                composer.focus()
                return true
            }
            return !query.isEmpty   // swallow Return on unmatched text rather than beep
        case #selector(NSResponder.cancelOperation(_:)):
            if !query.isEmpty {
                resetQuery()
                refreshSuggestions()
                return true
            }
            actions.cancelNewMessage()
            return true
        case #selector(NSResponder.deleteBackward(_:)):
            guard textView.string.isEmpty, let last = recipients.last else { return false }
            remove(last)
            return true
        default:
            return false
        }
    }

    // MARK: Existing conversation

    private func lookupMatch() {
        lookupGen &+= 1
        let gen = lookupGen
        lookupTask?.cancel()
        let list = recipients
        guard !list.isEmpty else {
            applyMatch(nil)
            return
        }
        // The old match is wrong for the new recipients: drop it now rather than
        // leave its thread (and composer) up until the lookup answers.
        if matchedConversation != nil { applyMatch(nil) }
        let people = self.people
        lookupTask = Task { [weak self] in
            let c = await people.conversation(with: list)
            guard let self, gen == self.lookupGen else { return }   // recipients changed meanwhile
            self.applyMatch(c)
        }
    }

    private func applyMatch(_ c: Conversation?) {
        let changed = c?.id != matchedConversation?.id
        matchedConversation = c
        if changed || !embedResolved {
            embedResolved = true
            if let old = embeddedController {
                old.view.removeFromSuperview()
                old.removeFromParent()
            }
            embeddedController = nil
            embedCount += 1
            if let vc = embedThread(c) {
                addChild(vc)
                root.addSubview(vc.view, positioned: .below, relativeTo: composerDivider)
                embeddedController = vc
            }
        }
        refreshChrome()
    }

    // MARK: Chrome (subtitle, empty state, errors)

    private func refreshChrome() {
        guard isViewLoaded else { return }
        let sub: String
        if let m = matchedConversation {
            sub = m.isRCS ? "Existing conversation · RCS" : "Existing conversation · SMS"
        } else if recipients.count > 1 {
            sub = "New group"
        } else {
            sub = ""
        }
        if sub != subtitle {
            subtitle = sub
            onSubtitleChange?(sub)
        }
        if recipients.isEmpty {
            emptyHint.stringValue = "Type a name or phone number above."
        } else if recipients.count == 1, let first = recipients.first {
            emptyHint.stringValue = "New conversation with \(first.label)"
        } else {
            emptyHint.stringValue = "New group with \(recipients.count) people"
        }
        let errText = peopleState.error.map { "\($0)\nPeople from your conversations are still searchable." } ?? ""
        if contactsErrorLabel.stringValue != errText {
            contactsErrorLabel.stringValue = errText
            contactsErrorLabel.preferredMaxLayoutWidth = 420
            contactsErrorSize = errText.isEmpty ? .zero : contactsErrorLabel.fittingSize
            contactsErrorSize.width = min(420, ceil(contactsErrorSize.width))
            contactsErrorSize.height = ceil(contactsErrorSize.height)
        }
        sendErrorLabel.stringValue = sendError ?? ""
        root.needsLayout = true
    }

    private func peopleChanged(_ snap: PeopleSnapshot) {
        let peopleChanged = snap.people.count != peopleState.people.count || snap.people != peopleState.people
        peopleState = snap
        if peopleChanged {
            if !query.trimmingCharacters(in: .whitespaces).isEmpty { runSearch(debounce: false) }
            if !recipients.isEmpty { lookupMatch() }
        }
        refreshSuggestions()
        refreshChrome()
    }

    // MARK: Sending

    private func sendNew(text: String, files: [URL]) async -> Bool {
        guard !recipients.isEmpty else {
            sendError = "Add someone in the To: line first."
            refreshChrome()
            return false
        }
        sendError = nil
        refreshChrome()
        let name = recipients.count > 1 ? groupField.stringValue.trimmingCharacters(in: .whitespaces) : ""
        return await actions.sendNew(to: recipients, groupName: name, text: text, files: files)
    }
}
