import Foundation

public enum ConnectionState: String, Codable, Sendable, Equatable {
    case unpaired
    case pairing
    case connecting
    case syncing
    case connected
    case phoneOffline = "phone_offline"
    case browserTakeover = "browser_takeover"
    case reconnecting
    case paused
    case authExpired = "auth_expired"

    public var displayTitle: String {
        switch self {
        case .unpaired: return "Not Paired"
        case .pairing: return "Pairing…"
        case .connecting: return "Connecting…"
        case .syncing: return "Syncing…"
        case .connected: return "Connected"
        case .phoneOffline: return "Can't Reach Phone"
        case .browserTakeover: return "Active Elsewhere"
        case .reconnecting: return "Reconnecting…"
        case .paused: return "Paused (Phone Alerts)"
        case .authExpired: return "Session Expired"
        }
    }

    public var isHealthy: Bool {
        self == .connected || self == .syncing
    }
}

public struct SIMInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: Int32 { number }
    public let number: Int32
    public let carrier: String?
    public let phoneNumber: String?
    public let rcsEnabled: Bool
}

public struct PairingStatus: Codable, Sendable, Equatable {
    public let mode: String
    public let stage: String
    public let emoji: String?
    public let emojiUrl: String?
    public let qrData: String?
    public let error: String?
    public let startedAt: Int64?
}

public struct StatusResponse: Codable, Sendable, Equatable {
    public let state: ConnectionState
    public let paired: Bool
    public let connected: Bool
    public let syncing: Bool
    public let phoneBatteryLow: Bool
    public let phoneConnection: String?
    public let rcsEnabled: Bool
    public let statusMessage: String?
    public let lastSyncAt: Int64?
    public let unreadTotal: Int
    public let pendingOutbox: Int
    public let accountGen: UInt64?
    public let activePairing: PairingStatus?
    public let simCards: [SIMInfo]?

    public static let initial = StatusResponse(
        state: .connecting,
        paired: false,
        connected: false,
        syncing: false,
        phoneBatteryLow: false,
        phoneConnection: nil,
        rcsEnabled: false,
        statusMessage: "Starting sync engine…",
        lastSyncAt: nil,
        unreadTotal: 0,
        pendingOutbox: 0,
        accountGen: nil,
        activePairing: nil,
        simCards: nil
    )
}

public struct Participant: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let firstName: String?
    public let fullName: String?
    public let phoneNumber: String?
    public let formattedNumber: String?
    public let avatarHexColor: String?
    public let contactId: String?
    public let isMe: Bool

    public var displayName: String {
        if let full = fullName, !full.isEmpty { return full }
        if let first = firstName, !first.isEmpty { return first }
        if let fmt = formattedNumber, !fmt.isEmpty { return fmt }
        if let num = phoneNumber, !num.isEmpty { return num }
        return "Unknown"
    }
}

public struct Conversation: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public var name: String
    public var previewText: String
    public var lastMessageId: String?
    public var lastMessageTimestamp: Int64
    public var unread: Bool
    public var unreadCount: Int
    public var isGroupChat: Bool
    public var isRcs: Bool
    public var isArchived: Bool
    public var isSpam: Bool
    public var isPinned: Bool
    public var isMuted: Bool
    public var readOnly: Bool
    public var avatarHexColor: String?
    public var groupAvatarUrl: String?
    public var defaultOutgoingId: String?
    public var simNumber: Int32?
    public var participants: [Participant]
    public var draft: String?

    private static func participantPhoneDigits(_ participant: Participant) -> String {
        PhoneNormalizer.digitsOnly(participant.phoneNumber ?? participant.formattedNumber ?? "")
    }

    private static func participantDedupeKey(_ participant: Participant) -> String {
        let digits = participantPhoneDigits(participant)
        if !digits.isEmpty { return "phone:\(digits)" }
        let raw = (participant.phoneNumber ?? participant.formattedNumber ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !raw.isEmpty { return "raw:\(raw)" }
        return "id:\(participant.id)"
    }

    private var selfPhoneDigits: Set<String> {
        var digitsSet: Set<String> = []
        for p in participants {
            let directlySelf = p.isMe
                || (!p.id.isEmpty && p.id == defaultOutgoingId)
                || p.contactId == "profile"
            if directlySelf {
                let digits = Self.participantPhoneDigits(p)
                if !digits.isEmpty {
                    digitsSet.insert(digits)
                }
            }
        }
        return digitsSet
    }

    private func isSelf(_ participant: Participant, selfDigits: Set<String>) -> Bool {
        if participant.isMe { return true }
        if !participant.id.isEmpty && participant.id == defaultOutgoingId { return true }
        if participant.contactId == "profile" { return true }
        let digits = Self.participantPhoneDigits(participant)
        return !digits.isEmpty && selfDigits.contains(digits)
    }

    /// Returns true when `participant` represents the local user, including Google Messages'
    /// duplicate self-profile entries (`contactId == "profile"` or matching your own number)
    /// that arrive with `isMe == false`.
    public func isSelfParticipant(_ participant: Participant) -> Bool {
        isSelf(participant, selfDigits: selfPhoneDigits)
    }

    /// All participant IDs belonging to the local user in this conversation.
    public var selfParticipantIDs: Set<String> {
        var ids: Set<String> = []
        if let outId = defaultOutgoingId, !outId.isEmpty {
            ids.insert(outId)
        }
        let selfDigits = selfPhoneDigits
        for p in participants where !p.id.isEmpty && isSelf(p, selfDigits: selfDigits) {
            ids.insert(p.id)
        }
        return ids
    }

    /// Canonical single self participant entry, preferring the primary outgoing `isMe` record.
    public var selfParticipant: Participant? {
        let selfDigits = selfPhoneDigits
        let selves = participants.filter { isSelf($0, selfDigits: selfDigits) }
        return selves.first(where: { $0.isMe && $0.id == defaultOutgoingId })
            ?? selves.first(where: { $0.isMe })
            ?? selves.first
    }

    /// Deduplicated non-self participants in conversation order.
    public var otherParticipants: [Participant] {
        let selfDigits = selfPhoneDigits
        var ordered: [Participant] = []
        var indexByKey: [String: Int] = [:]
        for p in participants {
            if isSelf(p, selfDigits: selfDigits) { continue }

            let key = Self.participantDedupeKey(p)
            if let existingIdx = indexByKey[key] {
                let existing = ordered[existingIdx]
                let existingHasName = !(existing.fullName ?? existing.firstName ?? "").isEmpty
                let candidateHasName = !(p.fullName ?? p.firstName ?? "").isEmpty
                if !existingHasName && candidateHasName {
                    ordered[existingIdx] = p
                }
            } else {
                indexByKey[key] = ordered.count
                ordered.append(p)
            }
        }
        return ordered
    }

    /// Deduplicated participants representing each unique person in the conversation (others + you once).
    public var uniqueParticipants: [Participant] {
        var result = otherParticipants
        if let me = selfParticipant {
            result.append(me)
        }
        return result
    }

    /// Total unique people in the conversation (deduplicating duplicate self-profile entries).
    public var participantCount: Int {
        uniqueParticipants.count
    }

    public var primaryOtherParticipant: Participant? {
        otherParticipants.first ?? (isGroupChat ? nil : selfParticipant)
    }

    public var primaryPhoneNumber: String? {
        primaryOtherParticipant?.phoneNumber ?? primaryOtherParticipant?.formattedNumber
    }

    public var lastMessageDate: Date {
        Date(timeIntervalSince1970: Double(lastMessageTimestamp) / 1000.0)
    }
}

public struct MediaAttachment: Codable, Sendable, Identifiable, Hashable {
    public var id: String {
        if !mediaId.isEmpty { return mediaId }
        if let thumb = thumbnailMediaId, !thumb.isEmpty { return thumb }
        if let local = localPath, !local.isEmpty { return local }
        if let action = actionMessageId, !action.isEmpty { return action }
        return "\(mimeType)-\(fileName ?? "")-\(size)"
    }
    public let mediaId: String
    public let thumbnailMediaId: String?
    public let fileName: String?
    public let mimeType: String
    public let size: Int64
    public let width: Int64?
    public let height: Int64?
    public let decryptionKeyB64: String?
    public let thumbKeyB64: String?
    public let localPath: String?
    public let actionMessageId: String?

    public var fileExtension: String {
        if let name = fileName, !name.isEmpty {
            let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
            if !ext.isEmpty { return ext }
        }
        if let localPath, !localPath.isEmpty {
            let ext = URL(fileURLWithPath: localPath).pathExtension.lowercased()
            if !ext.isEmpty { return ext }
        }
        return ""
    }

    private var normalizedMime: String {
        mimeType.lowercased().split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    public var isGIF: Bool {
        normalizedMime == "image/gif" || fileExtension == "gif"
    }

    public var isImage: Bool {
        if normalizedMime.hasPrefix("image/") { return true }
        if normalizedMime.isEmpty || normalizedMime == "application/octet-stream" {
            return ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff"].contains(fileExtension)
        }
        return false
    }

    public var isVideo: Bool {
        if normalizedMime.hasPrefix("video/") { return true }
        if normalizedMime.isEmpty || normalizedMime == "application/octet-stream" {
            return ["mp4", "m4v", "mov", "3gp", "3g2", "webm", "mkv", "avi"].contains(fileExtension)
        }
        return false
    }

    public var isAudio: Bool {
        if normalizedMime.hasPrefix("audio/") { return true }
        if normalizedMime.isEmpty || normalizedMime == "application/octet-stream" {
            return ["m4a", "mp3", "wav", "aac", "ogg", "opus", "caf", "amr", "flac", "aiff", "aif"].contains(fileExtension)
        }
        return false
    }

    public var isPDF: Bool {
        normalizedMime == "application/pdf" || fileExtension == "pdf"
    }

    public var isVCard: Bool {
        ["text/vcard", "text/x-vcard", "text/directory"].contains(normalizedMime) || fileExtension == "vcf"
    }

    public var isCalendar: Bool {
        ["text/calendar", "text/x-calendar", "application/ics"].contains(normalizedMime) || ["ics", "vcs"].contains(fileExtension)
    }

    public var fileIconName: String {
        if isVideo { return "film" }
        if isAudio { return "waveform" }
        if isPDF { return "doc.richtext.fill" }
        if isVCard { return "person.crop.circle.fill" }
        if isCalendar { return "calendar" }
        switch fileExtension {
        case "zip", "gz", "tar", "rar", "7z":
            return "doc.zipper"
        case "csv", "xls", "xlsx", "numbers":
            return "tablecells.fill"
        case "doc", "docx", "rtf", "pages":
            return "doc.text.fill"
        case "ppt", "pptx", "key":
            return "rectangle.on.rectangle.angled"
        case "txt", "md", "json", "xml", "log":
            return "doc.plaintext.fill"
        case "pkpass":
            return "wallet.pass.fill"
        default:
            return "doc.fill"
        }
    }

    /// True when `localPath` points to a tiny inline protobuf blur preview (e.g. 60x80 `inline_*.jpg`)
    /// rather than a full local file saved on disk.
    public var isInlinePreviewPath: Bool {
        guard let localPath, !localPath.isEmpty else { return false }
        return URL(fileURLWithPath: localPath).lastPathComponent.hasPrefix("inline_")
    }

    /// Local file path suitable for full-resolution display or playback. Yields to remote
    /// `mediaId`/`thumbnailMediaId` when `localPath` is only a tiny `inline_*` blur preview.
    public var usableLocalPath: String? {
        guard let localPath, !localPath.isEmpty else { return nil }
        if isInlinePreviewPath && hasRemoteMedia { return nil }
        return localPath
    }

    /// True when a full or remote-thumbnail media blob can be fetched from Google's media CDN.
    public var hasRemoteMedia: Bool {
        if !mediaId.isEmpty && !mediaId.hasPrefix("inline_") {
            return true
        }
        if let thumb = thumbnailMediaId, !thumb.isEmpty {
            return true
        }
        return false
    }

    public var isRenderable: Bool {
        let isEmptyStub = (localPath?.isEmpty ?? true) && mediaId.isEmpty && (thumbnailMediaId?.isEmpty ?? true)
        if isEmptyStub && (normalizedMime.hasPrefix("apple/plugin:") || normalizedMime.hasPrefix("application/vnd.gsma.bot")) {
            return false
        }
        return true
    }
}

public struct Reaction: Codable, Sendable, Hashable, Identifiable {
    public var id: String { emoji }
    public let emoji: String
    public let participantIds: [String]
}

public struct LinkPreview: Codable, Sendable, Hashable {
    public let url: String
    public let title: String?
    public let description: String?
    public let imageUrl: String?
    public let domain: String?
}

public struct ReplyInfo: Codable, Sendable, Hashable {
    public let messageId: String
    public let sender: String?
    public let preview: String?
}

public struct Message: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let tmpId: String?
    public let conversationId: String
    public let senderId: String?
    public let senderName: String?
    public let senderNumber: String?
    public let isFromMe: Bool
    public let timestamp: Int64
    public let text: String
    public let subject: String?
    public let status: String
    public let statusText: String?
    public let isRcs: Bool
    public let isSystem: Bool
    public let attachments: [MediaAttachment]?
    public let reactions: [Reaction]?
    public let replyTo: ReplyInfo?
    public let linkPreview: LinkPreview?
    public let otpCode: String?

    public var date: Date {
        Date(timeIntervalSince1970: Double(timestamp) / 1000.0)
    }

    public var deliveryLabel: String? {
        guard isFromMe else { return nil }
        switch status {
        case "sending": return "Sending…"
        case "queued": return "Queued (offline)"
        case "scheduled": return "Scheduled"
        case "sent": return "Sent"
        case "delivered": return "Delivered"
        case "read": return "Read"
        case "failed": return statusText ?? "Not Delivered"
        default: return nil
        }
    }

    /// Single-line sidebar preview summary matching Go core's `formatMessagePreview`.
    public var previewSummary: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let att = attachments?.first(where: \.isRenderable) {
            let label: String
            if att.isGIF { label = "GIF" }
            else if att.isImage { label = "Photo" }
            else if att.isVideo { label = "Video" }
            else if att.isAudio { label = "Voice message" }
            else if att.isPDF { label = "PDF" }
            else if att.isVCard { label = "Contact" }
            else if att.isCalendar { label = "Calendar invite" }
            else { label = att.fileName?.isEmpty == false ? att.fileName! : "Attachment" }
            return isFromMe ? "You: \(label)" : label
        }
        return ""
    }
}

public struct Contact: Codable, Sendable, Identifiable, Hashable {
    public var id: String { "\(phoneNumber)|\(participantId ?? name)" }
    public let participantId: String?
    public let contactId: String?
    public let name: String
    public let phoneNumber: String
    public let formattedNumber: String?
    public let avatarHexColor: String?
    public var fromMacContacts: Bool?
}

public struct SearchResult: Codable, Sendable {
    public var conversations: [Conversation]
    public var messages: [Message]
}

public struct TypingEventPayload: Codable, Sendable {
    public let conversationId: String
    public let participantId: String?
    public let participant: String?
    public let isTyping: Bool

    public init(conversationId: String, participantId: String?, participant: String?, isTyping: Bool) {
        self.conversationId = conversationId
        self.participantId = participantId
        self.participant = participant
        self.isTyping = isTyping
    }
}

public struct TypingParticipant: Equatable, Sendable, Identifiable, Hashable {
    public let id: String
    public let participantId: String?
    public let phoneNumber: String?
    public let displayName: String
    public let avatarHexColor: String?

    public init(
        id: String,
        participantId: String? = nil,
        phoneNumber: String? = nil,
        displayName: String,
        avatarHexColor: String? = nil
    ) {
        self.id = id
        self.participantId = participantId
        self.phoneNumber = phoneNumber
        self.displayName = displayName
        self.avatarHexColor = avatarHexColor
    }
}

public struct SSEEvent: Codable, Sendable {
    public let type: String
    public let timestamp: Int64
    public let status: StatusResponse?
    public let conversation: Conversation?
    public let message: Message?
    public let conversationId: String?
    public let messageId: String?
    public let typing: TypingEventPayload?
    public let pairing: PairingStatus?
    public let isNewIncoming: Bool?
}

public enum SidebarFilter: String, CaseIterable, Identifiable, Sendable {
    case inbox = "All"
    case unread = "Unread"
    case archived = "Archived"

    public var id: String { rawValue }

    public var apiFolder: String {
        switch self {
        case .inbox: return "inbox"
        case .unread: return "unread"
        case .archived: return "archived"
        }
    }
}

public enum PhoneNormalizer {
    public static func digitsOnly(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        if digits.count == 11 && digits.hasPrefix("1") {
            return String(digits.dropFirst())
        }
        return digits
    }

    public static func initials(for name: String) -> String {
        let parts = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" })
            .filter { !$0.isEmpty }
        if parts.isEmpty { return "?" }
        if parts.count == 1 {
            let s = String(parts[0])
            if s.first?.isNumber == true || s.first == "+" { return "#" }
            return String(s.prefix(2)).uppercased()
        }
        let first = parts.first?.first.map(String.init) ?? ""
        let last = parts.last?.first.map(String.init) ?? ""
        return (first + last).uppercased()
    }
}
