import SwiftUI

public struct ConversationRowView: View {
    public let conversation: Conversation
    public let isSelected: Bool
    public let displayName: String
    public let draft: String?
    public let typingLabel: String?
    public let api: APIClient?
    public let onAction: ((String) -> Void)?

    @State private var isHovered = false

    public init(
        conversation: Conversation,
        isSelected: Bool,
        displayName: String,
        draft: String?,
        typingLabel: String?,
        api: APIClient?,
        onAction: ((String) -> Void)? = nil
    ) {
        self.conversation = conversation
        self.isSelected = isSelected
        self.displayName = displayName
        self.draft = draft
        self.typingLabel = typingLabel
        self.api = api
        self.onAction = onAction
    }

    public var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(conversation.unread ? Color.accentColor : Color.clear)
                .frame(width: 8, height: 8)

            AvatarView(
                name: displayName,
                phoneNumber: conversation.primaryPhoneNumber,
                participantId: conversation.primaryOtherParticipant?.id,
                hexColor: conversation.avatarHexColor,
                isGroup: conversation.isGroupChat,
                participants: conversation.participants,
                size: 38,
                api: api
            )

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 4) {
                    Text(displayName)
                        .font(.system(size: 13.5, weight: conversation.unread ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if conversation.isRcs {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary.opacity(0.75))
                            .help("RCS encrypted chat")
                    }

                    Spacer(minLength: 4)

                    if conversation.isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .help("Notifications muted")
                    }

                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }

                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(Self.formatRelativeDate(conversation.lastMessageDate, now: context.date))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }

                HStack(alignment: .top, spacing: 6) {
                    Group {
                        if let typingLabel {
                            Text("\(typingLabel) is typing…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        } else if let draft, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: 4) {
                                Text("Draft:")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.red)
                                Text(draft)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } else {
                            Text(conversation.previewText.isEmpty ? "No messages yet" : conversation.previewText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // Fixed-width trailing slot so hovering to reveal "..." never shifts or reflows preview text.
                    // Keep the Menu mounted at all times so moving the pointer into the open popup never tears it down.
                    ZStack(alignment: .trailing) {
                        if !isHovered && conversation.unread && conversation.unreadCount > 1 {
                            Text(conversation.unreadCount > 99 ? "99+" : "\(conversation.unreadCount)")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor, in: Capsule())
                                .fixedSize()
                        }

                        if let onAction {
                            Menu {
                                Button {
                                    onAction(conversation.isMuted ? "unmute" : "mute")
                                } label: {
                                    Label(conversation.isMuted ? "Unmute Notifications" : "Mute Notifications",
                                          systemImage: conversation.isMuted ? "bell" : "bell.slash")
                                }
                                Button {
                                    onAction(conversation.isPinned ? "unpin" : "pin")
                                } label: {
                                    Label(conversation.isPinned ? "Unpin" : "Pin to Top",
                                          systemImage: conversation.isPinned ? "pin.slash" : "pin")
                                }
                                Button {
                                    onAction(conversation.unread ? "mark_read" : "mark_unread")
                                } label: {
                                    Label(conversation.unread ? "Mark as Read" : "Mark as Unread",
                                          systemImage: conversation.unread ? "envelope.open" : "envelope.badge")
                                }
                                Button {
                                    onAction(conversation.isArchived ? "unarchive" : "archive")
                                } label: {
                                    Label(conversation.isArchived ? "Move to Inbox" : "Archive",
                                          systemImage: conversation.isArchived ? "tray.and.arrow.up" : "archivebox")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    onAction("delete")
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .opacity(isHovered ? 1 : 0)
                            .allowsHitTesting(isHovered)
                        }
                    }
                    .frame(minWidth: 30, minHeight: 18, alignment: .trailing)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
    }

    public static func formatRelativeDate(_ date: Date, now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 && elapsed > -60 {
            return "Now"
        }
        if elapsed >= 60 && elapsed < 3600 {
            return "\(Int(elapsed / 60)) min"
        }

        let cal = Calendar.current
        if cal.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if let sixDaysAgo = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now)), date >= sixDaysAgo {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        if cal.component(.year, from: date) == cal.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}
