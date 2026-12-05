import AppKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

public struct CachedLinkPreview: Codable, Sendable, Equatable {
    public let url: String
    public let title: String?
    public let description: String?
    public let siteName: String?
    public let domain: String
    public let imageLocalPath: String?
    public let failed: Bool
}

@MainActor
@Observable
public final class LinkPreviewService {
    public static let shared = LinkPreviewService()

    /// "contacts" (default, safest), "all", or "off"
    public var mode: String {
        didSet {
            UserDefaults.standard.set(mode, forKey: "gmessage.linkPreviewMode")
        }
    }

    public private(set) var previewsByURL: [String: CachedLinkPreview] = [:]

    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private let cacheDir: URL

    private init() {
        self.mode = UserDefaults.standard.string(forKey: "gmessage.linkPreviewMode") ?? "contacts"
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDir = appSupport
            .appendingPathComponent("GMessage", isDirectory: true)
            .appendingPathComponent("link-previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    public func preview(for urlString: String) -> CachedLinkPreview? {
        guard let cached = previewsByURL[urlString], !cached.failed else { return nil }
        return cached
    }

    public func fetchIfAllowed(url: URL, isFromMe: Bool, isKnownContact: Bool) async {
        let key = url.absoluteString
        guard Self.shouldPrefetch(url: url, isFromMe: isFromMe, isKnownContact: isKnownContact, mode: mode) else {
            return
        }
        if previewsByURL[key] != nil || inFlight.contains(key) {
            return
        }

        // Check disk cache first for instant render across launches
        if let disk = loadFromDisk(urlString: key) {
            previewsByURL[key] = disk
            return
        }

        inFlight.insert(key)
        defer { inFlight.remove(key) }

        let dir = cacheDir
        let fetched = await Task.detached(priority: .utility) {
            await Self.fetchOpenGraphPreview(url: url, cacheDir: dir)
        }.value

        if let fetched {
            previewsByURL[key] = fetched
            saveToDisk(fetched)
        } else {
            // Negative-cache in memory for this session so scrolling doesn't retry dead/blocked URLs
            previewsByURL[key] = CachedLinkPreview(
                url: key,
                title: nil,
                description: nil,
                siteName: nil,
                domain: url.host ?? key,
                imageLocalPath: nil,
                failed: true
            )
        }
    }

    // MARK: - Disk Cache

    private func cacheFileURL(for urlString: String, ext: String) -> URL {
        let hash = SHA256.hash(data: Data(urlString.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(hash).\(ext)")
    }

    private func loadFromDisk(urlString: String) -> CachedLinkPreview? {
        let file = cacheFileURL(for: urlString, ext: "json")
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode(CachedLinkPreview.self, from: data) else {
            return nil
        }
        return decoded
    }

    private func saveToDisk(_ preview: CachedLinkPreview) {
        let file = cacheFileURL(for: preview.url, ext: "json")
        if let data = try? JSONEncoder().encode(preview) {
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: - Privacy-Safe Ephemeral OpenGraph Fetcher

    private nonisolated static func fetchOpenGraphPreview(url: URL, cacheDir: URL) async -> CachedLinkPreview? {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10

        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        do {
            let (bytes, resp) = try await session.bytes(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            guard contentType.isEmpty || contentType.contains("text/html") || contentType.contains("application/xhtml") else {
                return nil
            }

            // Read at most 200 KB of HTML (meta tags live in <head>)
            var htmlData = Data()
            htmlData.reserveCapacity(32768)
            for try await chunk in bytes.lines {
                if let d = (chunk + "\n").data(using: .utf8) {
                    htmlData.append(d)
                }
                if htmlData.count >= 200_000 || chunk.lowercased().contains("</head>") {
                    break
                }
            }

            guard let html = String(data: htmlData, encoding: .utf8) ?? String(data: htmlData, encoding: .isoLatin1) else {
                return nil
            }

            let finalURL = http.url ?? url
            let parsed = parseOpenGraphHTML(html, baseURL: finalURL)
            guard (parsed.title?.isEmpty == false) || (parsed.imageURL != nil) else {
                return nil
            }

            // Download preview thumbnail image (max 3 MB, ephemeral, no cookies)
            var imageLocalPath: String?
            if let imgURL = parsed.imageURL, isSafePublicHTTPURL(imgURL) {
                var imgReq = URLRequest(url: imgURL)
                imgReq.timeoutInterval = 6
                if let (imgData, imgResp) = try? await session.data(for: imgReq),
                   let imgHTTP = imgResp as? HTTPURLResponse,
                   (200...299).contains(imgHTTP.statusCode),
                   !imgData.isEmpty,
                   imgData.count <= 3_000_000,
                   NSImage(data: imgData) != nil {
                    let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
                    let imgPath = cacheDir.appendingPathComponent("\(hash).img")
                    if (try? imgData.write(to: imgPath, options: .atomic)) != nil {
                        imageLocalPath = imgPath.path
                    }
                }
            }

            let domain = (finalURL.host ?? url.host ?? url.absoluteString)
                .replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)

            return CachedLinkPreview(
                url: url.absoluteString,
                title: parsed.title,
                description: parsed.description,
                siteName: parsed.siteName,
                domain: domain,
                imageLocalPath: imageLocalPath,
                failed: false
            )
        } catch {
            return nil
        }
    }

    // MARK: - Pure Static Helpers (Unit Tested)

    public nonisolated static func extractFirstWebURL(from text: String) -> URL? {
        guard !text.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            if let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }

    /// Converts message text into an AttributedString with clickable underlined URLs.
    public nonisolated static func attributedText(from text: String, isFromMe: Bool) -> AttributedString {
        var attr = AttributedString(text)
        guard !text.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return attr
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: nsRange) {
            guard let url = match.url,
                  let swiftRange = Range(match.range, in: text),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: attr),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: attr) else {
                continue
            }
            let attrRange = lower..<upper
            attr[attrRange].link = url
            attr[attrRange].underlineStyle = .single
            if isFromMe {
                attr[attrRange].foregroundColor = .white
            }
        }
        return attr
    }

    public nonisolated static func shouldPrefetch(url: URL, isFromMe: Bool, isKnownContact: Bool, mode: String) -> Bool {
        switch mode {
        case "off":
            return false
        case "contacts":
            if !isFromMe && !isKnownContact {
                return false
            }
        default:
            break
        }

        guard isSafePublicHTTPURL(url) else { return false }

        // Skip one-click auth, login, verification, or unsubscribe links
        let combined = ((url.path) + "?" + (url.query ?? "")).lowercased()
        let sensitiveTokens = [
            "unsubscribe", "optout", "opt-out", "opt_out",
            "verify", "confirm", "activate", "reset-password", "password-reset",
            "magic", "signin", "sign-in", "login", "oauth",
            "token=", "access_token=", "code=", "secret=", "ticket=", "auth="
        ]
        for token in sensitiveTokens where combined.contains(token) {
            return false
        }
        return true
    }

    public nonisolated static func isSafePublicHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".internal") || host == "::1" {
            return false
        }
        // Block private/link-local IPv4 ranges (127.x, 10.x, 192.168.x, 169.254.x, 172.16-31.x, 0.x)
        if host.hasPrefix("127.") || host.hasPrefix("10.") || host.hasPrefix("192.168.") ||
            host.hasPrefix("169.254.") || host.hasPrefix("0.") {
            return false
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return false
            }
        }
        return host.contains(".")
    }

    public struct ParsedOG: Sendable, Equatable {
        public let title: String?
        public let description: String?
        public let siteName: String?
        public let imageURL: URL?
    }

    public nonisolated static func parseOpenGraphHTML(_ html: String, baseURL: URL) -> ParsedOG {
        var metaByKey: [String: String] = [:]

        // Parse <meta ...> tags tolerating either property/name + content attribute order
        if let metaRegex = try? NSRegularExpression(pattern: #"<meta\s+[^>]*>"#, options: [.caseInsensitive]) {
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in metaRegex.matches(in: html, options: [], range: range) {
                guard let swiftRange = Range(match.range, in: html) else { continue }
                let tag = String(html[swiftRange])
                let key = (extractHTMLAttribute("property", from: tag) ?? extractHTMLAttribute("name", from: tag))?.lowercased()
                let content = extractHTMLAttribute("content", from: tag)
                if let key, let content, !content.isEmpty, metaByKey[key] == nil {
                    metaByKey[key] = decodeHTMLEntities(content).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        var title = metaByKey["og:title"] ?? metaByKey["twitter:title"]
        if title == nil || title?.isEmpty == true {
            if let titleRegex = try? NSRegularExpression(pattern: #"<title[^>]*>(.*?)</title>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]),
               let match = titleRegex.firstMatch(in: html, options: [], range: NSRange(html.startIndex..<html.endIndex, in: html)),
               let swiftRange = Range(match.range(at: 1), in: html) {
                let rawTitle = decodeHTMLEntities(String(html[swiftRange]))
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawTitle.isEmpty {
                    title = rawTitle
                }
            }
        }

        let desc = metaByKey["og:description"] ?? metaByKey["twitter:description"] ?? metaByKey["description"]
        let siteName = metaByKey["og:site_name"]
        let rawImg = metaByKey["og:image"] ?? metaByKey["og:image:secure_url"] ?? metaByKey["twitter:image"]
        var imageURL: URL?
        if let rawImg, !rawImg.isEmpty {
            if rawImg.hasPrefix("//") {
                imageURL = URL(string: "https:" + rawImg)
            } else {
                imageURL = URL(string: rawImg, relativeTo: baseURL)?.absoluteURL
            }
        }

        return ParsedOG(title: title, description: desc, siteName: siteName, imageURL: imageURL)
    }

    private nonisolated static func extractHTMLAttribute(_ name: String, from tag: String) -> String? {
        let pattern = #"(?:^|\s)"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, options: [], range: NSRange(tag.startIndex..<tag.endIndex, in: tag)) else {
            return nil
        }
        for group in 1...3 {
            let r = match.range(at: group)
            if r.location != NSNotFound, let sr = Range(r, in: tag) {
                return String(tag[sr])
            }
        }
        return nil
    }

    private nonisolated static func decodeHTMLEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#x2F;", with: "/")
    }
}
