import AppKit
import SwiftUI

public struct ConversationListView: View {
    @Bindable public var state: AppState
    @Environment(\.controlActiveState) private var controlActiveState
    @FocusState private var isSearchFocused: Bool
    @State private var conversationToDelete: Conversation?
    @State private var mouseUpMonitor: Any?

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Persistent inline search bar — never loses focus when results update
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Search messages", text: $state.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($isSearchFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.escape) {
                        state.searchQuery = ""
                        state.searchResults = nil
                        isSearchFocused = false
                        return .handled
                    }
                if state.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                } else if !state.searchQuery.isEmpty {
                    Button {
                        state.searchQuery = ""
                        state.searchResults = nil
                        isSearchFocused = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.85), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSearchFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: 1)
            )
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            // Filter bar
            Picker("Filter", selection: $state.sidebarFilter) {
                ForEach(SidebarFilter.allCases) { filter in
                    if filter == .unread && state.unreadMessageCount > 0 {
                        Text("Unread (\(state.unreadMessageCount))").tag(filter)
                    } else {
                        Text(filter.rawValue).tag(filter)
                    }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            // Single stable List so typing in search never tears down the sidebar or steals focus
            sidebarList

            Divider()
            connectionStatusFooter
        }
        .onChange(of: state.searchQuery) { _, newValue in
            Task { await state.runSearch(newValue) }
        }
        .onAppear {
            // Prevent AppKit from auto-focusing the sidebar search box when the window opens
            isSearchFocused = false
            DispatchQueue.main.async {
                isSearchFocused = false
                if let tv = NSApp.keyWindow?.firstResponder as? NSTextView, tv.isFieldEditor {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
            }
            installSidebarClickFocusMonitor()
        }
        .onDisappear {
            if let monitor = mouseUpMonitor {
                NSEvent.removeMonitor(monitor)
                mouseUpMonitor = nil
            }
        }
        .alert(
            "Delete this conversation?",
            isPresented: Binding(
                get: { conversationToDelete != nil },
                set: { if !$0 { conversationToDelete = nil } }
            ),
            presenting: conversationToDelete
        ) { conv in
            Button("Delete", role: .destructive) {
                conversationToDelete = nil
                Task { await state.performConversationAction("delete", conversationId: conv.id) }
            }
            Button("Cancel", role: .cancel) {
                conversationToDelete = nil
            }
        } message: { _ in
            Text("This deletes the thread from GMessage and your paired Android phone.")
        }
    }

    private var isSearchActive: Bool {
        !state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sidebarList: some View {
        List(selection: Binding(
            get: { isSearchActive ? nil : state.selectedConversationId },
            set: { newId in
                guard !isSearchActive, let newId else { return }
                isSearchFocused = false
                state.selectConversation(newId)
            }
        )) {
            if isSearchActive, let results = state.searchResults {
                if !results.conversations.isEmpty {
                    Section("Conversations") {
                        ForEach(results.conversations) { conv in
                            let liveConv = state.conversations.first(where: { $0.id == conv.id }) ?? conv
                            Button {
                                isSearchFocused = false
                                state.selectConversation(liveConv)
                            } label: {
                                ConversationRowView(
                                    conversation: liveConv,
                                    isSelected: state.selectedConversationId == liveConv.id,
                                    displayName: state.resolvedConversationName(liveConv),
                                    draft: state.drafts[liveConv.id],
                                    typingLabel: nil,
                                    api: state.api
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets(top: 1, leading: 2, bottom: 1, trailing: 6))
                            .listRowBackground(selectedRowBackground(isSelected: state.selectedConversationId == liveConv.id))
                        }
                    }
                }
                if !results.messages.isEmpty {
                    Section("Matching Messages") {
                        ForEach(results.messages) { msg in
                            let convName = state.conversations
                                .first(where: { $0.id == msg.conversationId })
                                .map { state.resolvedConversationName($0) }
                            let senderLabel = state.resolvedSenderName(for: msg)
                            let headerTitle: String = {
                                if let convName, !convName.isEmpty, convName != senderLabel {
                                    return "\(senderLabel) · \(convName)"
                                }
                                return senderLabel
                            }()
                            Button {
                                state.jumpToMessage(id: msg.id, in: msg.conversationId)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(headerTitle)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(ConversationRowView.formatRelativeDate(msg.date))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(msg.text)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if results.conversations.isEmpty && results.messages.isEmpty && !state.isSearching {
                    Text("No results for \"\(state.searchQuery)\"")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                }
            } else if !state.pinnedConversations.isEmpty {
                Section("Pinned") {
                    ForEach(state.pinnedConversations) { conv in
                        row(for: conv)
                    }
                }
                if !state.regularConversations.isEmpty {
                    Section("Messages") {
                        ForEach(state.regularConversations) { conv in
                            row(for: conv)
                        }
                    }
                }
            } else {
                ForEach(state.regularConversations) { conv in
                    row(for: conv)
                }
            }
        }
        .listStyle(.sidebar)
        .background(SidebarSelectionStyleBridge(selectionToken: state.selectedConversationId))
        .overlay {
            if !isSearchActive && state.filteredConversations.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: state.sidebarFilter == .unread ? "checkmark.circle" : "bubble.left.and.bubble.right")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text(emptyTitle)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    if state.status.state == .unpaired {
                        Button("Pair Google Messages") {
                            state.showPairingSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
            }
        }
    }

    private func row(for conv: Conversation) -> some View {
        ConversationRowView(
            conversation: conv,
            isSelected: state.selectedConversationId == conv.id,
            displayName: state.resolvedConversationName(conv),
            draft: state.drafts[conv.id],
            typingLabel: state.typingByConversation[conv.id],
            api: state.api,
            onAction: { action in
                if action == "delete" {
                    conversationToDelete = conv
                    return
                }
                Task {
                    if action == "mark_read" {
                        await state.markConversationRead(conv.id)
                    } else {
                        await state.performConversationAction(action, conversationId: conv.id)
                    }
                }
            }
        )
        .tag(conv.id)
        .listRowInsets(EdgeInsets(top: 1, leading: 2, bottom: 1, trailing: 6))
        .listRowBackground(selectedRowBackground(isSelected: state.selectedConversationId == conv.id))
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task {
                    if conv.unread {
                        await state.markConversationRead(conv.id)
                    } else {
                        await state.performConversationAction("mark_unread", conversationId: conv.id)
                    }
                }
            } label: {
                Label(conv.unread ? "Read" : "Unread", systemImage: conv.unread ? "envelope.open" : "envelope.badge")
            }
            .tint(.blue)

            Button {
                Task {
                    await state.performConversationAction(conv.isPinned ? "unpin" : "pin", conversationId: conv.id)
                }
            } label: {
                Label(conv.isPinned ? "Unpin" : "Pin", systemImage: conv.isPinned ? "pin.slash" : "pin")
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                Task {
                    await state.performConversationAction(conv.isArchived ? "unarchive" : "archive", conversationId: conv.id)
                }
            } label: {
                Label(conv.isArchived ? "Unarchive" : "Archive", systemImage: conv.isArchived ? "tray.and.arrow.up" : "archivebox")
            }
            .tint(.purple)

            Button {
                Task {
                    await state.performConversationAction(conv.isMuted ? "unmute" : "mute", conversationId: conv.id)
                }
            } label: {
                Label(conv.isMuted ? "Unmute" : "Mute", systemImage: conv.isMuted ? "bell" : "bell.slash")
            }
            .tint(.indigo)
        }
        .contextMenu {
            Button(conv.isPinned ? "Unpin Conversation" : "Pin Conversation") {
                Task { await state.performConversationAction(conv.isPinned ? "unpin" : "pin", conversationId: conv.id) }
            }
            Button(conv.unread ? "Mark as Read" : "Mark as Unread") {
                Task {
                    if conv.unread {
                        await state.markConversationRead(conv.id)
                    } else {
                        await state.performConversationAction("mark_unread", conversationId: conv.id)
                    }
                }
            }
            Button(conv.isMuted ? "Unmute Notifications" : "Mute Notifications") {
                Task { await state.performConversationAction(conv.isMuted ? "unmute" : "mute", conversationId: conv.id) }
            }
            Button(conv.isArchived ? "Move to Inbox" : "Archive Conversation") {
                Task { await state.performConversationAction(conv.isArchived ? "unarchive" : "archive", conversationId: conv.id) }
            }
            Divider()
            if let phone = conv.primaryPhoneNumber {
                Button("Copy Phone Number") {
                    state.copyToClipboard(phone, label: "Copied \(phone)")
                }
            }
            Divider()
            Button("Delete Conversation", role: .destructive) {
                conversationToDelete = conv
            }
        }
    }

    private var connectionStatusFooter: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(state.status.state.displayTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                    if state.status.syncing {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    if state.status.phoneBatteryLow {
                        Image(systemName: "battery.25")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .help("Paired phone battery is low")
                    }
                }
                if state.status.pendingOutbox > 0 {
                    Text("\(state.status.pendingOutbox) queued to send")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                } else if let msg = state.status.statusMessage, !state.status.state.isHealthy {
                    Text(msg)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            if state.status.state == .browserTakeover {
                Button("Use Here") {
                    Task { await state.takeoverSession() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            } else if state.status.state == .paused {
                Button("Resume") {
                    Task { await state.resumeSync(clearManual: true) }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            } else if state.status.state == .unpaired || state.status.state == .authExpired {
                Button("Pair") {
                    state.showPairingSheet = true
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            } else if state.status.state.isHealthy {
                Button {
                    Task { await state.toggleManualPause() }
                } label: {
                    Image(systemName: "pause.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Pause Sync (Phone Alerts Only)")
            } else if state.status.state == .phoneOffline {
                Button("Retry") {
                    Task { await state.reconnectAndSync() }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            } else if !state.status.state.isHealthy {
                Button {
                    Task { await state.reconnectAndSync() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reconnect")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var statusDotColor: Color {
        switch state.status.state {
        case .connected: return .green
        case .paused: return .blue
        case .syncing, .connecting, .reconnecting, .pairing: return .orange
        case .browserTakeover: return .yellow
        case .phoneOffline, .unpaired, .authExpired: return .red
        }
    }

    private func installSidebarClickFocusMonitor() {
        guard mouseUpMonitor == nil else { return }
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in
            // Purely passive observation: always return the event untouched so NSTableView selection works natively.
            guard let win = event.window,
                  win.attachedSheet == nil,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  !isSearchActive,
                  state.selectedConversationId != nil,
                  let hitView = win.contentView?.hitTest(event.locationInWindow) else {
                return event
            }
            // Ignore clicks on buttons, menus, or text inputs inside a row (e.g., the hover "…" menu)
            var cursor: NSView? = hitView
            var insideTableRow = false
            while let view = cursor {
                if view is NSButton || view is NSPopUpButton {
                    return event
                }
                if let tf = view as? NSTextField, tf.isEditable || tf.isSelectable {
                    return event
                }
                if let tv = view as? NSTextView, tv.isEditable {
                    return event
                }
                if let rowView = view as? NSTableRowView {
                    insideTableRow = !rowView.isGroupRowStyle
                    break
                }
                cursor = view.superview
            }
            if insideTableRow {
                isSearchFocused = false
                state.requestComposerFocus()
                if let selId = state.selectedConversationId {
                    state.handleExplicitChatInteraction(for: selId)
                }
            }
            return event
        }
    }

    @ViewBuilder
    private func selectedRowBackground(isSelected: Bool) -> some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(controlActiveState == .key ? Color.accentColor : Color.primary.opacity(0.11))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
        } else {
            Color.clear
        }
    }

    private var emptyTitle: String {
        switch state.sidebarFilter {
        case .inbox: return "No Conversations"
        case .unread: return "All Caught Up"
        case .archived: return "No Archived Chats"
        }
    }
}

/// Disables NSTableView's default first-responder-dependent blue/grey highlight so SwiftUI's
/// `.listRowBackground` renders a steady Apple Messages-style selection pill tied to window active state
/// (eliminating the blue → grey flash when focus moves from the sidebar into the message composer).
private struct SidebarSelectionStyleBridge: NSViewRepresentable {
    let selectionToken: String?

    func makeNSView(context: Context) -> BridgeView {
        BridgeView()
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.applyStyle()
    }

    final class BridgeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyStyle()
            DispatchQueue.main.async { [weak self] in
                self?.applyStyle()
            }
        }

        func applyStyle() {
            guard let root = enclosingSidebarRoot() else { return }
            if let table = findTableView(in: root), table.selectionHighlightStyle != .none {
                table.selectionHighlightStyle = .none
            }
        }

        private func enclosingSidebarRoot() -> NSView? {
            var cur: NSView? = superview
            for _ in 0..<4 {
                guard let next = cur?.superview else { break }
                cur = next
                if findTableView(in: cur!) != nil {
                    return cur
                }
            }
            return cur
        }

        private func findTableView(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for sub in view.subviews {
                if let found = findTableView(in: sub) {
                    return found
                }
            }
            return nil
        }
    }
}
