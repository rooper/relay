import AppKit
import RelayCore
import WebKit

/// Shows Google's own sign-in page in a private, throwaway web session and
/// hands back the cookies the hub needs for Google-account pairing. Nothing is
/// saved on this Mac: the session lives only in memory and is discarded when
/// the window closes. (The hub keeps the cookies to stay paired.)
@MainActor
final class GoogleSignInController: NSObject, WKNavigationDelegate, NSWindowDelegate {
    private static let start = URL(string:
        "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fmessages.google.com%2Fweb%2Fconversations")!
    // Google's sign-in refuses unfamiliar embedded browsers; present as Safari.
    private static let safariUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Safari/605.1.15"

    enum SignInError: LocalizedError {
        case closed
        var errorDescription: String? { "Google sign-in was closed before it finished." }
    }

    private var window: NSWindow?
    private var webView: WKWebView?
    private var timer: Timer?
    private var completion: ((Result<[String: String], Error>) -> Void)?
    private var finished = false

    func begin(completion: @escaping (Result<[String: String], Error>) -> Void) {
        self.completion = completion
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 700), configuration: config)
        web.customUserAgent = Self.safariUA
        web.navigationDelegate = self
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 700),
                           styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.title = "Sign in with Google — Relay"
        win.isReleasedWhenClosed = false
        win.contentView = web
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win
        webView = web
        web.load(URLRequest(url: Self.start))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkCookies() }
        }
    }

    private func checkCookies() async {
        guard !finished, let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
        if let picked = GoogleCookies.pick(await store.allCookies()) { finish(.success(picked)) }
    }

    // Once signed in, don't let the Messages web app load: it would start its
    // own pairing request on the phone and confuse the real one.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let url = navigationAction.request.url, url.host == "messages.google.com", url.path.hasPrefix("/web"),
           navigationAction.targetFrame?.isMainFrame ?? true,
           let picked = GoogleCookies.pick(await webView.configuration.websiteDataStore.httpCookieStore.allCookies())
        {
            finish(.success(picked))
            return .cancel
        }
        return .allow
    }

    func windowWillClose(_ notification: Notification) {
        finish(.failure(SignInError.closed))
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        let done = completion
        completion = nil
        window?.delegate = nil
        window?.close()
        webView?.navigationDelegate = nil
        webView = nil
        window = nil
        done?(result)
    }
}
