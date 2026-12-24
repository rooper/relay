import Foundation

public struct SSEEvent: Sendable, Equatable {
    public var event: String
    public var data: String
}

/// Incremental Server-Sent Events parser. Feed it lines (without the newline);
/// it returns an event when a blank line completes one. Comment lines (`:`)
/// are reported as activity via `isComment` so the watchdog can reset.
public struct SSEParser: Sendable {
    private var eventName = ""
    private var dataLines: [String] = []

    public init() {}

    public enum Output: Equatable, Sendable {
        case none
        case comment
        case event(SSEEvent)
    }

    public mutating func feed(line rawLine: String) -> Output {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            defer { eventName = ""; dataLines = [] }
            if dataLines.isEmpty && eventName.isEmpty { return .none }
            return .event(SSEEvent(event: eventName.isEmpty ? "message" : eventName,
                                   data: dataLines.joined(separator: "\n")))
        }
        if line.hasPrefix(":") { return .comment }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "event": eventName = String(value)
        case "data": dataLines.append(String(value))
        default: break // id / retry: unused
        }
        return .none
    }
}

/// One SSE connection to `/v1/events`. Calls `onEvent` for each event and
/// returns (throws) when the stream ends, errors, or goes quiet for `idleTimeout`.
public final class SSEConnection: @unchecked Sendable {
    public struct IdleTimeout: LocalizedError {
        public var seconds: TimeInterval
        public var errorDescription: String? { "No data from hub for \(Int(seconds)) s" }
    }

    private let api: APIClient
    private let idleTimeout: TimeInterval

    public init(api: APIClient, idleTimeout: TimeInterval = 45) {
        self.api = api
        self.idleTimeout = idleTimeout
    }

    public func run(onOpen: @escaping @Sendable () async -> Void,
                    onEvent: @escaping @Sendable (SSEEvent) async -> Void) async throws {
        var req = api.authorizedRequest(api.url("/v1/events"))
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = idleTimeout
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = idleTimeout   // idle gap between packets
        cfg.timeoutIntervalForResource = 60 * 60 * 24 * 365
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = api.makeStreamSession(cfg)
        defer { session.invalidateAndCancel() }

        let lastActivity = ActivityClock()
        let idle = idleTimeout

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let (bytes, resp): (URLSession.AsyncBytes, URLResponse)
                do {
                    (bytes, resp) = try await session.bytes(for: req)
                } catch let err as URLError {
                    throw APIError(statusCode: nil, message: self.api.unreachableMessage(err), code: "NSURLErrorDomain code \(err.errorCode)")
                }
                guard let http = resp as? HTTPURLResponse else {
                    throw APIError(statusCode: nil, message: "Hub sent a non-HTTP response")
                }
                guard http.statusCode == 200 else {
                    var body = Data()
                    for try await b in bytes { body.append(b); if body.count > 4096 { break } }
                    throw APIError(statusCode: http.statusCode, message: APIClient.errorMessage(from: body, status: http.statusCode))
                }
                await lastActivity.touch()
                await onOpen()
                var parser = SSEParser()
                var buffer = [UInt8]()
                buffer.reserveCapacity(4096)
                for try await byte in bytes {
                    if byte == UInt8(ascii: "\n") {
                        let line = String(decoding: buffer, as: UTF8.self)
                        buffer.removeAll(keepingCapacity: true)
                        await lastActivity.touch()
                        switch parser.feed(line: line) {
                        case .none, .comment: break
                        case .event(let ev): await onEvent(ev)
                        }
                    } else {
                        buffer.append(byte)
                    }
                }
                throw APIError(statusCode: nil, message: "Hub closed the event stream")
            }
            group.addTask {
                while true {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    if await lastActivity.secondsSince() > idle {
                        throw IdleTimeout(seconds: idle)
                    }
                }
            }
            // First task to finish (always by throwing) ends the connection.
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}

actor ActivityClock {
    private var last = Date()
    func touch() { last = Date() }
    func secondsSince() -> TimeInterval { Date().timeIntervalSince(last) }
}
