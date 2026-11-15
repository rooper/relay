import Foundation

/// The phone-number labels the Add to Contacts sheet offers (People API `type`).
public enum GoogleContactPhoneLabel: String, CaseIterable, Codable, Sendable {
    case mobile, home, work, other

    public var title: String {
        switch self {
        case .mobile: return "Mobile"
        case .home: return "Home"
        case .work: return "Work"
        case .other: return "Other"
        }
    }
}

public struct GoogleContactPhone: Codable, Hashable, Sendable {
    /// As the user typed it ("(555) 010-0001").
    public var value: String
    /// E.164 when Google could work it out ("+15550100001"); "" otherwise.
    public var canonicalForm: String
    /// "mobile", "home", "work", "other" or a custom label.
    public var type: String
    /// Google's localized label ("Mobile").
    public var formattedType: String
    /// "CONTACT" for numbers on the contact itself. Numbers from the person's
    /// own Google profile ("PROFILE") are never written back on update.
    public var sourceType: String

    public init(value: String, canonicalForm: String = "", type: String = "", formattedType: String = "", sourceType: String = "CONTACT") {
        self.value = value
        self.canonicalForm = canonicalForm
        self.type = type
        self.formattedType = formattedType
        self.sourceType = sourceType
    }

    /// `PhoneNumber.key` of the number.
    public var key: String { PhoneNumber.key(canonicalForm.isEmpty ? value : canonicalForm) }
}

/// A `metadata.sources` entry; updateContact sends the contact's source back.
public struct GoogleContactSource: Codable, Hashable, Sendable {
    public var type: String
    public var id: String
    public var etag: String

    public init(type: String, id: String, etag: String) {
        self.type = type
        self.id = id
        self.etag = etag
    }
}

/// A person from Google Contacts (People API), trimmed to what Relay uses.
public struct GoogleContact: Codable, Hashable, Sendable, Identifiable {
    /// "people/c1234567890".
    public var resourceName: String
    public var etag: String
    public var givenName: String
    public var familyName: String
    public var displayName: String
    public var phones: [GoogleContactPhone]
    public var emails: [String]
    public var sources: [GoogleContactSource]

    public init(resourceName: String, etag: String = "", givenName: String = "", familyName: String = "",
                displayName: String = "", phones: [GoogleContactPhone] = [], emails: [String] = [],
                sources: [GoogleContactSource] = []) {
        self.resourceName = resourceName
        self.etag = etag
        self.givenName = givenName
        self.familyName = familyName
        self.displayName = displayName
        self.phones = phones
        self.emails = emails
        self.sources = sources
    }

    public var id: String { resourceName }

    /// The name to show; "" when the contact has none.
    public var name: String {
        if !displayName.isEmpty { return displayName }
        return [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The name, or the first email/number when there's no name.
    public var label: String {
        let n = name
        if !n.isEmpty { return n }
        if let e = emails.first { return e }
        return phones.first?.value ?? "No Name"
    }

    /// Numbers and emails for a secondary line ("(555) 010-0001 · ann@example.com").
    public var detail: String {
        (phones.map(\.value) + emails).joined(separator: " · ")
    }

    public func hasNumber(key: String) -> Bool {
        !key.isEmpty && phones.contains { $0.key == key }
    }
}

/// What the Add to Contacts sheet saves.
public struct GoogleContactDraft: Equatable, Sendable {
    public var givenName: String
    public var familyName: String
    public var company: String
    public var number: String
    public var label: GoogleContactPhoneLabel

    public init(givenName: String, familyName: String, company: String = "", number: String, label: GoogleContactPhoneLabel = .mobile) {
        self.givenName = givenName
        self.familyName = familyName
        self.company = company
        self.number = number
        self.label = label
    }

    func trimmed() -> GoogleContactDraft {
        let t = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return GoogleContactDraft(givenName: t(givenName), familyName: t(familyName), company: t(company), number: t(number), label: label)
    }

    /// Nil when it can be saved, otherwise what's missing.
    public var problem: String? {
        let d = trimmed()
        if PhoneNumber.key(d.number).count < 3 { return "Enter a phone number." }
        if d.givenName.isEmpty && d.familyName.isEmpty && d.company.isEmpty { return "Enter a name or company." }
        return nil
    }
}

// MARK: - People API JSON

/// The subset of the People API `Person` resource Relay reads.
struct GooglePersonJSON: Codable {
    struct FieldSource: Codable { var type: String? }
    struct FieldMetadata: Codable {
        var primary: Bool?
        var source: FieldSource?
    }
    struct Name: Codable {
        var metadata: FieldMetadata?
        var displayName: String?
        var givenName: String?
        var familyName: String?
    }
    struct Phone: Codable {
        var metadata: FieldMetadata?
        var value: String?
        var canonicalForm: String?
        var type: String?
        var formattedType: String?
    }
    struct Email: Codable {
        var metadata: FieldMetadata?
        var value: String?
    }
    struct Source: Codable {
        var type: String?
        var id: String?
        var etag: String?
    }
    struct Metadata: Codable {
        var sources: [Source]?
        var deleted: Bool?
    }

    var resourceName: String?
    var etag: String?
    var metadata: Metadata?
    var names: [Name]?
    var phoneNumbers: [Phone]?
    var emailAddresses: [Email]?

    var deleted: Bool { metadata?.deleted == true }

    func contact() -> GoogleContact? {
        guard let rn = resourceName, !rn.isEmpty else { return nil }
        let name = names?.first { $0.metadata?.primary == true } ?? names?.first
        let phones: [GoogleContactPhone] = (phoneNumbers ?? []).compactMap { p in
            guard let v = p.value, !v.isEmpty else { return nil }
            return GoogleContactPhone(value: v, canonicalForm: p.canonicalForm ?? "", type: p.type ?? "",
                                      formattedType: p.formattedType ?? "", sourceType: p.metadata?.source?.type ?? "CONTACT")
        }
        let emails = (emailAddresses ?? []).compactMap { $0.value }.filter { !$0.isEmpty }
        let sources = (metadata?.sources ?? []).compactMap { s -> GoogleContactSource? in
            guard let type = s.type else { return nil }
            return GoogleContactSource(type: type, id: s.id ?? "", etag: s.etag ?? "")
        }
        return GoogleContact(resourceName: rn, etag: etag ?? "", givenName: name?.givenName ?? "",
                             familyName: name?.familyName ?? "", displayName: name?.displayName ?? "",
                             phones: phones, emails: emails, sources: sources)
    }
}

/// One `people.connections.list` page.
struct GoogleConnectionsPage: Codable {
    var connections: [GooglePersonJSON]?
    var nextPageToken: String?
    var nextSyncToken: String?
    var totalItems: Int?
}
