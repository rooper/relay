import Foundation
import Network

/// One-shot HTTP listener on 127.0.0.1 (random port) that receives Google's
/// OAuth redirect: `GET /?state=…&code=…` (or `?error=…`). It answers the
/// browser with a small page, hands the code to `waitForCode()`, then stops.
/// Requests that aren't a redirect (e.g. /favicon.ico) get a 404 and the
/// listener keeps waiting.
public final class GoogleLoopbackListener: @unchecked Sendable {
    private let expectedState: String
    private let queue = DispatchQueue(label: "relay.google-contacts.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var waitContinuation: CheckedContinuation<String, Error>?
    private var outcome: Result<String, Error>?
    private var cancelled = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    public init(expectedState: String) {
        self.expectedState = expectedState
    }

    deinit { listener?.cancel() }

    /// Starts listening and returns the port.
    public func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            throw GoogleContactsError(kind: .browser, message: "Couldn't listen on 127.0.0.1 for Google's sign-in response: \(error.localizedDescription)")
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                listener = l
                startContinuation = cont
                lock.unlock()
                l.stateUpdateHandler = { [weak self, weak l] state in
                    guard let self, let l else { return }
                    self.listenerStateChanged(state, l)
                }
                l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
                l.start(queue: queue)
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// Waits for the redirect. Returns the authorization code; throws Google's
    /// error (`?error=access_denied`), a state mismatch, or CancellationError.
    public func waitForCode() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                } else if let outcome {
                    lock.unlock()
                    cont.resume(with: outcome)
                } else {
                    waitContinuation = cont
                    lock.unlock()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// Stops listening; a pending `start`/`waitForCode` throws CancellationError.
    public func cancel() {
        lock.lock()
        cancelled = true
        let s = startContinuation
        let w = waitContinuation
        startContinuation = nil
        waitContinuation = nil
        let l = listener
        lock.unlock()
        l?.cancel()
        s?.resume(throwing: CancellationError())
        w?.resume(throwing: CancellationError())
    }

    // MARK: - Network callbacks (on `queue`)

    private func listenerStateChanged(_ state: NWListener.State, _ l: NWListener) {
        switch state {
        case .ready:
            lock.lock()
            let s = startContinuation
            startContinuation = nil
            lock.unlock()
            if let port = l.port?.rawValue {
                s?.resume(returning: port)
            } else {
                s?.resume(throwing: GoogleContactsError(kind: .browser, message: "The sign-in listener on 127.0.0.1 has no port"))
            }
        case .failed(let err):
            let e = GoogleContactsError(kind: .browser, message: "The sign-in listener on 127.0.0.1 failed: \(err.localizedDescription)")
            lock.lock()
            let s = startContinuation
            startContinuation = nil
            lock.unlock()
            s?.resume(throwing: e)
            finish(.failure(e))
            l.cancel()
        case .cancelled:
            lock.lock()
            let s = startContinuation
            startContinuation = nil
            lock.unlock()
            s?.resume(throwing: CancellationError())
        default:
            break
        }
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        lock.lock()
        connections[id] = conn
        lock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self else { return }
                self.lock.lock()
                self.connections[id] = nil
                self.lock.unlock()
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if buf.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.handleRequest(buf, conn)
            } else if error != nil || isComplete || buf.count > 65_536 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func handleRequest(_ data: Data, _ conn: NWConnection) {
        let head = String(decoding: data.prefix(8_192), as: UTF8.self)
        let requestLine = head.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET",
              let comps = URLComponents(string: "http://127.0.0.1" + String(parts[1])) else {
            respond(conn, status: "400 Bad Request", html: Self.page(title: "Bad request", body: ""))
            return
        }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] { q[item.name] = item.value ?? "" }
        guard q["code"] != nil || q["error"] != nil || q["state"] != nil else {
            respond(conn, status: "404 Not Found", html: Self.page(title: "Not found", body: ""))
            return
        }
        lock.lock()
        let alreadyDone = cancelled || outcome != nil
        lock.unlock()
        if alreadyDone {
            respond(conn, status: "200 OK", html: Self.page(
                title: "Relay isn't waiting for this sign-in",
                body: "You can close this tab. To connect Google Contacts, click Connect in Relay again."))
            return
        }
        if q["state"] != expectedState {
            // Not ours: an old tab, or another local process or web page that
            // found the port. Refuse it but keep waiting, so it can't abort the
            // real sign-in (it can't hijack one either: state and PKCE). The
            // 5-minute timeout and Cancel still end the wait.
            respond(conn, status: "400 Bad Request", html: Self.page(
                title: "Relay couldn't connect",
                body: "This sign-in response doesn't match the one Relay started. Close this tab and click Connect in Relay again."))
            return
        }
        if let err = q["error"], !err.isEmpty {
            let desc = (q["error_description"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let text = desc.isEmpty ? err : "\(desc) (\(err))"
            let e = GoogleContactsError(kind: .oauth, message: "Google sign-in failed: \(text)", reason: err)
            respond(conn, status: "200 OK", html: Self.page(
                title: "Relay isn't connected",
                body: "Google said: \(text). You can close this tab and try again in Relay."))
            finish(.failure(e))
            return
        }
        guard let code = q["code"], !code.isEmpty else {
            let e = GoogleContactsError(kind: .oauth, message: "Google's sign-in response had no authorization code.")
            respond(conn, status: "400 Bad Request", html: Self.page(title: "Relay couldn't connect", body: e.message))
            finish(.failure(e))
            return
        }
        respond(conn, status: "200 OK", html: Self.page(title: "Relay is connected.", body: "You can close this tab."))
        finish(.success(code))
    }

    private func finish(_ result: Result<String, Error>) {
        lock.lock()
        guard outcome == nil, !cancelled else { lock.unlock(); return }
        outcome = result
        let w = waitContinuation
        waitContinuation = nil
        let l = listener
        lock.unlock()
        w?.resume(with: result)
        l?.cancel()   // one shot; the answered connection finishes on its own
    }

    private func respond(_ conn: NWConnection, status: String, html: String) {
        let body = Data(html.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        conn.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    static func page(title: String, body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>Relay</title>
        <meta name="color-scheme" content="light dark">
        <style>body{font:15px -apple-system,system-ui,sans-serif;margin:0;display:flex;align-items:center;justify-content:center;height:100vh}
        main{text-align:center;max-width:420px;padding:24px}h1{font-size:20px;font-weight:600;margin:0 0 8px}p{color:GrayText;margin:0}</style>
        </head><body><main><h1>\(escapeHTML(title))</h1><p>\(escapeHTML(body))</p></main></body></html>
        """
    }

    static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
