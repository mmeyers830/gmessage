import SwiftUI

public struct QuickSwitcherView: View {
    @Bindable public var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var query: String = ""
    @FocusState private var isFocused: Bool

    private var matches: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pool = state.conversations.filter { !$0.isSpam }
        if q.isEmpty { return Array(pool.prefix(12)) }
        return pool.filter { c in
            state.resolvedConversationName(c).lowercased().contains(q)
                || c.previewText.lowercased().contains(q)
                || c.participants.contains(where: { ($0.phoneNumber ?? "").lowercased().contains(q) })
        }.prefix(15).map { $0 }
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
                    .onSubmit {
                        if let first = matches.first {
                            state.selectConversation(first.id)
                            dismiss()
                        }
                    }
                Button("Esc") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(14)

            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(matches) { conv in
                        Button {
                            state.selectConversation(conv.id)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                AvatarView(
                                    name: state.resolvedConversationName(conv),
                                    phoneNumber: conv.primaryPhoneNumber,
                                    participantId: conv.primaryOtherParticipant?.id,
                                    hexColor: conv.avatarHexColor,
                                    isGroup: conv.isGroupChat,
                                    participants: conv.participants,
                                    size: 30,
                                    api: state.api
                                )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(state.resolvedConversationName(conv))
                                        .font(.system(size: 13.5, weight: conv.unread ? .semibold : .medium))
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
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .frame(width: 480, height: 360)
        .onAppear { isFocused = true }
    }
}
