import Foundation

/// An address-book entry from the phone, as cached by the hub.
public struct Contact: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var contactId: String
    public var name: String
    public var number: String
    public var formattedNumber: String
    public var avatarColor: String

    public init(id: String = "", contactId: String = "", name: String, number: String,
                formattedNumber: String = "", avatarColor: String = "") {
        self.id = id
        self.contactId = contactId
        self.name = name
        self.number = number
        self.formattedNumber = formattedNumber
        self.avatarColor = avatarColor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        contactId = try c.decodeIfPresent(String.self, forKey: .contactId) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        number = try c.decodeIfPresent(String.self, forKey: .number) ?? ""
        formattedNumber = try c.decodeIfPresent(String.self, forKey: .formattedNumber) ?? ""
        avatarColor = try c.decodeIfPresent(String.self, forKey: .avatarColor) ?? ""
    }
}

public struct ContactList: Codable, Equatable, Sendable {
    public var contacts: [Contact]
    /// Unix ms of the last successful fetch from the phone; 0 = never.
    public var fetchedAt: Int64
    /// Set when a refresh was due but failed; `contacts` is then the older list.
    public var error: String

    public init(contacts: [Contact] = [], fetchedAt: Int64 = 0, error: String = "") {
        self.contacts = contacts
        self.fetchedAt = fetchedAt
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contacts = try c.decodeIfPresent([Contact].self, forKey: .contacts) ?? []
        fetchedAt = try c.decodeIfPresent(Int64.self, forKey: .fetchedAt) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

/// Phone-number helpers for matching the same person across contacts,
/// conversations and typed input.
public enum PhoneNumber {
    /// Comparable key: digits only, and the last 10 digits for full-length
    /// numbers so "+1 (555) 010-0001" and "5550100001" match. Short codes
    /// keep all their digits. Empty when there are no digits (e.g. emails).
    public static func key(_ s: String) -> String {
        let digits = s.filter(\.isASCII).filter(\.isNumber)
        return digits.count > 10 ? String(digits.suffix(10)) : digits
    }

    /// True when the text looks like something to dial/text rather than a name.
    public static func looksLikeNumber(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "+0123456789 ()-.")
        guard t.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return t.filter(\.isNumber).count >= 3
    }

    /// What to send to the phone for a typed number: digits, keeping a leading +.
    public static func cleaned(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        let digits = t.filter { $0.isASCII && $0.isNumber }
        return t.hasPrefix("+") ? "+" + digits : digits
    }
}

/// Someone you can message: from the phone's contacts and from everyone in
/// your existing conversations (so people you've texted but never saved
/// still come up).
public struct Person: Equatable, Hashable, Sendable, Identifiable {
    public var name: String
    public var number: String
    public var formattedNumber: String
    public var avatarColor: String
    public var participantId: String
    /// Most recent conversation activity with this person (µs), for ranking.
    public var lastTs: Int64

    public var id: String { PhoneNumber.key(number).isEmpty ? number : PhoneNumber.key(number) }
    public var label: String { name.isEmpty ? (formattedNumber.isEmpty ? number : formattedNumber) : name }
    public var numberLabel: String { formattedNumber.isEmpty ? number : formattedNumber }

    public init(name: String, number: String, formattedNumber: String = "", avatarColor: String = "",
                participantId: String = "", lastTs: Int64 = 0) {
        self.name = name
        self.number = number
        self.formattedNumber = formattedNumber
        self.avatarColor = avatarColor
        self.participantId = participantId
        self.lastTs = lastTs
    }

    public var asParticipant: Participant {
        Participant(id: participantId, name: name, number: number, formattedNumber: formattedNumber, avatarColor: avatarColor)
    }
}

public enum PeopleIndex {
    /// Merges contacts and conversation participants into one list, one entry
    /// per number. Contact names win; conversation recency is kept for ranking.
    public static func build(contacts: [Contact], conversations: [Conversation]) -> [Person] {
        var byKey: [String: Person] = [:]
        for conv in conversations where !conv.deleted {
            for p in conv.otherParticipants {
                let raw = p.number.isEmpty ? p.formattedNumber : p.number
                let key = PhoneNumber.key(raw)
                guard !key.isEmpty else { continue }
                if var existing = byKey[key] {
                    existing.lastTs = max(existing.lastTs, conv.lastTs)
                    if existing.name.isEmpty { existing.name = p.name }
                    byKey[key] = existing
                } else {
                    byKey[key] = Person(name: p.name, number: raw, formattedNumber: p.formattedNumber,
                                        avatarColor: p.avatarColor, participantId: p.id, lastTs: conv.lastTs)
                }
            }
        }
        for c in contacts {
            let key = PhoneNumber.key(c.number)
            guard !key.isEmpty else { continue }
            if var existing = byKey[key] {
                if !c.name.isEmpty { existing.name = c.name }
                if existing.formattedNumber.isEmpty { existing.formattedNumber = c.formattedNumber }
                if existing.avatarColor.isEmpty { existing.avatarColor = c.avatarColor }
                byKey[key] = existing
            } else {
                byKey[key] = Person(name: c.name, number: c.number, formattedNumber: c.formattedNumber,
                                    avatarColor: c.avatarColor, participantId: c.id)
            }
        }
        return Array(byKey.values)
    }

    /// People matching the query by name (any word prefix) or number digits,
    /// best first: name-prefix matches, then recent conversations, then A–Z.
    public static func search(_ query: String, in people: [Person], excluding: Set<String> = [], limit: Int = 8) -> [Person] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        let qDigits = q.filter(\.isNumber)
        let numeric = PhoneNumber.looksLikeNumber(q)
        func score(_ p: Person) -> Int? {
            if excluding.contains(p.id) { return nil }
            let name = p.name.lowercased()
            if !name.isEmpty {
                if name.hasPrefix(q) { return 0 }
                let words = name.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "." })
                if words.contains(where: { $0.hasPrefix(q) }) { return 1 }
                if !numeric && name.contains(q) { return 2 }
            }
            if numeric, qDigits.count >= 3 {
                let digits = (p.number + " " + p.formattedNumber).filter(\.isNumber)
                if digits.contains(qDigits) { return 1 }
            }
            return nil
        }
        return people.compactMap { p in score(p).map { (p, $0) } }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                if a.0.lastTs != b.0.lastTs { return a.0.lastTs > b.0.lastTs }
                return a.0.label.localizedCaseInsensitiveCompare(b.0.label) == .orderedAscending
            }
            .prefix(limit).map(\.0)
    }

    /// The existing conversation whose other participants are exactly these
    /// people (most recent if several). Nil when there isn't one.
    public static func conversation(with people: [Person], in conversations: [Conversation]) -> Conversation? {
        let want = Set(people.map(\.id))
        guard !want.isEmpty else { return nil }
        return conversations
            .filter { conv in
                guard !conv.deleted, !conv.readOnly else { return false }
                let have = Set(conv.otherParticipants.map { PhoneNumber.key($0.number.isEmpty ? $0.formattedNumber : $0.number) })
                return have == want
            }
            .max { $0.lastTs < $1.lastTs }
    }

    /// Conversations whose name or participants match a search query.
    public static func conversations(matching query: String, in conversations: [Conversation], limit: Int = 6) -> [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard q.count >= 2 else { return [] }
        let qDigits = q.filter(\.isNumber)
        let numeric = PhoneNumber.looksLikeNumber(q)
        func matches(_ c: Conversation) -> Bool {
            if c.deleted { return false }
            if c.displayName.lowercased().contains(q) { return true }
            for p in c.otherParticipants {
                if p.name.lowercased().contains(q) { return true }
                if numeric, qDigits.count >= 3, (p.number + p.formattedNumber).filter(\.isNumber).contains(qDigits) { return true }
            }
            return false
        }
        return Array(conversations.filter(matches).sorted { $0.lastTs > $1.lastTs }.prefix(limit))
    }
}
