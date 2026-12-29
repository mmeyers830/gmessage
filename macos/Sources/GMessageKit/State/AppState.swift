import AppKit
import Foundation
import Network
import Observation
import WebKit

public enum StartupSelectionBehavior: String, CaseIterable, Identifiable, Sendable {
    case rememberLast = "remember_last"
    case none = "none"
    case mostRecent = "most_recent"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rememberLast: return "Remember Last Conversation"
        case .none: return "No Conversation Selected"
        case .mostRecent: return "Most Recent Conversation"
        }
    }
}

public struct MessageJumpTarget: Equatable, Sendable {
    public let id: UUID
    public let conversationId: String
    public let messageId: String

    public init(id: UUID = UUID(), conversationId: String, messageId: String) {
        self.id = id
        self.conversationId = conversationId
        self.messageId = messageId
    }
}

public struct PendingAttachment: Identifiable, Sendable {
    public enum Kind: Sendable {
        case gif(previewURL: URL)
        case photo
        case file
    }

    public let id: UUID
    public let kind: Kind
    public let data: Data?
    public let fileURL: URL?
    public let fileName: String
    public let mimeType: String
    public let thumbnailData: Data?

    public var isGIF: Bool {
        if case .gif = kind { return true }
        return mimeType.lowercased() == "image/gif"
    }

    public init(
        id: UUID = UUID(),
        kind: Kind,
        data: Data? = nil,
        fileURL: URL? = nil,
        fileName: String,
        mimeType: String,
        thumbnailData: Data? = nil
    ) {
        self.id = id
        self.kind = kind
        self.data = data
        self.fileURL = fileURL
        self.fileName = fileName
        self.mimeType = mimeType
        self.thumbnailData = thumbnailData
    }
}

@MainActor
@Observable
public final class AppState {
    public var status: StatusResponse = .initial
    public var conversations: [Conversation] = []
    public var selectedConversationId: String?
    public var messagesByConversation: [String: [Message]] = [:]
    public var typingByConversation: [String: String] = [:] // convID -> formatted typing status (e.g. "Sam is typing…")
    public var typingParticipantsByConversation: [String: [TypingParticipant]] = [:] // convID -> active typers in order
    public var drafts: [String: String] = [:]
    public var pendingAttachments: [String: [PendingAttachment]] = [:]
    public var replyingTo: Message?

    public var sidebarFilter: SidebarFilter = .inbox
    public var searchQuery: String = ""
    public var searchResults: SearchResult?
    public var isSearching: Bool = false

    public var googleContacts: [Contact] = []
    public var showInspector: Bool = false
    public var showNewConversationSheet: Bool = false
    public var showQuickSwitcher: Bool = false
    public var showPairingSheet: Bool = false
    public var showInThreadSearch: Bool = false
    public var pendingJumpTarget: MessageJumpTarget?
    public var highlightedMessageId: String?
    public private(set) var composerFocusRequestId: UInt64 = 0

    public var isStartingCore: Bool = true
    public var loadingConversationIds: Set<String> = []
    public var startupError: String?
    public var toastMessage: String?

    // User preferences (persisted in UserDefaults)
    public var notificationsEnabled: Bool {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "gmessage.notificationsEnabled") }
    }
    public var sendTypingIndicators: Bool {
        didSet { UserDefaults.standard.set(sendTypingIndicators, forKey: "gmessage.sendTypingIndicators") }
    }
    public var keepRunningInMenuBar: Bool {
        didSet { UserDefaults.standard.set(keepRunningInMenuBar, forKey: "gmessage.keepRunningInMenuBar") }
    }
    public var spotlightIndexingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(spotlightIndexingEnabled, forKey: "gmessage.spotlightIndexingEnabled")
            if !spotlightIndexingEnabled {
                SpotlightService.shared.clearAll()
            } else {
                SpotlightService.shared.index(conversations: conversations)
            }
        }
    }
    /// "apple" = Blue RCS / Green SMS, "google" = Deep Blue RCS / Soft Blue SMS
    public var bubbleColorStyle: String {
        didSet { UserDefaults.standard.set(bubbleColorStyle, forKey: "gmessage.bubbleColorStyle") }
    }
    public var startupBehavior: StartupSelectionBehavior {
        didSet { UserDefaults.standard.set(startupBehavior.rawValue, forKey: "gmessage.startupBehavior") }
    }

    public private(set) var api: APIClient?
    /// Wired by the main SwiftUI scene/MenuBarExtra to `@Environment(\.openWindow)` so closing the main window never prevents reopening it.
    @ObservationIgnored public var openMainWindow: (() -> Void)?
    private let coreManager: CoreProcessManager
    private var hasBooted = false
    private var accountGeneration: UInt64 = 0
    private var isUnpairing = false
    private var lastCoreAccountGen: UInt64? = nil
    private var pendingPairedReset = false
    private var cookieClearTask: Task<Void, Never>?
    private enum SyncPowerTarget: Equatable {
        case pause(reason: String)
        case resume
    }
    private var desiredSyncPowerTarget: SyncPowerTarget?
    private var syncPowerTask: Task<Void, Never>?
    private var syncPowerTaskGen: UInt64 = 0
    private var sseTask: Task<Void, Never>?
    private var typingStopTasks: [String: Task<Void, Never>] = [:]
    private struct PendingConvAction {
        let id: UUID
        let action: String
        let name: String?
        let readLastMessageId: String?
    }

    private var outgoingTypingTasks: [String: Task<Void, Never>] = [:]
    private var lastTypingSentAt: [String: Date] = [:]
    private var draftSaveTasks: [String: Task<Void, Never>] = [:]
    private var draftSeqByConversation: [String: UInt64] = [:]
    private var pendingDraftSaves: [String: (text: String, seq: UInt64)] = [:]
    private var pendingConversationActions: [String: [PendingConvAction]] = [:]
    private var manuallyMarkedUnreadIds: Set<String> = []
    private var appActivatedReadTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var lastPhoneRefreshAt: [String: Date] = [:]
    private var phoneRefreshTasks: [String: Task<Void, Never>] = [:]
    private var retryingMessageIds: Set<String> = []
    private var networkReconnectTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var highlightClearTask: Task<Void, Never>?
    private var jumpLoadTask: Task<Void, Never>?
    private let pathMonitor = NWPathMonitor()
    private var lastNetworkSatisfied = true
    private var unexpectedRestartCount = 0
    private var lastUnexpectedExitAt: Date?

    public init() {
        let envDataDir = ProcessInfo.processInfo.environment["GMESSAGE_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.coreManager = CoreProcessManager(dataDir: (envDataDir?.isEmpty == false) ? envDataDir : nil)
        let ud = UserDefaults.standard
        self.notificationsEnabled = ud.object(forKey: "gmessage.notificationsEnabled") as? Bool ?? true
        self.sendTypingIndicators = ud.object(forKey: "gmessage.sendTypingIndicators") as? Bool ?? true
        self.keepRunningInMenuBar = ud.object(forKey: "gmessage.keepRunningInMenuBar") as? Bool ?? true
        self.spotlightIndexingEnabled = ud.object(forKey: "gmessage.spotlightIndexingEnabled") as? Bool ?? true
        self.bubbleColorStyle = ud.string(forKey: "gmessage.bubbleColorStyle") ?? "apple"
        if let rawStartup = ud.string(forKey: "gmessage.startupBehavior"),
           let parsedStartup = StartupSelectionBehavior(rawValue: rawStartup) {
            self.startupBehavior = parsedStartup
        } else {
            self.startupBehavior = .rememberLast
        }

        setupNotificationCallbacks()
        setupSystemObservers()
    }

    public var selectedConversation: Conversation? {
        guard let id = selectedConversationId else { return nil }
        if let found = conversations.first(where: { $0.id == id }) {
            return found
        }
        return searchResults?.conversations.first(where: { $0.id == id })
    }

    public var currentMessages: [Message] {
        guard let id = selectedConversationId else { return [] }
        return messagesByConversation[id] ?? []
    }

    public var pinnedConversations: [Conversation] {
        filteredConversations.filter { $0.isPinned }
    }

    public var regularConversations: [Conversation] {
        filteredConversations.filter { !$0.isPinned }
    }

    public var filteredConversations: [Conversation] {
        let base: [Conversation]
        switch sidebarFilter {
        case .inbox:
            base = conversations.filter { !$0.isArchived && !$0.isSpam }
        case .unread:
            base = conversations.filter { $0.unread && !$0.isArchived && !$0.isSpam }
        case .archived:
            base = conversations.filter { $0.isArchived && !$0.isSpam }
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return base }
        return base.filter { c in
            let resolved = resolvedConversationName(c).lowercased()
            return resolved.contains(q)
                || c.previewText.lowercased().contains(q)
                || c.participants.contains(where: { ($0.phoneNumber ?? "").lowercased().contains(q) })
        }
    }

    public var unreadConversations: [Conversation] {
        conversations.filter { $0.unread && !$0.isArchived && !$0.isSpam }
    }

    public var unreadMessageCount: Int {
        let localSum = conversations
            .filter { $0.unread && !$0.isArchived && !$0.isSpam && !$0.isMuted }
            .reduce(0) { $0 + max($1.unreadCount, 1) }
        return max(localSum, conversations.isEmpty ? status.unreadTotal : localSum)
    }

    public func resolvedConversationName(_ conv: Conversation) -> String {
        if conv.isGroupChat {
            return conv.name.isEmpty ? "Group Chat" : conv.name
        }
        return ContactsService.shared.resolvedName(forPhone: conv.primaryPhoneNumber, fallback: conv.name.isEmpty ? (conv.primaryPhoneNumber ?? "Unknown") : conv.name)
    }

    public func resolvedTypingParticipant(for payload: TypingEventPayload) -> TypingParticipant? {
        let conv = conversations.first(where: { $0.id == payload.conversationId })
        let raw = (payload.participant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = (payload.participantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = PhoneNormalizer.digitsOnly(raw)

        // Ignore self-typing echoes
        if let conv {
            if !pid.isEmpty && conv.selfParticipantIDs.contains(pid) {
                return nil
            }
            if !raw.isEmpty && conv.selfParticipantIDs.contains(raw) {
                return nil
            }
            if !digits.isEmpty,
               conv.participants.contains(where: { p in
                   guard conv.isSelfParticipant(p) else { return false }
                   let pDigits = PhoneNormalizer.digitsOnly(p.phoneNumber ?? p.formattedNumber ?? "")
                   return !pDigits.isEmpty && pDigits == digits
               }) {
                return nil
            }
        }

        // 1. Match participant in the conversation by participantId, raw ID, or normalized phone digits
        if let conv {
            let candidates = conv.otherParticipants
            let matched = candidates.first(where: { p in
                if !pid.isEmpty && p.id == pid { return true }
                if !raw.isEmpty && p.id == raw { return true }
                if !digits.isEmpty {
                    let pDigits = PhoneNormalizer.digitsOnly(p.phoneNumber ?? p.formattedNumber ?? "")
                    return !pDigits.isEmpty && pDigits == digits
                }
                return false
            }) ?? (!conv.isGroupChat ? conv.primaryOtherParticipant : nil)

            if let match = matched {
                let phone = match.phoneNumber ?? match.formattedNumber ?? (raw.isEmpty ? nil : raw)
                let macName = ContactsService.shared.resolvedName(forPhone: phone, fallback: "")
                let resolvedName: String = {
                    if !conv.isGroupChat {
                        let convName = resolvedConversationName(conv).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !convName.isEmpty && !AvatarView.looksLikePhoneNumber(convName) {
                            return convName
                        }
                    }
                    if !macName.isEmpty { return macName }
                    if let full = match.fullName?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !full.isEmpty, !AvatarView.looksLikePhoneNumber(full) {
                        return full
                    }
                    if let first = match.firstName?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !first.isEmpty, !AvatarView.looksLikePhoneNumber(first) {
                        return first
                    }
                    if conv.isGroupChat {
                        let fmt = (match.formattedNumber ?? match.phoneNumber ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !fmt.isEmpty { return fmt }
                    }
                    return ""
                }()
                let key = !match.id.isEmpty ? "p:\(match.id)" : (!digits.isEmpty ? "n:\(digits)" : "raw:\(raw)")
                return TypingParticipant(
                    id: key,
                    participantId: match.id.isEmpty ? nil : match.id,
                    phoneNumber: phone,
                    displayName: resolvedName,
                    avatarHexColor: match.avatarHexColor
                )
            }
        }

        // 2. Fall back to macOS Contacts / Google Contacts lookup by phone number
        let fallbackName = resolvedTypingName(for: payload)
        let key: String = {
            if !pid.isEmpty { return "p:\(pid)" }
            if !digits.isEmpty { return "n:\(digits)" }
            if !raw.isEmpty { return "raw:\(raw.lowercased())" }
            return "unknown"
        }()
        let finalName: String = {
            if !fallbackName.isEmpty { return fallbackName }
            if conv?.isGroupChat == true && !raw.isEmpty {
                return raw
            }
            return ""
        }()
        return TypingParticipant(
            id: key,
            participantId: pid.isEmpty ? nil : pid,
            phoneNumber: raw.isEmpty ? nil : raw,
            displayName: finalName,
            avatarHexColor: nil
        )
    }

    public func resolvedTypingName(for payload: TypingEventPayload) -> String {
        let conv = conversations.first(where: { $0.id == payload.conversationId })
        let raw = (payload.participant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = (payload.participantId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = PhoneNormalizer.digitsOnly(raw)

        // 1. For 1:1 conversations, always prefer the resolved conversation name (e.g. "Wifey")
        if let conv, !conv.isGroupChat {
            let name = resolvedConversationName(conv).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && !AvatarView.looksLikePhoneNumber(name) {
                return name
            }
        }

        // 2. Match participant in the conversation by participantId or normalized phone digits
        if let conv {
            if let match = conv.otherParticipants.first(where: { p in
                if !pid.isEmpty && p.id == pid { return true }
                if !raw.isEmpty && p.id == raw { return true }
                if !digits.isEmpty {
                    let pDigits = PhoneNormalizer.digitsOnly(p.phoneNumber ?? p.formattedNumber ?? "")
                    return !pDigits.isEmpty && pDigits == digits
                }
                return false
            }) {
                let macName = ContactsService.shared.resolvedName(forPhone: match.phoneNumber ?? raw, fallback: "")
                if !macName.isEmpty { return macName }
                if let full = match.fullName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !full.isEmpty, !AvatarView.looksLikePhoneNumber(full) {
                    return full
                }
                if let first = match.firstName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !first.isEmpty, !AvatarView.looksLikePhoneNumber(first) {
                    return first
                }
                if conv.isGroupChat {
                    let fmt = (match.formattedNumber ?? match.phoneNumber ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !fmt.isEmpty { return fmt }
                }
            }
        }

        // 3. Fall back to macOS Contacts / Google Contacts lookup by phone number
        if !raw.isEmpty {
            let macName = ContactsService.shared.resolvedName(forPhone: raw, fallback: "")
            if !macName.isEmpty { return macName }
            if !digits.isEmpty,
               let gc = googleContacts.first(where: { PhoneNormalizer.digitsOnly($0.phoneNumber) == digits }) {
                let gName = gc.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !gName.isEmpty && !AvatarView.looksLikePhoneNumber(gName) {
                    return gName
                }
            }
            if !AvatarView.looksLikePhoneNumber(raw) {
                return raw
            }
        }

        return ""
    }

    public static func formatTypingStatus(for typers: [TypingParticipant]) -> String {
        guard !typers.isEmpty else { return "" }
        let named = typers.map(\.displayName).filter { !$0.isEmpty }
        if typers.count == 1 {
            return named.first.map { "\($0) is typing…" } ?? "Typing…"
        }
        if typers.count == 2 {
            if named.count == 2 {
                return "\(named[0]) and \(named[1]) are typing…"
            }
            return "2 people are typing…"
        }
        if named.count >= 2 {
            let others = typers.count - 2
            return "\(named[0]), \(named[1]), and \(others) \(others == 1 ? "other" : "others") are typing…"
        }
        return "\(typers.count) people are typing…"
    }

    public func handleTypingEvent(_ payload: TypingEventPayload) {
        let convId = payload.conversationId
        guard !convId.isEmpty else { return }

        guard let typer = resolvedTypingParticipant(for: payload) else {
            // Self-typing echo — ignore
            return
        }

        let timerKey = "\(convId)|\(typer.id)"
        typingStopTasks[timerKey]?.cancel()
        typingStopTasks.removeValue(forKey: timerKey)

        var list = typingParticipantsByConversation[convId] ?? []
        if payload.isTyping {
            if let idx = list.firstIndex(where: { $0.id == typer.id }) {
                list[idx] = typer
            } else {
                list.append(typer)
            }
            typingParticipantsByConversation[convId] = list
            syncTypingSummary(for: convId)

            typingStopTasks[timerKey] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, !Task.isCancelled else { return }
                self.removeActiveTyper(id: typer.id, in: convId)
            }
        } else {
            if typer.id == "unknown" {
                // Generic stop event with no sender — clear conversation typing state
                clearAllTypers(in: convId)
            } else {
                removeActiveTyper(id: typer.id, in: convId)
            }
        }
    }

    private func removeActiveTyper(id typerId: String, in convId: String) {
        let timerKey = "\(convId)|\(typerId)"
        typingStopTasks[timerKey]?.cancel()
        typingStopTasks.removeValue(forKey: timerKey)
        guard var list = typingParticipantsByConversation[convId] else { return }
        list.removeAll(where: { $0.id == typerId })
        if list.isEmpty {
            typingParticipantsByConversation.removeValue(forKey: convId)
        } else {
            typingParticipantsByConversation[convId] = list
        }
        syncTypingSummary(for: convId)
    }

    private func clearAllTypers(in convId: String) {
        let prefix = "\(convId)|"
        for key in typingStopTasks.keys where key.hasPrefix(prefix) {
            typingStopTasks[key]?.cancel()
            typingStopTasks.removeValue(forKey: key)
        }
        typingParticipantsByConversation.removeValue(forKey: convId)
        typingByConversation.removeValue(forKey: convId)
    }

    private func clearTypingIfMatching(message msg: Message) {
        guard !msg.isSystem, !msg.isFromMe else { return }
        guard let list = typingParticipantsByConversation[msg.conversationId], !list.isEmpty else { return }
        let msgDigits = PhoneNormalizer.digitsOnly(msg.senderNumber ?? "")
        let matchedIds = list.filter { t in
            if let sid = msg.senderId, !sid.isEmpty, t.participantId == sid { return true }
            if !msgDigits.isEmpty,
               let tPhone = t.phoneNumber,
               PhoneNormalizer.digitsOnly(tPhone) == msgDigits {
                return true
            }
            if t.id == "unknown" && list.count == 1 { return true }
            return false
        }.map(\.id)
        for id in matchedIds {
            removeActiveTyper(id: id, in: msg.conversationId)
        }
    }

    private func syncTypingSummary(for convId: String) {
        let list = typingParticipantsByConversation[convId] ?? []
        if list.isEmpty {
            typingByConversation.removeValue(forKey: convId)
        } else {
            typingByConversation[convId] = Self.formatTypingStatus(for: list)
        }
    }

    public func resolvedSenderName(for message: Message) -> String {
        if message.isFromMe { return "You" }
        return ContactsService.shared.resolvedName(
            forPhone: message.senderNumber,
            fallback: message.senderName?.isEmpty == false ? message.senderName! : (message.senderNumber ?? "Unknown")
        )
    }

    /// Resolves participant IDs on a reaction into readable display names ("You", contact names, etc.).
    public func resolvedReactorNames(for reaction: Reaction, in conversation: Conversation) -> [String] {
        var myIds = selfParticipantIDs(for: conversation.id)
        myIds.formUnion(conversation.selfParticipantIDs)

        let threadMessages = messagesByConversation[conversation.id] ?? []
        var names: [String] = []
        var seen: Set<String> = []
        var includesMe = false

        func appendUnique(_ rawName: String) {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            names.append(trimmed)
        }

        for rawPid in reaction.participantIds {
            let pid = rawPid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty else { continue }
            if myIds.contains(pid) {
                includesMe = true
                continue
            }

            let pidDigits = PhoneNormalizer.digitsOnly(pid)
            // Internal Google Messages participant IDs are often short numeric strings (e.g. "42" or "987654"),
            // so only treat a participantId as a phone number if it has a "+" prefix or at least 10 digits.
            let looksLikePhone = (pid.hasPrefix("+") && pidDigits.count >= 7)
                || (AvatarView.looksLikePhoneNumber(pid) && pidDigits.count >= 10)

            // 1. Match conversation participants by ID or normalized phone number
            if let match = conversation.participants.first(where: { p in
                if p.id == pid { return true }
                if looksLikePhone && !pidDigits.isEmpty {
                    let pDigits = PhoneNormalizer.digitsOnly(p.phoneNumber ?? p.formattedNumber ?? "")
                    return !pDigits.isEmpty && pDigits == pidDigits
                }
                return false
            }) {
                if conversation.isSelfParticipant(match) {
                    includesMe = true
                    continue
                }
                let phone = match.phoneNumber ?? match.formattedNumber
                let macName = ContactsService.shared.resolvedName(forPhone: phone, fallback: "")
                if !macName.isEmpty {
                    appendUnique(macName)
                    continue
                }
                if let full = match.fullName?.trimmingCharacters(in: .whitespacesAndNewlines), !full.isEmpty {
                    appendUnique(full)
                    continue
                }
                if let first = match.firstName?.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty {
                    appendUnique(first)
                    continue
                }
                if let phone, !phone.isEmpty {
                    appendUnique(phone)
                    continue
                }
            }

            // 2. Match a message sender already present in this conversation
            if let senderMsg = threadMessages.first(where: { $0.senderId == pid && !$0.isFromMe }) {
                let resolved = resolvedSenderName(for: senderMsg)
                if !resolved.isEmpty && resolved != "Unknown" {
                    appendUnique(resolved)
                    continue
                }
            }

            // 3. Match Google Contacts by participantId or phone digits
            if let gc = googleContacts.first(where: { c in
                if let cpid = c.participantId, !cpid.isEmpty, cpid == pid { return true }
                if looksLikePhone && !pidDigits.isEmpty {
                    let cDigits = PhoneNormalizer.digitsOnly(c.phoneNumber)
                    return !cDigits.isEmpty && cDigits == pidDigits
                }
                return false
            }) {
                let macName = ContactsService.shared.resolvedName(forPhone: gc.phoneNumber, fallback: "")
                if !macName.isEmpty {
                    appendUnique(macName)
                    continue
                }
                let gName = gc.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !gName.isEmpty {
                    appendUnique(gName)
                    continue
                }
            }

            // 4. In a 1:1 thread, any non-self reactor is the other party
            if !conversation.isGroupChat {
                let convName = resolvedConversationName(conversation)
                if !convName.isEmpty && convName != "Unknown" {
                    appendUnique(convName)
                    continue
                }
            }

            // 5. Phone number lookup or safe fallback (never expose raw internal numeric participant IDs)
            if looksLikePhone {
                let macName = ContactsService.shared.resolvedName(forPhone: pid, fallback: pid)
                appendUnique(macName)
            } else {
                appendUnique("Someone")
            }
        }

        if includesMe {
            names.insert("You", at: 0)
        }
        return names.isEmpty ? ["Someone"] : names
    }

    public func reactionTooltipSummary(for reactions: [Reaction], in conversation: Conversation) -> String {
        reactions.map { r in
            let people = resolvedReactorNames(for: r, in: conversation).joined(separator: ", ")
            return "\(r.emoji) \(people)"
        }.joined(separator: "\n")
    }

    /// Returns true if the message sender is saved in macOS Contacts or Google Contacts
    /// (excluding unknown raw phone numbers and marketing short codes).
    public func isKnownContact(for message: Message, in conversation: Conversation) -> Bool {
        if message.isFromMe { return true }
        let phone = message.senderNumber ?? conversation.primaryPhoneNumber
        if ContactsService.shared.hasContact(forPhone: phone) {
            return true
        }
        if let senderId = message.senderId,
           let part = conversation.participants.first(where: { $0.id == senderId }) {
            if let cid = part.contactId, !cid.isEmpty {
                return true
            }
            let name = (part.fullName?.isEmpty == false ? part.fullName! : part.firstName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && !AvatarView.looksLikePhoneNumber(name) {
                return true
            }
        }
        if !conversation.isGroupChat {
            if let other = conversation.primaryOtherParticipant {
                if let cid = other.contactId, !cid.isEmpty { return true }
            }
            let convName = conversation.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !convName.isEmpty && !AvatarView.looksLikePhoneNumber(convName) {
                return true
            }
        }
        if let sName = message.senderName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sName.isEmpty && !AvatarView.looksLikePhoneNumber(sName) {
            return true
        }
        return false
    }

    // MARK: - Lifecycle

    public func boot(force: Bool = false) async {
        if hasBooted && !force && api != nil {
            return
        }
        hasBooted = true
        isStartingCore = true
        startupError = nil
        ContactsService.shared.loadIfAuthorized()
        NotificationService.shared.configure()
        UpdateService.shared.onBeforeRelaunch = { [weak self] in
            self?.shutdown()
        }
        UpdateService.shared.startAutomaticChecks()

        coreManager.onUnexpectedExit = { [weak self] exitCode in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                if let last = self.lastUnexpectedExitAt, now.timeIntervalSince(last) > 60 {
                    self.unexpectedRestartCount = 0
                }
                self.lastUnexpectedExitAt = now
                self.unexpectedRestartCount += 1
                guard self.unexpectedRestartCount <= 3 else {
                    self.startupError = "Sync engine stopped unexpectedly (exit code \(exitCode))."
                    return
                }
                self.showToast("Sync engine restarted — reconnecting…")
                try? await Task.sleep(for: .seconds(1.5))
                self.api = nil
                await self.boot(force: true)
            }
        }

        PresenceMonitor.shared.onPauseNeeded = { [weak self] reason in
            Task { @MainActor in
                await self?.pauseSync(reason: reason)
            }
        }
        PresenceMonitor.shared.onResumeNeeded = { [weak self] in
            Task { @MainActor in
                await self?.resumeSync()
            }
        }

        do {
            let endpoint = try await coreManager.start()
            let client = APIClient(endpoint: endpoint)
            self.api = client
            // Fresh gmessage-core process starts in-memory accountGen at 0 — re-seed baseline instead of treating restart as an account switch
            self.lastCoreAccountGen = nil
            self.pendingPairedReset = false
            self.isStartingCore = false

            startSSE()
            await refreshAll()
            PresenceMonitor.shared.start()
            PresenceMonitor.shared.reapply()

            let isDemoMode = ProcessInfo.processInfo.environment["GMESSAGE_DEMO_MODE"] == "1"
            if !isDemoMode && (status.state == .unpaired || status.state == .authExpired) {
                showPairingSheet = true
            }
        } catch {
            self.isStartingCore = false
            self.startupError = error.localizedDescription
        }
    }

    public func shutdown() {
        for (_, t) in draftSaveTasks { t.cancel() }
        draftSaveTasks.removeAll()
        let toFlush = pendingDraftSaves.map { (conversationId: $0.key, text: $0.value.text, seq: $0.value.seq) }
        pendingDraftSaves.removeAll()
        if !toFlush.isEmpty {
            api?.flushDraftsSync(toFlush)
        }
        PresenceMonitor.shared.stop()
        sseTask?.cancel()
        prewarmTask?.cancel()
        prewarmTask = nil
        for (_, t) in phoneRefreshTasks { t.cancel() }
        phoneRefreshTasks.removeAll()
        lastPhoneRefreshAt.removeAll()
        retryingMessageIds.removeAll()
        appActivatedReadTask?.cancel()
        appActivatedReadTask = nil
        syncPowerTaskGen &+= 1
        syncPowerTask?.cancel()
        syncPowerTask = nil
        desiredSyncPowerTarget = nil
        networkReconnectTask?.cancel()
        networkReconnectTask = nil
        pathMonitor.cancel()
        coreManager.stop()
    }

    private func setupNotificationCallbacks() {
        NotificationService.shared.onSelectConversation = { [weak self] convId, msgId in
            Task { @MainActor in
                self?.selectConversation(convId, forceMarkRead: true, markReadMessageId: msgId)
                self?.bringMainWindowToFront()
            }
        }
        NotificationService.shared.onQuickReply = { [weak self] convId, text in
            Task { @MainActor in
                await self?.sendText(text, in: convId, fromQuickReply: true)
                await self?.markConversationRead(convId)
            }
        }
        NotificationService.shared.onMarkRead = { [weak self] convId, msgId in
            Task { @MainActor in
                await self?.markConversationRead(convId, messageId: msgId)
            }
        }
        OTPAutoFillService.shared.onMarkRead = { [weak self] convId in
            Task { @MainActor in
                await self?.markConversationRead(convId)
            }
        }
    }

    private func setupSystemObservers() {
        // Reconnect when Mac wakes from sleep (only if paired and not paused/connecting already!)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard let self else { return }
                guard self.status.paired,
                      self.status.state != .pairing,
                      self.status.state != .authExpired else { return }
                if PresenceMonitor.shared.lastDesiredState == .connected {
                    // Only reconnect if not already connecting/connected (PresenceMonitor may have just resumed)
                    if self.status.state != .connecting {
                        await self.reconnectAndSync()
                    }
                } else {
                    PresenceMonitor.shared.evaluateNow()
                }
            }
        }

        // Reconnect automatically when Wi-Fi / Ethernet comes back online (serial main queue preserves transition ordering)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasSatisfied = self.lastNetworkSatisfied
                self.lastNetworkSatisfied = satisfied
                if !satisfied {
                    self.networkReconnectTask?.cancel()
                    self.networkReconnectTask = nil
                    return
                }
                // Only schedule reconnect on offline -> online transition; redundant .satisfied updates must NOT cancel a pending reconnect
                guard !wasSatisfied else { return }
                self.networkReconnectTask?.cancel()
                self.networkReconnectTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled, self.lastNetworkSatisfied else { return }
                    self.networkReconnectTask = nil
                    guard self.status.paired,
                          self.status.state != .pairing,
                          self.status.state != .authExpired else {
                        return
                    }
                    if PresenceMonitor.shared.lastDesiredState == .connected {
                        await self.reconnectAndSync()
                    } else {
                        PresenceMonitor.shared.evaluateNow()
                    }
                }
            }
        }
        pathMonitor.start(queue: .main)
    }

    public func bringMainWindowToFront() {
        guard let app = NSApp else { return }
        app.activate(ignoringOtherApps: true)
        if let win = app.windows.first(where: { $0.canBecomeMain && !$0.title.contains("Settings") && $0.isVisible }) {
            win.makeKeyAndOrderFront(nil)
            clearSidebarSearchFocusIfEmpty(in: win)
        } else if let openMainWindow {
            openMainWindow()
        } else if let win = app.windows.first(where: { $0.canBecomeMain && !$0.title.contains("Settings") }) {
            win.makeKeyAndOrderFront(nil)
            clearSidebarSearchFocusIfEmpty(in: win)
        }
    }

    private func clearSidebarSearchFocusIfEmpty(in win: NSWindow) {
        guard searchQuery.isEmpty else { return }
        DispatchQueue.main.async {
            // Only clear AppKit's field editor (used by TextField), never our Composer's NSTextView
            if let tv = win.firstResponder as? NSTextView, tv.isFieldEditor {
                win.makeFirstResponder(nil)
            }
        }
    }

    // MARK: - Data Loading & SSE

    private func startSSE() {
        sseTask?.cancel()
        guard let api else { return }
        sseTask = Task {
            for await event in api.eventStream() {
                if Task.isCancelled { break }
                handleEvent(event)
            }
        }
    }

    private func resetLocalAccountState() {
        accountGeneration &+= 1
        prewarmTask?.cancel()
        prewarmTask = nil
        for (_, t) in phoneRefreshTasks { t.cancel() }
        phoneRefreshTasks.removeAll()
        lastPhoneRefreshAt.removeAll()
        retryingMessageIds.removeAll()
        appActivatedReadTask?.cancel()
        appActivatedReadTask = nil
        manuallyMarkedUnreadIds.removeAll()
        syncPowerTaskGen &+= 1
        syncPowerTask?.cancel()
        syncPowerTask = nil
        desiredSyncPowerTarget = nil
        searchTask?.cancel()
        jumpLoadTask?.cancel()
        for (_, t) in draftSaveTasks { t.cancel() }
        draftSaveTasks.removeAll()
        pendingDraftSaves.removeAll()
        draftSeqByConversation.removeAll()
        for (_, t) in outgoingTypingTasks { t.cancel() }
        outgoingTypingTasks.removeAll()
        for (_, t) in typingStopTasks { t.cancel() }
        typingStopTasks.removeAll()
        lastTypingSentAt.removeAll()

        conversations = []
        messagesByConversation = [:]
        googleContacts = []
        searchQuery = ""
        searchResults = nil
        drafts = [:]
        pendingAttachments = [:]
        replyingTo = nil
        typingByConversation = [:]
        typingParticipantsByConversation = [:]
        pendingConversationActions = [:]
        loadingConversationIds = []
        showInspector = false
        showInThreadSearch = false
        selectedConversationId = nil
        pendingJumpTarget = nil
        highlightedMessageId = nil
        UserDefaults.standard.removeObject(forKey: "gmessage.lastSelectedConversationId")
        updateDockBadge(0)
        NotificationService.shared.clearAllNotifications()
        SpotlightService.shared.clearAll()
        LinkPreviewService.shared.clearCache()
        URLCache.shared.removeAllCachedResponses()
        RemoteMediaImageCache.clear()
        GIFImageCache.shared.clear()
        VideoPreviewCache.shared.clear()
        RichAttachmentCache.shared.clear()
        cookieClearTask?.cancel()
        cookieClearTask = Task {
            await self.clearGoogleWebViewCookies()
        }
    }

    private func clearGoogleWebViewCookies() async {
        // Clear Google Photos WebView cookies so a previous Google account does not stay signed in across unpair or direct re-pair
        let dataStore = WKWebsiteDataStore.default()
        let types: Set<String> = [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage]
        let records = await dataStore.dataRecords(ofTypes: types)
        let googleRecords = records.filter { $0.displayName.lowercased().contains("google") }
        if !googleRecords.isEmpty {
            await dataStore.removeData(ofTypes: types, for: googleRecords)
        }
    }

    @discardableResult
    private func syncCoreAccountGen(from st: StatusResponse) -> Bool {
        guard let newGen = st.accountGen else { return false }
        defer { lastCoreAccountGen = newGen }
        if let prev = lastCoreAccountGen, prev != newGen {
            return true
        }
        return false
    }

    private func handleEvent(_ event: SSEEvent) {
        switch event.type {
        case "status":
            if let st = event.status {
                if isUnpairing && st.state != .unpaired {
                    break
                }
                let prevState = status.state
                let wasPaired = status.paired
                let accountChanged = syncCoreAccountGen(from: st)
                status = st
                if accountChanged {
                    if pendingPairedReset {
                        pendingPairedReset = false
                    } else {
                        resetLocalAccountState()
                        if st.state == .connecting || st.state == .connected {
                            showPairingSheet = false
                            Task { await refreshAll() }
                        }
                    }
                } else if prevState != .unpaired && st.state == .unpaired {
                    resetLocalAccountState()
                } else {
                    updateDockBadge(unreadMessageCount)
                }
                if !wasPaired && st.paired {
                    PresenceMonitor.shared.reapply()
                }
                if prevState != .connected && st.state == .connected,
                   let sel = selectedConversationId {
                    revalidateConversationFromPhone(sel, force: true)
                }
                if st.state == .authExpired {
                    showPairingSheet = true
                }
            }

        case "pairing":
            if let p = event.pairing {
                let wasPaired = status.paired
                let nextState: ConnectionState
                switch p.stage {
                case "paired":
                    nextState = .connecting
                case "failed", "cancelled":
                    nextState = status.state
                default:
                    nextState = .pairing
                }
                status = StatusResponse(
                    state: nextState,
                    paired: p.stage == "paired" ? true : (p.stage == "failed" || p.stage == "cancelled" ? status.paired : false),
                    connected: status.connected,
                    syncing: status.syncing,
                    phoneBatteryLow: status.phoneBatteryLow,
                    phoneConnection: status.phoneConnection,
                    rcsEnabled: status.rcsEnabled,
                    statusMessage: p.error ?? status.statusMessage,
                    lastSyncAt: status.lastSyncAt,
                    unreadTotal: status.unreadTotal,
                    pendingOutbox: status.pendingOutbox,
                    accountGen: status.accountGen,
                    activePairing: p,
                    simCards: status.simCards
                )
                if p.stage == "paired" {
                    pendingPairedReset = true
                    resetLocalAccountState()
                    showPairingSheet = false
                    showToast("Paired with Google Messages!")
                    if !wasPaired {
                        PresenceMonitor.shared.reapply()
                    }
                    Task { await refreshAll() }
                }
            }

        case "conversation":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            if let conv = event.conversation {
                upsertLocalConversation(conv)
            }

        case "conversation_deleted":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            if let id = event.conversationId {
                conversations.removeAll(where: { $0.id == id })
                messagesByConversation.removeValue(forKey: id)
                draftSaveTasks[id]?.cancel()
                draftSaveTasks.removeValue(forKey: id)
                pendingDraftSaves.removeValue(forKey: id)
                draftSeqByConversation.removeValue(forKey: id)
                drafts.removeValue(forKey: id)
                manuallyMarkedUnreadIds.remove(id)
                clearAllTypers(in: id)
                if selectedConversationId == id {
                    showInspector = false
                    selectedConversationId = nil
                }
                if UserDefaults.standard.string(forKey: "gmessage.lastSelectedConversationId") == id {
                    UserDefaults.standard.removeObject(forKey: "gmessage.lastSelectedConversationId")
                }
                updateDockBadge(unreadMessageCount)
            }

        case "message":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            if let msg = event.message {
                let prevStatus = messagesByConversation[msg.conversationId]?.first(where: { $0.id == msg.id })?.status
                upsertLocalMessage(msg)
                clearTypingIfMatching(message: msg)
                if msg.isFromMe && msg.status == "failed" && prevStatus != "failed" {
                    showToast("Message failed to send: \(msg.statusText ?? "Not Delivered")")
                }
                if event.isNewIncoming == true {
                    // A brand-new incoming message overrides any prior manual "Mark as Unread" pin
                    manuallyMarkedUnreadIds.remove(msg.conversationId)
                    let conv = conversations.first(where: { $0.id == msg.conversationId })
                    NotificationService.shared.postIncomingMessage(
                        msg,
                        conversation: conv,
                        activeConversationId: selectedConversationId,
                        unreadCount: unreadMessageCount,
                        notificationsEnabled: notificationsEnabled
                    )
                    if let otp = msg.otpCode, !otp.isEmpty {
                        let senderLabel = conv.map { resolvedConversationName($0) } ?? resolvedSenderName(for: msg)
                        OTPAutoFillService.shared.handleIncomingOTP(
                            code: otp,
                            sender: senderLabel,
                            conversationId: msg.conversationId,
                            isMuted: conv?.isMuted == true
                        )
                    }
                    let windowVisible = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized }
                    if NSApp.isActive && windowVisible && selectedConversationId == msg.conversationId && PresenceMonitor.shared.isUserActivelyPresentForAutoRead() {
                        Task { await markConversationRead(msg.conversationId) }
                    }
                }
            }

        case "message_deleted":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            if let convId = event.conversationId, let msgId = event.messageId {
                messagesByConversation[convId]?.removeAll(where: { $0.id == msgId })
            }

        case "typing":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            if let t = event.typing {
                handleTypingEvent(t)
            }

        case "messages_synced":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            if let convId = event.conversationId, !convId.isEmpty {
                if convId == selectedConversationId || messagesByConversation[convId] != nil {
                    Task {
                        await loadMessages(for: convId, refresh: false)
                    }
                }
            }

        case "conversations_synced":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            Task {
                await refreshConversationsAndContacts()
            }

        case "sync_complete", "sse_reconnected":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            // Drop cached arrays for non-selected threads so prewarm & future clicks read fresh SQLite data
            if let sel = selectedConversationId, let existingSel = messagesByConversation[sel] {
                messagesByConversation = [sel: existingSel]
            } else {
                messagesByConversation = [:]
            }
            Task {
                await refreshConversationsAndContacts()
                if let sel = selectedConversationId {
                    await loadMessages(for: sel, refresh: false)
                    revalidateConversationFromPhone(sel, force: event.type == "sse_reconnected")
                }
            }

        case "contacts_updated":
            guard !isUnpairing, status.state != .unpaired, status.state != .pairing else { break }
            Task {
                await refreshContacts()
            }

        default:
            break
        }
    }

    public func refreshAll() async {
        guard let api else { return }
        let gen = accountGeneration
        if let st = try? await api.status() {
            guard gen == accountGeneration else { return }
            let accountChanged = syncCoreAccountGen(from: st)
            let wasPaired = status.paired
            status = st
            if accountChanged {
                if pendingPairedReset {
                    pendingPairedReset = false
                } else {
                    resetLocalAccountState()
                    if st.state == .connecting || st.state == .connected {
                        showPairingSheet = false
                        Task { await refreshAll() }
                    }
                    return
                }
            }
            updateDockBadge(st.unreadTotal)
            if !wasPaired && st.paired {
                PresenceMonitor.shared.reapply()
            }
        }
        guard gen == accountGeneration else { return }
        await refreshConversationsAndContacts()
        guard gen == accountGeneration else { return }
        if selectedConversationId == nil {
            let lastId = UserDefaults.standard.string(forKey: "gmessage.lastSelectedConversationId")
            if let restored = Self.resolveStartupConversationId(
                behavior: startupBehavior,
                lastSelectedId: lastId,
                conversations: conversations
            ) {
                // Restore conversation without silently clearing unread badges on launch
                selectedConversationId = restored
                await loadMessages(for: restored, refresh: false)
                revalidateConversationFromPhone(restored, force: false)
            }
        } else if let sel = selectedConversationId {
            await loadMessages(for: sel, refresh: false)
            revalidateConversationFromPhone(sel, force: false)
        }
        guard gen == accountGeneration else { return }
        updateDockBadge(unreadMessageCount)
    }

    public nonisolated static func resolveStartupConversationId(
        behavior: StartupSelectionBehavior,
        lastSelectedId: String?,
        conversations: [Conversation]
    ) -> String? {
        switch behavior {
        case .none:
            return nil
        case .rememberLast:
            guard let lastSelectedId, !lastSelectedId.isEmpty else { return nil }
            return conversations.first(where: { $0.id == lastSelectedId && !$0.isSpam })?.id
        case .mostRecent:
            // Pick the genuinely newest inbox thread by timestamp — never force the first pinned chat
            return conversations
                .filter { !$0.isArchived && !$0.isSpam }
                .max(by: { $0.lastMessageTimestamp < $1.lastMessageTimestamp })?.id
        }
    }

    public func refreshConversationsAndContacts() async {
        guard let api else { return }
        let gen = accountGeneration
        if let all = try? await api.listConversations(folder: "all", limit: 250) {
            guard gen == accountGeneration else { return }
            conversations = all.compactMap { applyPendingConversationActions(to: $0) }.sorted(by: conversationSort)
            for c in all where !(c.draft ?? "").isEmpty {
                if drafts[c.id] == nil {
                    drafts[c.id] = c.draft
                }
            }
            if spotlightIndexingEnabled {
                SpotlightService.shared.index(conversations: conversations)
            }
            updateDockBadge(unreadMessageCount)

            // Pre-warm top 12 inbox conversations from local SQLite into memory so switching
            // between recent threads renders instantaneously on frame 1 at the bottom.
            let topIds = conversations.filter { !$0.isArchived && !$0.isSpam }.prefix(12).map(\.id)
            prewarmTask?.cancel()
            prewarmTask = Task { [weak self] in
                for id in topIds {
                    guard let self, !Task.isCancelled, self.accountGeneration == gen else { return }
                    guard self.messagesByConversation[id] == nil else { continue }
                    if let msgs = try? await api.listMessages(conversationId: id, limit: 80, refresh: false),
                       !Task.isCancelled,
                       self.accountGeneration == gen,
                       !msgs.isEmpty,
                       self.messagesByConversation[id] == nil {
                        self.messagesByConversation[id] = msgs
                    }
                }
            }
        }
        await refreshContacts()
    }

    public func refreshContacts() async {
        guard let api else { return }
        let gen = accountGeneration
        if let contacts = try? await api.listContacts() {
            guard gen == accountGeneration else { return }
            googleContacts = contacts
        }
    }

    /// Derives searchable contacts from existing non-spam conversations and their participants so
    /// anyone you already message is always findable in New Message even if Google/macOS contact
    /// syncing hasn't included them or stores them under a different display name.
    public func searchableConversationContacts(matching query: String) -> [Contact] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let qDigits = PhoneNormalizer.digitsOnly(q)
        var seen: Set<String> = []
        var results: [Contact] = []

        func matches(_ names: [String], phone: String, formatted: String?) -> Bool {
            if q.isEmpty { return true }
            if names.contains(where: { $0.lowercased().contains(q) }) {
                return true
            }
            if phone.lowercased().contains(q) || (formatted?.lowercased().contains(q) == true) {
                return true
            }
            if !qDigits.isEmpty && PhoneNormalizer.digitsOnly(phone).contains(qDigits) {
                return true
            }
            return false
        }

        for conv in conversations where !conv.isSpam {
            if !conv.isGroupChat {
                guard let phone = conv.primaryPhoneNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !phone.isEmpty else { continue }
                let key = PhoneNormalizer.digitsOnly(phone)
                guard !key.isEmpty, !seen.contains(key) else { continue }
                let other = conv.primaryOtherParticipant
                let resolved = resolvedConversationName(conv)
                let nameCandidates = [
                    conv.name,
                    resolved,
                    other?.fullName ?? "",
                    other?.firstName ?? ""
                ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                let formatted = other?.formattedNumber ?? phone
                guard matches(nameCandidates, phone: phone, formatted: formatted) else { continue }
                let displayName: String = {
                    if !q.isEmpty, let matchedName = nameCandidates.first(where: { $0.lowercased().contains(q) }) {
                        return matchedName
                    }
                    return resolved.isEmpty ? (nameCandidates.first ?? phone) : resolved
                }()
                seen.insert(key)
                results.append(Contact(
                    participantId: other?.id,
                    contactId: other?.contactId,
                    name: displayName,
                    phoneNumber: phone,
                    formattedNumber: formatted,
                    avatarHexColor: other?.avatarHexColor ?? conv.avatarHexColor,
                    fromMacContacts: false
                ))
            } else {
                for p in conv.otherParticipants {
                    guard let phone = (p.phoneNumber ?? p.formattedNumber)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !phone.isEmpty else { continue }
                    let key = PhoneNormalizer.digitsOnly(phone)
                    guard !key.isEmpty, !seen.contains(key) else { continue }
                    let macName = ContactsService.shared.resolvedName(forPhone: phone, fallback: "")
                    let nameCandidates = [
                        macName,
                        p.fullName ?? "",
                        p.firstName ?? ""
                    ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    let formatted = p.formattedNumber ?? phone
                    guard matches(nameCandidates, phone: phone, formatted: formatted) else { continue }
                    let displayName: String = {
                        if !q.isEmpty, let matchedName = nameCandidates.first(where: { $0.lowercased().contains(q) }) {
                            return matchedName
                        }
                        return nameCandidates.first ?? formatted
                    }()
                    seen.insert(key)
                    results.append(Contact(
                        participantId: p.id,
                        contactId: p.contactId,
                        name: displayName,
                        phoneNumber: phone,
                        formattedNumber: formatted,
                        avatarHexColor: p.avatarHexColor,
                        fromMacContacts: false
                    ))
                }
            }
        }
        return results
    }

    public func requestComposerFocus() {
        composerFocusRequestId &+= 1
    }

    public func selectConversation(_ conversation: Conversation) {
        if !conversations.contains(where: { $0.id == conversation.id }) {
            upsertLocalConversation(conversation)
        }
        selectConversation(conversation.id)
    }

    public func selectConversation(_ id: String?, forceMarkRead: Bool = false, markReadMessageId: String? = nil) {
        let prevId = selectedConversationId
        let changed = prevId != id
        if changed, let prevId {
            stopOutgoingTyping(prevId)
            manuallyMarkedUnreadIds.remove(prevId)
        }
        appActivatedReadTask?.cancel()
        appActivatedReadTask = nil
        selectedConversationId = id
        if let id, !id.isEmpty {
            UserDefaults.standard.set(id, forKey: "gmessage.lastSelectedConversationId")
            manuallyMarkedUnreadIds.remove(id)
        } else {
            UserDefaults.standard.removeObject(forKey: "gmessage.lastSelectedConversationId")
        }
        replyingTo = nil
        if changed {
            showInThreadSearch = false
        }
        guard let id else { return }
        requestComposerFocus()
        NotificationService.shared.clearNotifications(forConversation: id)

        // Decide & optimistically mark read immediately without waiting for loadMessages
        // so single-clicking an unread thread or macOS notification clears the unread badge right away.
        let shouldMarkRead = forceMarkRead || (conversations.first(where: { $0.id == id })?.unread == true)
        if shouldMarkRead {
            Task { await markConversationRead(id, messageId: markReadMessageId) }
        }
        Task {
            await loadMessages(for: id, refresh: false)
            if !shouldMarkRead, conversations.first(where: { $0.id == id })?.unread == true {
                await markConversationRead(id, messageId: markReadMessageId)
            }
            revalidateConversationFromPhone(id, force: false)
        }
    }

    /// Reconciles a conversation's recent messages directly against the paired phone in the background
    /// (stale-while-revalidate) so missed live pushes or late MMS downloads self-heal immediately.
    public func revalidateConversationFromPhone(_ conversationId: String, force: Bool = false) {
        guard !conversationId.isEmpty, api != nil, status.connected, status.state == .connected else { return }
        let hasLocalGap: Bool = {
            guard let conv = conversations.first(where: { $0.id == conversationId }) else { return false }
            let loaded = messagesByConversation[conversationId] ?? []
            if let lastId = conv.lastMessageId, !lastId.isEmpty, !loaded.contains(where: { $0.id == lastId }) {
                return true
            }
            if conv.lastMessageTimestamp > 0 {
                let latestLoadedTS = loaded.filter { !$0.isSystem }.map(\.timestamp).max() ?? 0
                if conv.lastMessageTimestamp > latestLoadedTS + 1000 {
                    return true
                }
            }
            return false
        }()
        let minInterval: TimeInterval = hasLocalGap ? 3 : 15
        if !force, let last = lastPhoneRefreshAt[conversationId], Date().timeIntervalSince(last) < minInterval {
            return
        }
        lastPhoneRefreshAt[conversationId] = Date()
        phoneRefreshTasks[conversationId]?.cancel()
        let gen = accountGeneration
        phoneRefreshTasks[conversationId] = Task { [weak self] in
            guard let self else { return }
            await self.loadMessages(for: conversationId, refresh: true)
            if self.accountGeneration == gen {
                self.phoneRefreshTasks.removeValue(forKey: conversationId)
            }
        }
    }

    public func jumpToMessage(id messageId: String, in conversationId: String) {
        guard !messageId.isEmpty, !conversationId.isEmpty else { return }
        if selectedConversationId != conversationId {
            selectConversation(conversationId)
        }
        let target = MessageJumpTarget(conversationId: conversationId, messageId: messageId)
        pendingJumpTarget = target

        jumpLoadTask?.cancel()
        jumpLoadTask = Task { [weak self] in
            guard let self else { return }
            if self.messagesByConversation[conversationId] == nil {
                await self.loadMessages(for: conversationId, refresh: false)
            }
            // If target message is older than the currently loaded slice, page backward automatically
            var pagesLoaded = 0
            while !Task.isCancelled && pagesLoaded < 8 {
                let loaded = self.messagesByConversation[conversationId] ?? []
                if loaded.contains(where: { $0.id == messageId }) {
                    return
                }
                let added = await self.loadOlderMessages(for: conversationId)
                if added == 0 { break }
                pagesLoaded += 1
            }
            guard !Task.isCancelled else { return }
            let loaded = self.messagesByConversation[conversationId] ?? []
            if !loaded.contains(where: { $0.id == messageId }) {
                if self.pendingJumpTarget?.id == target.id {
                    self.pendingJumpTarget = nil
                }
                self.showToast("Original message isn't in loaded history")
            }
        }
    }

    public func flashHighlight(messageId: String) {
        highlightClearTask?.cancel()
        highlightedMessageId = messageId
        highlightClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard let self, !Task.isCancelled else { return }
            if self.highlightedMessageId == messageId {
                self.highlightedMessageId = nil
            }
        }
    }

    public func selectConversationByIndex(_ index: Int) {
        let list = filteredConversations
        guard index >= 0 && index < list.count else { return }
        selectConversation(list[index].id)
    }

    public func stepConversation(delta: Int) {
        let list = filteredConversations
        guard !list.isEmpty else { return }
        guard let cur = selectedConversationId, let idx = list.firstIndex(where: { $0.id == cur }) else {
            selectConversation(list.first?.id)
            return
        }
        let next = max(0, min(list.count - 1, idx + delta))
        selectConversation(list[next].id)
    }

    public func selectNextUnreadConversation() {
        let unread = unreadConversations
        guard !unread.isEmpty else {
            showToast("No unread conversations")
            return
        }
        if let cur = selectedConversationId, let idx = unread.firstIndex(where: { $0.id == cur }) {
            let next = unread[(idx + 1) % unread.count]
            selectConversation(next.id)
        } else {
            selectConversation(unread[0].id)
        }
    }

    public func loadMessages(for conversationId: String, refresh: Bool = false) async {
        guard let api else { return }
        let gen = accountGeneration
        let pageLimit = 80
        let preFetchIds = Set((messagesByConversation[conversationId] ?? []).map(\.id))
        let hadMessages = !preFetchIds.isEmpty
        if !hadMessages {
            loadingConversationIds.insert(conversationId)
        }
        defer { loadingConversationIds.remove(conversationId) }
        if let fresh = try? await api.listMessages(conversationId: conversationId, limit: pageLimit, refresh: refresh) {
            guard gen == accountGeneration else { return }
            if let existing = messagesByConversation[conversationId], !existing.isEmpty {
                // Drop stale tmp placeholders from `fresh` if SSE already confirmed them in `existing` while the fetch was in flight
                let existingConfirmedTmpIds = Set(existing.compactMap { m -> String? in
                    guard let tmp = m.tmpId, !tmp.isEmpty, m.id != tmp else { return nil }
                    return tmp
                })
                let cleanFresh = fresh.filter { !existingConfirmedTmpIds.contains($0.id) }
                // Only preserve older already-paged rows when SQLite returned a full page; if fewer than `pageLimit`
                // rows were returned, `fresh` contains the entire thread and any missing older row was deleted.
                let hasOlderPages = fresh.count >= pageLimit
                let isLocalInFlight: (Message) -> Bool = { m in
                    let isLocalTmp = m.id.hasPrefix("tmp_") || (m.tmpId.map { !$0.isEmpty && m.id == $0 } ?? false)
                    return isLocalTmp && (m.status == "sending" || m.status == "queued")
                }
                if cleanFresh.isEmpty {
                    let kept = existing.filter {
                        isLocalInFlight($0) || !preFetchIds.contains($0.id)
                    }
                    messagesByConversation[conversationId] = kept
                } else {
                    // Preserve older already-paged messages (when page is full), local in-flight optimistic rows, and live SSE arrivals that landed while this fetch was in flight.
                    // Pre-existing confirmed/server rows absent from `cleanFresh` were deleted and must be dropped.
                    let freshIds = Set(cleanFresh.map(\.id))
                    let freshTmpIds = Set(cleanFresh.compactMap(\.tmpId))
                    let oldestFresh = cleanFresh.first!
                    let kept = existing.filter { m in
                        guard !freshIds.contains(m.id) && !freshTmpIds.contains(m.id) else { return false }
                        if isLocalInFlight(m) { return true }
                        if !preFetchIds.contains(m.id) { return true }
                        if hasOlderPages && (m.timestamp < oldestFresh.timestamp || (m.timestamp == oldestFresh.timestamp && m.id < oldestFresh.id)) {
                            return true
                        }
                        return false
                    }
                    messagesByConversation[conversationId] = (kept + cleanFresh).sorted(by: {
                        if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                        return $0.id < $1.id
                    })
                }
            } else {
                messagesByConversation[conversationId] = fresh
            }
            if let latest = (messagesByConversation[conversationId] ?? []).last(where: { !$0.isSystem && !$0.previewSummary.isEmpty }) {
                reconcileConversationSummary(from: latest)
            }
        }
    }

    @discardableResult
    public func loadOlderMessages(for conversationId: String) async -> Int {
        guard let api, let oldest = messagesByConversation[conversationId]?.first else { return 0 }
        let gen = accountGeneration
        if let older = try? await api.listMessages(conversationId: conversationId, limit: 60, before: oldest.timestamp, beforeId: oldest.id), !older.isEmpty {
            guard gen == accountGeneration else { return 0 }
            let existing = messagesByConversation[conversationId] ?? []
            let existingIds = Set(existing.map(\.id))
            let unique = older.filter { !existingIds.contains($0.id) }
            if !unique.isEmpty {
                messagesByConversation[conversationId] = (unique + existing).sorted(by: {
                    if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                    return $0.id < $1.id
                })
            }
            return unique.count
        }
        return 0
    }

    public func requestFullSizeMedia(messageId: String, actionMessageId: String) async {
        guard let api else { return }
        do {
            try await api.requestFullSizeMedia(messageId: messageId, actionMessageId: actionMessageId)
            showToast("Loading full-size media from phone…")
        } catch {
            showToast("Could not request media: \(error.localizedDescription)")
        }
    }

    // MARK: - Messaging Actions

    public func setPendingGIF(_ gif: GIFItem, data: Data, for conversationId: String) {
        var list = pendingAttachments[conversationId] ?? []
        let item = PendingAttachment(
            kind: .gif(previewURL: gif.previewURL),
            data: data,
            fileName: "animation.gif",
            mimeType: "image/gif"
        )
        if let existingIdx = list.firstIndex(where: { $0.isGIF }) {
            list[existingIdx] = item
        } else {
            list.append(item)
        }
        pendingAttachments[conversationId] = list
    }

    public func addPendingFile(_ url: URL, to conversationId: String) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            showToast("Could not read \(url.lastPathComponent)")
            return
        }
        let mime = APIClient.mimeType(for: url.pathExtension)
        let isGif = mime == "image/gif"
        let kind: PendingAttachment.Kind = isGif
            ? .gif(previewURL: url)
            : (mime.hasPrefix("image/") ? .photo : .file)
        let item = PendingAttachment(
            kind: kind,
            data: data,
            fileURL: url,
            fileName: url.lastPathComponent,
            mimeType: mime,
            thumbnailData: mime.hasPrefix("image/") ? data : nil
        )
        var list = pendingAttachments[conversationId] ?? []
        if isGif, let existingIdx = list.firstIndex(where: { $0.isGIF }) {
            list[existingIdx] = item
        } else {
            list.append(item)
        }
        pendingAttachments[conversationId] = list

        if mime.hasPrefix("video/") {
            let itemId = item.id
            Task { [weak self] in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let preview = await VideoPreviewLoader.extractPreview(from: url, maxDimension: 200),
                      let tiff = preview.thumbnail.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
                    return
                }
                guard let self else { return }
                if var items = self.pendingAttachments[conversationId],
                   let idx = items.firstIndex(where: { $0.id == itemId }) {
                    let cur = items[idx]
                    items[idx] = PendingAttachment(
                        id: cur.id,
                        kind: cur.kind,
                        data: cur.data,
                        fileURL: cur.fileURL,
                        fileName: cur.fileName,
                        mimeType: cur.mimeType,
                        thumbnailData: jpg
                    )
                    self.pendingAttachments[conversationId] = items
                }
            }
        }
    }

    public func addPendingImageData(_ data: Data, fileName: String = "image.png", mimeType: String = "image/png", to conversationId: String) {
        let item = PendingAttachment(
            kind: .photo,
            data: data,
            fileName: fileName,
            mimeType: mimeType,
            thumbnailData: data
        )
        var list = pendingAttachments[conversationId] ?? []
        list.append(item)
        pendingAttachments[conversationId] = list
    }

    public func removePendingAttachment(_ id: UUID, from conversationId: String) {
        pendingAttachments[conversationId]?.removeAll(where: { $0.id == id })
    }

    private var canSendMessages: Bool {
        !isUnpairing && status.paired && status.state != .unpaired && status.state != .pairing && status.state != .authExpired
    }

    public func sendComposedMessage(in conversationId: String) async {
        let caption = (drafts[conversationId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pendingAttachments[conversationId] ?? []
        guard !caption.isEmpty || !attachments.isEmpty else { return }

        guard let api else {
            showToast("Sync engine not ready — please try again")
            return
        }
        guard canSendMessages else {
            showToast("Pair Google Messages to send")
            return
        }

        let replyId: String? = (replyingTo?.conversationId == conversationId) ? replyingTo?.id : nil
        if replyingTo?.conversationId == conversationId {
            replyingTo = nil
        }
        let clearDraftSeq = clearComposerDraft(for: conversationId)
        pendingAttachments[conversationId] = []
        stopOutgoingTyping(conversationId)
        handleExplicitChatInteraction(for: conversationId)

        if attachments.isEmpty {
            await sendText(caption, in: conversationId, overrideReplyId: replyId, alreadyClearedDraft: true, clearedDraftSeq: clearDraftSeq)
            return
        }

        let gen = accountGeneration
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
            guard canSendMessages else {
                pendingAttachments[conversationId, default: []].insert(contentsOf: attachments, at: 0)
                if !caption.isEmpty && (drafts[conversationId] ?? "").isEmpty {
                    updateDraft(caption, for: conversationId)
                }
                showToast("Pair Google Messages to send")
                return
            }
        }
        var failedAttachments: [PendingAttachment] = []
        var restoreCaption = false
        for (idx, att) in attachments.enumerated() {
            guard gen == accountGeneration else { return }
            let isLast = idx == attachments.count - 1
            let itemCaption = isLast ? caption : ""
            let itemReply = idx == 0 ? replyId : nil
            let keepFollowUpDraft = !(drafts[conversationId] ?? "").isEmpty
            let itemDraftSeq: UInt64? = keepFollowUpDraft ? nil : clearDraftSeq
            do {
                if let data = att.data {
                    let msg = try await api.sendMediaData(
                        conversationId: conversationId,
                        data: data,
                        fileName: att.fileName,
                        mimeType: att.mimeType,
                        caption: itemCaption,
                        replyToId: itemReply,
                        preserveDraft: keepFollowUpDraft,
                        draftSeq: itemDraftSeq
                    )
                    guard gen == accountGeneration else { return }
                    upsertLocalMessage(msg)
                } else if let url = att.fileURL {
                    let msg = try await api.sendMedia(
                        conversationId: conversationId,
                        fileURL: url,
                        caption: itemCaption,
                        replyToId: itemReply,
                        preserveDraft: keepFollowUpDraft,
                        draftSeq: itemDraftSeq
                    )
                    guard gen == accountGeneration else { return }
                    upsertLocalMessage(msg)
                }
            } catch {
                guard gen == accountGeneration else { return }
                failedAttachments.append(att)
                if isLast && !caption.isEmpty {
                    restoreCaption = true
                }
                showToast("Attachment failed: \(error.localizedDescription)")
            }
        }
        guard gen == accountGeneration else { return }
        if !failedAttachments.isEmpty {
            pendingAttachments[conversationId, default: []].insert(contentsOf: failedAttachments, at: 0)
        }
        if restoreCaption && (drafts[conversationId] ?? "").isEmpty {
            updateDraft(caption, for: conversationId)
        }
    }

    public func sendText(
        _ text: String,
        in conversationId: String? = nil,
        overrideReplyId: String? = nil,
        fromQuickReply: Bool = false,
        alreadyClearedDraft: Bool = false,
        clearedDraftSeq: UInt64? = nil
    ) async {
        guard let api, let convId = conversationId ?? selectedConversationId else { return }
        guard canSendMessages else {
            if !fromQuickReply {
                showToast("Pair Google Messages to send")
            }
            return
        }
        let gen = accountGeneration
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Resolve reply target and clear composer draft BEFORE awaiting resumeSync so any follow-up draft
        // or reply typed while resuming is never wiped when resumeSync completes.
        let replyId: String?
        let clearDraftSeq: UInt64?
        if fromQuickReply || alreadyClearedDraft {
            replyId = overrideReplyId
            clearDraftSeq = fromQuickReply ? nil : clearedDraftSeq
        } else {
            let matchingReply = (replyingTo?.conversationId == convId) ? replyingTo?.id : nil
            replyId = overrideReplyId ?? matchingReply
            if replyingTo?.conversationId == convId {
                replyingTo = nil
            }
            clearDraftSeq = clearComposerDraft(for: convId)
            stopOutgoingTyping(convId)
        }
        if !fromQuickReply {
            handleExplicitChatInteraction(for: convId)
        }

        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
            guard canSendMessages else {
                if !fromQuickReply {
                    if (drafts[convId] ?? "").isEmpty {
                        updateDraft(trimmed, for: convId)
                    }
                    showToast("Pair Google Messages to send")
                }
                return
            }
        }

        let keepDraft = fromQuickReply || !(drafts[convId] ?? "").isEmpty
        do {
            let msg = try await api.sendMessage(
                conversationId: convId,
                text: trimmed,
                replyToId: replyId,
                preserveDraft: keepDraft,
                draftSeq: keepDraft ? nil : clearDraftSeq
            )
            guard gen == accountGeneration else { return }
            upsertLocalMessage(msg)
        } catch {
            guard gen == accountGeneration else { return }
            if !fromQuickReply && (drafts[convId] ?? "").isEmpty {
                updateDraft(trimmed, for: convId)
            }
            showToast("Send failed: \(error.localizedDescription)")
        }
    }

    public func sendAttachment(fileURL: URL, caption: String = "") async {
        guard let api, let convId = selectedConversationId else { return }
        guard canSendMessages else {
            showToast("Pair Google Messages to send")
            return
        }
        let gen = accountGeneration
        let replyId: String? = (replyingTo?.conversationId == convId) ? replyingTo?.id : nil
        if replyingTo?.conversationId == convId {
            replyingTo = nil
        }
        handleExplicitChatInteraction(for: convId)
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
            guard canSendMessages else {
                showToast("Pair Google Messages to send")
                return
            }
        }
        do {
            let msg = try await api.sendMedia(
                conversationId: convId,
                fileURL: fileURL,
                caption: caption,
                replyToId: replyId,
                preserveDraft: !(drafts[convId] ?? "").isEmpty
            )
            guard gen == accountGeneration else { return }
            upsertLocalMessage(msg)
        } catch {
            guard gen == accountGeneration else { return }
            showToast("Attachment failed: \(error.localizedDescription)")
        }
    }

    public func sendImageData(_ data: Data, fileName: String = "image.png", mimeType: String = "image/png", caption: String = "") async {
        guard let api, let convId = selectedConversationId else { return }
        guard canSendMessages else {
            showToast("Pair Google Messages to send")
            return
        }
        let gen = accountGeneration
        let replyId: String? = (replyingTo?.conversationId == convId) ? replyingTo?.id : nil
        if replyingTo?.conversationId == convId {
            replyingTo = nil
        }
        handleExplicitChatInteraction(for: convId)
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
            guard canSendMessages else {
                showToast("Pair Google Messages to send")
                return
            }
        }
        do {
            let msg = try await api.sendMediaData(
                conversationId: convId,
                data: data,
                fileName: fileName,
                mimeType: mimeType,
                caption: caption,
                replyToId: replyId,
                preserveDraft: !(drafts[convId] ?? "").isEmpty
            )
            guard gen == accountGeneration else { return }
            upsertLocalMessage(msg)
        } catch {
            guard gen == accountGeneration else { return }
            showToast("Image upload failed: \(error.localizedDescription)")
        }
    }

    public func selfParticipantIDs(for conversationId: String) -> Set<String> {
        var ids: Set<String> = ["me"]
        if let conv = conversations.first(where: { $0.id == conversationId }) {
            ids.formUnion(conv.selfParticipantIDs)
        }
        return ids
    }

    public func react(to message: Message, emoji: String) async {
        guard let api else { return }
        handleExplicitChatInteraction(for: message.conversationId)
        let gen = accountGeneration
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
        }
        let myIds = selfParticipantIDs(for: message.conversationId)
        let existingMine = message.reactions?.first(where: { !Set($0.participantIds).isDisjoint(with: myIds) })
        let action: String
        if existingMine?.emoji == emoji {
            action = "remove"
        } else if existingMine != nil {
            action = "switch"
        } else {
            action = "add"
        }
        do {
            try await api.sendReaction(conversationId: message.conversationId, messageId: message.id, emoji: emoji, action: action)
        } catch {
            guard gen == accountGeneration else { return }
            showToast("Reaction failed: \(error.localizedDescription)")
        }
    }

    public func deleteMessage(_ message: Message) async {
        guard let api else { return }
        let gen = accountGeneration
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
        }
        do {
            try await api.deleteMessage(conversationId: message.conversationId, messageId: message.id)
        } catch {
            guard gen == accountGeneration else { return }
            showToast("Could not delete message: \(error.localizedDescription)")
            await loadMessages(for: message.conversationId, refresh: false)
        }
    }

    public func retryFailedMessage(_ message: Message) async {
        guard let api else { return }
        guard !retryingMessageIds.contains(message.id) else { return }
        guard canSendMessages else {
            showToast("Pair Google Messages to send")
            return
        }
        retryingMessageIds.insert(message.id)
        defer { retryingMessageIds.remove(message.id) }

        let gen = accountGeneration
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
            guard canSendMessages else {
                showToast("Pair Google Messages to send")
                return
            }
        }
        let isLocalTmp = message.id.hasPrefix("tmp_") || (message.tmpId.map { !$0.isEmpty && message.id == $0 } ?? false)
        if let att = message.attachments?.first,
           let localPath = att.localPath,
           FileManager.default.fileExists(atPath: localPath) {
            let fileURL = URL(fileURLWithPath: localPath)
            do {
                let fileData = try Data(contentsOf: fileURL)
                let originalName = (att.fileName?.isEmpty == false ? att.fileName! : fileURL.lastPathComponent)
                let originalMime = att.mimeType.isEmpty ? APIClient.mimeType(for: fileURL.pathExtension) : att.mimeType
                let resent = try await api.sendMediaData(
                    conversationId: message.conversationId,
                    data: fileData,
                    fileName: originalName,
                    mimeType: originalMime,
                    caption: message.text,
                    replyToId: message.replyTo?.messageId,
                    preserveDraft: true
                )
                guard gen == accountGeneration else { return }
                try? await api.deleteMessage(conversationId: message.conversationId, messageId: message.id)
                guard gen == accountGeneration else { return }
                messagesByConversation[message.conversationId]?.removeAll(where: { $0.id == message.id })
                upsertLocalMessage(resent)
            } catch {
                guard gen == accountGeneration else { return }
                showToast("Retry failed: \(error.localizedDescription)")
            }
        } else if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                // Reuse the existing tmpId for local failed rows so Retry updates the bubble in-place
                // (failed -> sending -> sent/queued) without ever creating a duplicate message.
                let reuseTmpId = isLocalTmp ? message.id : nil
                let resent = try await api.sendMessage(
                    conversationId: message.conversationId,
                    text: message.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    tmpId: reuseTmpId,
                    replyToId: message.replyTo?.messageId,
                    preserveDraft: true
                )
                guard gen == accountGeneration else { return }
                if reuseTmpId == nil {
                    try? await api.deleteMessage(conversationId: message.conversationId, messageId: message.id)
                    guard gen == accountGeneration else { return }
                    messagesByConversation[message.conversationId]?.removeAll(where: { $0.id == message.id })
                }
                upsertLocalMessage(resent)
            } catch {
                guard gen == accountGeneration else { return }
                showToast("Retry failed: \(error.localizedDescription)")
            }
        } else {
            showToast("Cannot retry — original attachment file is no longer available")
        }
    }

    /// Marks the conversation read when the user explicitly interacts with it (clicking into the
    /// timeline/composer, typing, sending, reacting, or re-clicking the active sidebar row).
    public func handleExplicitChatInteraction(for conversationId: String) {
        guard !conversationId.isEmpty else { return }
        manuallyMarkedUnreadIds.remove(conversationId)
        appActivatedReadTask?.cancel()
        appActivatedReadTask = nil
        guard conversations.first(where: { $0.id == conversationId })?.unread == true else { return }
        Task { await markConversationRead(conversationId) }
    }

    /// When the user switches back to GMessage with an unread conversation visibly open, mark it read
    /// after a brief dwell (750ms) so accidental Cmd+Tab pass-throughs and manual "Mark as Unread" pins
    /// are never prematurely cleared.
    public func handleAppDidBecomeActive() {
        appActivatedReadTask?.cancel()
        appActivatedReadTask = nil
        guard let convId = selectedConversationId,
              !isUnpairing,
              !showPairingSheet,
              !showNewConversationSheet,
              !showQuickSwitcher,
              !manuallyMarkedUnreadIds.contains(convId),
              conversations.first(where: { $0.id == convId })?.unread == true,
              PresenceMonitor.shared.isUserActivelyPresentForAutoRead() else {
            return
        }
        let gen = accountGeneration
        appActivatedReadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, !Task.isCancelled, self.accountGeneration == gen else { return }
            guard let app = NSApp, app.isActive else { return }
            let hasVisibleMain = app.windows.contains { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized && $0.attachedSheet == nil }
            guard hasVisibleMain,
                  !self.isUnpairing,
                  !self.showPairingSheet,
                  !self.showNewConversationSheet,
                  !self.showQuickSwitcher,
                  self.selectedConversationId == convId,
                  !self.manuallyMarkedUnreadIds.contains(convId),
                  self.conversations.first(where: { $0.id == convId })?.unread == true,
                  PresenceMonitor.shared.isUserActivelyPresentForAutoRead() else {
                return
            }
            await self.markConversationRead(convId)
        }
    }

    public func handleAppDidResignActive() {
        appActivatedReadTask?.cancel()
        appActivatedReadTask = nil
    }

    public func markConversationRead(_ conversationId: String, messageId: String? = nil) async {
        manuallyMarkedUnreadIds.remove(conversationId)
        NotificationService.shared.clearNotifications(forConversation: conversationId)
        let conv = conversations.first(where: { $0.id == conversationId })
        let newestCachedServerMsgId = messagesByConversation[conversationId]?
            .reversed()
            .first(where: { !$0.id.isEmpty && !($0.tmpId != nil && $0.id == $0.tmpId) && !$0.id.hasPrefix("tmp_") && !$0.isSystem })?
            .id
        let resolvedMessageId: String? = {
            if let explicit = messageId, !explicit.isEmpty, !explicit.hasPrefix("tmp_") {
                return explicit
            }
            if let lastId = conv?.lastMessageId, !lastId.isEmpty, !lastId.hasPrefix("tmp_") {
                return lastId
            }
            return newestCachedServerMsgId
        }()
        let readLastMsgId = resolvedMessageId ?? conv?.lastMessageId
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].unread = false
            conversations[idx].unreadCount = 0
            updateDockBadge(unreadMessageCount)
        }
        guard let api else { return }
        if pendingConversationActions[conversationId]?.contains(where: { $0.action == "mark_read" && $0.readLastMessageId == readLastMsgId }) == true {
            return
        }
        let token = UUID()
        pendingConversationActions[conversationId, default: []].append(
            PendingConvAction(id: token, action: "mark_read", name: nil, readLastMessageId: readLastMsgId)
        )
        defer {
            removePendingConversationAction(token, for: conversationId)
        }
        try? await api.markRead(conversationId: conversationId, messageId: resolvedMessageId)
    }

    public func performConversationAction(_ action: String, conversationId: String, name: String? = nil) async {
        guard let api else { return }
        let gen = accountGeneration
        if action != "pin" && action != "unpin" && status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
        }

        let token = UUID()
        pendingConversationActions[conversationId, default: []].append(
            PendingConvAction(id: token, action: action, name: name, readLastMessageId: nil)
        )
        defer {
            removePendingConversationAction(token, for: conversationId)
        }

        // Apply optimistic local state update immediately so sidebar & details pane respond instantaneously
        if action == "mark_unread" {
            manuallyMarkedUnreadIds.insert(conversationId)
            appActivatedReadTask?.cancel()
            appActivatedReadTask = nil
        }
        applyLocalConversationAction(action, conversationId: conversationId, name: name)

        do {
            try await api.conversationAction(conversationId: conversationId, action: action, name: name)
            guard gen == accountGeneration else { return }
            switch action {
            case "mute": showToast("Notifications muted")
            case "unmute": showToast("Notifications unmuted")
            case "pin": showToast("Conversation pinned")
            case "unpin": showToast("Conversation unpinned")
            case "archive": showToast("Conversation archived")
            case "unarchive": showToast("Moved to Inbox")
            case "mark_unread": showToast("Marked as unread")
            case "rename": showToast("Group renamed")
            case "delete": showToast("Conversation deleted")
            default: break
            }
        } catch {
            guard gen == accountGeneration else { return }
            if action == "mark_unread" {
                manuallyMarkedUnreadIds.remove(conversationId)
            }
            showToast("Action failed: \(error.localizedDescription)")
            await refreshConversationsAndContacts()
        }
    }

    public func leaveGroup(conversationId: String) async {
        guard let api else { return }
        let gen = accountGeneration
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return }
        }
        do {
            try await api.leaveGroup(conversationId: conversationId)
            guard gen == accountGeneration else { return }
            showToast("Left RCS group")
            await refreshConversationsAndContacts()
        } catch {
            guard gen == accountGeneration else { return }
            showToast("Could not leave group: \(error.localizedDescription)")
        }
    }

    private func applyLocalConversationAction(_ action: String, conversationId: String, name: String?) {
        if action == "delete" {
            conversations.removeAll(where: { $0.id == conversationId })
            searchResults?.conversations.removeAll(where: { $0.id == conversationId })
            messagesByConversation.removeValue(forKey: conversationId)
            if selectedConversationId == conversationId {
                showInspector = false
                selectedConversationId = nil
            }
            if UserDefaults.standard.string(forKey: "gmessage.lastSelectedConversationId") == conversationId {
                UserDefaults.standard.removeObject(forKey: "gmessage.lastSelectedConversationId")
            }
            updateDockBadge(unreadMessageCount)
            return
        }

        func mutate(_ conv: inout Conversation) {
            switch action {
            case "mute": conv.isMuted = true
            case "unmute": conv.isMuted = false
            case "pin": conv.isPinned = true
            case "unpin": conv.isPinned = false
            case "archive": conv.isArchived = true
            case "unarchive": conv.isArchived = false
            case "mark_unread":
                conv.unread = true
                conv.unreadCount = max(conv.unreadCount, 1)
            case "rename":
                if let name, !name.isEmpty {
                    conv.name = name
                }
            default:
                break
            }
        }

        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            mutate(&conversations[idx])
            conversations.sort(by: conversationSort)
        }
        if let sIdx = searchResults?.conversations.firstIndex(where: { $0.id == conversationId }) {
            mutate(&searchResults!.conversations[sIdx])
        }
        updateDockBadge(unreadMessageCount)
    }

    @discardableResult
    public func createConversation(numbers: [String], groupName: String? = nil, initialDraft: String? = nil) async -> String? {
        guard let api, !numbers.isEmpty else { return "Enter at least one recipient." }
        let gen = accountGeneration
        if status.state == .paused {
            await resumeSync(clearManual: true)
            guard gen == accountGeneration else { return "Account changed" }
        }
        do {
            let conv = try await api.createConversation(numbers: numbers, groupName: groupName, createRcsGroup: numbers.count > 1)
            guard gen == accountGeneration else { return nil }
            upsertLocalConversation(conv)
            if let initialDraft, !initialDraft.isEmpty {
                updateDraft(initialDraft, for: conv.id)
            }
            showNewConversationSheet = false
            selectConversation(conv.id)
            return nil
        } catch {
            guard gen == accountGeneration else { return nil }
            let msg = "Could not create conversation: \(error.localizedDescription)"
            showToast(msg)
            return error.localizedDescription
        }
    }

    private func nextDraftSeq(for conversationId: String) -> UInt64 {
        let next = (draftSeqByConversation[conversationId] ?? 0) &+ 1
        let safeNext: UInt64 = next == 0 ? 1 : next
        draftSeqByConversation[conversationId] = safeNext
        return safeNext
    }

    private func scheduleDraftPersistence(_ text: String, for conversationId: String, seq: UInt64, immediate: Bool) {
        draftSaveTasks[conversationId]?.cancel()
        pendingDraftSaves[conversationId] = (text: text, seq: seq)
        let gen = accountGeneration
        draftSaveTasks[conversationId] = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(450))
            }
            guard !Task.isCancelled else { return }
            guard let self, self.accountGeneration == gen, let client = self.api else { return }
            do {
                try await client.saveDraft(conversationId: conversationId, text: text, seq: seq)
                if self.accountGeneration == gen, self.pendingDraftSaves[conversationId]?.seq == seq {
                    self.pendingDraftSaves.removeValue(forKey: conversationId)
                }
            } catch {
                // Keep pendingDraftSaves entry so shutdown() or a subsequent edit/send retries cleanly
            }
        }
    }

    private func clearComposerDraft(for conversationId: String) -> UInt64 {
        let seq = nextDraftSeq(for: conversationId)
        drafts[conversationId] = ""
        scheduleDraftPersistence("", for: conversationId, seq: seq, immediate: true)
        return seq
    }

    public func updateDraft(_ text: String, for conversationId: String) {
        let seq = nextDraftSeq(for: conversationId)
        drafts[conversationId] = text
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        scheduleDraftPersistence(isEmpty ? "" : text, for: conversationId, seq: seq, immediate: isEmpty)
        if !isEmpty {
            handleExplicitChatInteraction(for: conversationId)
        }
        if sendTypingIndicators {
            if !isEmpty {
                sendOutgoingTyping(conversationId)
            } else {
                stopOutgoingTyping(conversationId)
            }
        }
    }

    private func sendOutgoingTyping(_ conversationId: String) {
        let now = Date()
        if let last = lastTypingSentAt[conversationId], now.timeIntervalSince(last) < 3.0 {
            // Reset inactivity stop timer without spamming SetTyping(true) every keystroke
        } else {
            lastTypingSentAt[conversationId] = now
            Task { try? await api?.setTyping(conversationId: conversationId, typing: true) }
        }
        outgoingTypingTasks[conversationId]?.cancel()
        outgoingTypingTasks[conversationId] = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled {
                lastTypingSentAt.removeValue(forKey: conversationId)
                try? await api?.setTyping(conversationId: conversationId, typing: false)
            }
        }
    }

    private func stopOutgoingTyping(_ conversationId: String) {
        outgoingTypingTasks[conversationId]?.cancel()
        outgoingTypingTasks.removeValue(forKey: conversationId)
        guard lastTypingSentAt.removeValue(forKey: conversationId) != nil else { return }
        Task { try? await api?.setTyping(conversationId: conversationId, typing: false) }
    }

    // MARK: - Search

    public func runSearch(_ query: String) async {
        searchTask?.cancel()
        guard let api else { return }
        if searchQuery != query {
            searchQuery = query
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            searchResults = nil
            isSearching = false
            return
        }
        isSearching = true
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let result = try? await api.search(query: q, limit: 40)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q else { return }
                self.searchResults = result
                self.isSearching = false
            }
        }
        searchTask = task
        await task.value
    }

    // MARK: - Pairing & Connection

    public func startGaiaPairing(rawCookies: String? = nil, cookies: [String: String]? = nil) async throws -> PairingStatus {
        guard let api else { throw APIError(statusCode: 0, message: "Sync core not ready") }
        PresenceMonitor.shared.setManuallyPaused(false, notify: false)
        return try await api.startGaiaPairing(rawCookies: rawCookies, cookies: cookies)
    }

    public func startQRPairing() async throws -> PairingStatus {
        guard let api else { throw APIError(statusCode: 0, message: "Sync core not ready") }
        PresenceMonitor.shared.setManuallyPaused(false, notify: false)
        return try await api.startQRPairing()
    }

    public func cancelPairing() async {
        if let stage = status.activePairing?.stage, stage == "failed" || stage == "cancelled" {
            status = StatusResponse(
                state: status.state,
                paired: status.paired,
                connected: status.connected,
                syncing: status.syncing,
                phoneBatteryLow: status.phoneBatteryLow,
                phoneConnection: status.phoneConnection,
                rcsEnabled: status.rcsEnabled,
                statusMessage: status.statusMessage,
                lastSyncAt: status.lastSyncAt,
                unreadTotal: status.unreadTotal,
                pendingOutbox: status.pendingOutbox,
                accountGen: status.accountGen,
                activePairing: nil,
                simCards: status.simCards
            )
        }
        try? await api?.cancelPairing()
    }

    public func unpair() async {
        guard let api else { return }
        isUnpairing = true
        defer { isUnpairing = false }
        resetLocalAccountState()
        PresenceMonitor.shared.setManuallyPaused(false, notify: false)
        if let st = try? await api.unpair() {
            _ = syncCoreAccountGen(from: st)
            pendingPairedReset = false
            status = st
            resetLocalAccountState()
            await cookieClearTask?.value
            showPairingSheet = true
        }
    }

    public func pauseSync(reason: String = "manual", manual: Bool = false) async {
        guard api != nil else { return }
        guard status.paired && status.state != .unpaired && status.state != .pairing && status.state != .authExpired else { return }
        if manual {
            PresenceMonitor.shared.setManuallyPaused(true, notify: false)
        }
        desiredSyncPowerTarget = .pause(reason: reason)
        await drainSyncPowerTransitions()
    }

    public func resumeSync(clearManual: Bool = false) async {
        guard api != nil else { return }
        if clearManual {
            PresenceMonitor.shared.setManuallyPaused(false, notify: false)
        }
        guard status.paired || status.state == .paused else { return }
        desiredSyncPowerTarget = .resume
        await drainSyncPowerTransitions()
    }

    /// Coalesces and serializes `/api/pause` and `/api/resume` RPCs so at most one transition is in flight
    /// at a time and the latest desired state always wins (preventing out-of-order HTTP arrival races).
    private func drainSyncPowerTransitions() async {
        while true {
            if let running = syncPowerTask {
                await running.value
                if desiredSyncPowerTarget == nil {
                    return
                }
                continue
            }
            guard desiredSyncPowerTarget != nil else { return }
            syncPowerTaskGen &+= 1
            let myTaskGen = syncPowerTaskGen
            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.syncPowerTaskGen == myTaskGen {
                        self.syncPowerTask = nil
                    }
                }
                while !Task.isCancelled, let target = self.desiredSyncPowerTarget {
                    self.desiredSyncPowerTarget = nil
                    guard let api = self.api else { return }
                    let gen = self.accountGeneration
                    switch target {
                    case .pause(let reason):
                        guard self.status.paired && self.status.state != .unpaired && self.status.state != .pairing && self.status.state != .authExpired else {
                            continue
                        }
                        if let st = try? await api.pauseSession(reason: reason) {
                            guard gen == self.accountGeneration, !Task.isCancelled else { return }
                            self.status = st
                        }
                    case .resume:
                        guard self.status.paired || self.status.state == .paused else {
                            continue
                        }
                        if let st = try? await api.resumeSession() {
                            guard gen == self.accountGeneration, !Task.isCancelled else { return }
                            self.status = st
                        }
                        guard gen == self.accountGeneration, !Task.isCancelled else { return }
                        if self.desiredSyncPowerTarget == nil {
                            await self.refreshConversationsAndContacts()
                        }
                    }
                }
            }
            syncPowerTask = task
            await task.value
            if desiredSyncPowerTarget == nil {
                return
            }
        }
    }

    public func toggleManualPause() async {
        let currentlyPaused: Bool
        if let pending = desiredSyncPowerTarget {
            if case .pause = pending {
                currentlyPaused = true
            } else {
                currentlyPaused = false
            }
        } else {
            currentlyPaused = status.state == .paused || PresenceMonitor.shared.isManuallyPaused
        }
        if currentlyPaused {
            await resumeSync(clearManual: true)
            showToast("Sync resumed")
        } else {
            await pauseSync(reason: "manual", manual: true)
            showToast("Sync paused — phone alerts active")
        }
    }

    public func reconnectAndSync() async {
        guard let api else { return }
        let gen = accountGeneration
        if PresenceMonitor.shared.isManuallyPaused {
            PresenceMonitor.shared.setManuallyPaused(false, notify: false)
        }
        if let st = try? await api.reconnect() {
            guard gen == accountGeneration else { return }
            status = st
        }
        guard gen == accountGeneration else { return }
        await refreshConversationsAndContacts()
    }

    public func takeoverSession() async {
        guard let api else { return }
        let gen = accountGeneration
        if let st = try? await api.takeoverSession() {
            guard gen == accountGeneration else { return }
            status = st
            showToast("Resumed Google Messages here")
        }
    }

    public func forceSync() async {
        guard let api else { return }
        if status.state == .paused {
            await resumeSync(clearManual: true)
        }
        try? await api.triggerSync()
        showToast("Syncing with phone…")
    }

    public func openQuickLook(for attachment: MediaAttachment) {
        guard let api else { return }
        Task {
            let hasLocalFile = attachment.usableLocalPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
            if !hasLocalFile && status.state == .paused {
                await resumeSync(clearManual: true)
            }
            do {
                let fileURL = try await api.downloadMediaToTempFile(attachment: attachment)
                QuickLookController.shared.preview(url: fileURL)
            } catch {
                showToast("Could not preview attachment: \(error.localizedDescription)")
            }
        }
    }

    public func copyToClipboard(_ text: String, label: String = "Copied") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(label)
    }

    public func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled {
                toastMessage = nil
            }
        }
    }

    public func handleIncomingURL(_ url: URL) {
        // Supports sms:+14155550142?body=Hello, SMSTO:..., or gmessage://conversation/<id>
        let scheme = url.scheme?.lowercased()
        if scheme == "sms" || scheme == "smsto" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let bodyText = comps?.queryItems?.first(where: { $0.name.lowercased() == "body" })?.value
            let rawPath: String = {
                if let comps {
                    let pathPart = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !pathPart.isEmpty {
                        return pathPart
                    }
                    if let host = comps.host, !host.isEmpty {
                        return host
                    }
                }
                let s = url.absoluteString
                let withoutScheme: String
                if let colon = s.firstIndex(of: ":") {
                    withoutScheme = String(s[s.index(after: colon)...])
                } else {
                    withoutScheme = s
                }
                return withoutScheme.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
            }()
            let target = (rawPath.removingPercentEncoding ?? rawPath)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
            if !target.isEmpty {
                let targetDigits = PhoneNormalizer.digitsOnly(target)
                if !targetDigits.isEmpty,
                   let existing = conversations.first(where: { !$0.isGroupChat && PhoneNormalizer.digitsOnly($0.primaryPhoneNumber ?? "") == targetDigits }) {
                    if let bodyText, !bodyText.isEmpty {
                        updateDraft(bodyText, for: existing.id)
                    }
                    selectConversation(existing.id)
                } else {
                    Task { await createConversation(numbers: [target], initialDraft: bodyText) }
                }
            }
        } else if scheme == "gmessage", url.host?.lowercased() == "conversation" {
            let convId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !convId.isEmpty, conversations.contains(where: { $0.id == convId }) {
                selectConversation(convId)
            }
        }
    }

    // MARK: - Local Mutations

    private func removePendingConversationAction(_ id: UUID, for conversationId: String) {
        guard var list = pendingConversationActions[conversationId] else { return }
        list.removeAll(where: { $0.id == id })
        if list.isEmpty {
            pendingConversationActions.removeValue(forKey: conversationId)
        } else {
            pendingConversationActions[conversationId] = list
        }
    }

    private func applyPendingConversationActions(to incoming: Conversation) -> Conversation? {
        var conv = incoming
        if let actions = pendingConversationActions[conv.id], !actions.isEmpty {
            if actions.contains(where: { $0.action == "delete" }) {
                return nil
            }
            for pending in actions {
                switch pending.action {
                case "mute": conv.isMuted = true
                case "unmute": conv.isMuted = false
                case "pin": conv.isPinned = true
                case "unpin": conv.isPinned = false
                case "archive": conv.isArchived = true
                case "unarchive": conv.isArchived = false
                case "mark_read":
                    if pending.readLastMessageId == nil || conv.lastMessageId == nil || conv.lastMessageId == pending.readLastMessageId {
                        conv.unread = false
                        conv.unreadCount = 0
                    }
                case "mark_unread":
                    conv.unread = true
                    conv.unreadCount = max(conv.unreadCount, 1)
                case "rename":
                    if let name = pending.name, !name.isEmpty {
                        conv.name = name
                    }
                default: break
                }
            }
        }
        return conv
    }

    private func upsertLocalConversation(_ incoming: Conversation) {
        // Apply incoming SSE updates (new previews, timestamps, participants) while preserving in-flight optimistic action fields
        guard let conv = applyPendingConversationActions(to: incoming) else { return }
        if let idx = conversations.firstIndex(where: { $0.id == conv.id }) {
            conversations[idx] = conv
        } else {
            conversations.append(conv)
        }
        if let sIdx = searchResults?.conversations.firstIndex(where: { $0.id == conv.id }) {
            searchResults?.conversations[sIdx] = conv
        }
        conversations.sort(by: conversationSort)
        updateDockBadge(unreadMessageCount)
    }

    private func upsertLocalMessage(_ msg: Message) {
        // If Android re-homed an incoming group MMS from the sender's 1:1 DM into a group thread,
        // evict any stale copy from other conversations in memory.
        for (otherConvId, otherMsgs) in messagesByConversation where otherConvId != msg.conversationId {
            if otherMsgs.contains(where: { $0.id == msg.id }) {
                messagesByConversation[otherConvId] = otherMsgs.filter { $0.id != msg.id }
            }
        }
        var list = messagesByConversation[msg.conversationId] ?? []
        // If this is a stale optimistic placeholder returned after the phone's confirmed echo already arrived, ignore it
        let isOptimisticPlaceholder = (msg.tmpId != nil && msg.id == msg.tmpId) || msg.id.hasPrefix("tmp_")
        if isOptimisticPlaceholder && list.contains(where: { $0.id != msg.id && $0.tmpId == msg.id }) {
            return
        }
        if let tmpId = msg.tmpId, !tmpId.isEmpty, tmpId != msg.id {
            list.removeAll(where: { $0.id == tmpId })
        }
        if let idx = list.firstIndex(where: { $0.id == msg.id }) {
            let timestampChanged = list[idx].timestamp != msg.timestamp
            list[idx] = msg
            if timestampChanged {
                list.sort(by: {
                    if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                    return $0.id < $1.id
                })
            }
        } else {
            list.append(msg)
            list.sort(by: {
                if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                return $0.id < $1.id
            })
        }
        messagesByConversation[msg.conversationId] = list
        reconcileConversationSummary(from: msg)
    }

    /// Keeps the sidebar conversation preview, date, sort order, and SMS/RCS badge in sync
    /// whenever newer visible messages arrive or are fetched for a thread (strictly newer timestamp
    /// so we never clobber a newer reaction preview such as "❤️ to ...").
    public func reconcileConversationSummary(from msg: Message) {
        guard !msg.isSystem else { return }
        let preview = msg.previewSummary
        guard !preview.isEmpty else { return }
        guard let idx = conversations.firstIndex(where: { $0.id == msg.conversationId }) else { return }
        var conv = conversations[idx]
        let shouldUpdate = msg.timestamp > conv.lastMessageTimestamp
            || (msg.timestamp == conv.lastMessageTimestamp && ((conv.lastMessageId?.isEmpty ?? true) || conv.previewText.isEmpty))
        guard shouldUpdate else { return }

        conv.lastMessageId = msg.id
        conv.lastMessageTimestamp = msg.timestamp
        conv.previewText = preview
        conv.isRcs = msg.isRcs
        conversations[idx] = conv
        if let sIdx = searchResults?.conversations.firstIndex(where: { $0.id == conv.id }) {
            searchResults?.conversations[sIdx] = conv
        }
        conversations.sort(by: conversationSort)
    }

    public func syncDockBadge() {
        updateDockBadge(unreadMessageCount)
    }

    private func updateDockBadge(_ count: Int) {
        NotificationService.shared.setBadgeCount(count)
    }

    private func conversationSort(_ a: Conversation, _ b: Conversation) -> Bool {
        if a.isPinned != b.isPinned { return a.isPinned }
        return a.lastMessageTimestamp > b.lastMessageTimestamp
    }
}
