import AppKit
import SwiftUI
import WebKit

public struct PickedGooglePhoto: Sendable {
    public let data: Data
    public let fileName: String
    public let mimeType: String
}

/// Embedded Google Photos picker sheet backed by a persistent WKWebView.
/// Pre-seeds .google.com cookies from the paired session so users land straight in their library,
/// lets them browse/search/select one or more photos, and downloads high-res JPEG/PNG bytes directly.
public struct GooglePhotosPickerSheet: View {
    public let api: APIClient?
    public let onPhotosPicked: ([PickedGooglePhoto]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedURLs: [String] = []
    @State private var isAttaching = false
    @State private var errorMessage: String?
    @State private var currentTitle: String = "Google Photos"
    @State private var controller = GooglePhotosWebController()

    public init(api: APIClient?, onPhotosPicked: @escaping ([PickedGooglePhoto]) -> Void) {
        self.api = api
        self.onPhotosPicked = onPhotosPicked
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "photo.stack.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.blue, .green, .orange, .red],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(currentTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                }

                Spacer()

                HStack(spacing: 4) {
                    Button {
                        controller.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Back")

                    Button {
                        controller.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Reload")

                    Button {
                        controller.goHome()
                    } label: {
                        Image(systemName: "house")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Google Photos Home")
                }

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            GooglePhotosWebView(
                api: api,
                controller: controller,
                onSelectionChanged: { urls in
                    selectedURLs = urls
                },
                onTitleChanged: { title in
                    if !title.isEmpty {
                        currentTitle = title
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Bottom action bar
            HStack(spacing: 12) {
                if let err = errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if selectedURLs.isEmpty {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("Click any photo to open it — or check multiple photos in the grid — then click Attach.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(selectedURLs.count == 1 ? "1 photo ready to attach" : "\(selectedURLs.count) photos ready to attach")
                        .font(.caption.weight(.medium))
                }

                Spacer()

                if isAttaching {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    attachSelected()
                } label: {
                    Text(selectedURLs.count > 1 ? "Attach \(selectedURLs.count) Photos" : "Attach Photo")
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedURLs.isEmpty || isAttaching)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .frame(width: 940, height: 660)
    }

    private func attachSelected() {
        let urls = selectedURLs
        guard !urls.isEmpty, !isAttaching else { return }
        isAttaching = true
        errorMessage = nil

        Task {
            let photos = await controller.downloadPhotos(from: urls)
            isAttaching = false
            if photos.isEmpty {
                errorMessage = "Could not download the selected photo. Try opening it full-screen in Google Photos and clicking Attach."
                return
            }
            onPhotosPicked(photos)
            dismiss()
        }
    }
}

@MainActor
final class GooglePhotosWebController {
    weak var webView: WKWebView?

    func goBack() {
        webView?.goBack()
    }

    func reload() {
        webView?.reload()
    }

    func goHome() {
        if let url = URL(string: "https://photos.google.com/") {
            webView?.load(URLRequest(url: url))
        }
    }

    func downloadPhotos(from urls: [String]) async -> [PickedGooglePhoto] {
        var results: [PickedGooglePhoto] = []
        let cookies = await currentCookies()

        for (index, rawURL) in urls.enumerated() {
            let upgraded = Self.upgradeGooglePhotoURL(rawURL)
            var imageData: Data?
            var mimeType = "image/jpeg"

            // 1. Try native URLSession with the WebView's live Google cookies (fast, no CORS limit)
            if let url = URL(string: upgraded),
               let (data, detectedMime) = await Self.fetchImageData(url: url, cookies: cookies) {
                imageData = data
                mimeType = detectedMime
            } else if upgraded != rawURL, let fallbackURL = URL(string: rawURL),
                      let (data, detectedMime) = await Self.fetchImageData(url: fallbackURL, cookies: cookies) {
                imageData = data
                mimeType = detectedMime
            }

            // 2. Fallback: fetch inside the WebView's JS context
            if imageData == nil, let webView {
                if let (data, detectedMime) = await fetchViaWebView(webView: webView, urlString: upgraded) {
                    imageData = data
                    mimeType = detectedMime
                } else if upgraded != rawURL,
                          let (data, detectedMime) = await fetchViaWebView(webView: webView, urlString: rawURL) {
                    imageData = data
                    mimeType = detectedMime
                }
            }

            guard let rawData = imageData, let nsImage = NSImage(data: rawData) else { continue }

            // Ensure broad SMS/RCS compatibility (convert WebP/HEIC to clean JPEG if needed)
            let finalData: Data
            let finalMime: String
            let ext: String
            let lowerMime = mimeType.lowercased()
            if lowerMime == "image/jpeg" || lowerMime == "image/png" || lowerMime == "image/gif" {
                finalData = rawData
                finalMime = lowerMime
                ext = lowerMime == "image/png" ? "png" : (lowerMime == "image/gif" ? "gif" : "jpg")
            } else if let tiff = nsImage.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) {
                finalData = jpeg
                finalMime = "image/jpeg"
                ext = "jpg"
            } else {
                finalData = rawData
                finalMime = lowerMime.hasPrefix("image/") ? lowerMime : "image/jpeg"
                ext = "jpg"
            }

            let fileName = "google-photo-\(index + 1).\(ext)"
            results.append(PickedGooglePhoto(data: finalData, fileName: fileName, mimeType: finalMime))
        }
        return results
    }

    private func currentCookies() async -> [HTTPCookie] {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else { return [] }
        return await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    private static func fetchImageData(url: URL, cookies: [HTTPCookie]) async -> (Data, String)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("https://photos.google.com/", forHTTPHeaderField: "Referer")
        let matching = cookies.filter { cookie in
            guard let host = url.host?.lowercased() else { return false }
            let dom = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == dom || host.hasSuffix("." + dom)
        }
        if !matching.isEmpty {
            let header = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            req.setValue(header, forHTTPHeaderField: "Cookie")
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                return nil
            }
            let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg")
                .split(separator: ";").first.map(String.init) ?? "image/jpeg"
            guard mime.lowercased().hasPrefix("image/") else { return nil }
            return (data, mime)
        } catch {
            return nil
        }
    }

    private func fetchViaWebView(webView: WKWebView, urlString: String) async -> (Data, String)? {
        let js = """
        const resp = await fetch(url, { credentials: 'include' });
        if (!resp.ok) return null;
        const blob = await resp.blob();
        const dataUrl = await new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onloadend = () => resolve(reader.result);
            reader.onerror = reject;
            reader.readAsDataURL(blob);
        });
        return { dataUrl, mime: blob.type || 'image/jpeg' };
        """
        do {
            let raw = try await webView.callAsyncJavaScript(js, arguments: ["url": urlString], contentWorld: .page)
            guard let dict = raw as? [String: Any],
                  let dataUrl = dict["dataUrl"] as? String,
                  let commaIdx = dataUrl.firstIndex(of: ",") else {
                return nil
            }
            let b64 = String(dataUrl[dataUrl.index(after: commaIdx)...])
            guard let data = Data(base64Encoded: b64), !data.isEmpty else { return nil }
            let mime = (dict["mime"] as? String) ?? "image/jpeg"
            return (data, mime)
        } catch {
            return nil
        }
    }

    /// Rewrites a Google Photos thumbnail URL (e.g. `https://lh3.googleusercontent.com/...=w240-h240-no`
    /// or `...=w240-h240-no?authuser=0`) into a crisp high-resolution image URL (`=s2048-no`) suitable for RCS/MMS sharing.
    public nonisolated static func upgradeGooglePhotoURL(_ raw: String) -> String {
        guard raw.contains("googleusercontent.com") else { return raw }
        let querySuffix: String
        let pathPart: String
        if let qIdx = raw.firstIndex(of: "?") {
            pathPart = String(raw[..<qIdx])
            querySuffix = String(raw[qIdx...])
        } else {
            pathPart = raw
            querySuffix = ""
        }
        if let eqRange = pathPart.range(of: "=", options: .backwards) {
            let base = String(pathPart[..<eqRange.lowerBound])
            let suffix = String(pathPart[eqRange.upperBound...])
            if !suffix.contains("/") {
                return base + "=s2048-no" + querySuffix
            }
        }
        return pathPart + "=s2048-no" + querySuffix
    }
}

private struct GooglePhotosWebView: NSViewRepresentable {
    let api: APIClient?
    let controller: GooglePhotosWebController
    let onSelectionChanged: ([String]) -> Void
    let onTitleChanged: (String) -> Void

    private static let photosURL = URL(string: "https://photos.google.com/")!
    private static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    private static let selectionObserverScript = """
    (function() {
        if (window.__gmessagePhotosInstalled) return;
        window.__gmessagePhotosInstalled = true;

        function extractGoogleImageURL(el) {
            if (!el) return null;
            const imgs = el.tagName === 'IMG' ? [el] : Array.from(el.querySelectorAll('img'));
            for (const img of imgs) {
                const src = img.currentSrc || img.src || '';
                if (src.includes('googleusercontent.com') && !src.includes('=s32') && !src.includes('=s48') && !src.includes('=s64')) {
                    return src;
                }
            }
            const nodes = [el, ...Array.from(el.querySelectorAll('[style*="background-image"]'))];
            for (const node of nodes) {
                const bg = (node.style && node.style.backgroundImage) || getComputedStyle(node).backgroundImage || '';
                const m = bg.match(/url\\(["']?(https:\\/\\/[^"')]*googleusercontent\\.com[^"')]+)["']?\\)/);
                if (m && m[1]) return m[1];
            }
            return null;
        }

        function findContainerWithImage(node) {
            let cur = node;
            for (let i = 0; i < 6 && cur; i++) {
                const url = extractGoogleImageURL(cur);
                if (url) return url;
                cur = cur.parentElement;
            }
            return null;
        }

        function collectSelectedURLs() {
            const urls = [];
            const seen = new Set();

            // 1. Multi-selected grid items (checked checkboxes)
            const checked = document.querySelectorAll('[aria-checked="true"]');
            for (const item of checked) {
                const url = findContainerWithImage(item);
                if (url && !seen.has(url)) {
                    seen.add(url);
                    urls.push(url);
                }
            }

            // 2. Single photo opened in Google Photos viewer (/photo/...)
            if (urls.length === 0 && window.location.pathname.includes('/photo/')) {
                let bestUrl = null;
                let bestArea = 0;
                for (const img of document.querySelectorAll('img')) {
                    const src = img.currentSrc || img.src || '';
                    if (!src.includes('googleusercontent.com')) continue;
                    const rect = img.getBoundingClientRect();
                    if (rect.width < 120 || rect.height < 120) continue;
                    if (rect.right < 0 || rect.left > window.innerWidth) continue;
                    const area = rect.width * rect.height;
                    if (area > bestArea) {
                        bestArea = area;
                        bestUrl = src;
                    }
                }
                if (bestUrl) urls.push(bestUrl);
            }
            return urls;
        }

        let lastPayload = '';
        function reportSelection() {
            try {
                const urls = collectSelectedURLs();
                const payload = JSON.stringify(urls);
                if (payload !== lastPayload) {
                    lastPayload = payload;
                    window.webkit.messageHandlers.gmessagePhotos.postMessage({ type: 'selection', urls });
                }
            } catch (e) {}
        }

        document.addEventListener('click', () => setTimeout(reportSelection, 120), true);
        setInterval(reportSelection, 450);
    })();
    """

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectionChanged: onSelectionChanged, onTitleChanged: onTitleChanged)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "gmessagePhotos")
        ucc.addUserScript(WKUserScript(
            source: Self.selectionObserverScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        config.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = Self.safariUserAgent
        controller.webView = webView

        // Pre-seed general .google.com cookies from paired session if not already present, then load Google Photos
        Task { @MainActor in
            await seedGoogleCookiesIfNeeded(in: webView)
            webView.load(URLRequest(url: Self.photosURL))
        }
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "gmessagePhotos")
        nsView.configuration.userContentController.removeAllUserScripts()
        nsView.loadHTMLString("", baseURL: nil)
    }

    @MainActor
    private func seedGoogleCookiesIfNeeded(in webView: WKWebView) async {
        guard let api, let cookieMap = try? await api.googleCookies(), !cookieMap.isEmpty else { return }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let existing: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { cont.resume(returning: $0) }
        }
        let alreadySignedIn = existing.contains { $0.domain.contains("google.com") && ($0.name == "SID" || $0.name == "__Secure-1PSID") }
        guard !alreadySignedIn else { return }

        for (name, value) in cookieMap where !value.isEmpty {
            let isSecure = name.hasPrefix("__Secure-") || name.hasPrefix("__Host-")
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: ".google.com",
                .path: "/",
            ]
            if isSecure {
                props[.secure] = "TRUE"
            }
            if let cookie = HTTPCookie(properties: props) {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    store.setCookie(cookie) { cont.resume() }
                }
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let onSelectionChanged: ([String]) -> Void
        let onTitleChanged: (String) -> Void

        init(onSelectionChanged: @escaping ([String]) -> Void, onTitleChanged: @escaping (String) -> Void) {
            self.onSelectionChanged = onSelectionChanged
            self.onTitleChanged = onTitleChanged
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let title = webView.title, !title.isEmpty {
                DispatchQueue.main.async {
                    self.onTitleChanged(title)
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "gmessagePhotos",
                  let body = message.body as? [String: Any],
                  body["type"] as? String == "selection",
                  let urls = body["urls"] as? [String] else {
                return
            }
            DispatchQueue.main.async {
                self.onSelectionChanged(urls)
            }
        }
    }
}
