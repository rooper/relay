import Foundation

/// Files that belong to this Mac, not to a build: ~/Library/Application
/// Support/Relay. Released builds carry no hub config or OAuth client, so
/// those live here and survive updates.
public enum SupportFiles {
    public static var dir: URL {
        URL(fileURLWithPath: LocalStore.defaultPath()).deletingLastPathComponent()
    }
    /// nil in development builds and tests: they must never find the real hub.
    public static var installedDir: URL? { DevEnv.isDevBuild ? nil : dir }
    public static let config = "config.json"
    public static let googleOAuth = "google-oauth.json"

    /// Keeps a private build's hub config and OAuth client on this Mac, so the
    /// released builds that replace it (which have neither) keep working.
    public static func adoptBundled(bundle: Bundle = .main, dir: URL = SupportFiles.dir) throws {
        let fm = FileManager.default
        for name in [config, googleOAuth] {
            guard let src = bundle.url(forResource: (name as NSString).deletingPathExtension, withExtension: "json") else { continue }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let dst = dir.appendingPathComponent(name)
            let data = try Data(contentsOf: src)
            if (try? Data(contentsOf: dst)) == data { continue }
            try data.write(to: dst, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        }
    }

    /// The file on this Mac, else the one built into the app.
    static func find(_ name: String, bundle: Bundle, dir: URL?) -> URL? {
        if let file = dir?.appendingPathComponent(name), FileManager.default.fileExists(atPath: file.path) { return file }
        return bundle.url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension)
    }
}
