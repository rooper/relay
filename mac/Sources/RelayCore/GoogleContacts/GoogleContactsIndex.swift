import Foundation

/// An immutable, prebuilt view of the cached contacts: sorted list, O(1)
/// number lookup, PeopleIndex input and a search haystack. Build it off the
/// main thread (sorting and folding 5,000 names takes tens of ms); reading
/// it is cheap anywhere.
public final class GoogleContactsIndex: Sendable {
    /// Sorted by name (A–Z, diacritics and case ignored); nameless contacts last.
    public let contacts: [GoogleContact]
    /// One `Contact` per phone number, for `PeopleIndex.build`.
    public let relayContacts: [Contact]
    /// `PhoneNumber.key` → contact name (contacts without a name are skipped).
    public let nameByNumberKey: [String: String]
    private let positionByKey: [String: Int]
    private let positionByResource: [String: Int]
    private let haystacks: [Haystack]

    private struct Haystack: Sendable {
        var name: String
        var words: [Substring]
        var digits: String
        var emails: String
    }

    public static let empty = GoogleContactsIndex(contacts: [])

    public init(contacts unsorted: [GoogleContact]) {
        let folded = unsorted.map { c -> (GoogleContact, String) in
            let n = c.name
            return (c, n.isEmpty ? "\u{10FFFF}" + Self.fold(c.label) : Self.fold(n))
        }
        let sorted = folded.sorted { a, b in
            a.1 != b.1 ? a.1 < b.1 : a.0.resourceName < b.0.resourceName
        }
        var list: [GoogleContact] = []
        var hay: [Haystack] = []
        var relay: [Contact] = []
        var names: [String: String] = [:]
        var byKey: [String: Int] = [:]
        var byResource: [String: Int] = [:]
        list.reserveCapacity(sorted.count)
        hay.reserveCapacity(sorted.count)
        for (i, (c, _)) in sorted.enumerated() {
            list.append(c)
            byResource[c.resourceName] = i
            let name = c.name
            let foldedName = Self.fold(name)
            hay.append(Haystack(name: foldedName,
                                words: foldedName.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "." || $0 == "," }),
                                digits: c.phones.map { ($0.value + " " + $0.canonicalForm).filter(\.isNumber) }.joined(separator: " "),
                                emails: c.emails.joined(separator: " ").lowercased()))
            for p in c.phones {
                let key = p.key
                guard !key.isEmpty else { continue }
                if byKey[key] == nil { byKey[key] = i }
                if !name.isEmpty, names[key] == nil { names[key] = name }
                relay.append(Contact(id: c.resourceName, contactId: c.resourceName, name: name,
                                     number: p.canonicalForm.isEmpty ? p.value : p.canonicalForm,
                                     formattedNumber: p.value))
            }
        }
        contacts = list
        haystacks = hay
        relayContacts = relay
        nameByNumberKey = names
        positionByKey = byKey
        positionByResource = byResource
    }

    public var count: Int { contacts.count }

    /// O(1). The first contact (in sort order) with this number.
    public func contact(forNumber number: String) -> GoogleContact? {
        let key = PhoneNumber.key(number)
        guard !key.isEmpty, let i = positionByKey[key], contacts.indices.contains(i) else { return nil }
        return contacts[i]
    }

    public func contact(resourceName: String) -> GoogleContact? {
        guard let i = positionByResource[resourceName], contacts.indices.contains(i) else { return nil }
        return contacts[i]
    }

    /// Name (prefix, word prefix, substring), number digits and email
    /// matches, best first. Empty query: every contact. Synchronous: call it
    /// off the main thread. Returns early (partial) when the task is cancelled.
    public func search(_ query: String, limit: Int = 500) -> [GoogleContact] {
        let q = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !q.isEmpty else { return Array(contacts.prefix(limit)) }
        let qDigits = q.filter(\.isNumber)
        let numeric = PhoneNumber.looksLikeNumber(q) && qDigits.count >= 3
        var buckets: [[Int]] = [[], [], [], []]
        for (i, h) in haystacks.enumerated() {
            if i % 512 == 0, Task.isCancelled { break }
            if !h.name.isEmpty {
                if h.name.hasPrefix(q) { buckets[0].append(i); continue }
                if h.words.contains(where: { $0.hasPrefix(q) }) { buckets[1].append(i); continue }
            }
            if numeric, h.digits.contains(qDigits) { buckets[1].append(i); continue }
            if !numeric {
                if h.name.contains(q) { buckets[2].append(i); continue }
                if h.emails.contains(q) { buckets[3].append(i); continue }
            }
        }
        var out: [GoogleContact] = []
        out.reserveCapacity(min(limit, buckets.reduce(0) { $0 + $1.count }))
        for b in buckets {
            for i in b {
                if out.count >= limit { return out }
                out.append(contacts[i])
            }
        }
        return out
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// The on-disk copy: contacts plus the incremental sync token.
struct GoogleContactsCacheFile: Codable, Sendable {
    static let currentVersion = 1
    var version: Int
    var email: String
    var syncToken: String?
    var lastSyncedAt: Date?
    var contacts: [GoogleContact]
}

/// Reads and writes the cache file (mode 0600, atomic replace).
struct GoogleContactsCache: Sendable {
    let url: URL

    /// nil when there's no cache yet.
    func load() throws -> GoogleContactsCacheFile? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .secondsSince1970
            let file = try dec.decode(GoogleContactsCacheFile.self, from: data)
            guard file.version == GoogleContactsCacheFile.currentVersion else { return nil }
            return file
        } catch {
            throw GoogleContactsError(kind: .cache, message: "Couldn't read the saved Google contacts (\(url.lastPathComponent)): \(error.localizedDescription)")
        }
    }

    func save(_ file: GoogleContactsCacheFile) throws {
        do {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .secondsSince1970
            let data = try enc.encode(file)
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            // Created 0600 from the start, then renamed over the old file.
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw GoogleContactsError(kind: .cache, message: "Couldn't write \(tmp.path)")
            }
            if rename(tmp.path, url.path) != 0 {
                let why = String(cString: strerror(errno))
                try? fm.removeItem(at: tmp)
                throw GoogleContactsError(kind: .cache, message: "Couldn't replace \(url.path): \(why)")
            }
        } catch let e as GoogleContactsError {
            throw e
        } catch {
            throw GoogleContactsError(kind: .cache, message: "Couldn't save Google contacts to \(url.path): \(error.localizedDescription)")
        }
    }

    func delete() throws {
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } catch {
            throw GoogleContactsError(kind: .cache, message: "Couldn't delete the saved Google contacts at \(url.path): \(error.localizedDescription)")
        }
    }
}
