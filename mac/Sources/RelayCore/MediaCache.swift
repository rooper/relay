import CryptoKit
import Foundation

/// Disk cache for attachment and avatar bytes under ~/Library/Caches/Relay.
/// Media is immutable (cached forever); avatars are refreshed after `maxAge`.
public actor MediaCache {
    private let api: APIClient
    private let dir: URL
    private var inflight: [String: Task<Data?, Error>] = [:]

    /// Bump to drop everything cached by older versions. 2: hubs before Nov 2026
    /// could hand out a tiny preview as a sent photo's full-size file.
    static let version = "2"

    public init(api: APIClient, directory: URL? = nil) {
        self.api = api
        let base = directory ?? Self.directory
        self.dir = base
        Self.purgeIfOutdated(base)
    }

    /// Empties the cache directory when it was written by an older version.
    /// Everything here can be fetched from the hub again (the hub has its own
    /// cache). The old directory is moved aside instantly and deleted in the
    /// background, so a big cache can't stall launch.
    static func purgeIfOutdated(_ base: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let marker = base.appendingPathComponent(".version")
        if (try? String(contentsOf: marker, encoding: .utf8)) == version { return }
        let aside = base.deletingLastPathComponent().appendingPathComponent(".\(base.lastPathComponent)-old-\(UUID().uuidString)")
        if (try? fm.moveItem(at: base, to: aside)) != nil {
            try? fm.createDirectory(at: base, withIntermediateDirectories: true)
            DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: aside) }
        } else {
            for name in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
                try? fm.removeItem(at: base.appendingPathComponent(name))
            }
        }
        try? version.write(to: marker, atomically: true, encoding: .utf8)
    }

    public static var directory: URL {
        if let dev = DevEnv.dir { return dev.appendingPathComponent("cache", isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Relay", isDirectory: true)
    }

    private func key(_ path: String, _ query: [URLQueryItem]) -> String {
        let raw = path + "?" + query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Bytes for `path`, or nil when the hub says 404. Throws on any other failure.
    public func data(path: String, query: [URLQueryItem] = [], maxAge: TimeInterval? = nil) async throws -> Data? {
        let k = key(path, query)
        let file = dir.appendingPathComponent(k)
        let missing = dir.appendingPathComponent(k + ".404")
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: file.path), let mod = attrs[.modificationDate] as? Date {
            if maxAge == nil || Date().timeIntervalSince(mod) < maxAge! {
                return try Data(contentsOf: file)
            }
        }
        if let attrs = try? fm.attributesOfItem(atPath: missing.path), let mod = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mod) < (maxAge ?? 3600) {
            return nil
        }
        if let task = inflight[k] { return try await task.value }
        let api = self.api
        let task = Task<Data?, Error> {
            guard let (data, _) = try await api.fetchBytes(path: path, query: query) else {
                try? Data().write(to: missing)
                return nil
            }
            try? data.write(to: file, options: .atomic)
            try? fm.removeItem(at: missing)
            return data
        }
        inflight[k] = task
        defer { inflight[k] = nil }
        return try await task.value
    }

    /// A file URL with the right extension (for opening in another app or Quick Look).
    public func fileURL(path: String, query: [URLQueryItem] = [], fileName: String, mime: String) async throws -> URL? {
        guard let data = try await data(path: path, query: query) else { return nil }
        let k = key(path, query)
        let folder = dir.appendingPathComponent("open", isDirectory: true).appendingPathComponent(k, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var name = fileName.isEmpty ? "attachment" : fileName.replacingOccurrences(of: "/", with: "_")
        if (name as NSString).pathExtension.isEmpty {
            name += "." + MimeTypes.fileExtension(forMime: mime)
        }
        let url = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
        }
        return url
    }
}
