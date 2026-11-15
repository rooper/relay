import Foundation
import RelayCore

/// Where CommonImagePipeline gets bytes: the hub through MediaCache in the
/// app, or anything else in tests and the lab.
public protocol CommonMediaSource: Sendable {
    /// The participant's photo, or nil when there's none (hub 404).
    func avatarData(participantId: String) async throws -> Data?
    /// An attachment (the hub's small preview when `thumbnail`), or nil on 404.
    func attachmentData(messageId: String, index: Int, thumbnail: Bool) async throws -> Data?
}

/// The real source: the disk cache in front of the hub (v1 MediaViews paths
/// and cache lifetimes: avatars refreshed daily, media kept forever).
public struct CommonHubMediaSource: CommonMediaSource {
    public static let avatarMaxAge: TimeInterval = 24 * 3600
    public let cache: MediaCache

    public init(cache: MediaCache) { self.cache = cache }

    public func avatarData(participantId: String) async throws -> Data? {
        try await cache.data(path: APIClient.avatarPath(participantId: participantId), maxAge: Self.avatarMaxAge)
    }

    public func attachmentData(messageId: String, index: Int, thumbnail: Bool) async throws -> Data? {
        let query = thumbnail ? [URLQueryItem(name: "thumb", value: "1")] : []
        return try await cache.data(path: APIClient.mediaPath(messageId: messageId, index: index), query: query)
    }
}

/// A source made of closures (tests, lab scenarios, previews). No hub involved.
public struct CommonClosureMediaSource: CommonMediaSource {
    private let avatar: @Sendable (String) async throws -> Data?
    private let attachment: @Sendable (String, Int, Bool) async throws -> Data?

    public init(avatar: @escaping @Sendable (_ participantId: String) async throws -> Data?,
                attachment: @escaping @Sendable (_ messageId: String, _ index: Int, _ thumbnail: Bool) async throws -> Data?) {
        self.avatar = avatar
        self.attachment = attachment
    }

    public func avatarData(participantId: String) async throws -> Data? { try await avatar(participantId) }

    public func attachmentData(messageId: String, index: Int, thumbnail: Bool) async throws -> Data? {
        try await attachment(messageId, index, thumbnail)
    }
}

/// Why a thumbnail couldn't be shown (v1 AttachmentView wording).
public struct CommonMediaError: LocalizedError, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    public static let notAvailable = CommonMediaError("Not available")
    public static let undecodable = CommonMediaError("Couldn't decode image")
    public static let noHub = CommonMediaError("Not connected to a hub")
}
