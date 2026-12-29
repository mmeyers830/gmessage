import AppKit
import CryptoKit
import Darwin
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

public struct ResolvedLinkPreview: Equatable, Sendable {
    public let url: String
    public let title: String?
    public let description: String?
    public let domain: String
    public let imageLocalPath: String?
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
    public private(set) var remoteImagesByURL: [String: String] = [:]

    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var inFlightImages: Set<String> = []
    @ObservationIgnored private let cacheGeneration = CacheGenerationBox()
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
        guard let cached = previewsByURL[urlString],
              !cached.failed,
              !Self.isBareShellStub(
                  title: cached.title,
                  description: cached.description,
                  imageLocalPath: cached.imageLocalPath,
                  domain: cached.domain
              ) else {
            return nil
        }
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
        let genBox = cacheGeneration
        let startGen = genBox.current()
        let fetched = await Task.detached(priority: .utility) {
            await Self.fetchOpenGraphPreview(url: url, cacheDir: dir, isCurrent: { genBox.current() == startGen })
        }.value

        // Drop results if clearCache() / unpair() ran while this fetch was in flight
        guard genBox.current() == startGen else {
            if let imgPath = fetched?.imageLocalPath {
                try? FileManager.default.removeItem(atPath: imgPath)
            }
            return
        }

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

    public func cachedImagePath(for imageURLString: String) -> String? {
        if let path = remoteImagesByURL[imageURLString], !path.isEmpty {
            return path
        }
        return nil
    }

    public func fetchImageIfAllowed(imageURL: URL, pageURL: URL, isFromMe: Bool, isKnownContact: Bool) async {
        let key = imageURL.absoluteString
        if remoteImagesByURL[key] != nil || inFlightImages.contains(key) {
            return
        }
        guard Self.shouldPrefetch(url: pageURL, isFromMe: isFromMe, isKnownContact: isKnownContact, mode: mode),
              Self.isSafePublicHTTPURL(imageURL) else {
            return
        }

        let diskFile = cacheFileURL(for: "img:" + key, ext: "img")
        if FileManager.default.fileExists(atPath: diskFile.path) {
            remoteImagesByURL[key] = diskFile.path
            return
        }

        inFlightImages.insert(key)
        defer { inFlightImages.remove(key) }

        let genBox = cacheGeneration
        let startGen = genBox.current()
        let fetchedPath = await Task.detached(priority: .utility) {
            await Self.downloadSafeImage(url: imageURL, destination: diskFile, isCurrent: { genBox.current() == startGen })
        }.value

        guard genBox.current() == startGen else {
            if let path = fetchedPath {
                try? FileManager.default.removeItem(atPath: path)
            }
            return
        }
        remoteImagesByURL[key] = fetchedPath ?? ""
    }

    public func clearCache() {
        cacheGeneration.bump()
        previewsByURL.removeAll()
        inFlight.removeAll()
        remoteImagesByURL.removeAll()
        inFlightImages.removeAll()
        if let files = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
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
        if !decoded.failed && Self.isBareShellStub(
            title: decoded.title,
            description: decoded.description,
            imageLocalPath: decoded.imageLocalPath,
            domain: decoded.domain
        ) {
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

    private nonisolated static func makeEphemeralSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config, delegate: SafeRedirectDelegate(), delegateQueue: nil)
    }

    private nonisolated static func downloadSafeImage(
        url: URL,
        destination: URL,
        using existingSession: URLSession? = nil,
        isCurrent: @Sendable () -> Bool = { true }
    ) async -> String? {
        guard isCurrent(), isSafeResolvedHTTPURL(url) else { return nil }
        let session = existingSession ?? makeEphemeralSession()
        defer {
            if existingSession == nil {
                session.invalidateAndCancel()
            }
        }
        var imgReq = URLRequest(url: url)
        imgReq.timeoutInterval = 6
        let maxBytes = 3_000_000
        do {
            let (bytes, imgResp) = try await session.bytes(for: imgReq)
            guard isCurrent(),
                  let imgHTTP = imgResp as? HTTPURLResponse,
                  (200...299).contains(imgHTTP.statusCode) else {
                return nil
            }
            if imgResp.expectedContentLength > Int64(maxBytes) {
                return nil
            }
            if let finalURL = imgHTTP.url, !isSafePublicHTTPURL(finalURL) {
                return nil
            }
            var imgData = Data()
            imgData.reserveCapacity(min(max(Int(imgResp.expectedContentLength), 4096), 262_144))
            for try await byte in bytes {
                imgData.append(byte)
                if imgData.count > maxBytes || !isCurrent() {
                    return nil
                }
            }
            guard isCurrent(), !imgData.isEmpty, NSImage(data: imgData) != nil else { return nil }
            try imgData.write(to: destination, options: .atomic)
            if !isCurrent() {
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
            return destination.path
        } catch {
            return nil
        }
    }

    private nonisolated static func fetchOpenGraphPreview(
        url: URL,
        cacheDir: URL,
        isCurrent: @Sendable () -> Bool = { true }
    ) async -> CachedLinkPreview? {
        guard isCurrent(), isSafeResolvedHTTPURL(url) else { return nil }
        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        do {
            let (bytes, resp) = try await session.bytes(for: req)
            guard isCurrent(), let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            guard contentType.isEmpty || contentType.contains("text/html") || contentType.contains("application/xhtml") else {
                return nil
            }

            // Stream bytes directly with a hard 200 KB cap (prevents unbounded buffering on single-line/minified HTML)
            let maxHTMLBytes = 200_000
            var htmlData = Data()
            htmlData.reserveCapacity(32768)
            for try await byte in bytes {
                htmlData.append(byte)
                if htmlData.count >= maxHTMLBytes {
                    break
                }
                // Stop early as soon as </head> is closed
                if byte == 0x3E && htmlData.count >= 7 {
                    let tail = htmlData.suffix(7)
                    if String(data: tail, encoding: .ascii)?.lowercased() == "</head>" {
                        break
                    }
                }
                if !isCurrent() {
                    return nil
                }
            }

            guard isCurrent(), let html = String(data: htmlData, encoding: .utf8) ?? String(data: htmlData, encoding: .isoLatin1) else {
                return nil
            }

            let finalURL = http.url ?? url
            let parsed = parseOpenGraphHTML(html, baseURL: finalURL)
            guard (parsed.title?.isEmpty == false) || (parsed.imageURL != nil) else {
                return nil
            }

            // Download preview thumbnail image (streamed max 3 MB, ephemeral, no cookies, SSRF-checked)
            var imageLocalPath: String?
            if let imgURL = parsed.imageURL {
                let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
                let imgPath = cacheDir.appendingPathComponent("\(hash).img")
                imageLocalPath = await downloadSafeImage(url: imgURL, destination: imgPath, using: session, isCurrent: isCurrent)
            }

            let domain = (finalURL.host ?? url.host ?? url.absoluteString)
                .replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)

            if isBareShellStub(
                title: parsed.title,
                description: parsed.description,
                imageLocalPath: imageLocalPath,
                domain: domain
            ) {
                return nil
            }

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

    /// Detects empty anti-bot / JavaScript shell responses (e.g. X.com returning only `<title>X</title>`
    /// with no description or image, or Cloudflare "Just a moment...") so they never overwrite richer previews.
    public nonisolated static func isBareShellStub(
        title: String?,
        description: String?,
        imageLocalPath: String?,
        domain: String
    ) -> Bool {
        let hasDesc = !(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasImage = !(imageLocalPath?.isEmpty ?? true)
        if hasDesc || hasImage {
            return false
        }
        let cleanTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanTitle.isEmpty {
            return true
        }
        let cleanDomain = domain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let domainBase = cleanDomain.split(separator: ".").first.map(String.init) ?? cleanDomain
        if cleanTitle == cleanDomain || cleanTitle == domainBase {
            return true
        }
        let genericShellTitles: Set<String> = [
            "x", "twitter", "x (formerly twitter)",
            "just a moment...", "just a moment",
            "attention required! | cloudflare",
            "access denied", "403 forbidden", "404 not found",
            "page not found", "robot or human?",
            "verify you are human", "javascript is not available",
            "javascript is not available.",
            "sign in", "log in", "login", "error", "redirecting...",
        ]
        return genericShellTitles.contains(cleanTitle)
    }

    /// Combines Google Messages' server-supplied `LinkPreview` with GMessage's locally fetched
    /// `CachedLinkPreview`, always preferring richer metadata and never letting a bare stub
    /// overwrite a complete server preview.
    public nonisolated static func resolveDisplayPreview(
        server: LinkPreview?,
        cached: CachedLinkPreview?,
        cachedServerImagePath: String?
    ) -> ResolvedLinkPreview? {
        let usableCached: CachedLinkPreview? = {
            guard let cached, !cached.failed else { return nil }
            if isBareShellStub(
                title: cached.title,
                description: cached.description,
                imageLocalPath: cached.imageLocalPath,
                domain: cached.domain
            ) {
                return nil
            }
            return cached
        }()

        let serverTitle = server?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverDesc = server?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverImage = (cachedServerImagePath?.isEmpty == false) ? cachedServerImagePath : nil
        let serverHasAny = server != nil && (
            !(serverTitle?.isEmpty ?? true)
            || !(serverDesc?.isEmpty ?? true)
            || serverImage != nil
            || !(server?.imageUrl?.isEmpty ?? true)
        )

        func richness(title: String?, desc: String?, hasImage: Bool) -> Int {
            var score = 0
            if let t = title, !t.isEmpty { score += 1 }
            if let d = desc, !d.isEmpty { score += 2 }
            if hasImage { score += 3 }
            return score
        }

        if let server, serverHasAny, let cached = usableCached {
            let sScore = richness(
                title: serverTitle,
                desc: serverDesc,
                hasImage: serverImage != nil || !(server.imageUrl?.isEmpty ?? true)
            )
            let cTitle = cached.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cDesc = cached.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cScore = richness(title: cTitle, desc: cDesc, hasImage: !(cached.imageLocalPath?.isEmpty ?? true))

            if sScore >= cScore {
                return ResolvedLinkPreview(
                    url: server.url,
                    title: (serverTitle?.isEmpty == false) ? serverTitle : cTitle,
                    description: (serverDesc?.isEmpty == false) ? serverDesc : cDesc,
                    domain: (server.domain?.isEmpty == false) ? server.domain! : (cached.siteName ?? cached.domain),
                    imageLocalPath: serverImage ?? cached.imageLocalPath
                )
            } else {
                return ResolvedLinkPreview(
                    url: cached.url,
                    title: (cTitle?.isEmpty == false) ? cTitle : serverTitle,
                    description: (cDesc?.isEmpty == false) ? cDesc : serverDesc,
                    domain: cached.siteName ?? cached.domain,
                    imageLocalPath: cached.imageLocalPath ?? serverImage
                )
            }
        }

        if let server, serverHasAny {
            return ResolvedLinkPreview(
                url: server.url,
                title: serverTitle,
                description: serverDesc,
                domain: (server.domain?.isEmpty == false) ? server.domain! : server.url,
                imageLocalPath: serverImage
            )
        }

        if let cached = usableCached {
            return ResolvedLinkPreview(
                url: cached.url,
                title: cached.title,
                description: cached.description,
                domain: cached.siteName ?? cached.domain,
                imageLocalPath: cached.imageLocalPath
            )
        }

        return nil
    }

    // MARK: - Pure Static Helpers (Unit Tested)

    private nonisolated static let sharedLinkDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    public nonisolated static func extractFirstWebURL(from text: String) -> URL? {
        guard !text.isEmpty, let detector = sharedLinkDetector else {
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

    /// Returns all detected link ranges and URLs in `text` (http/https/mailto/tel).
    public nonisolated static func detectedLinkRanges(in text: String) -> [(range: NSRange, url: URL)] {
        guard !text.isEmpty, let detector = sharedLinkDetector else {
            return []
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var out: [(NSRange, URL)] = []
        for match in detector.matches(in: text, options: [], range: nsRange) {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto", "tel"].contains(scheme) else {
                continue
            }
            out.append((match.range, url))
        }
        return out
    }

    public nonisolated static func hasLinks(in text: String) -> Bool {
        !detectedLinkRanges(in: text).isEmpty
    }

    /// Converts message text into an AttributedString with clickable underlined URLs.
    public nonisolated static func attributedText(from text: String, isFromMe: Bool) -> AttributedString {
        var attr = AttributedString(text)
        for item in detectedLinkRanges(in: text) {
            guard let swiftRange = Range(item.range, in: text),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: attr),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: attr) else {
                continue
            }
            let attrRange = lower..<upper
            attr[attrRange].link = item.url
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
              var host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // Strip trailing FQDN dots so "localhost." and "printer.local." cannot bypass suffix checks
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty, !host.contains("%") else { return false }

        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".internal") || host.hasSuffix(".localhost") {
            return false
        }

        // Check IPv6 literals via inet_pton (catches expanded, zero-padded, IPv4-mapped/compatible, NAT64, fe80::/10, fc00::/7)
        if host.contains(":") {
            var addr6 = in6_addr()
            guard inet_pton(AF_INET6, host, &addr6) == 1 else {
                return false
            }
            return isPublicIPv6(addr6)
        }

        // Check IPv4 literals including octal (0177.0.0.1), hex (0x7f.0.0.1), and decimal integer forms via inet_aton
        var addr4 = in_addr()
        if inet_aton(host, &addr4) != 0 {
            return isPublicIPv4(UInt32(bigEndian: addr4.s_addr))
        }

        return host.contains(".")
    }

    /// Performs literal validation plus DNS resolution via getaddrinfo to verify every resolved IP is globally routable.
    public nonisolated static func isSafeResolvedHTTPURL(_ url: URL) -> Bool {
        guard isSafePublicHTTPURL(url), var host = url.host?.lowercased() else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }

        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else {
            return false
        }
        defer { freeaddrinfo(first) }

        var checkedAny = false
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                checkedAny = true
                if !isPublicIPv4(UInt32(bigEndian: sin.sin_addr.s_addr)) {
                    return false
                }
            } else if info.pointee.ai_family == AF_INET6, let sa = info.pointee.ai_addr {
                let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                checkedAny = true
                if !isPublicIPv6(sin6.sin6_addr) {
                    return false
                }
            }
            cur = info.pointee.ai_next
        }
        return checkedAny
    }

    private nonisolated static func isPublicIPv4(_ ip: UInt32) -> Bool {
        let b0 = (ip >> 24) & 0xff
        let b1 = (ip >> 16) & 0xff
        let b2 = (ip >> 8) & 0xff
        if b0 == 0 { return false }                             // 0.0.0.0/8
        if b0 == 10 { return false }                            // 10.0.0.0/8 (RFC1918)
        if b0 == 100 && (b1 & 0xc0) == 64 { return false }      // 100.64.0.0/10 (CGNAT)
        if b0 == 127 { return false }                           // 127.0.0.0/8 (loopback)
        if b0 == 169 && b1 == 254 { return false }              // 169.254.0.0/16 (link-local / cloud metadata)
        if b0 == 172 && (16...31).contains(b1) { return false } // 172.16.0.0/12 (RFC1918)
        if b0 == 192 && b1 == 0 && b2 == 0 { return false }     // 192.0.0.0/24 (IETF protocol)
        if b0 == 192 && b1 == 0 && b2 == 2 { return false }     // 192.0.2.0/24 (TEST-NET-1)
        if b0 == 192 && b1 == 168 { return false }              // 192.168.0.0/16 (RFC1918)
        if b0 == 198 && (b1 == 18 || b1 == 19) { return false } // 198.18.0.0/15 (benchmarking)
        if b0 == 198 && b1 == 51 && b2 == 100 { return false }  // 198.51.100.0/24 (TEST-NET-2)
        if b0 == 203 && b1 == 0 && b2 == 113 { return false }   // 203.0.113.0/24 (TEST-NET-3)
        if b0 >= 224 { return false }                           // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved
        return true
    }

    private nonisolated static func isPublicIPv6(_ addr: in6_addr) -> Bool {
        let bytes: [UInt8] = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return false }

        // Unspecified :: and loopback ::1
        let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && (bytes[15] == 0 || bytes[15] == 1) { return false }

        // IPv4-compatible ::w.x.y.z
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isPublicIPv4(v4)
        }
        // IPv4-mapped ::ffff:w.x.y.z
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isPublicIPv4(v4)
        }
        // NAT64 well-known 64:ff9b::/96 and local-use 64:ff9b:1::/48
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b {
            return false
        }
        // Discard-only 100::/64
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) {
            return false
        }
        // ULA fc00::/7
        if (bytes[0] & 0xfe) == 0xfc { return false }
        // Link-local fe80::/10 and site-local fec0::/10
        if bytes[0] == 0xfe && (bytes[1] & 0x80) == 0x80 { return false }
        // Multicast ff00::/8
        if bytes[0] == 0xff { return false }
        // Documentation 2001:db8::/32
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
        // Only allow global unicast (2000::/3)
        return (bytes[0] & 0xe0) == 0x20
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

private final class CacheGenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int = 0

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func bump() {
        lock.lock()
        value &+= 1
        lock.unlock()
    }
}

private final class SafeRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, LinkPreviewService.isSafeResolvedHTTPURL(url) {
            completionHandler(request)
        } else {
            // Block redirect to private/loopback/non-HTTP targets (SSRF guard)
            completionHandler(nil)
        }
    }
}
