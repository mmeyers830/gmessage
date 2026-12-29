import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct ChatDetailView: View {
    @Bindable public var state: AppState
    public let conversation: Conversation

    @State private var isDropTargeted = false
    @State private var emojiAutocomplete = EmojiAutocompleteState()

    public var body: some View {
        VStack(spacing: 0) {
            if state.showInThreadSearch {
                InThreadSearchBar(state: state, conversationId: conversation.id)
                Divider()
            }

            ZStack(alignment: .bottomLeading) {
                ConversationTimelineView(state: state, conversation: conversation)
                    // Re-create the scroll view per conversation so .defaultScrollAnchor(.bottom)
                    // always starts cleanly at the very bottom with zero top-to-bottom sweep.
                    .id(conversation.id)
                    .background(Color(nsColor: .textBackgroundColor))

                if let active = emojiAutocomplete.activeShortcode, !emojiAutocomplete.suggestions.isEmpty {
                    EmojiAutocompletePopup(
                        query: active.query,
                        suggestions: emojiAutocomplete.suggestions,
                        selectedIndex: emojiAutocomplete.selectedIndex,
                        onHover: { idx in
                            emojiAutocomplete.selectedIndex = idx
                        },
                        onSelect: { entry in
                            emojiAutocomplete.onAccept?(entry)
                        }
                    )
                    .padding(.leading, 14)
                    .padding(.bottom, 6)
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }
            }
            .animation(.easeOut(duration: 0.12), value: emojiAutocomplete.suggestions.map(\.id))

            ComposerView(state: state, conversation: conversation, emojiAutocomplete: emojiAutocomplete)
                .id(conversation.id)
        }
        .background(
            ChatDetailInteractionObserver {
                state.handleExplicitChatInteraction(for: conversation.id)
            }
        )
        .overlay {
            if isDropTargeted {
                ZStack {
                    Color.accentColor.opacity(0.14)
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(Color.accentColor)
                        Text("Drop to add attachment")
                            .font(.title3.weight(.semibold))
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .ignoresSafeArea()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        state.addPendingFile(url, to: conversation.id)
                    }
                }
            }
            return true
        }
    }
}

/// Passive mouse-up observer scoped to `ChatDetailView` so clicking anywhere inside the
/// message timeline or composer marks the active conversation read without intercepting
/// text selection, drags, links, or context menus.
private struct ChatDetailInteractionObserver: NSViewRepresentable {
    let onInteract: () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onInteract = onInteract
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onInteract = onInteract
    }

    final class ObserverView: NSView {
        var onInteract: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installIfNeeded()
            } else {
                removeMonitor()
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        private func installIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                guard let self,
                      let win = event.window,
                      win === self.window,
                      win.attachedSheet == nil,
                      let container = self.superview,
                      let hit = win.contentView?.hitTest(event.locationInWindow),
                      hit.isDescendant(of: container) else {
                    return event
                }
                self.onInteract?()
                return event
            }
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// Isolated per-conversation timeline anchored natively to the bottom.
/// Starts at the latest message instantaneously on frame 1 (no top-to-bottom scroll animation),
/// and only animates smoothly when a brand-new message is sent or received in the open chat.
private struct ConversationTimelineView: View {
    @Bindable var state: AppState
    let conversation: Conversation

    @State private var lastSeenMessageId: String?
    @State private var hasSettledInitialScroll = false
    @State private var isLoadingOlder = false
    @State private var hoveredReactionMessageId: String?

    private var messages: [Message] {
        (state.messagesByConversation[conversation.id] ?? []).filter { msg in
            // Hide completely empty placeholder/tombstone records that have no visible content
            msg.isSystem
                || !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !(msg.subject?.isEmpty ?? true)
                || (msg.attachments?.contains(where: \.isRenderable) ?? false)
                || msg.linkPreview != nil
        }
    }

    private var isInitialLoading: Bool {
        messages.isEmpty && state.loadingConversationIds.contains(conversation.id)
    }

    var body: some View {
        Group {
            if isInitialLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Loading messages…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                timelineScrollView
            }
        }
    }

    private var timelineScrollView: some View {
        let msgs = messages
        let lastOutgoingId = msgs.last(where: { $0.isFromMe })?.id

        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                // Using VStack (rather than LazyVStack) ensures exact synchronous height measurement
                // for the conversation window so .defaultScrollAnchor(.bottom) lands pixel-perfect
                // at the bottom with zero height-estimation wobble or top-to-bottom sweep.
                VStack(spacing: 2) {
                    if msgs.count >= 25 {
                        Button {
                            guard !isLoadingOlder else { return }
                            isLoadingOlder = true
                            Task {
                                await state.loadOlderMessages(for: conversation.id)
                                isLoadingOlder = false
                            }
                        } label: {
                            if isLoadingOlder {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Load earlier messages")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.vertical, 10)
                    }

                    ForEach(Array(msgs.enumerated()), id: \.element.id) { index, msg in
                        let prev = index > 0 ? msgs[index - 1] : nil
                        let next = index + 1 < msgs.count ? msgs[index + 1] : nil

                        if shouldShowTimestampDivider(prev: prev, current: msg) {
                            Text(formatTimelineTimestamp(msg.date))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.top, 14)
                                .padding(.bottom, 6)
                        }

                        let sameSenderAsPrev = prev != nil
                            && prev?.isFromMe == msg.isFromMe
                            && prev?.senderId == msg.senderId
                            && prev?.isSystem == false
                            && !shouldShowTimestampDivider(prev: prev, current: msg)
                        let sameSenderAsNext = next != nil
                            && next?.isFromMe == msg.isFromMe
                            && next?.senderId == msg.senderId
                            && next?.isSystem == false
                            && !shouldShowTimestampDivider(prev: msg, current: next!)

                        MessageBubbleView(
                            message: msg,
                            conversation: conversation,
                            showSenderName: !sameSenderAsPrev,
                            showAvatar: !sameSenderAsNext,
                            connectTop: sameSenderAsPrev,
                            connectBottom: sameSenderAsNext,
                            isLastFromMe: msg.id == lastOutgoingId,
                            state: state,
                            onReactionHoverChange: { hovering in
                                if hovering {
                                    hoveredReactionMessageId = msg.id
                                } else if hoveredReactionMessageId == msg.id {
                                    hoveredReactionMessageId = nil
                                }
                            }
                        )
                        .id(msg.id)
                        .zIndex(hoveredReactionMessageId == msg.id ? 20 : 0)
                        .padding(.top, sameSenderAsPrev ? 1 : 7)
                    }

                    let activeTypers = state.typingParticipantsByConversation[conversation.id] ?? []
                    if !activeTypers.isEmpty {
                        TypingIndicatorBubble(
                            typers: activeTypers,
                            isGroupChat: conversation.isGroupChat,
                            api: state.api
                        )
                        .id("typing-indicator")
                    }

                    Color.clear
                        .frame(height: 10)
                        .id("bottom-anchor")
                }
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .onAppear {
                lastSeenMessageId = msgs.last?.id
                if handlePendingJumpIfReady(proxy: proxy, msgs: msgs, animated: false) {
                    hasSettledInitialScroll = true
                    return
                }
                // Snap immediately without animation on initial mount just in case
                if !msgs.isEmpty {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                    hasSettledInitialScroll = true
                }
            }
            .onChange(of: state.pendingJumpTarget) { _, _ in
                _ = handlePendingJumpIfReady(proxy: proxy, msgs: msgs, animated: hasSettledInitialScroll)
            }
            .onChange(of: msgs.count) { _, _ in
                if handlePendingJumpIfReady(proxy: proxy, msgs: msgs, animated: hasSettledInitialScroll) {
                    hasSettledInitialScroll = true
                }
            }
            .onChange(of: msgs.last?.id) { oldId, newId in
                guard let newId, newId != oldId else { return }
                // Don't snap to bottom if a jump-to-message is actively targeting this conversation
                if state.pendingJumpTarget?.conversationId == conversation.id {
                    if handlePendingJumpIfReady(proxy: proxy, msgs: msgs, animated: false) {
                        lastSeenMessageId = newId
                        hasSettledInitialScroll = true
                    }
                    return
                }
                if !hasSettledInitialScroll || lastSeenMessageId == nil {
                    // First batch of messages arrived for this conversation: snap immediately with NO animation
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                    lastSeenMessageId = newId
                    hasSettledInitialScroll = true
                } else {
                    // Genuine new message sent or received in the currently open thread: smooth glide
                    lastSeenMessageId = newId
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
            }
            .onChange(of: state.typingParticipantsByConversation[conversation.id]) { _, newVal in
                if let newVal, !newVal.isEmpty, hasSettledInitialScroll, state.pendingJumpTarget == nil {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
            }
        }
    }

    @discardableResult
    private func handlePendingJumpIfReady(proxy: ScrollViewProxy, msgs: [Message], animated: Bool) -> Bool {
        guard let target = state.pendingJumpTarget,
              target.conversationId == conversation.id,
              msgs.contains(where: { $0.id == target.messageId }) else {
            return false
        }
        state.pendingJumpTarget = nil
        if animated {
            withAnimation(.easeInOut(duration: 0.28)) {
                proxy.scrollTo(target.messageId, anchor: .center)
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                proxy.scrollTo(target.messageId, anchor: .center)
            }
        }
        state.flashHighlight(messageId: target.messageId)
        return true
    }

    private func shouldShowTimestampDivider(prev: Message?, current: Message) -> Bool {
        guard let prev else { return true }
        return current.date.timeIntervalSince(prev.date) > 45 * 60
            || !Calendar.current.isDate(prev.date, inSameDayAs: current.date)
    }

    private func formatTimelineTimestamp(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "Today " + date.formatted(date: .omitted, time: .shortened)
        } else if cal.isDateInYesterday(date) {
            return "Yesterday " + date.formatted(date: .omitted, time: .shortened)
        } else {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
    }
}

private struct TypingIndicatorBubble: View {
    let typers: [TypingParticipant]
    let isGroupChat: Bool
    let api: APIClient?
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: Int = 0

    private var tooltipText: String {
        let formatted = AppState.formatTypingStatus(for: typers)
        return formatted.isEmpty ? "Typing…" : formatted
    }

    private var groupHeaderNames: String {
        let named = typers.map(\.displayName).filter { !$0.isEmpty }
        if typers.count == 1 {
            return named.first ?? "Someone"
        }
        if typers.count == 2 {
            if named.count == 2 {
                return "\(named[0]) and \(named[1])"
            }
            return "2 people"
        }
        if named.count >= 2 {
            let others = typers.count - 2
            return "\(named[0]), \(named[1]), and \(others) \(others == 1 ? "other" : "others")"
        }
        return "\(typers.count) people"
    }

    private var groupHeaderVerb: String {
        typers.count == 1 ? " is typing" : " are typing"
    }

    private var singleTyperColor: Color {
        guard typers.count == 1, let first = typers.first, !first.displayName.isEmpty else {
            return .secondary
        }
        return AvatarView.resolvedColor(hex: first.avatarHexColor, seed: first.phoneNumber ?? first.displayName)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if isGroupChat {
                if typers.count == 1, let first = typers.first {
                    AvatarView(
                        name: first.displayName.isEmpty ? "?" : first.displayName,
                        phoneNumber: first.phoneNumber,
                        participantId: first.participantId,
                        hexColor: first.avatarHexColor,
                        size: 28,
                        api: api
                    )
                } else {
                    let clusterParticipants = typers.prefix(3).map { t in
                        Participant(
                            id: t.participantId ?? t.id,
                            firstName: t.displayName.isEmpty ? nil : t.displayName,
                            fullName: t.displayName.isEmpty ? nil : t.displayName,
                            phoneNumber: t.phoneNumber,
                            formattedNumber: t.phoneNumber,
                            avatarHexColor: t.avatarHexColor,
                            contactId: nil,
                            isMe: false
                        )
                    }
                    AvatarView(
                        name: groupHeaderNames,
                        isGroup: true,
                        participants: clusterParticipants,
                        size: 28,
                        api: api
                    )
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                if isGroupChat {
                    HStack(spacing: 0) {
                        Text(groupHeaderNames)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(typers.count == 1 ? singleTyperColor : .primary)
                        Text(groupHeaderVerb)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .padding(.leading, 10)
                }

                HStack(spacing: 4.5) {
                    ForEach(0..<3, id: \.self) { idx in
                        Circle()
                            .fill(Color.secondary)
                            .frame(width: 6.5, height: 6.5)
                            .opacity(phase == idx ? 0.95 : 0.35)
                            .scaleEffect(phase == idx ? 1.15 : 0.9)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(colorScheme == .dark ? Color(white: 0.22) : Color(red: 0.91, green: 0.91, blue: 0.93), in: Capsule())
                .help(tooltipText)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 7)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(360))
                withAnimation(.easeInOut(duration: 0.25)) {
                    phase = (phase + 1) % 3
                }
            }
        }
    }
}

private struct InThreadSearchBar: View {
    @Bindable var state: AppState
    let conversationId: String

    @State private var query: String = ""
    @State private var currentMatchIndex: Int = 0
    @FocusState private var isFocused: Bool

    /// Matching messages ordered newest-first so Match 1 is the most recent hit.
    private var matchingMessageIDs: [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        let msgs = state.messagesByConversation[conversationId] ?? []
        return msgs.reversed().compactMap { msg in
            if msg.text.lowercased().contains(q) || (msg.subject?.lowercased().contains(q) == true) {
                return msg.id
            }
            return nil
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Find in conversation…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($isFocused)
                    .onSubmit {
                        stepMatch(by: 1)
                    }
                    .onKeyPress(.upArrow) {
                        stepMatch(by: 1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        stepMatch(by: -1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        state.showInThreadSearch = false
                        return .handled
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        currentMatchIndex = 0
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))

            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let total = matchingMessageIDs.count
                Text(total == 0 ? "0 matches" : "\(min(currentMatchIndex + 1, total)) of \(total)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 56, alignment: .trailing)

                HStack(spacing: 2) {
                    Button {
                        stepMatch(by: 1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(total == 0)
                    .help("Older match")

                    Button {
                        stepMatch(by: -1)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(total == 0)
                    .help("Newer match")
                }
            }

            Button("Done") {
                state.showInThreadSearch = false
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .onAppear {
            isFocused = true
        }
        .onChange(of: query) { _, _ in
            currentMatchIndex = 0
            if let first = matchingMessageIDs.first {
                state.jumpToMessage(id: first, in: conversationId)
            }
        }
    }

    private func stepMatch(by delta: Int) {
        let ids = matchingMessageIDs
        guard !ids.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + delta + ids.count) % ids.count
        state.jumpToMessage(id: ids[currentMatchIndex], in: conversationId)
    }
}
