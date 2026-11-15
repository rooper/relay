import XCTest
@testable import RelayCore
import RelayLab

/// People API client + engine against the in-memory fake (no network).
final class GoogleContactsPeopleTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-gc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeEngine(_ fake: GoogleContactsFakeTransport, tokens: GoogleTokens? = nil,
                            store: GoogleTokenStoring = GoogleMemoryTokenStore()) -> GoogleContactsEngine {
        let client = GoogleOAuthClient(config: GoogleOAuthConfig(clientId: "id", clientSecret: "secret"), transport: fake)
        let t = tokens ?? fake.signedInTokens()
        let manager = GoogleTokenManager(client: client, store: store, tokens: t)
        return GoogleContactsEngine(people: GooglePeopleClient(transport: fake, tokens: manager), tokens: manager,
                                    cache: GoogleContactsCache(url: dir.appendingPathComponent("gc.json")),
                                    email: t.email, now: { Date() })
    }

    private func listRequests(_ fake: GoogleContactsFakeTransport) -> [URLComponents] {
        fake.requests(pathContaining: "/people/me/connections").compactMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false) }
    }

    private func q(_ c: URLComponents, _ name: String) -> String? {
        c.queryItems?.first { $0.name == name }?.value
    }

    func testFullSyncPagesAndKeepsSyncToken() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.seed(count: 2_500)
        let engine = makeEngine(fake)
        let out = try await engine.sync()
        XCTAssertEqual(out.index.count, 2_500)
        let reqs = listRequests(fake)
        XCTAssertEqual(reqs.count, 3, "1000 + 1000 + 500")
        for r in reqs {
            XCTAssertEqual(q(r, "personFields"), "names,phoneNumbers,emailAddresses,metadata")
            XCTAssertEqual(q(r, "pageSize"), "1000")
            XCTAssertEqual(q(r, "requestSyncToken"), "true")
            XCTAssertNil(q(r, "syncToken"))
        }
        XCTAssertNil(q(reqs[0], "pageToken"))
        XCTAssertEqual(q(reqs[1], "pageToken"), "page-1000")
        XCTAssertEqual(q(reqs[2], "pageToken"), "page-2000")
        XCTAssertTrue(fake.requests.allSatisfy { $0.authorization?.hasPrefix("Bearer fake-access-") == true })

        // Incremental: one rename, one delete, one new contact.
        let names = fake.resourceNames
        fake.rename(names[0], given: "Renamed", family: "Person")
        fake.delete(names[1])
        fake.addContact(given: "Brand", family: "New", number: "(555) 777-0001")
        let out2 = try await engine.sync()
        let inc = try XCTUnwrap(listRequests(fake).last)
        XCTAssertTrue(q(inc, "syncToken")?.hasPrefix("fake-sync-") == true)
        XCTAssertEqual(out2.index.count, 2_500)
        XCTAssertEqual(out2.index.contact(resourceName: names[0])?.name, "Renamed Person")
        XCTAssertNil(out2.index.contact(resourceName: names[1]), "deleted person removed")
        XCTAssertEqual(out2.index.contact(forNumber: "+1 555 777 0001")?.name, "Brand New")
    }

    func testExpiredSyncTokenFallsBackToFullSync() async throws {
        for status in [410, 400] {
            let fake = GoogleContactsFakeTransport()
            fake.seed(count: 30)
            let engine = makeEngine(fake)
            _ = try await engine.sync()
            fake.delete(fake.resourceNames[0])
            fake.expireSyncTokens(times: 1, status: status)
            let out = try await engine.sync()
            XCTAssertEqual(out.index.count, 29, "status \(status)")
            let reqs = listRequests(fake)
            XCTAssertEqual(reqs.count, 3, "full, expired incremental, full again (status \(status))")
            XCTAssertNotNil(q(reqs[1], "syncToken"))
            XCTAssertNil(q(reqs[2], "syncToken"))
            // And the next sync is incremental again.
            _ = try await engine.sync()
            XCTAssertNotNil(q(try XCTUnwrap(listRequests(fake).last), "syncToken"))
        }
    }

    func testCreateContact() async throws {
        let fake = GoogleContactsFakeTransport()
        let engine = makeEngine(fake)
        _ = try await engine.sync()
        let (c, out) = try await engine.create(GoogleContactDraft(givenName: "Ann", familyName: "Fake", company: "Acme Labs",
                                                                  number: "(555) 010-0001", label: .work))
        XCTAssertEqual(c.name, "Ann Fake")
        XCTAssertEqual(out.index.contact(forNumber: "5550100001")?.resourceName, c.resourceName, "in the index right away")
        let req = try XCTUnwrap(fake.requests(pathContaining: "people:createContact").first)
        XCTAssertEqual(req.method, "POST")
        XCTAssertTrue(req.url.absoluteString.contains("personFields=names%2CphoneNumbers%2CemailAddresses%2Cmetadata")
                      || req.url.absoluteString.contains("personFields=names,phoneNumbers,emailAddresses,metadata"), req.url.absoluteString)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.body)) as? [String: Any])
        let names = try XCTUnwrap(body["names"] as? [[String: String]])
        XCTAssertEqual(names, [["givenName": "Ann", "familyName": "Fake"]])
        let phones = try XCTUnwrap(body["phoneNumbers"] as? [[String: String]])
        XCTAssertEqual(phones, [["value": "(555) 010-0001", "type": "work"]])
        let orgs = try XCTUnwrap(body["organizations"] as? [[String: String]])
        XCTAssertEqual(orgs, [["name": "Acme Labs"]])
    }

    func testCreateErrorCarriesGoogleText() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.failCreates(status: 429, googleStatus: "RESOURCE_EXHAUSTED", message: "Quota exceeded for quota metric 'Critical write requests'.")
        let engine = makeEngine(fake)
        do {
            _ = try await engine.create(GoogleContactDraft(givenName: "A", familyName: "", number: "5550100001"))
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.errorDescription, "Couldn't save the contact to Google: Quota exceeded for quota metric 'Critical write requests'. (HTTP 429)")
        }
    }

    func testAddNumberRetriesOnceAfterEtagConflict() async throws {
        let fake = GoogleContactsFakeTransport()
        let ann = fake.addContact(given: "Ann", family: "Fake", number: "(555) 010-0001")
        let engine = makeEngine(fake)
        _ = try await engine.sync()
        fake.conflictNextUpdates(1)
        let (updated, out) = try await engine.addPhone("(555) 010-0099", label: .home, to: ann.resourceName)
        XCTAssertEqual(updated.phones.map(\.value), ["(555) 010-0001", "(555) 010-0099"])
        XCTAssertEqual(out.index.contact(forNumber: "5550100099")?.resourceName, ann.resourceName)
        let updates = fake.requests(pathContaining: ":updateContact")
        XCTAssertEqual(updates.count, 2, "first attempt conflicts, second succeeds")
        XCTAssertEqual(fake.requests(pathContaining: "/v1/\(ann.resourceName)?").count, 1, "re-read once before retrying")
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(updates[0].body)) as? [String: Any])
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(updates[1].body)) as? [String: Any])
        XCTAssertEqual(first["etag"] as? String, ann.etag)
        XCTAssertNotEqual(second["etag"] as? String, ann.etag, "retry uses the fresh etag")
        XCTAssertNotNil((first["metadata"] as? [String: Any])?["sources"])
        XCTAssertTrue(updates[0].url.absoluteString.contains("updatePersonFields=phoneNumbers"))
        XCTAssertEqual(updates[0].method, "PATCH")
        XCTAssertEqual(fake.storedContact(ann.resourceName)?.phones.count, 2)
    }

    func testAddNumberGivesUpAfterSecondConflict() async throws {
        let fake = GoogleContactsFakeTransport()
        let ann = fake.addContact(given: "Ann", number: "(555) 010-0001")
        let engine = makeEngine(fake)
        _ = try await engine.sync()
        fake.conflictNextUpdates(2)
        do {
            _ = try await engine.addPhone("5550100099", label: .mobile, to: ann.resourceName)
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertTrue(e.message.contains("Request person.etag is different"), e.message)
        }
        XCTAssertEqual(fake.requests(pathContaining: ":updateContact").count, 2, "only one retry")
    }

    func testAddNumberAlreadyPresentIsNoOp() async throws {
        let fake = GoogleContactsFakeTransport()
        let ann = fake.addContact(given: "Ann", number: "(555) 010-0001")
        let engine = makeEngine(fake)
        _ = try await engine.sync()
        let (c, _) = try await engine.addPhone("+1 555 010 0001", label: .mobile, to: ann.resourceName)
        XCTAssertEqual(c.phones.count, 1)
        XCTAssertTrue(fake.requests(pathContaining: ":updateContact").isEmpty)
    }

    func testUnauthorizedRefreshesOnceAndRetries() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.seed(count: 3)
        let store = GoogleMemoryTokenStore()
        let engine = makeEngine(fake, store: store)
        fake.invalidateAccessTokens()
        let out = try await engine.sync()
        XCTAssertEqual(out.index.count, 3)
        XCTAssertEqual(fake.requests(pathContaining: "/token").count, 1, "one refresh")
        XCTAssertNotNil(store.stored, "refreshed tokens saved")
    }

    func testExpiringTokenIsRefreshedBeforeTheCall() async throws {
        let fake = GoogleContactsFakeTransport()
        let engine = makeEngine(fake, tokens: fake.signedInTokens(expiresIn: 30))
        _ = try await engine.sync()
        let all = fake.requests
        XCTAssertEqual(all.first?.url.path, "/token", "refresh happens first (expires within 2 minutes)")
    }

    func testRevokedRefreshTokenSurfacesInvalidGrant() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.refreshRevoked = true
        let engine = makeEngine(fake, tokens: fake.signedInTokens(expiresIn: 0))
        do {
            _ = try await engine.sync()
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertTrue(e.isRevokedSignIn)
        }
    }

    func testCacheRoundTripIsPrivate() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.seed(count: 10)
        let engine = makeEngine(fake)
        _ = try await engine.sync()
        let url = dir.appendingPathComponent("gc.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let engine2 = makeEngine(fake)
        let cached = try await engine2.loadCache()
        XCTAssertEqual(cached?.index.count, 10)
        XCTAssertNotNil(cached?.lastSyncedAt)
        // Another account's cache is ignored.
        let other = GoogleContactsFakeTransport(email: "other@example.com")
        let engine3 = makeEngine(other)
        let none = try await engine3.loadCache()
        XCTAssertNil(none)
        try await engine.invalidate(deleteCache: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPersonParsing() throws {
        let json = #"""
        {"resourceName":"people/c42","etag":"%E1","metadata":{"sources":[{"type":"CONTACT","id":"2a","etag":"#s"},{"type":"PROFILE","id":"9"}]},
         "names":[{"metadata":{"primary":false},"displayName":"Other"},{"metadata":{"primary":true},"displayName":"Ann Fake","givenName":"Ann","familyName":"Fake"}],
         "phoneNumbers":[{"metadata":{"source":{"type":"CONTACT"}},"value":"(555) 010-0001","canonicalForm":"+15550100001","type":"mobile","formattedType":"Mobile"},
                         {"metadata":{"source":{"type":"PROFILE"}},"value":"555-010-0002"}],
         "emailAddresses":[{"value":"ann@example.com"}]}
        """#
        let p = try JSONDecoder().decode(GooglePersonJSON.self, from: Data(json.utf8))
        let c = try XCTUnwrap(p.contact())
        XCTAssertEqual(c.name, "Ann Fake", "primary name wins")
        XCTAssertEqual(c.phones.map(\.key), ["5550100001", "5550100002"])
        XCTAssertEqual(c.phones.map(\.sourceType), ["CONTACT", "PROFILE"])
        XCTAssertEqual(c.emails, ["ann@example.com"])
        XCTAssertEqual(c.sources.map(\.type), ["CONTACT", "PROFILE"])
        let deleted = try JSONDecoder().decode(GooglePersonJSON.self, from: Data(#"{"resourceName":"people/c1","metadata":{"deleted":true}}"#.utf8))
        XCTAssertTrue(deleted.deleted)
    }

    func testIndexLookupSearchAndRelayContacts() {
        let contacts = [
            GoogleContact(resourceName: "people/c1", givenName: "Zoë", familyName: "Ersatz", displayName: "Zoë Ersatz",
                          phones: [GoogleContactPhone(value: "(555) 010-0001", canonicalForm: "+15550100001")]),
            GoogleContact(resourceName: "people/c2", givenName: "Ann", familyName: "Fake", displayName: "Ann Fake",
                          phones: [GoogleContactPhone(value: "555-010-0002"), GoogleContactPhone(value: "555 010 0003")],
                          emails: ["ann@example.com"]),
            GoogleContact(resourceName: "people/c3", phones: [GoogleContactPhone(value: "555-010-0004")]),
        ]
        let idx = GoogleContactsIndex(contacts: contacts)
        XCTAssertEqual(idx.contacts.map(\.resourceName), ["people/c2", "people/c1", "people/c3"], "A–Z, nameless last")
        XCTAssertEqual(idx.contact(forNumber: "+1 (555) 010-0003")?.name, "Ann Fake")
        XCTAssertNil(idx.contact(forNumber: "nobody"))
        XCTAssertEqual(idx.nameByNumberKey["5550100001"], "Zoë Ersatz")
        XCTAssertNil(idx.nameByNumberKey["5550100004"], "nameless contacts don't name anyone")
        XCTAssertEqual(idx.relayContacts.count, 4, "one per number")
        XCTAssertEqual(idx.relayContacts.first { $0.number == "+15550100001" }?.formattedNumber, "(555) 010-0001")
        XCTAssertEqual(idx.search("zoe").map(\.resourceName), ["people/c1"], "diacritic-insensitive")
        XCTAssertEqual(idx.search("fa").map(\.resourceName), ["people/c2"], "word prefix")
        XCTAssertEqual(idx.search("010-0004").map(\.resourceName), ["people/c3"], "digits")
        XCTAssertEqual(idx.search("example.com").map(\.resourceName), ["people/c2"], "email")
        XCTAssertEqual(idx.search("").count, 3)
        XCTAssertEqual(idx.search("", limit: 2).count, 2)
    }

    func testDraftValidation() {
        XCTAssertEqual(GoogleContactDraft(givenName: "A", familyName: "", number: "12").problem, "Enter a phone number.")
        XCTAssertEqual(GoogleContactDraft(givenName: " ", familyName: "", number: "5550100001").problem, "Enter a name or company.")
        XCTAssertNil(GoogleContactDraft(givenName: "", familyName: "", company: "Acme", number: "5550100001").problem)
    }
}
