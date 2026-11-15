import Foundation

/// Where the phone's address book comes from (APIClient, or a fake).
public protocol ContactsFetching: Sendable {
    func contacts() async throws -> ContactList
}

extension APIClient: ContactsFetching {}

/// Everyone you can message (phone contacts plus the people in your
/// conversations) for New Message, with v1 AppModel.loadContacts semantics:
/// a load within the last 15 minutes is reused unless it failed, and failures
/// show as "Couldn't load your phone's contacts: …". Merging, searching and
/// matching run off the main thread.
@MainActor
public final class PeopleProvider: PeopleProviding {
    public static let reuseInterval: TimeInterval = 15 * 60

    public private(set) var current: PeopleSnapshot = .empty

    private let handlers = FeedHandlers<PeopleSnapshot>()
    private let pipe = FeedPipe<[Person]>()
    private let queue = DispatchQueue(label: "relay.feed.people", qos: .userInitiated)
    private let conversations: @Sendable () -> [Conversation]
    private var source: ContactsFetching?
    private var inboxSubscription: FeedSubscription?
    private var contacts: [Contact] = []
    /// Google Contacts (`setExtraContacts`); merged after the phone's, so their names win.
    private var extraContacts: [Contact] = []
    private var contactsError: String?
    private var loadedAt: Date?
    private var loading = false
    private var loadGeneration = 0
    private let now: () -> Date

    /// People from `inbox`'s conversations, contacts from `contacts` (nil: no hub configured).
    public convenience init(contacts: ContactsFetching?, inbox: InboxFeed) {
        let latest = inbox.latest
        self.init(contacts: contacts, conversations: {
            let s = latest.value
            return s.inbox.map(\.conversation) + s.archive.map(\.conversation)
        }, now: { Date() })
        inboxSubscription = inbox.subscribe { [weak self] _ in self?.rebuild() }
    }

    init(contacts: ContactsFetching?, conversations: @escaping @Sendable () -> [Conversation], now: @escaping () -> Date) {
        source = contacts
        self.conversations = conversations
        self.now = now
        pipe.onDeliver = { [weak self] people in self?.publish(people: people) }
        rebuild()
    }

    public func subscribe(_ onChange: @escaping @MainActor @Sendable (PeopleSnapshot) -> Void) -> FeedSubscription {
        handlers.add(onChange)
    }

    /// A new hub client (config reload): forget the old contacts.
    public func setContactsSource(_ source: ContactsFetching?) {
        self.source = source
        loadGeneration += 1
        contacts = []
        contactsError = nil
        loadedAt = nil
        loading = false
        rebuild()
        publish(people: current.people)
    }

    /// More contacts from outside the hub (Google Contacts). Merged after the
    /// phone's contacts, off main; call again with each new list.
    public func setExtraContacts(_ list: [Contact]) {
        extraContacts = list
        rebuild()
    }

    /// v1 loadContacts.
    public func refresh() {
        guard let source, !loading else { return }
        if let at = loadedAt, now().timeIntervalSince(at) < Self.reuseInterval, contactsError == nil { return }
        loading = true
        loadGeneration += 1
        let generation = loadGeneration
        publish(people: current.people)
        Task { [weak self] in
            let result: Result<ContactList, Error>
            do { result = .success(try await source.contacts()) } catch { result = .failure(error) }
            guard let self, generation == self.loadGeneration else { return }
            self.loading = false
            switch result {
            case .success(let list):
                self.contacts = list.contacts
                self.contactsError = list.error.isEmpty ? nil : list.error
                self.loadedAt = self.now()
                self.rebuild()
            case .failure(let error):
                self.contactsError = "Couldn't load your phone's contacts: \(error.localizedDescription)"
            }
            self.publish(people: self.current.people)
        }
    }

    public func search(_ query: String, excluding: Set<String>) async -> [Person] {
        let people = current.people
        return await FeedWork.value(on: queue) { PeopleIndex.search(query, in: people, excluding: excluding) }
    }

    public func conversation(with people: [Person]) async -> Conversation? {
        let conversations = self.conversations
        return await FeedWork.value(on: queue) { PeopleIndex.conversation(with: people, in: conversations()) }
    }

    /// Re-merges contacts and conversations off main (latest wins).
    private func rebuild() {
        let contacts = self.contacts
        let extra = self.extraContacts
        let conversations = self.conversations
        let pipe = self.pipe
        queue.async {
            let t0 = FeedClockTime.now()
            let all = extra.isEmpty ? contacts : contacts + extra
            let people = PeopleIndex.build(contacts: all, conversations: conversations()).sorted { $0.id < $1.id }
            pipe.recordBuild(ms: FeedClockTime.ms(since: t0))
            pipe.offer { base, _ in base == people ? nil : people }
        }
    }

    private func publish(people: [Person]) {
        let next = PeopleSnapshot(people: people, loading: loading, error: contactsError)
        guard next != current else { return }
        current = next
        handlers.notify(next)
    }
}
