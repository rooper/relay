import CryptoKit
import CoreServices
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

    nonisolated func key(_ path: String, _ query: [URLQueryItem]) -> String {
        let raw = path + "?" + query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Bytes for `path`, or nil when the hub says 404. Throws on any other failure.
    /// A 404 is remembered for a while, so scrolling doesn't ask again and again;
    /// `askAgain` is for when the user asks for the file.
    public func data(path: String, query: [URLQueryItem] = [], maxAge: TimeInterval? = nil,
                     askAgain: Bool = false) async throws -> Data? {
        let k = key(path, query)
        let file = dir.appendingPathComponent(k)
        let missing = dir.appendingPathComponent(k + ".404")
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: file.path), let mod = attrs[.modificationDate] as? Date {
            if maxAge == nil || Date().timeIntervalSince(mod) < maxAge! {
                return try Data(contentsOf: file)
            }
        }
        if !askAgain, let attrs = try? fm.attributesOfItem(atPath: missing.path), let mod = attrs[.modificationDate] as? Date,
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

    /// The sender's file name without path parts, invisible characters (which
    /// can disguise the extension) or a length the disk refuses.
    static func safeName(_ raw: String, mime: String) -> String {
        let hidden = CharacterSet.controlCharacters.union(.illegalCharacters).union(.newlines).union(CharacterSet(charactersIn: "/:"))
        let clean = String(String.UnicodeScalarView(raw.unicodeScalars.map { hidden.contains($0) ? "_" : $0 }))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        var ext = (clean as NSString).pathExtension
        if ext.isEmpty || ext.utf8.count > 20 { ext = MimeTypes.fileExtension(forMime: mime) }
        var base = (clean as NSString).pathExtension == ext ? (clean as NSString).deletingPathExtension : clean
        while base.utf8.count > 180 { base.removeLast() }
        return (base.isEmpty ? "attachment" : base) + "." + ext
    }

    /// A file URL with the right extension (for opening in another app or Quick Look).
    public func fileURL(path: String, query: [URLQueryItem] = [], fileName: String, mime: String) async throws -> URL? {
        guard let data = try await data(path: path, query: query, askAgain: true) else { return nil }
        let k = key(path, query)
        let folder = dir.appendingPathComponent("open", isDirectory: true).appendingPathComponent(k, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder.appendingPathComponent(Self.safeName(fileName, mime: mime))
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
        }
        // Someone else chose this file: macOS checks it before it's first opened.
        var v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeInstantMessageAttachment as String,
                                  kLSQuarantineAgentNameKey as String: "Relay"]
        try url.setResourceValues(v)
        return url
    }
}
