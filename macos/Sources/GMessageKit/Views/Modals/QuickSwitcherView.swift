import SwiftUI

public struct QuickSwitcherView: View {
    @Bindable public var state: AppState
    public var onDismiss: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isFocused: Bool

    private func close() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    private var matches: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pool = state.conversations.filter { !$0.isSpam }
        if q.isEmpty { return Array(pool.prefix(15)) }
        return pool.filter { c in
            state.resolvedConversationName(c).lowercased().contains(q)
                || c.previewText.lowercased().contains(q)
                || c.participants.contains(where: { ($0.phoneNumber ?? "").lowercased().contains(q) })
        }.prefix(20).map { $0 }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                TextField("Jump to conversation…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($isFocused)
                    .onKeyPress(.downArrow) {
                        moveSelection(by: 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        moveSelection(by: -1)
                        return .handled
                    }
                    .onKeyPress(.tab) {
                        moveSelection(by: 1)
                        return .handled
                    }
                    .onKeyPress(characters: CharacterSet(charactersIn: "n")) { press in
                        guard press.modifiers.contains(.control) else { return .ignored }
                        moveSelection(by: 1)
                        return .handled
                    }
                    .onKeyPress(characters: CharacterSet(charactersIn: "p")) { press in
                        guard press.modifiers.contains(.control) else { return .ignored }
                        moveSelection(by: -1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                    .onSubmit {
                        confirmSelection()
                    }
                Button("Esc") { close() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(14)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if matches.isEmpty {
                            Text("No matching conversations")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 32)
                        } else {
                            ForEach(Array(matches.enumerated()), id: \.element.id) { index, conv in
                                let isSelected = index == selectedIndex
                                Button {
                                    state.selectConversation(conv.id)
                                    close()
                                } label: {
                                    HStack(spacing: 10) {
                                        AvatarView(
                                            name: state.resolvedConversationName(conv),
                                            phoneNumber: conv.primaryPhoneNumber,
                                            participantId: conv.primaryOtherParticipant?.id,
                                            hexColor: conv.avatarHexColor,
                                            isGroup: conv.isGroupChat,
                                            participants: conv.otherParticipants,
                                            size: 30,
                                            api: state.api
                                        )
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(state.resolvedConversationName(conv))
                                                .font(.system(size: 13.5, weight: conv.unread ? .semibold : .medium))
                                                .foregroundStyle(.primary)
                                            Text(conv.previewText)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if conv.unread {
                                            Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                                        }
                                        Text(ConversationRowView.formatRelativeDate(conv.lastMessageDate))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 6)
                                .id(conv.id)
                                .onHover { hovering in
                                    if hovering {
                                        selectedIndex = index
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .onChange(of: selectedIndex) { _, newIdx in
                    if matches.indices.contains(newIdx) {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(matches[newIdx].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 14) {
                Label("Navigate", systemImage: "arrow.up.arrow.down")
                Label("Open", systemImage: "return")
                Spacer()
                Text("⌘P")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .frame(width: 480, height: 390)
        .onAppear {
            selectedIndex = 0
            isFocused = true
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.return) {
            confirmSelection()
            return .handled
        }
        .onKeyPress(.escape) {
            close()
            return .handled
        }
    }

    private func moveSelection(by delta: Int) {
        guard !matches.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + matches.count) % matches.count
    }

    private func confirmSelection() {
        guard !matches.isEmpty else { return }
        let idx = min(max(selectedIndex, 0), matches.count - 1)
        state.selectConversation(matches[idx].id)
        close()
    }
}
