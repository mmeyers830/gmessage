import AppKit
import SwiftUI
import WebKit

public struct GoogleWebLoginView: NSViewRepresentable {
    public let onCookiesCaptured: ([String: String]) -> Void

    public init(onCookiesCaptured: @escaping ([String: String]) -> Void) {
        self.onCookiesCaptured = onCookiesCaptured
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onCookiesCaptured: onCookiesCaptured)
    }

    // Use AccountChooser continuing to /web/config (the lightweight JSON config endpoint,
    // NOT /web/authentication). This sets all required Google + messages.google.com cookies
    // (including OSID) without booting the Messages Web JS SPA, which would otherwise start
    // a competing Gaia pairing attempt on the phone at the same time as our native client.
    private static let loginURL = URL(
        string: "https://accounts.google.com/AccountChooser?continue=https%3A%2F%2Fmessages.google.com%2Fweb%2Fconfig"
    )!

    private static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    public func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = Self.safariUserAgent
        webView.load(URLRequest(url: Self.loginURL))
        return webView
    }

    public func updateNSView(_ nsView: WKWebView, context: Context) {}

    public final class Coordinator: NSObject, WKNavigationDelegate {
        private let onCookiesCaptured: ([String: String]) -> Void
        private var captured = false

        init(onCookiesCaptured: @escaping ([String: String]) -> Void) {
            self.onCookiesCaptured = onCookiesCaptured
        }

        public func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            checkCookies(in: webView, responseURL: navigationResponse.response.url)
            decisionHandler(.allow)
        }

        public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            checkCookies(in: webView, responseURL: webView.url)
        }

        private func checkCookies(in webView: WKWebView, responseURL: URL?) {
            guard !captured else { return }
            let url = responseURL ?? webView.url
            guard let host = url?.host, host.contains("messages.google.com") else { return }

            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self, weak webView] cookies in
                guard let self, !self.captured else { return }
                var map: [String: String] = [:]
                for cookie in cookies where cookie.domain.contains("google.com") {
                    // Prefer messages.google.com specific cookies (e.g. OSID) when domain matches
                    if map[cookie.name] == nil || cookie.domain.contains("messages.google.com") {
                        map[cookie.name] = cookie.value
                    }
                }
                let required = ["SID", "HSID", "SSID", "APISID", "SAPISID", "OSID"]
                let hasAll = required.allSatisfy { !(map[$0]?.isEmpty ?? true) }
                let hasCore = !(map["SID"]?.isEmpty ?? true)
                    && (!(map["SAPISID"]?.isEmpty ?? true) || !(map["__Secure-3PAPISID"]?.isEmpty ?? true))
                    && !(map["OSID"]?.isEmpty ?? true)
                if hasAll || hasCore {
                    self.captured = true
                    DispatchQueue.main.async {
                        webView?.stopLoading()
                        self.onCookiesCaptured(map)
                    }
                }
            }
        }
    }
}
