import AppKit
import Foundation
import Network
import Observation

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
    public var typingByConversation: [String: String] = [:] // convID -> participant name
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
    private let coreManager: CoreProcessManager
    private var sseTask: Task<Void, Never>?
    private var typingStopTasks: [String: Task<Void, Never>] = [:]
    private var outgoingTypingTask: Task<Void, Never>?
    private var draftSaveTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var highlightClearTask: Task<Void, Never>?
    private var jumpLoadTask: Task<Void, Never>?
    private let pathMonitor = NWPathMonitor()
    private var lastNetworkSatisfied = true

    public init() {
        self.coreManager = CoreProcessManager()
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

    public func resolvedSenderName(for message: Message) -> String {
        if message.isFromMe { return "You" }
        return ContactsService.shared.resolvedName(
            forPhone: message.senderNumber,
            fallback: message.senderName?.isEmpty == false ? message.senderName! : (message.senderNumber ?? "Unknown")
        )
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

    public func boot() async {
        isStartingCore = true
        startupError = nil
        ContactsService.shared.loadIfAuthorized()
        NotificationService.shared.configure()
        UpdateService.shared.onBeforeRelaunch = { [weak self] in
            self?.shutdown()
        }
        UpdateService.shared.startAutomaticChecks()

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
            self.isStartingCore = false

            await refreshAll()
            startSSE()
            PresenceMonitor.shared.start()

            if status.state == .unpaired || status.state == .authExpired {
                showPairingSheet = true
            }
        } catch {
            self.isStartingCore = false
            self.startupError = error.localizedDescription
        }
    }

    public func shutdown() {
        PresenceMonitor.shared.stop()
        sseTask?.cancel()
        pathMonitor.cancel()
        coreManager.stop()
    }

    private func setupNotificationCallbacks() {
        NotificationService.shared.onSelectConversation = { [weak self] convId in
            Task { @MainActor in
                self?.selectConversation(convId)
                self?.bringMainWindowToFront()
            }
        }
        NotificationService.shared.onQuickReply = { [weak self] convId, text in
            Task { @MainActor in
                await self?.sendText(text, in: convId)
                await self?.markConversationRead(convId)
            }
        }
        NotificationService.shared.onMarkRead = { [weak self] convId in
            Task { @MainActor in
                await self?.markConversationRead(convId)
            }
        }
        OTPAutoFillService.shared.onMarkRead = { [weak self] convId in
            Task { @MainActor in
                await self?.markConversationRead(convId)
            }
        }
    }

    private func setupSystemObservers() {
        // Reconnect instantly when Mac wakes from sleep so messages never get stale!
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard let self else { return }
                if PresenceMonitor.shared.lastDesiredState == .connected {
                    await self.reconnectAndSync()
                } else {
                    PresenceMonitor.shared.evaluateNow()
                }
            }
        }

        // Reconnect automatically when Wi-Fi / Ethernet comes back online
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                if satisfied && !self.lastNetworkSatisfied {
                    try? await Task.sleep(for: .seconds(1))
                    if PresenceMonitor.shared.lastDesiredState == .connected {
                        await self.reconnectAndSync()
                    } else {
                        PresenceMonitor.shared.evaluateNow()
                    }
                }
                self.lastNetworkSatisfied = satisfied
            }
        }
        pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    public func bringMainWindowToFront() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = NSApp.windows.first(where: { $0.canBecomeMain && !$0.title.contains("Settings") }) {
            win.makeKeyAndOrderFront(nil)
            if searchQuery.isEmpty {
                DispatchQueue.main.async {
                    if win.firstResponder is NSTextView {
                        win.makeFirstResponder(nil)
                    }
                }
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

    private func handleEvent(_ event: SSEEvent) {
        switch event.type {
        case "status":
            if let st = event.status {
                let prevState = status.state
                status = st
                updateDockBadge(unreadMessageCount)
                if st.state == .connected && prevState == .pairing {
                    showPairingSheet = false
                    Task { await refreshAll() }
                }
                if st.state == .authExpired {
                    showPairingSheet = true
                }
            }

        case "pairing":
            if let p = event.pairing {
                status = StatusResponse(
                    state: p.stage == "paired" ? .connecting : (p.stage == "failed" ? .unpaired : .pairing),
                    paired: p.stage == "paired" ? true : status.paired,
                    connected: status.connected,
                    syncing: status.syncing,
                    phoneBatteryLow: status.phoneBatteryLow,
                    phoneConnection: status.phoneConnection,
                    rcsEnabled: status.rcsEnabled,
                    statusMessage: p.error ?? status.statusMessage,
                    lastSyncAt: status.lastSyncAt,
                    unreadTotal: status.unreadTotal,
                    pendingOutbox: status.pendingOutbox,
                    activePairing: p,
                    simCards: status.simCards
                )
                if p.stage == "paired" {
                    showPairingSheet = false
                    showToast("Paired with Google Messages!")
                    Task { await refreshAll() }
                }
            }

        case "conversation":
            if let conv = event.conversation {
                upsertLocalConversation(conv)
            }

        case "conversation_deleted":
            if let id = event.conversationId {
                conversations.removeAll(where: { $0.id == id })
                messagesByConversation.removeValue(forKey: id)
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
            if let msg = event.message {
                let prevStatus = messagesByConversation[msg.conversationId]?.first(where: { $0.id == msg.id })?.status
                upsertLocalMessage(msg)
                if msg.isFromMe && msg.status == "failed" && prevStatus != "failed" {
                    showToast("Message failed to send: \(msg.statusText ?? "Not Delivered")")
                }
                if event.isNewIncoming == true {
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
            if let convId = event.conversationId, let msgId = event.messageId {
                messagesByConversation[convId]?.removeAll(where: { $0.id == msgId })
            }

        case "typing":
            if let t = event.typing {
                typingStopTasks[t.conversationId]?.cancel()
                if t.isTyping {
                    let label = t.participant?.isEmpty == false ? t.participant! : "Typing"
                    typingByConversation[t.conversationId] = label
                    typingStopTasks[t.conversationId] = Task {
                        try? await Task.sleep(for: .seconds(8))
                        if !Task.isCancelled {
                            typingByConversation.removeValue(forKey: t.conversationId)
                        }
                    }
                } else {
                    typingByConversation.removeValue(forKey: t.conversationId)
                }
            }

        case "sync_complete", "sse_reconnected":
            Task {
                await refreshConversationsAndContacts()
                if let sel = selectedConversationId {
                    await loadMessages(for: sel, refresh: false)
                }
            }

        default:
            break
        }
    }

    public func refreshAll() async {
        guard let api else { return }
        if let st = try? await api.status() {
            status = st
            updateDockBadge(st.unreadTotal)
        }
        await refreshConversationsAndContacts()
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
            }
        } else if let sel = selectedConversationId {
            await loadMessages(for: sel, refresh: false)
        }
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
        if let all = try? await api.listConversations(folder: "all", limit: 250) {
            conversations = all.sorted(by: conversationSort)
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
            Task {
                for id in topIds where self.messagesByConversation[id] == nil {
                    if let msgs = try? await api.listMessages(conversationId: id, limit: 80, refresh: false), !msgs.isEmpty {
                        self.messagesByConversation[id] = msgs
                    }
                }
            }
        }
        if let contacts = try? await api.listContacts() {
            googleContacts = contacts
        }
    }

    public func selectConversation(_ conversation: Conversation) {
        if !conversations.contains(where: { $0.id == conversation.id }) {
            upsertLocalConversation(conversation)
        }
        selectConversation(conversation.id)
    }

    public func selectConversation(_ id: String?) {
        let changed = selectedConversationId != id
        selectedConversationId = id
        if let id, !id.isEmpty {
            UserDefaults.standard.set(id, forKey: "gmessage.lastSelectedConversationId")
        } else {
            UserDefaults.standard.removeObject(forKey: "gmessage.lastSelectedConversationId")
        }
        replyingTo = nil
        if changed {
            showInThreadSearch = false
        }
        guard let id else { return }
        NotificationService.shared.clearNotifications(forConversation: id)
        Task {
            await loadMessages(for: id, refresh: false)
            if conversations.first(where: { $0.id == id })?.unread == true {
                await markConversationRead(id)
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
        let hadMessages = !(messagesByConversation[conversationId]?.isEmpty ?? true)
        if !hadMessages {
            loadingConversationIds.insert(conversationId)
        }
        defer { loadingConversationIds.remove(conversationId) }
        if let msgs = try? await api.listMessages(conversationId: conversationId, limit: 80, refresh: refresh) {
            messagesByConversation[conversationId] = msgs
        }
    }

    @discardableResult
    public func loadOlderMessages(for conversationId: String) async -> Int {
        guard let api, let oldest = messagesByConversation[conversationId]?.first else { return 0 }
        if let older = try? await api.listMessages(conversationId: conversationId, limit: 60, before: oldest.timestamp, beforeId: oldest.id), !older.isEmpty {
            let existing = messagesByConversation[conversationId] ?? []
            let existingIds = Set(existing.map(\.id))
            let unique = older.filter { !existingIds.contains($0.id) }
            if !unique.isEmpty {
                messagesByConversation[conversationId] = (unique + existing).sorted(by: { $0.timestamp < $1.timestamp })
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

    public func sendComposedMessage(in conversationId: String) async {
        let caption = (drafts[conversationId] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pendingAttachments[conversationId] ?? []
        guard !caption.isEmpty || !attachments.isEmpty else { return }

        let replyId = replyingTo?.id
        replyingTo = nil
        drafts[conversationId] = ""
        pendingAttachments[conversationId] = []
        stopOutgoingTyping(conversationId)

        if attachments.isEmpty {
            await sendText(caption, in: conversationId, overrideReplyId: replyId)
            return
        }

        if status.state == .paused {
            await resumeSync(clearManual: true)
        }

        guard let api else { return }
        for (idx, att) in attachments.enumerated() {
            let isLast = idx == attachments.count - 1
            let itemCaption = isLast ? caption : ""
            let itemReply = idx == 0 ? replyId : nil
            do {
                if let data = att.data {
                    let msg = try await api.sendMediaData(
                        conversationId: conversationId,
                        data: data,
                        fileName: att.fileName,
                        mimeType: att.mimeType,
                        caption: itemCaption,
                        replyToId: itemReply
                    )
                    upsertLocalMessage(msg)
                } else if let url = att.fileURL {
                    let msg = try await api.sendMedia(
                        conversationId: conversationId,
                        fileURL: url,
                        caption: itemCaption,
                        replyToId: itemReply
                    )
                    upsertLocalMessage(msg)
                }
            } catch {
                showToast("Attachment failed: \(error.localizedDescription)")
            }
        }
    }

    public func sendText(_ text: String, in conversationId: String? = nil, overrideReplyId: String? = nil) async {
        guard let api, let convId = conversationId ?? selectedConversationId else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if status.state == .paused {
            await resumeSync(clearManual: true)
        }

        let replyId = overrideReplyId ?? replyingTo?.id
        replyingTo = nil
        drafts[convId] = ""
        stopOutgoingTyping(convId)

        do {
            let msg = try await api.sendMessage(conversationId: convId, text: trimmed, replyToId: replyId)
            upsertLocalMessage(msg)
        } catch {
            showToast("Send failed: \(error.localizedDescription)")
        }
    }

    public func sendAttachment(fileURL: URL, caption: String = "") async {
        guard let api, let convId = selectedConversationId else { return }
        if status.state == .paused {
            await resumeSync(clearManual: true)
        }
        let replyId = replyingTo?.id
        replyingTo = nil
        do {
            let msg = try await api.sendMedia(conversationId: convId, fileURL: fileURL, caption: caption, replyToId: replyId)
            upsertLocalMessage(msg)
        } catch {
            showToast("Attachment failed: \(error.localizedDescription)")
        }
    }

    public func sendImageData(_ data: Data, fileName: String = "image.png", mimeType: String = "image/png", caption: String = "") async {
        guard let api, let convId = selectedConversationId else { return }
        if status.state == .paused {
            await resumeSync(clearManual: true)
        }
        let replyId = replyingTo?.id
        replyingTo = nil
        do {
            let msg = try await api.sendMediaData(conversationId: convId, data: data, fileName: fileName, mimeType: mimeType, caption: caption, replyToId: replyId)
            upsertLocalMessage(msg)
        } catch {
            showToast("Image upload failed: \(error.localizedDescription)")
        }
    }

    public func selfParticipantIDs(for conversationId: String) -> Set<String> {
        var ids: Set<String> = ["me"]
        if let conv = conversations.first(where: { $0.id == conversationId }) {
            if let outId = conv.defaultOutgoingId, !outId.isEmpty {
                ids.insert(outId)
            }
            for p in conv.participants where p.isMe && !p.id.isEmpty {
                ids.insert(p.id)
            }
        }
        return ids
    }

    public func react(to message: Message, emoji: String) async {
        guard let api else { return }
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
        try? await api.sendReaction(conversationId: message.conversationId, messageId: message.id, emoji: emoji, action: action)
    }

    public func deleteMessage(_ message: Message) async {
        guard let api else { return }
        try? await api.deleteMessage(conversationId: message.conversationId, messageId: message.id)
    }

    public func retryFailedMessage(_ message: Message) async {
        guard let api else { return }
        try? await api.deleteMessage(conversationId: message.conversationId, messageId: message.id)
        if let localPath = message.attachments?.first?.localPath,
           FileManager.default.fileExists(atPath: localPath) {
            let fileURL = URL(fileURLWithPath: localPath)
            do {
                let resent = try await api.sendMedia(
                    conversationId: message.conversationId,
                    fileURL: fileURL,
                    caption: message.text,
                    replyToId: message.replyTo?.messageId
                )
                upsertLocalMessage(resent)
            } catch {
                showToast("Retry failed: \(error.localizedDescription)")
            }
        } else if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await sendText(message.text, in: message.conversationId, overrideReplyId: message.replyTo?.messageId)
        }
    }

    public func markConversationRead(_ conversationId: String) async {
        guard let api else { return }
        NotificationService.shared.clearNotifications(forConversation: conversationId)
        if let idx = conversations.firstIndex(where: { $0.id == conversationId }) {
            conversations[idx].unread = false
            conversations[idx].unreadCount = 0
            updateDockBadge(unreadMessageCount)
        }
        try? await api.markRead(conversationId: conversationId)
    }

    public func performConversationAction(_ action: String, conversationId: String, name: String? = nil) async {
        guard let api else { return }

        // Apply optimistic local state update immediately so sidebar & details pane respond instantaneously
        applyLocalConversationAction(action, conversationId: conversationId, name: name)

        do {
            try await api.conversationAction(conversationId: conversationId, action: action, name: name)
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
            showToast("Action failed: \(error.localizedDescription)")
            await refreshConversationsAndContacts()
        }
    }

    public func leaveGroup(conversationId: String) async {
        guard let api else { return }
        if status.state == .paused {
            await resumeSync(clearManual: true)
        }
        do {
            try await api.leaveGroup(conversationId: conversationId)
            showToast("Left RCS group")
            await refreshConversationsAndContacts()
        } catch {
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

    public func createConversation(numbers: [String], groupName: String? = nil) async {
        guard let api, !numbers.isEmpty else { return }
        do {
            let conv = try await api.createConversation(numbers: numbers, groupName: groupName, createRcsGroup: numbers.count > 1)
            upsertLocalConversation(conv)
            selectConversation(conv.id)
            showNewConversationSheet = false
        } catch {
            showToast("Could not create conversation: \(error.localizedDescription)")
        }
    }

    public func updateDraft(_ text: String, for conversationId: String) {
        drafts[conversationId] = text
        draftSaveTask?.cancel()
        draftSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled {
                try? await api?.saveDraft(conversationId: conversationId, text: text)
            }
        }
        if sendTypingIndicators && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sendOutgoingTyping(conversationId)
        }
    }

    private func sendOutgoingTyping(_ conversationId: String) {
        outgoingTypingTask?.cancel()
        Task { try? await api?.setTyping(conversationId: conversationId, typing: true) }
        outgoingTypingTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled {
                try? await api?.setTyping(conversationId: conversationId, typing: false)
            }
        }
    }

    private func stopOutgoingTyping(_ conversationId: String) {
        outgoingTypingTask?.cancel()
        Task { try? await api?.setTyping(conversationId: conversationId, typing: false) }
    }

    // MARK: - Search

    public func runSearch(_ query: String) async {
        searchTask?.cancel()
        guard let api else { return }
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
        return try await api.startGaiaPairing(rawCookies: rawCookies, cookies: cookies)
    }

    public func startQRPairing() async throws -> PairingStatus {
        guard let api else { throw APIError(statusCode: 0, message: "Sync core not ready") }
        return try await api.startQRPairing()
    }

    public func cancelPairing() async {
        try? await api?.cancelPairing()
    }

    public func unpair() async {
        guard let api else { return }
        PresenceMonitor.shared.isManuallyPaused = false
        if let st = try? await api.unpair() {
            status = st
            conversations = []
            messagesByConversation = [:]
            selectedConversationId = nil
            UserDefaults.standard.removeObject(forKey: "gmessage.lastSelectedConversationId")
            updateDockBadge(0)
            SpotlightService.shared.clearAll()
            showPairingSheet = true
        }
    }

    public func pauseSync(reason: String = "manual", manual: Bool = false) async {
        guard let api else { return }
        guard status.paired && status.state != .unpaired && status.state != .pairing && status.state != .authExpired else { return }
        if manual && !PresenceMonitor.shared.isManuallyPaused {
            PresenceMonitor.shared.isManuallyPaused = true
        }
        if let st = try? await api.pauseSession(reason: reason) {
            status = st
        }
    }

    public func resumeSync(clearManual: Bool = false) async {
        guard let api else { return }
        if clearManual && PresenceMonitor.shared.isManuallyPaused {
            PresenceMonitor.shared.isManuallyPaused = false
        }
        guard status.paired || status.state == .paused else { return }
        if let st = try? await api.resumeSession() {
            status = st
        }
        await refreshConversationsAndContacts()
    }

    public func toggleManualPause() async {
        if status.state == .paused || PresenceMonitor.shared.isManuallyPaused {
            await resumeSync(clearManual: true)
            showToast("Sync resumed")
        } else {
            await pauseSync(reason: "manual", manual: true)
            showToast("Sync paused — phone alerts active")
        }
    }

    public func reconnectAndSync() async {
        guard let api else { return }
        if PresenceMonitor.shared.isManuallyPaused {
            PresenceMonitor.shared.isManuallyPaused = false
        }
        if let st = try? await api.reconnect() {
            status = st
        }
        await refreshConversationsAndContacts()
    }

    public func takeoverSession() async {
        guard let api else { return }
        if let st = try? await api.takeoverSession() {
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
            let hasLocalFile = attachment.localPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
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
        // Supports sms:+14155550142 or gmessage://conversation/<id>
        let scheme = url.scheme?.lowercased()
        if scheme == "sms" || scheme == "smsto" {
            let target = url.absoluteString
                .replacingOccurrences(of: "smsto:", with: "")
                .replacingOccurrences(of: "sms:", with: "")
                .replacingOccurrences(of: "//", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty {
                Task { await createConversation(numbers: [target]) }
            }
        } else if scheme == "gmessage", url.host == "conversation" {
            let convId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !convId.isEmpty {
                selectConversation(convId)
            }
        }
    }

    // MARK: - Local Mutations

    private func upsertLocalConversation(_ conv: Conversation) {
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
        var list = messagesByConversation[msg.conversationId] ?? []
        if let tmpId = msg.tmpId, !tmpId.isEmpty, tmpId != msg.id {
            list.removeAll(where: { $0.id == tmpId })
        }
        if let idx = list.firstIndex(where: { $0.id == msg.id }) {
            list[idx] = msg
        } else {
            list.append(msg)
            list.sort(by: { $0.timestamp < $1.timestamp })
        }
        messagesByConversation[msg.conversationId] = list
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
