import CryptoKit
import Foundation
import RelayLab
import XCTest
@testable import RelayCore

final class SelfRepairTests: XCTestCase {
    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("relay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: Updater

    /// An ad-hoc signed Relay.app; `body` changes its code hash.
    private func makeApp(in dir: URL, build: String, body: String) throws -> URL {
        let app = dir.appendingPathComponent("Relay.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try "#!/bin/sh\necho \(body)\n".write(to: macOS.appendingPathComponent("Relay"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macOS.appendingPathComponent("Relay").path)
        try """
        <?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>t.relay</string>\
        <key>CFBundleExecutable</key><string>Relay</string><key>CFBundleVersion</key><string>\(build)</string></dict></plist>
        """.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        try Updater.run("/usr/bin/codesign", "--force", "--sign", "-", app.path)
        return app
    }

    private func release(_ app: URL, build: String, sha: String? = nil, in dir: URL) throws -> URL {
        let zip = dir.appendingPathComponent("Relay-\(build).zip")
        try Updater.run("/usr/bin/ditto", "-c", "-k", "--keepParent", app.path, zip.path)
        let hash = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        let manifest = dir.appendingPathComponent("manifest-\(build).json")
        try JSONSerialization.data(withJSONObject: ["build": build, "app_url": zip.absoluteString, "app_sha256": sha ?? hash])
            .write(to: manifest)
        return manifest
    }

    func testUpdaterInstallsANewerBuildAndKeepsTheOldOne() async throws {
        let dir = try tempDir()
        let current = try makeApp(in: dir.appendingPathComponent("Applications"), build: "202601010000", body: "same")
        // Ad-hoc signatures are pinned to the exact code, so "same signer" here means the same app.
        let manifest = try release(current, build: "202601010000", in: dir)
        let up = Updater(manifestURL: manifest, build: "202512310000", app: current, work: dir.appendingPathComponent("Updates"))
        let prepared = try await up.prepare()
        let new = try XCTUnwrap(prepared)
        try up.install(new)
        XCTAssertNotNil(Bundle(url: current)?.executableURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Updates/previous.app").path))
    }

    func testUpdaterIgnoresOldBuildsAndRefusesTamperedOnes() async throws {
        let dir = try tempDir()
        let current = try makeApp(in: dir.appendingPathComponent("a"), build: "202601010000", body: "mine")
        let other = try makeApp(in: dir.appendingPathComponent("b"), build: "202602010000", body: "someone else's")
        let work = dir.appendingPathComponent("Updates")

        let same = Updater(manifestURL: try release(current, build: "202601010000", in: dir), build: "202601010000", app: current, work: work)
        let none = try await same.prepare()
        XCTAssertNil(none, "already current")

        for (sha, want) in [("00", "checksum"), (nil, "same certificate")] as [(String?, String)] {
            let up = Updater(manifestURL: try release(other, build: "202602010000", sha: sha, in: dir), build: "202601010000", app: current, work: work)
            do {
                _ = try await up.prepare()
                XCTFail("accepted a bad update (\(want))")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(want), error.localizedDescription)
            }
            try FileManager.default.removeItem(at: dir.appendingPathComponent("Relay-202602010000.zip"))
        }
    }

    // MARK: Incidents

    func testIncidentsWaitOnDiskUntilTheHubHasThem() async throws {
        let file = try tempDir().appendingPathComponent("incidents.json")
        let offline = Incidents(file: file, enabled: true)
        offline.connect { _ in throw URLError(.cannotConnectToHost) }
        offline.report("Sync keeps failing", "HTTP 500")
        offline.report("Sync keeps failing", "HTTP 500")
        try await Task.sleep(for: .milliseconds(200))

        let sent = AppHandlersBox()
        let again = Incidents(file: file, enabled: true)
        again.connect { await sent.add($0.kind) }
        try await Task.sleep(for: .milliseconds(300))
        let kinds = await sent.kinds
        XCTAssertEqual(kinds, ["Sync keeps failing"], "sent once, after a relaunch")
        XCTAssertEqual(try JSONDecoder().decode([Incidents.Item].self, from: Data(contentsOf: file)), [])
    }

    private actor AppHandlersBox {
        var kinds: [String] = []
        func add(_ k: String) { kinds.append(k) }
    }

    func testCrashReportSummary() throws {
        let ips = #"{"app_name":"Relay"}"# + "\n" + #"""
        {"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"usedImages":[{"name":"Relay","CFBundleVersion":"202612210000"}],
         "threads":[{"frames":[]},{"triggered":true,"frames":[{"imageIndex":0,"symbol":"ThreadLayout.height()","sourceLine":12},{"imageIndex":9}]}]}
        """#
        let s = try XCTUnwrap(CrashReports.summarize(ips))
        XCTAssertEqual(s.kind, "App crashed: EXC_BREAKPOINT SIGTRAP")
        XCTAssertTrue(s.detail.hasPrefix("Relay  ThreadLayout.height() line 12\n?  ?"), s.detail)
        XCTAssertTrue(s.detail.contains("build 202612210000"))
        XCTAssertNil(CrashReports.summarize("junk"))
    }

    // MARK: Keychain prompts

    private final class PromptingStore: GoogleTokenStoring, @unchecked Sendable {
        let answered = DispatchSemaphore(value: 0)
        func load() throws -> GoogleTokens? { answered.wait(); answered.signal(); return nil }
        func save(_ tokens: GoogleTokens) throws {}
        func delete() throws {}
    }

    /// Dec 2026: an unanswered Keychain prompt held a shared concurrency thread.
    @MainActor
    func testAnUnansweredKeychainPromptHoldsNothingUp() async throws {
        let store = PromptingStore()
        let dir = try tempDir()
        let services = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { i in
            GoogleContactsService(config: .success(GoogleOAuthConfig(clientId: "c", clientSecret: "s")),
                                  transport: GoogleContactsFakeTransport(), tokenStore: store,
                                  cacheURL: dir.appendingPathComponent("\(i).json"), opener: { _ in true })
        }
        services.forEach { $0.start() }
        try await Task.sleep(for: .milliseconds(200))
        let other = expectation(description: "other background work runs")
        Task.detached { other.fulfill() }
        await fulfillment(of: [other], timeout: 3)
        store.answered.signal()
    }

    // MARK: Config that survives updates

    func testBundledConfigIsKeptForReleasedBuilds() throws {
        let dir = try tempDir()
        let res = dir.appendingPathComponent("Private.app/Contents/Resources")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        try #"{"hub_url":"https://203.0.113.5","token":"tok"}"#.write(to: res.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let released = dir.appendingPathComponent("Released.app/Contents")
        try FileManager.default.createDirectory(at: released, withIntermediateDirectories: true)
        let support = dir.appendingPathComponent("Support")
        try SupportFiles.adoptBundled(bundle: XCTUnwrap(Bundle(url: dir.appendingPathComponent("Private.app"))), dir: support)
        let mode = try FileManager.default.attributesOfItem(atPath: support.appendingPathComponent("config.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "self-repair-\(UUID().uuidString)"))
        let bundle = try XCTUnwrap(Bundle(url: dir.appendingPathComponent("Released.app")))
        guard case .success(let c) = ConfigStore.load(defaults: defaults, bundle: bundle, supportDir: support) else { return XCTFail("no config") }
        XCTAssertEqual(c.config.token, "tok")
    }
}
