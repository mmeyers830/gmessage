import CryptoKit
import Foundation

public struct APIError: LocalizedError, Sendable {
    public let statusCode: Int
    public let message: String

    public var errorDescription: String? { message }
}

public actor APIClient {
    private let endpoint: CoreEndpoint
    private let session: URLSession
    private let mediaSession: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public init(endpoint: CoreEndpoint) {
        self.endpoint = endpoint
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        self.session = URLSession(configuration: config)
        let mediaConfig = URLSessionConfiguration.default
        mediaConfig.timeoutIntervalForRequest = 180
        mediaConfig.timeoutIntervalForResource = 600
        self.mediaSession = URLSession(configuration: mediaConfig)
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    nonisolated public var baseURL: URL { endpoint.baseURL }
    nonisolated public var token: String { endpoint.token }

    nonisolated public func mediaURL(for attachment: MediaAttachment, thumbnail: Bool = false) -> URL? {
        let primaryID = thumbnail ? attachment.thumbnailMediaId : attachment.mediaId
        let fallbackID = thumbnail ? attachment.mediaId : attachment.thumbnailMediaId
        let useThumb: Bool
        let id: String
        if let primaryID, !primaryID.isEmpty {
            id = primaryID
            useThumb = thumbnail
        } else if let fallbackID, !fallbackID.isEmpty {
            id = fallbackID
            useThumb = !thumbnail
        } else {
            return nil
        }
        let key = useThumb ? (attachment.thumbKeyB64 ?? attachment.decryptionKeyB64) : (attachment.decryptionKeyB64 ?? attachment.thumbKeyB64)
        var url = endpoint.baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("media")
        if attachment.isVideo && !useThumb {
            // Give AVURLAsset / AVPlayer an explicit container extension in the URL path
            let ext = Self.fileExtension(for: attachment.mimeType, fallbackName: attachment.fileName)
            let safeExt = ext == "bin" ? "mp4" : ext
            url = url.appendingPathComponent("video.\(safeExt)")
        } else if attachment.isAudio && !useThumb {
            // Give AVURLAsset / AVPlayer an explicit audio extension (including .caf, .m4a, .mp3, .amr)
            let ext = Self.fileExtension(for: attachment.mimeType, fallbackName: attachment.fileName)
            let safeExt = ext == "bin" ? "m4a" : ext
            url = url.appendingPathComponent("audio.\(safeExt)")
        }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "token", value: endpoint.token),
        ]
        if let key, !key.isEmpty {
            items.append(URLQueryItem(name: "key", value: key))
        }
        if !attachment.mimeType.isEmpty {
            items.append(URLQueryItem(name: "mime", value: attachment.mimeType))
        }
        comps?.queryItems = items
        if let encoded = comps?.percentEncodedQuery {
            comps?.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
        }
        return comps?.url
    }

    nonisolated public func avatarURL(participantId: String) -> URL? {
        guard !participantId.isEmpty else { return nil }
        let url = endpoint.baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("avatars")
            .appendingPathComponent(participantId)
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "token", value: endpoint.token)]
        return comps?.url
    }

    // MARK: - Core Requests

    private func buildURL(segments: [String], query: [URLQueryItem] = []) -> URL {
        var url = endpoint.baseURL
        for seg in segments {
            url.appendPathComponent(seg)
        }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query
        }
        return comps.url!
    }

    private func request<T: Decodable>(_ segments: [String], method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil, contentType: String? = "application/json") async throws -> T {
        var req = URLRequest(url: buildURL(segments: segments, query: query))
        req.httpMethod = method
        req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            if let contentType {
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
        }

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw APIError(statusCode: 0, message: "Invalid response from sync core")
        }
        guard (200..<300).contains(http.statusCode) else {
            if let errObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msg = errObj["error"] as? String {
                throw APIError(statusCode: http.statusCode, message: msg)
            }
            throw APIError(statusCode: http.statusCode, message: "HTTP \(http.statusCode)")
        }
        return try decoder.decode(T.self, from: data)
    }

    private func request<T: Decodable>(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil, contentType: String? = "application/json") async throws -> T {
        let segments = path.split(separator: "/").map(String.init)
        return try await request(segments, method: method, query: query, body: body, contentType: contentType)
    }

    private func requestVoid(_ segments: [String], method: String = "POST", query: [URLQueryItem] = [], body: Data? = nil) async throws {
        struct OKResp: Decodable { let ok: Bool? }
        let _: OKResp = try await request(segments, method: method, query: query, body: body)
    }

    private func requestVoid(_ path: String, method: String = "POST", query: [URLQueryItem] = [], body: Data? = nil) async throws {
        let segments = path.split(separator: "/").map(String.init)
        try await requestVoid(segments, method: method, query: query, body: body)
    }

    // MARK: - Status & Lifecycle

    public func status() async throws -> StatusResponse {
        try await request("api/status")
    }

    public func startGaiaPairing(rawCookies: String? = nil, cookies: [String: String]? = nil) async throws -> PairingStatus {
        struct Body: Encodable {
            let rawCookies: String?
            let cookies: [String: String]?
        }
        let data = try encoder.encode(Body(rawCookies: rawCookies, cookies: cookies))
        return try await request("api/pair/gaia", method: "POST", body: data)
    }

    public func startQRPairing() async throws -> PairingStatus {
        try await request("api/pair/qr", method: "POST")
    }

    public func cancelPairing() async throws {
        try await requestVoid("api/pair/cancel", method: "POST")
    }

    public func unpair() async throws -> StatusResponse {
        try await request("api/unpair", method: "POST")
    }

    public func reconnect() async throws -> StatusResponse {
        try await request("api/reconnect", method: "POST")
    }

    public func takeoverSession() async throws -> StatusResponse {
        try await request("api/takeover", method: "POST")
    }

    public func pauseSession(reason: String = "manual") async throws -> StatusResponse {
        struct Body: Encodable { let reason: String }
        let data = try encoder.encode(Body(reason: reason))
        return try await request("api/pause", method: "POST", body: data)
    }

    public func resumeSession() async throws -> StatusResponse {
        try await request("api/resume", method: "POST")
    }

    public func triggerSync() async throws {
        try await requestVoid("api/sync", method: "POST")
    }

    // MARK: - Conversations & Messages

    public func listConversations(folder: String = "inbox", limit: Int = 200) async throws -> [Conversation] {
        try await request("api/conversations", query: [
            URLQueryItem(name: "folder", value: folder),
            URLQueryItem(name: "limit", value: "\(limit)")
        ])
    }

    public func createConversation(numbers: [String], groupName: String? = nil, createRcsGroup: Bool = false) async throws -> Conversation {
        struct Body: Encodable {
            let numbers: [String]
            let groupName: String?
            let createRcsGroup: Bool
        }
        let data = try encoder.encode(Body(numbers: numbers, groupName: groupName, createRcsGroup: createRcsGroup))
        return try await request("api/conversations", method: "POST", body: data)
    }

    public func listMessages(conversationId: String, limit: Int = 80, before: Int64 = 0, beforeId: String? = nil, refresh: Bool = false) async throws -> [Message] {
        var q = [URLQueryItem(name: "limit", value: "\(limit)")]
        if before > 0 { q.append(URLQueryItem(name: "before", value: "\(before)")) }
        if let beforeId, !beforeId.isEmpty { q.append(URLQueryItem(name: "beforeId", value: beforeId)) }
        if refresh { q.append(URLQueryItem(name: "refresh", value: "1")) }
        return try await request(["api", "conversations", conversationId, "messages"], query: q)
    }

    public func requestFullSizeMedia(messageId: String, actionMessageId: String) async throws {
        struct Body: Encodable { let messageId: String; let actionMessageId: String }
        let data = try encoder.encode(Body(messageId: messageId, actionMessageId: actionMessageId))
        try await requestVoid(["api", "media", "request-full"], method: "POST", body: data)
    }

    public func sendMessage(conversationId: String, text: String, tmpId: String? = nil, replyToId: String? = nil, forceRcs: Bool = false, simNumber: Int32 = 0, preserveDraft: Bool = false, draftSeq: UInt64? = nil) async throws -> Message {
        struct Body: Encodable {
            let conversationId: String
            let text: String
            let tmpId: String?
            let replyToId: String?
            let forceRcs: Bool
            let simNumber: Int32
            let preserveDraft: Bool
            let draftSeq: UInt64?
        }
        let data = try encoder.encode(Body(conversationId: conversationId, text: text, tmpId: tmpId, replyToId: replyToId, forceRcs: forceRcs, simNumber: simNumber, preserveDraft: preserveDraft, draftSeq: draftSeq))
        return try await request("api/messages/send", method: "POST", body: data)
    }

    public func sendMedia(conversationId: String, fileURL: URL, caption: String = "", replyToId: String? = nil, preserveDraft: Bool = false, draftSeq: UInt64? = nil) async throws -> Message {
        let fileData = try Data(contentsOf: fileURL)
        return try await sendMediaData(
            conversationId: conversationId,
            data: fileData,
            fileName: fileURL.lastPathComponent,
            mimeType: Self.mimeType(for: fileURL.pathExtension),
            caption: caption,
            replyToId: replyToId,
            preserveDraft: preserveDraft,
            draftSeq: draftSeq
        )
    }

    public func sendMediaData(conversationId: String, data: Data, fileName: String, mimeType: String, caption: String = "", replyToId: String? = nil, preserveDraft: Bool = false, draftSeq: UInt64? = nil) async throws -> Message {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        appendField("conversationId", conversationId)
        appendField("mimeType", mimeType)
        if !caption.isEmpty { appendField("caption", caption) }
        if let replyToId, !replyToId.isEmpty { appendField("replyToId", replyToId) }
        if preserveDraft { appendField("preserveDraft", "1") }
        if let draftSeq, draftSeq > 0 { appendField("draftSeq", "\(draftSeq)") }

        let safeFileName = Self.sanitizeMultipartFilename(fileName)
        let safeMimeType = Self.sanitizeHeaderValue(mimeType)

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(safeMimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        return try await request(
            "api/messages/send-media",
            method: "POST",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )
    }

    public func sendReaction(conversationId: String, messageId: String, emoji: String, action: String = "add") async throws {
        struct Body: Encodable {
            let conversationId: String
            let messageId: String
            let emoji: String
            let action: String
        }
        let data = try encoder.encode(Body(conversationId: conversationId, messageId: messageId, emoji: emoji, action: action))
        try await requestVoid("api/messages/react", method: "POST", body: data)
    }

    public func deleteMessage(conversationId: String, messageId: String) async throws {
        try await requestVoid(["api", "messages", messageId], method: "DELETE", query: [
            URLQueryItem(name: "conversationId", value: conversationId)
        ])
    }

    public func markRead(conversationId: String, messageId: String? = nil) async throws {
        struct Body: Encodable { let messageId: String? }
        let data = try encoder.encode(Body(messageId: messageId))
        try await requestVoid(["api", "conversations", conversationId, "read"], method: "POST", body: data)
    }

    public func setTyping(conversationId: String, typing: Bool) async throws {
        struct Body: Encodable { let typing: Bool }
        let data = try encoder.encode(Body(typing: typing))
        try await requestVoid(["api", "conversations", conversationId, "typing"], method: "POST", body: data)
    }

    public func conversationAction(conversationId: String, action: String, name: String? = nil) async throws {
        struct Body: Encodable { let action: String; let name: String? }
        let data = try encoder.encode(Body(action: action, name: name))
        try await requestVoid(["api", "conversations", conversationId, "action"], method: "POST", body: data)
    }

    public func saveDraft(conversationId: String, text: String, seq: UInt64? = nil) async throws {
        struct Body: Encodable {
            let text: String
            let seq: UInt64?
        }
        let data = try encoder.encode(Body(text: text, seq: seq))
        try await requestVoid(["api", "conversations", conversationId, "draft"], method: "POST", body: data)
    }

    public nonisolated func flushDraftsSync(_ items: [(conversationId: String, text: String, seq: UInt64)], totalTimeout: TimeInterval = 0.5) {
        guard !items.isEmpty else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = totalTimeout
        config.timeoutIntervalForResource = totalTimeout
        let flushSession = URLSession(configuration: config)
        defer { flushSession.invalidateAndCancel() }

        let group = DispatchGroup()
        let enc = JSONEncoder()
        struct Body: Encodable {
            let text: String
            let seq: UInt64
        }
        for item in items {
            guard !item.conversationId.isEmpty,
                  let body = try? enc.encode(Body(text: item.text, seq: item.seq)) else { continue }
            var url = endpoint.baseURL
            url.appendPathComponent("api")
            url.appendPathComponent("conversations")
            url.appendPathComponent(item.conversationId)
            url.appendPathComponent("draft")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            group.enter()
            let task = flushSession.dataTask(with: req) { _, _, _ in
                group.leave()
            }
            task.resume()
        }
        _ = group.wait(timeout: .now() + totalTimeout)
    }

    public func leaveGroup(conversationId: String) async throws {
        try await requestVoid(["api", "conversations", conversationId, "leave"], method: "POST")
    }

    public func search(query: String, limit: Int = 50) async throws -> SearchResult {
        try await request("api/search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "\(limit)")
        ])
    }

    public func listContacts(query: String = "") async throws -> [Contact] {
        var q: [URLQueryItem] = []
        if !query.isEmpty { q.append(URLQueryItem(name: "q", value: query)) }
        return try await request("api/contacts", query: q)
    }

    public func googleCookies() async throws -> [String: String] {
        struct Resp: Decodable { let cookies: [String: String] }
        let resp: Resp = try await request("api/google-cookies")
        return resp.cookies
    }

    public func downloadMediaToTempFile(attachment: MediaAttachment) async throws -> URL {
        // Never short-circuit to a tiny 60x80 inline protobuf preview when a crisp remote media/thumbnail ID exists
        if let localPath = attachment.localPath,
           FileManager.default.fileExists(atPath: localPath),
           (!attachment.isInlinePreviewPath || !attachment.hasRemoteMedia) {
            return URL(fileURLWithPath: localPath)
        }
        let candidates = [
            mediaURL(for: attachment, thumbnail: false),
            mediaURL(for: attachment, thumbnail: true),
        ].compactMap { $0 }
        guard !candidates.isEmpty else {
            throw APIError(statusCode: 400, message: "Missing media URL")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("GMessagePreview", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let idHash = SHA256.hash(data: Data(attachment.id.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let expectedExt = Self.fileExtension(for: attachment.mimeType, fallbackName: attachment.fileName)
        let expectedBase: String = {
            if let fn = attachment.fileName?.trimmingCharacters(in: .whitespacesAndNewlines), !fn.isEmpty {
                let last = (fn as NSString).lastPathComponent
                return last.contains(".") ? last : "\(last).\(expectedExt)"
            }
            return "attachment.\(expectedExt)"
        }()
        let cachedDest = dir.appendingPathComponent("\(idHash)-\(expectedBase)")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cachedDest.path),
           let size = attrs[.size] as? NSNumber, size.int64Value > 0 {
            return cachedDest
        }

        var seen = Set<String>()
        var lastError: Error = APIError(statusCode: 502, message: "Could not download attachment")
        var downloadedTmpURL: URL?
        var responseMime: String?

        for url in candidates {
            guard seen.insert(url.absoluteString).inserted else { continue }
            do {
                let (tmpURL, resp) = try await mediaSession.download(from: url)
                guard let http = resp as? HTTPURLResponse else {
                    try? FileManager.default.removeItem(at: tmpURL)
                    continue
                }
                let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: tmpURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if (200..<300).contains(http.statusCode), fileSize > 0, !contentType.contains("application/json") {
                    downloadedTmpURL = tmpURL
                    responseMime = contentType.split(separator: ";").first.map(String.init)
                    break
                }
                if let errData = try? Data(contentsOf: tmpURL),
                   let errObj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any],
                   let msg = errObj["error"] as? String {
                    lastError = APIError(statusCode: http.statusCode, message: msg)
                } else {
                    lastError = APIError(statusCode: http.statusCode, message: "HTTP \(http.statusCode)")
                }
                try? FileManager.default.removeItem(at: tmpURL)
            } catch {
                lastError = error
            }
        }

        guard let tmpURL = downloadedTmpURL else {
            if let localPath = attachment.localPath, FileManager.default.fileExists(atPath: localPath) {
                return URL(fileURLWithPath: localPath)
            }
            throw lastError
        }
        let effectiveMime = (responseMime?.isEmpty == false && responseMime != "application/octet-stream")
            ? responseMime!
            : attachment.mimeType
        let ext = Self.fileExtension(for: effectiveMime, fallbackName: attachment.fileName)
        let baseRaw: String = {
            if let fn = attachment.fileName?.trimmingCharacters(in: .whitespacesAndNewlines), !fn.isEmpty {
                let last = (fn as NSString).lastPathComponent
                if last.contains(".") {
                    return last
                }
                return "\(last).\(ext)"
            }
            return "attachment.\(ext)"
        }()
        let fileName = "\(idHash)-\(baseRaw)"
        let dest = dir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmpURL, to: dest)
        return dest
    }

    // MARK: - SSE Event Stream

    public nonisolated func eventStream() -> AsyncStream<SSEEvent> {
        let ep = self.endpoint
        return AsyncStream { continuation in
            let task = Task {
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 120
                config.timeoutIntervalForResource = .infinity
                let sseSession = URLSession(configuration: config)
                defer { sseSession.invalidateAndCancel() }
                let decoder = JSONDecoder()
                var hadConnectedOnce = false

                while !Task.isCancelled {
                    var req = URLRequest(url: ep.baseURL.appendingPathComponent("api").appendingPathComponent("events"))
                    req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    do {
                        let (bytes, resp) = try await sseSession.bytes(for: req)
                        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                            try await Task.sleep(for: .seconds(2))
                            continue
                        }
                        if hadConnectedOnce {
                            continuation.yield(SSEEvent(
                                type: "sse_reconnected",
                                timestamp: Int64(Date().timeIntervalSince1970 * 1000),
                                status: nil,
                                conversation: nil,
                                message: nil,
                                conversationId: nil,
                                messageId: nil,
                                typing: nil,
                                pairing: nil,
                                isNewIncoming: nil
                            ))
                        }
                        hadConnectedOnce = true
                        for try await line in bytes.lines {
                            if Task.isCancelled { break }
                            guard line.hasPrefix("data: ") else { continue }
                            let payload = String(line.dropFirst(6))
                            if let data = payload.data(using: .utf8),
                               let event = try? decoder.decode(SSEEvent.self, from: data) {
                                continuation.yield(event)
                            }
                        }
                    } catch {
                        if Task.isCancelled { break }
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - MIME helpers

    public nonisolated static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "avif": return "image/avif"
        case "bmp": return "image/bmp"
        case "tif", "tiff": return "image/tiff"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "3gp": return "video/3gpp"
        case "3g2": return "video/3gpp2"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "amr": return "audio/amr"
        case "caf": return "audio/x-caf"
        case "ogg", "opus": return "audio/ogg"
        case "wav": return "audio/wav"
        case "flac": return "audio/flac"
        case "aif", "aiff": return "audio/aiff"
        case "pdf": return "application/pdf"
        case "vcf": return "text/vcard"
        case "ics": return "text/calendar"
        case "vcs": return "text/x-calendar"
        case "txt": return "text/plain"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "zip": return "application/zip"
        case "pkpass": return "application/vnd.apple.pkpass"
        default: return "application/octet-stream"
        }
    }

    public nonisolated static func sanitizeMultipartFilename(_ name: String) -> String {
        let stripped = name
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return stripped.isEmpty ? "attachment.bin" : stripped
    }

    public nonisolated static func sanitizeHeaderValue(_ value: String) -> String {
        let stripped = value
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? "application/octet-stream" : stripped
    }

    public nonisolated static func fileExtension(for mime: String, fallbackName: String?) -> String {
        if let name = fallbackName, name.contains("."), let ext = name.split(separator: ".").last, !ext.isEmpty, ext.count <= 6 {
            return String(ext)
        }
        let baseMime = mime.lowercased().split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        switch baseMime {
        case "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/heif": return "heif"
        case "image/avif": return "avif"
        case "image/bmp": return "bmp"
        case "image/tiff": return "tiff"
        case "video/mp4", "video/x-m4v": return "mp4"
        case "video/quicktime": return "mov"
        case "video/3gpp": return "3gp"
        case "video/3gpp2": return "3g2"
        case "video/webm": return "webm"
        case "video/x-matroska": return "mkv"
        case "audio/mp4", "audio/x-m4a": return "m4a"
        case "audio/mpeg": return "mp3"
        case "audio/aac", "audio/x-aac": return "aac"
        case "audio/amr", "audio/amr-wb": return "amr"
        case "audio/x-caf", "audio/caf": return "caf"
        case "audio/ogg", "audio/opus": return "ogg"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/flac": return "flac"
        case "audio/aiff", "audio/x-aiff": return "aiff"
        case "application/pdf": return "pdf"
        case "text/vcard", "text/x-vcard", "text/directory": return "vcf"
        case "text/calendar", "text/x-calendar", "application/ics": return "ics"
        case "text/plain": return "txt"
        case "text/csv": return "csv"
        case "application/json": return "json"
        case "application/zip": return "zip"
        case "application/vnd.apple.pkpass": return "pkpass"
        default: return "bin"
        }
    }
}
