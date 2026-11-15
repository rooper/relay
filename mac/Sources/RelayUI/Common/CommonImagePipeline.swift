import AppKit
import RelayCore

/// Avatars and attachment thumbnails for cells (MediaProviding).
///
/// Fetching (CommonMediaSource → MediaCache → hub), decoding (ImageIO) and
/// drawing (CommonAvatarRenderer) run off the main thread. Finished images
/// live in cost-limited NSCaches, so `cachedAvatar` / `cachedThumbnail` are
/// O(1) memory lookups. Concurrent requests for the same image share one load.
///
/// v1 behaviour kept: a missing photo (404), an undecodable one or a hub that
/// can't fetch it shows initials (the hub's reachability is the status
/// banner's job); failures are retried after `transientRetry`. A thumbnail
/// that the hub doesn't have throws "Not available", bytes that don't decode
/// throw "Couldn't decode image", and other fetch errors are rethrown.
@MainActor
public final class CommonImagePipeline: MediaProviding {
    public struct Stats: Sendable, Equatable {
        public var avatarRequests = 0
        /// `avatar(...)` answered from memory.
        public var avatarHits = 0
        /// `avatar(...)` joined a load already in flight.
        public var avatarJoins = 0
        public var avatarRenders = 0
        /// Photo fetches that failed (initials shown, retried later).
        public var photoFailures = 0
        public var thumbnailRequests = 0
        public var thumbnailHits = 0
        public var thumbnailJoins = 0
        public var thumbnailDecodes = 0
        public var thumbnailFailures = 0
        /// `cached…` lookups that hit / missed.
        public var cachedHits = 0
        public var cachedMisses = 0
    }

    /// An avatar drawn without its photo because the fetch failed is redrawn after this long.
    public static let transientRetry: TimeInterval = 60

    public private(set) var stats = Stats()

    private var source: CommonMediaSource?
    private var generation = 0
    private let avatars = NSCache<NSString, Entry>()
    private let thumbnails = NSCache<NSString, Entry>()
    private var avatarLoads: [NSString: Task<Rendered, Never>] = [:]
    private var thumbnailLoads: [NSString: Task<Rendered?, Error>] = [:]
    /// Returned only if CoreGraphics can't allocate an avatar bitmap.
    private let placeholder: CGImage

    private final class Entry: NSObject {
        let image: CGImage
        let expires: TimeInterval?
        init(_ image: CGImage, expires: TimeInterval?) {
            self.image = image
            self.expires = expires
        }
    }

    /// CGImage is immutable and thread-safe.
    private struct Rendered: @unchecked Sendable {
        var image: CGImage
        /// Drawn without the photo because fetching it failed: retry later.
        var transient: Bool
    }

    /// `source` nil: no hub configured (avatars show initials; thumbnails
    /// throw "Not connected to a hub"). Throws only if CoreGraphics can't
    /// allocate a 1-pixel bitmap.
    public init(source: CommonMediaSource?, avatarCacheBytes: Int = 64 << 20, thumbnailCacheBytes: Int = 192 << 20) throws {
        guard let ctx = CommonAvatarRenderer.bitmap(1, 1), let img = ctx.makeImage() else {
            throw CommonMediaError("Couldn't allocate image memory")
        }
        placeholder = img
        self.source = source
        avatars.totalCostLimit = avatarCacheBytes
        avatars.countLimit = 6_000
        thumbnails.totalCostLimit = thumbnailCacheBytes
        thumbnails.countLimit = 1_500
    }

    /// The hub's media through its disk cache.
    public convenience init(cache: MediaCache) throws {
        try self.init(source: CommonHubMediaSource(cache: cache))
    }

    /// A new hub client (config reload): forget everything cached in memory.
    public func setSource(_ source: CommonMediaSource?) {
        self.source = source
        generation += 1
        avatars.removeAllObjects()
        thumbnails.removeAllObjects()
        avatarLoads.removeAll()
        thumbnailLoads.removeAll()
    }

    // MARK: Avatars

    public func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? {
        let image = lookup(avatars, Self.avatarKey(key, CommonAvatarRenderer.pixels(diameter: diameter, scale: scale)))
        if image == nil { stats.cachedMisses += 1 } else { stats.cachedHits += 1 }
        return image
    }

    public func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage {
        stats.avatarRequests += 1
        let px = CommonAvatarRenderer.pixels(diameter: diameter, scale: scale)
        let k = Self.avatarKey(key, px)
        if let hit = lookup(avatars, k) {
            stats.avatarHits += 1
            return hit
        }
        if let running = avatarLoads[k] {
            stats.avatarJoins += 1
            return await running.value.image
        }
        let source = self.source
        let placeholder = self.placeholder
        let task = Task.detached(priority: .userInitiated) { () -> Rendered in
            var photo: CGImage?
            var failed = false
            if !key.participantId.isEmpty, let source {
                do {
                    if let data = try await source.avatarData(participantId: key.participantId) {
                        photo = CommonAvatarRenderer.decodePhoto(data, pixels: px)
                    }
                } catch {
                    failed = true
                }
            }
            let image = CommonAvatarRenderer.render(key, pixels: px, photo: photo)
            return Rendered(image: image ?? placeholder, transient: failed || image == nil)
        }
        avatarLoads[k] = task
        let gen = generation
        let result = await task.value
        if gen == generation {
            avatarLoads[k] = nil
            stats.avatarRenders += 1
            if result.transient { stats.photoFailures += 1 }
            store(result, in: avatars, key: k)
        }
        return result.image
    }

    // MARK: Thumbnails

    /// v1 AttachmentView: photos, and videos the hub has a preview frame for.
    public nonisolated static func hasPreview(_ a: Attachment) -> Bool {
        a.kind == "image" || (a.kind == "video" && a.hasThumbnail)
    }

    public func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? {
        guard Self.hasPreview(attachment) else { return nil }
        let image = lookup(thumbnails, Self.thumbnailKey(message, attachment, maxPixel))
        if image == nil { stats.cachedMisses += 1 } else { stats.cachedHits += 1 }
        return image
    }

    public func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? {
        guard Self.hasPreview(attachment) else { return nil }
        stats.thumbnailRequests += 1
        let k = Self.thumbnailKey(message, attachment, maxPixel)
        if let hit = lookup(thumbnails, k) {
            stats.thumbnailHits += 1
            return hit
        }
        let task: Task<Rendered?, Error>
        if let running = thumbnailLoads[k] {
            stats.thumbnailJoins += 1
            task = running
        } else {
            guard let source else { throw CommonMediaError.noHub }
            let id = message.id, index = attachment.index, thumb = attachment.hasThumbnail
            let limit = max(1, maxPixel)
            task = Task.detached(priority: .userInitiated) { () throws -> Rendered? in
                guard let data = try await source.attachmentData(messageId: id, index: index, thumbnail: thumb) else {
                    throw CommonMediaError.notAvailable
                }
                guard let image = CommonAvatarRenderer.decodeThumbnail(data, maxPixel: limit) else {
                    throw CommonMediaError.undecodable
                }
                return Rendered(image: image, transient: false)
            }
            thumbnailLoads[k] = task
            let gen = generation
            do {
                let result = try await task.value
                if gen == generation {
                    thumbnailLoads[k] = nil
                    stats.thumbnailDecodes += 1
                    if let result { store(result, in: thumbnails, key: k) }
                }
                return result?.image
            } catch {
                if gen == generation {
                    thumbnailLoads[k] = nil
                    stats.thumbnailFailures += 1
                }
                throw error
            }
        }
        return try await task.value?.image
    }

    // MARK: Cache

    private static func avatarKey(_ key: AvatarKey, _ px: Int) -> NSString {
        "\(key.participantId)\u{1}\(key.initials)\u{1}\(key.colorHex)\u{1}\(key.isGroup ? 1 : 0)\u{1}\(px)" as NSString
    }

    /// Includes `hasThumbnail` so a preview the hub learns about later replaces the full-size decode (v1).
    private static func thumbnailKey(_ m: Message, _ a: Attachment, _ maxPixel: Int) -> NSString {
        "\(m.id)\u{1}\(a.index)\u{1}\(a.hasThumbnail ? 1 : 0)\u{1}\(maxPixel)" as NSString
    }

    private func lookup(_ cache: NSCache<NSString, Entry>, _ key: NSString) -> CGImage? {
        guard let e = cache.object(forKey: key) else { return nil }
        if let expires = e.expires, ProcessInfo.processInfo.systemUptime >= expires {
            cache.removeObject(forKey: key)
            return nil
        }
        return e.image
    }

    private func store(_ r: Rendered, in cache: NSCache<NSString, Entry>, key: NSString) {
        let expires = r.transient ? ProcessInfo.processInfo.systemUptime + Self.transientRetry : nil
        cache.setObject(Entry(r.image, expires: expires), forKey: key, cost: r.image.bytesPerRow * r.image.height)
    }
}
