import AppKit
import RelayCore

/// "Add to Contacts…" sheet: saves a phone number to Google Contacts as a new
/// contact, or adds it to an existing one. Shows Connect first when the
/// account isn't connected, and says so plainly when the build has no OAuth
/// client. Present it with `presentAsSheet`; it dismisses itself when done
/// and then calls `onFinish` (the saved contact, or nil when cancelled).
///
/// Laid out by frame (no Auto Layout): panes measure their height for the
/// fixed width, and `preferredContentSize` follows, so the sheet resizes
/// when the mode changes or an error appears.
@MainActor
public final class ContactsAddContactViewController: NSViewController, NSTextFieldDelegate, NSSearchFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate {
    public enum Mode: Equatable, Sendable {
        /// Not connected (signed out, signing in, error, not configured).
        case connect
        case newContact
        case existing
    }

    /// Called once, after the sheet dismissed itself: the created/updated contact, or nil.
    public var onFinish: (@MainActor (GoogleContact?) -> Void)?
    public let service: GoogleContactsService
    public private(set) var mode: Mode = .connect
    /// The query the Add to Existing list currently shows results for.
    public private(set) var appliedQuery = ""
    /// Rows in the Add to Existing list.
    public var resultCount: Int { results.count }
    /// True while a save is in flight.
    public var isSaving: Bool { saving }

    static let width: CGFloat = 460
    private static let margin: CGFloat = 20
    private static let listHeight: CGFloat = 240

    private let initialNumber: String
    private let suggestedName: String
    private var subscription: FeedSubscription?
    private var wantsExisting = false
    private var saving = false
    private var finished = false
    private var connectError: String?
    private var formError: String?
    private var existingError: String?
    private var results: [GoogleContact] = []
    /// The query `results` belong to; nil until the list has loaded once.
    private var resultsQuery: String?
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var shownIndex: GoogleContactsIndex?
    private var activePane: ContactsPaneView?
    private var builtPanes: Set<ObjectIdentifier> = []
    private var focusScheduled = false

    // Controls are lazy: opening the sheet creates only the shown pane's views.
    // Connect pane
    private lazy var connectPane = ContactsPaneView()
    private lazy var connectIcon = NSImageView()
    private lazy var connectTitle = NSTextField(labelWithString: "Add to Google Contacts")
    private lazy var connectNumber = NSTextField(labelWithString: "")
    private lazy var connectBody = NSTextField(wrappingLabelWithString: "")
    private lazy var connectErrorLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var connectSpinner = NSProgressIndicator()
    private lazy var connectCancel = NSButton(title: "Cancel", target: nil, action: nil)
    private lazy var connectButton = NSButton(title: "Connect Google Contacts…", target: nil, action: nil)

    // New contact pane
    private lazy var formPane = ContactsPaneView()
    private lazy var formTitle = NSTextField(labelWithString: "Add to Google Contacts")
    private lazy var formSubtitle = NSTextField(wrappingLabelWithString: "")
    private lazy var phoneLabel = NSTextField(labelWithString: "Phone:")
    private lazy var firstLabel = NSTextField(labelWithString: "First:")
    private lazy var lastLabel = NSTextField(labelWithString: "Last:")
    private lazy var companyLabel = NSTextField(labelWithString: "Company:")
    private lazy var numberField = NSTextField(string: "")
    private lazy var formLabelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var firstField = NSTextField(string: "")
    private lazy var lastField = NSTextField(string: "")
    private lazy var companyField = NSTextField(string: "")
    private lazy var formDuplicateIcon = NSImageView()
    private lazy var formDuplicate = NSTextField(wrappingLabelWithString: "")
    private lazy var formErrorLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var formSpinner = NSProgressIndicator()
    private lazy var existingButton = NSButton(title: "Add to Existing Contact…", target: nil, action: nil)
    private lazy var formCancel = NSButton(title: "Cancel", target: nil, action: nil)
    private lazy var saveButton = NSButton(title: "Save", target: nil, action: nil)

    // Existing contact pane
    private lazy var existingPane = ContactsPaneView()
    private lazy var existingTitle = NSTextField(labelWithString: "Add to Existing Contact")
    private lazy var existingSubtitle = NSTextField(wrappingLabelWithString: "")
    private lazy var labelCaption = NSTextField(labelWithString: "Label:")
    private lazy var existingLabelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var existingDuplicateIcon = NSImageView()
    private lazy var existingDuplicate = NSTextField(wrappingLabelWithString: "")
    private lazy var searchField = NSSearchField()
    private lazy var table = NSTableView()
    private lazy var tableScroll = NSScrollView()
    private lazy var emptyLabel = NSTextField(labelWithString: "")
    private lazy var existingErrorLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var existingSpinner = NSProgressIndicator()
    private lazy var newContactButton = NSButton(title: "New Contact…", target: nil, action: nil)
    private lazy var existingCancel = NSButton(title: "Cancel", target: nil, action: nil)
    private lazy var addButton = NSButton(title: "Add", target: nil, action: nil)

    public init(number: String, suggestedName: String, service: GoogleContactsService) {
        self.initialNumber = number
        self.suggestedName = suggestedName
        self.service = service
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - View

    public override func loadView() {
        let root = ContactsSheetRootView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 200))
        root.onWindow = { [weak self] in self?.focusFirstField() }
        view = root
        numberField.stringValue = initialNumber
        let (first, last) = Self.split(suggestedName)
        firstField.stringValue = first
        lastField.stringValue = last
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        subscription = service.subscribe { [weak self] snap in self?.apply(snap) }
        apply(service.current)
        service.syncIfStale()
    }

    public override func cancelOperation(_ sender: Any?) { cancel() }

    /// "Ann Fake" → ("Ann", "Fake"); numbers and blanks → ("", "").
    static func split(_ name: String) -> (String, String) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !PhoneNumber.looksLikeNumber(t) else { return ("", "") }
        guard let space = t.firstIndex(of: " ") else { return (t, "") }
        return (String(t[..<space]), t[space...].trimmingCharacters(in: .whitespaces))
    }

    // MARK: - Public actions (buttons; also used by lab scenarios)

    public func showExisting() {
        wantsExisting = true
        existingError = nil
        render()
        // The list fills in the next turn, so building the pane and loading
        // rows never share one main-thread work item.
        Task { @MainActor [weak self] in
            guard let self, self.mode == .existing, self.resultsQuery == nil else { return }
            self.runSearch()
        }
    }

    public func showNewContact() {
        wantsExisting = false
        formError = nil
        render()
        focusFirstField()
    }

    // MARK: - State

    private func apply(_ snap: GoogleContactsSnapshot) {
        if snap.index !== shownIndex {
            shownIndex = snap.index
            if mode == .existing, resultsQuery != nil { runSearch() }
        }
        render()
    }

    private func render() {
        let snap = service.current
        let newMode: Mode = snap.isConnected ? (wantsExisting ? .existing : .newContact) : .connect
        let changed = newMode != mode || activePane == nil
        mode = newMode
        let pane = newMode == .connect ? connectPane : newMode == .newContact ? formPane : existingPane
        buildIfNeeded(pane)
        switch newMode {
        case .connect: renderConnect(snap)
        case .newContact: renderForm(snap)
        case .existing: renderExisting(snap)
        }
        if changed { show(pane) }
        updateSize()
        if changed, newMode != .connect { focusFirstField() }
    }

    /// Panes are built the first time they're shown (opening the sheet only
    /// pays for the one it shows).
    private func buildIfNeeded(_ pane: ContactsPaneView) {
        guard builtPanes.insert(ObjectIdentifier(pane)).inserted else { return }
        if pane === connectPane { buildConnectPane() }
        else if pane === formPane { buildFormPane() }
        else if pane === existingPane { buildExistingPane() }
    }

    private func show(_ pane: ContactsPaneView) {
        guard pane !== activePane else { return }
        activePane?.removeFromSuperview()   // removed, so its key equivalents can't fire
        activePane = pane
        pane.frame = view.bounds
        pane.autoresizingMask = [.width, .height]
        view.addSubview(pane)
    }

    /// Measures the active pane and sizes the view (and the sheet) to it.
    private func updateSize() {
        guard let pane = activePane else { return }
        let size = NSSize(width: Self.width, height: ceil(pane.height(for: Self.width)))
        if view.frame.size != size { view.setFrameSize(size) }
        if preferredContentSize != size { preferredContentSize = size }
        pane.needsLayout = true
    }

    /// Focus moves in its own turn (the field editor is set up then, not
    /// while the sheet is being built).
    private func focusFirstField() {
        guard !focusScheduled else { return }
        focusScheduled = true
        Task { @MainActor [weak self] in
            self?.focusScheduled = false
            self?.focusNow()
        }
    }

    private func focusNow() {
        guard let window = view.window else { return }
        switch mode {
        case .newContact:
            let target = firstField.stringValue.isEmpty ? firstField : (PhoneNumber.key(numberField.stringValue).isEmpty ? numberField : firstField)
            window.makeFirstResponder(target)
        case .existing:
            window.makeFirstResponder(searchField)
        case .connect:
            break
        }
    }

    private func renderConnect(_ snap: GoogleContactsSnapshot) {
        connectNumber.stringValue = numberField.stringValue
        setSpinner(connectSpinner, false)
        connectCancel.isHidden = false
        connectButton.isEnabled = true
        connectButton.title = "Connect Google Contacts…"
        connectButton.action = #selector(connect)
        connectButton.keyEquivalent = "\r"
        var error: String? = connectError
        switch snap.state {
        case .notConfigured(let message):
            connectBody.stringValue = message
            connectButton.isEnabled = false
        case .signedOut:
            connectBody.stringValue = "Connect your Google account to save numbers to Google Contacts. They sync to your phone, and all your contacts show up in New Message."
        case .signingIn:
            connectBody.stringValue = "Finish signing in to Google in your browser…"
            setSpinner(connectSpinner, true)
            // One way out while waiting: stop the sign-in (the sheet stays open).
            connectCancel.isHidden = true
            connectButton.title = "Cancel Sign-In"
            connectButton.action = #selector(cancelSignIn)
            connectButton.keyEquivalent = "\u{1b}"
        case .error(let message):
            connectBody.stringValue = "Connect your Google account to save numbers to Google Contacts."
            error = message
        case .connected:
            break
        }
        if error == nil, let e = snap.error, !snap.isConnected { error = e }
        setError(connectErrorLabel, error)
    }

    private func renderForm(_ snap: GoogleContactsSnapshot) {
        formSubtitle.stringValue = Self.subtitle(for: snap)
        if let dup = service.contact(forNumber: numberField.stringValue) {
            setDuplicate(formDuplicate, formDuplicateIcon, "Already in your contacts as \(dup.label).")
        } else {
            setDuplicate(formDuplicate, formDuplicateIcon, nil)
        }
        saveButton.isEnabled = draft.problem == nil && !saving
        for f in [numberField, firstField, lastField, companyField] { f.isEnabled = !saving }
        formLabelPopup.isEnabled = !saving
        existingButton.isEnabled = !saving
        setSpinner(formSpinner, saving)
        setError(formErrorLabel, formError ?? snap.error)
    }

    private func renderExisting(_ snap: GoogleContactsSnapshot) {
        let number = numberField.stringValue
        let key = PhoneNumber.key(number)
        existingSubtitle.stringValue = "Adds \(number) to the contact you pick."
        let selected = selectedContact
        let selectedHasIt = selected?.hasNumber(key: key) ?? false
        if let selected, selectedHasIt {
            setDuplicate(existingDuplicate, existingDuplicateIcon, "\(selected.label) already has this number.")
        } else if let dup = service.contact(forNumber: number) {
            setDuplicate(existingDuplicate, existingDuplicateIcon, "Already in your contacts as \(dup.label).")
        } else {
            setDuplicate(existingDuplicate, existingDuplicateIcon, nil)
        }
        addButton.isEnabled = selected != nil && !selectedHasIt && !saving && key.count >= 3
        searchField.isEnabled = !saving
        table.isEnabled = !saving
        existingLabelPopup.isEnabled = !saving
        newContactButton.isEnabled = !saving
        setSpinner(existingSpinner, saving)
        if resultsQuery == nil {
            emptyLabel.isHidden = true   // loading (next turn)
        } else if results.isEmpty {
            emptyLabel.isHidden = false
            if snap.count == 0 {
                emptyLabel.stringValue = snap.syncing ? "Downloading your contacts…" : "No contacts yet."
            } else {
                emptyLabel.stringValue = "No contacts match “\(appliedQuery)”."
            }
        } else {
            emptyLabel.isHidden = true
        }
        setError(existingErrorLabel, existingError ?? snap.error)
    }

    private static func subtitle(for snap: GoogleContactsSnapshot) -> String {
        if case .connected(let email) = snap.state, !email.isEmpty {
            return "Saves to Google Contacts for \(email) and syncs to your phone."
        }
        return "Saves to Google Contacts and syncs to your phone."
    }

    private var draft: GoogleContactDraft {
        GoogleContactDraft(givenName: firstField.stringValue, familyName: lastField.stringValue,
                           company: companyField.stringValue, number: numberField.stringValue,
                           label: Self.label(formLabelPopup))
    }

    private var selectedContact: GoogleContact? {
        let row = table.selectedRow
        return results.indices.contains(row) ? results[row] : nil
    }

    private static func label(_ popup: NSPopUpButton) -> GoogleContactPhoneLabel {
        let i = popup.indexOfSelectedItem
        let all = GoogleContactPhoneLabel.allCases
        return all.indices.contains(i) ? all[i] : .mobile
    }

    private func setError(_ label: NSTextField, _ text: String?) {
        let t = text ?? ""
        label.stringValue = t
        label.isHidden = t.isEmpty
    }

    private func setDuplicate(_ label: NSTextField, _ icon: NSImageView, _ text: String?) {
        label.stringValue = text ?? ""
        label.isHidden = text == nil
        icon.isHidden = text == nil
    }

    private func setSpinner(_ s: NSProgressIndicator, _ on: Bool) {
        s.isHidden = !on
        if on { s.startAnimation(nil) } else { s.stopAnimation(nil) }
    }

    // MARK: - Actions

    @objc private func connect() {
        connectError = nil
        service.signIn()
        render()
    }

    @objc private func cancelSignIn() {
        service.cancelSignIn()
    }

    @objc private func cancel() {
        if case .signingIn = service.current.state { service.cancelSignIn() }
        finish(nil)
    }

    @objc private func labelChanged(_ sender: NSPopUpButton) {
        let i = sender.indexOfSelectedItem
        formLabelPopup.selectItem(at: i)
        existingLabelPopup.selectItem(at: i)
    }

    @objc private func save() {
        guard !saving, mode == .newContact, draft.problem == nil else { return }
        let d = draft
        saving = true
        formError = nil
        render()
        Task { [weak self] in
            guard let self else { return }
            do {
                let contact = try await self.service.createContact(d)
                self.saving = false
                self.finish(contact)
            } catch {
                self.saving = false
                self.formError = "Couldn't save to Google Contacts: \(Self.describe(error))"
                self.render()
            }
        }
    }

    @objc private func addToSelected() {
        guard !saving, mode == .existing, let target = selectedContact, addButton.isEnabled else { return }
        let number = numberField.stringValue
        let label = Self.label(existingLabelPopup)
        saving = true
        existingError = nil
        render()
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.service.addNumber(number, label: label, to: target)
                self.saving = false
                self.finish(updated)
            } catch {
                self.saving = false
                self.existingError = "Couldn't add the number in Google Contacts: \(Self.describe(error))"
                self.render()
            }
        }
    }

    @objc private func showExistingAction() { showExisting() }
    @objc private func showNewContactAction() { showNewContact() }

    /// Google's text without the service's own "Couldn't …:" prefix (the
    /// sheet adds its own).
    private static func describe(_ error: Error) -> String {
        if let e = error as? GoogleContactsError {
            let text = e.errorDescription ?? e.message
            if text.hasPrefix("Couldn't"), let colon = text.range(of: ": ") { return String(text[colon.upperBound...]) }
            return text
        }
        return error.localizedDescription
    }

    private func finish(_ contact: GoogleContact?) {
        guard !finished else { return }
        finished = true
        searchTask?.cancel()
        subscription?.cancel()
        if presentingViewController != nil { dismiss(nil) }
        onFinish?(contact)
    }

    // MARK: - Search

    private func runSearch() {
        searchGeneration &+= 1
        let generation = searchGeneration
        let query = searchField.stringValue
        searchTask?.cancel()
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applyResults(service.current.contacts, query: query)
            return
        }
        searchTask = Task { [weak self] in
            guard let self else { return }
            let found = await self.service.search(query)
            guard !Task.isCancelled, generation == self.searchGeneration else { return }
            self.applyResults(found, query: query)
        }
    }

    /// Swaps the data and reloads in the same turn; keeps the selection.
    private func applyResults(_ found: [GoogleContact], query: String) {
        let keep = selectedContact?.resourceName
        let queryChanged = query != resultsQuery
        results = found
        appliedQuery = query
        resultsQuery = query
        table.reloadData()
        if let keep, let row = found.firstIndex(where: { $0.resourceName == keep }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            // A new query brings the picked contact into view; background syncs don't move the list.
            if queryChanged { table.scrollRowToVisible(row) }
        } else if !found.isEmpty, !query.trimmingCharacters(in: .whitespaces).isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
        render()
    }

    public func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSSearchField) === searchField {
            runSearch()
        } else {
            formError = nil
            render()
        }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard control === searchField, !results.isEmpty else { return false }
        let row = table.selectedRow
        if sel == #selector(NSResponder.moveDown(_:)) {
            let next = min(results.count - 1, row + 1)
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        }
        if sel == #selector(NSResponder.moveUp(_:)) {
            let prev = max(0, row - 1)
            table.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            table.scrollRowToVisible(prev)
            return true
        }
        return false
    }

    // MARK: - Table

    public func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard results.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: ContactsResultCell.id, owner: nil) as? ContactsResultCell) ?? ContactsResultCell()
        cell.configure(results[row])
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        existingError = nil
        render()
    }

    // MARK: - Building

    private func buildConnectPane() {
        connectIcon.image = NSImage(systemSymbolName: "person.crop.circle.badge.plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 34, weight: .regular))
        connectIcon.contentTintColor = .controlAccentColor
        connectIcon.imageScaling = .scaleProportionallyUpOrDown
        styleTitle(connectTitle)
        connectNumber.textColor = .secondaryLabelColor
        connectNumber.isSelectable = true
        connectNumber.lineBreakMode = .byTruncatingTail
        styleWrapping(connectBody)
        styleError(connectErrorLabel)
        styleSpinner(connectSpinner)
        configure(connectCancel, action: #selector(cancel), key: "\u{1b}")
        configure(connectButton, action: #selector(connect), key: "\r")
        connectPane.add([connectIcon, connectTitle, connectNumber, connectBody, connectErrorLabel,
                         connectSpinner, connectCancel, connectButton])
        connectPane.arrange = { [weak self] width, apply in self?.arrangeConnect(width, apply) ?? 0 }
    }

    private func buildFormPane() {
        styleTitle(formTitle)
        styleWrapping(formSubtitle, size: 11, color: .secondaryLabelColor)
        for l in [phoneLabel, firstLabel, lastLabel, companyLabel] { l.alignment = .right }
        for (f, placeholder) in [(numberField, "Phone"), (firstField, "First name"), (lastField, "Last name"), (companyField, "Company (optional)")] {
            f.placeholderString = placeholder
            f.delegate = self
            f.lineBreakMode = .byTruncatingTail
            f.usesSingleLineMode = true
            f.cell?.isScrollable = true
        }
        configureLabelPopup(formLabelPopup)
        configureDuplicate(formDuplicate, formDuplicateIcon)
        styleError(formErrorLabel)
        styleSpinner(formSpinner)
        configure(existingButton, action: #selector(showExistingAction), key: "")
        configure(formCancel, action: #selector(cancel), key: "\u{1b}")
        configure(saveButton, action: #selector(save), key: "\r")
        formPane.add([formTitle, formSubtitle, phoneLabel, numberField, formLabelPopup, firstLabel, firstField,
                      lastLabel, lastField, companyLabel, companyField, formDuplicateIcon, formDuplicate,
                      formErrorLabel, existingButton, formSpinner, formCancel, saveButton])
        formPane.arrange = { [weak self] width, apply in self?.arrangeForm(width, apply) ?? 0 }
    }

    private func buildExistingPane() {
        styleTitle(existingTitle)
        styleWrapping(existingSubtitle, size: 11, color: .secondaryLabelColor)
        configureLabelPopup(existingLabelPopup)
        searchField.placeholderString = "Search contacts"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("contact"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = ContactsResultCell.height
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(addToSelected)
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.borderType = .bezelBorder
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byTruncatingTail

        configureDuplicate(existingDuplicate, existingDuplicateIcon)
        styleError(existingErrorLabel)
        styleSpinner(existingSpinner)
        configure(newContactButton, action: #selector(showNewContactAction), key: "")
        configure(existingCancel, action: #selector(cancel), key: "\u{1b}")
        configure(addButton, action: #selector(addToSelected), key: "\r")
        existingPane.add([existingTitle, existingSubtitle, labelCaption, existingLabelPopup, existingDuplicateIcon,
                          existingDuplicate, searchField, tableScroll, emptyLabel, existingErrorLabel,
                          newContactButton, existingSpinner, existingCancel, addButton])
        existingPane.arrange = { [weak self] width, apply in self?.arrangeExisting(width, apply) ?? 0 }
    }

    // MARK: - Frame layout (flipped: y grows downward)

    private func arrangeConnect(_ width: CGFloat, _ apply: Bool) -> CGFloat {
        let m = Self.margin
        let r = ContactsRowLayout(apply: apply)
        let icon: CGFloat = 40
        r.place(connectIcon, NSRect(x: m, y: m, width: icon, height: icon))
        let tx = m + icon + 14
        let tw = width - tx - m
        var y = m
        y = r.line(connectTitle, x: tx, y: y, width: tw) + 2
        y = r.line(connectNumber, x: tx, y: y, width: tw) + 10
        y = r.wrap(connectBody, x: tx, y: y, width: tw)
        y = r.wrap(connectErrorLabel, x: tx, y: y + 8, width: tw, collapsedY: y)
        y = max(y, m + icon) + 18
        y = r.buttons(leading: [], trailing: [connectSpinner, connectCancel, connectButton], y: y, width: width, margin: m)
        return y + m
    }

    private func arrangeForm(_ width: CGFloat, _ apply: Bool) -> CGFloat {
        let m = Self.margin
        let w = width - 2 * m
        let r = ContactsRowLayout(apply: apply)
        var y = r.line(formTitle, x: m, y: m, width: w) + 2
        y = r.wrap(formSubtitle, x: m, y: y, width: w) + 14
        let labelW: CGFloat = 66
        let fx = m + labelW + 8
        let fw = width - m - fx
        let popup = formLabelPopup.intrinsicContentSize
        y = r.fieldRow(phoneLabel, numberField, x: m, labelWidth: labelW, fieldX: fx, fieldWidth: fw - popup.width - 8, y: y)
        r.place(formLabelPopup, NSRect(x: width - m - popup.width, y: y - 8 - Self.fieldHeight + (Self.fieldHeight - popup.height) / 2,
                                       width: popup.width, height: popup.height))
        y = r.fieldRow(firstLabel, firstField, x: m, labelWidth: labelW, fieldX: fx, fieldWidth: fw, y: y)
        y = r.fieldRow(lastLabel, lastField, x: m, labelWidth: labelW, fieldX: fx, fieldWidth: fw, y: y)
        y = r.fieldRow(companyLabel, companyField, x: m, labelWidth: labelW, fieldX: fx, fieldWidth: fw, y: y) - 8
        y = r.notice(formDuplicateIcon, formDuplicate, x: fx, y: y + 10, width: fw, collapsedY: y)
        y = r.wrap(formErrorLabel, x: fx, y: y + 10, width: fw, collapsedY: y)
        y = r.buttons(leading: [existingButton], trailing: [formSpinner, formCancel, saveButton], y: y + 20, width: width, margin: m)
        return y + m
    }

    private func arrangeExisting(_ width: CGFloat, _ apply: Bool) -> CGFloat {
        let m = Self.margin
        let w = width - 2 * m
        let r = ContactsRowLayout(apply: apply)
        let popup = existingLabelPopup.intrinsicContentSize
        let caption = labelCaption.intrinsicContentSize
        let rightW = popup.width + caption.width + 6
        let headW = w - rightW - 12
        var y = r.line(existingTitle, x: m, y: m, width: headW) + 2
        y = r.wrap(existingSubtitle, x: m, y: y, width: headW)
        let popupY = m + max(0, (y - m - popup.height) / 2)
        r.place(existingLabelPopup, NSRect(x: width - m - popup.width, y: popupY, width: popup.width, height: popup.height))
        r.place(labelCaption, NSRect(x: width - m - popup.width - 6 - caption.width, y: popupY + (popup.height - caption.height) / 2,
                                     width: caption.width, height: caption.height))
        y = max(y, popupY + popup.height)
        y = r.notice(existingDuplicateIcon, existingDuplicate, x: m, y: y + 10, width: w, collapsedY: y)
        let sh = max(22, searchField.intrinsicContentSize.height)
        r.place(searchField, NSRect(x: m, y: y + 12, width: w, height: sh))
        y += 12 + sh + 10
        r.place(tableScroll, NSRect(x: m, y: y, width: w, height: Self.listHeight))
        r.place(emptyLabel, NSRect(x: m + 12, y: y + Self.listHeight / 2 - 9, width: w - 24, height: 18))
        y += Self.listHeight
        y = r.wrap(existingErrorLabel, x: m, y: y + 10, width: w, collapsedY: y)
        y = r.buttons(leading: [newContactButton], trailing: [existingSpinner, existingCancel, addButton], y: y + 20, width: width, margin: m)
        return y + m
    }

    static let fieldHeight: CGFloat = 22

    // MARK: - Styling

    private func configureDuplicate(_ label: NSTextField, _ icon: NSImageView) {
        icon.image = NSImage(systemSymbolName: "person.crop.circle.badge.checkmark", accessibilityDescription: nil)
        icon.contentTintColor = .systemOrange
        styleWrapping(label, size: 12, color: .secondaryLabelColor)
        label.isHidden = true
        icon.isHidden = true
    }

    private func configureLabelPopup(_ popup: NSPopUpButton) {
        popup.removeAllItems()
        popup.addItems(withTitles: GoogleContactPhoneLabel.allCases.map(\.title))
        popup.selectItem(at: 0)
        popup.target = self
        popup.action = #selector(labelChanged(_:))
    }

    private func styleTitle(_ l: NSTextField) {
        l.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        l.lineBreakMode = .byTruncatingTail
    }

    private func styleWrapping(_ l: NSTextField, size: CGFloat = NSFont.systemFontSize, color: NSColor = .labelColor) {
        l.font = .systemFont(ofSize: size)
        l.textColor = color
        l.isSelectable = false
    }

    private func styleError(_ l: NSTextField) {
        styleWrapping(l, size: 12, color: .systemRed)
        l.isSelectable = true   // so Google's text can be copied
        l.isHidden = true
    }

    private func styleSpinner(_ s: NSProgressIndicator) {
        s.style = .spinning
        s.controlSize = .small
        s.isDisplayedWhenStopped = false
        s.isHidden = true
    }

    private func configure(_ b: NSButton, action: Selector, key: String) {
        b.target = self
        b.action = action
        b.bezelStyle = .push
        b.keyEquivalent = key
    }
}

/// Places views by frame, top to bottom (flipped). With `apply == false`
/// it only measures, so a pane can report its height without moving anything.
@MainActor
private struct ContactsRowLayout {
    let apply: Bool

    /// Positions `v` so its alignment rect is `r` (controls draw bezels outside it).
    func place(_ v: NSView, _ r: NSRect) {
        guard apply else { return }
        v.frame = v.frame(forAlignmentRect: r.integral)
    }

    /// A single-line label; returns the y below it.
    func line(_ l: NSTextField, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let h = ceil(l.intrinsicContentSize.height)
        place(l, NSRect(x: x, y: y, width: width, height: h))
        return y + h
    }

    /// A wrapping label measured for `width`. Hidden/empty labels take no
    /// space and return `collapsedY` (defaults to `y`).
    func wrap(_ l: NSTextField, x: CGFloat, y: CGFloat, width: CGFloat, collapsedY: CGFloat? = nil) -> CGFloat {
        guard !l.isHidden, !l.stringValue.isEmpty, let cell = l.cell else { return collapsedY ?? y }
        let h = ceil(cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height)
        place(l, NSRect(x: x, y: y, width: width, height: h))
        return y + h
    }

    /// "Label:  [field]" with the label centred on the field; returns y below plus row spacing.
    func fieldRow(_ label: NSTextField, _ field: NSTextField, x: CGFloat, labelWidth: CGFloat, fieldX: CGFloat,
                  fieldWidth: CGFloat, y: CGFloat) -> CGFloat {
        let fh = ContactsAddContactViewController.fieldHeight
        let lh = ceil(label.intrinsicContentSize.height)
        place(label, NSRect(x: x, y: y + (fh - lh) / 2, width: labelWidth, height: lh))
        place(field, NSRect(x: fieldX, y: y, width: fieldWidth, height: fh))
        return y + fh + 8
    }

    /// Icon + wrapping text (duplicate notices).
    func notice(_ icon: NSImageView, _ label: NSTextField, x: CGFloat, y: CGFloat, width: CGFloat, collapsedY: CGFloat) -> CGFloat {
        guard !label.isHidden else { return collapsedY }
        place(icon, NSRect(x: x, y: y, width: 16, height: 16))
        return max(y + 16, wrap(label, x: x + 22, y: y + 1, width: width - 22))
    }

    /// One row of buttons: `leading` from the left edge, `trailing` from the
    /// right (last one rightmost). Hidden views take no space.
    func buttons(leading: [NSView], trailing: [NSView], y: CGFloat, width: CGFloat, margin: CGFloat) -> CGFloat {
        let all = (leading + trailing).filter { !$0.isHidden }
        let h = all.map { ceil($0.intrinsicContentSize.height) }.max() ?? 0
        var x = margin
        for v in leading where !v.isHidden {
            let s = v.intrinsicContentSize
            let bw = max(ceil(s.width), 80)
            place(v, NSRect(x: x, y: y + (h - s.height) / 2, width: bw, height: ceil(s.height)))
            x += bw + 10
        }
        x = width - margin
        for v in trailing.reversed() where !v.isHidden {
            let s = v is NSProgressIndicator ? NSSize(width: 16, height: 16) : v.intrinsicContentSize
            let bw = v is NSButton ? max(ceil(s.width), 80) : ceil(s.width)
            x -= bw
            place(v, NSRect(x: x, y: y + (h - s.height) / 2, width: bw, height: ceil(s.height)))
            x -= 10
        }
        return y + h
    }
}

/// A pane laid out by frame. `arrange(width, apply)` returns the height.
private final class ContactsPaneView: NSView {
    var arrange: (@MainActor (CGFloat, Bool) -> CGFloat)?

    override var isFlipped: Bool { true }

    func add(_ views: [NSView]) {
        for v in views { addSubview(v) }
    }

    func height(for width: CGFloat) -> CGFloat { arrange?(width, false) ?? 0 }

    override func layout() {
        super.layout()
        _ = arrange?(bounds.width, true)
    }
}

/// The sheet's root. Calls back when it joins a window (first responder
/// setup works whether it's presented as a sheet or hosted in a lab window).
private final class ContactsSheetRootView: NSView {
    var onWindow: (@MainActor () -> Void)?

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onWindow?() }
    }
}

/// One Add to Existing row: name over numbers/emails. No subviews: it draws
/// both lines itself (cheap to create, nothing to lay out or put in the key
/// view loop), in the selected colours when the row is selected.
private final class ContactsResultCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("ContactsResultCell")
    static let height: CGFloat = 38

    private var name = ""
    private var detail = ""

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))
        identifier = Self.id
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if oldValue != backgroundStyle { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }

    func configure(_ c: GoogleContact) {
        name = c.label
        detail = c.detail
        needsDisplay = true
    }

    private static let truncating: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    override func draw(_ dirtyRect: NSRect) {
        let selected = backgroundStyle == .emphasized
        let primary: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let secondary: NSColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        let w = max(0, bounds.width - 20)
        (name as NSString).draw(with: NSRect(x: 10, y: 3, width: w, height: 17), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: primary,
                                             .paragraphStyle: Self.truncating])
        (detail as NSString).draw(with: NSRect(x: 10, y: 21, width: w, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                  attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: secondary,
                                               .paragraphStyle: Self.truncating])
    }
}
