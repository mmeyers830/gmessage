import SwiftUI
import UniformTypeIdentifiers

public struct ChatDetailView: View {
    @Bindable public var state: AppState
    public let conversation: Conversation

    @State private var isDropTargeted = false

    public var body: some View {
        VStack(spacing: 0) {
            ConversationTimelineView(state: state, conversation: conversation)
                // Re-create the scroll view per conversation so .defaultScrollAnchor(.bottom)
                // always starts cleanly at the very bottom with zero top-to-bottom sweep.
                .id(conversation.id)
                .background(Color(nsColor: .textBackgroundColor))

            ComposerView(state: state, conversation: conversation)
        }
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

/// Isolated per-conversation timeline anchored natively to the bottom.
/// Starts at the latest message instantaneously on frame 1 (no top-to-bottom scroll animation),
/// and only animates smoothly when a brand-new message is sent or received in the open chat.
private struct ConversationTimelineView: View {
    @Bindable var state: AppState
    let conversation: Conversation

    @State private var lastSeenMessageId: String?
    @State private var hasSettledInitialScroll = false
    @State private var isLoadingOlder = false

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
                    if msgs.count >= 40 {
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
                            state: state
                        )
                        .id(msg.id)
                        .padding(.top, sameSenderAsPrev ? 1 : 7)
                    }

                    if let typing = state.typingByConversation[conversation.id] {
                        TypingIndicatorBubble(label: typing)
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
            .onChange(of: msgs.last?.id) { oldId, newId in
                guard let newId, newId != oldId else { return }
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
            .onChange(of: state.typingByConversation[conversation.id]) { _, newVal in
                if newVal != nil && hasSettledInitialScroll {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
            }
        }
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
    let label: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: Int = 0

    var body: some View {
        HStack {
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
            .help("\(label) is typing…")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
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
