import AppKit
import SwiftUI

public struct ConversationRowView: View {
    public let conversation: Conversation
    public let isSelected: Bool
    public let displayName: String
    public let draft: String?
    public let typingLabel: String?
    public let api: APIClient?
    public let onSelect: (() -> Void)?
    public let onAction: ((String) -> Void)?

    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isRowHovered = false
    @State private var isMenuHovered = false

    private var isHovered: Bool {
        isRowHovered || isMenuHovered
    }

    private var isEmphasizedSelection: Bool {
        isSelected && controlActiveState == .key
    }

    public init(
        conversation: Conversation,
        isSelected: Bool,
        displayName: String,
        draft: String?,
        typingLabel: String?,
        api: APIClient?,
        onSelect: (() -> Void)? = nil,
        onAction: ((String) -> Void)? = nil
    ) {
        self.conversation = conversation
        self.isSelected = isSelected
        self.displayName = displayName
        self.draft = draft
        self.typingLabel = typingLabel
        self.api = api
        self.onSelect = onSelect
        self.onAction = onAction
    }

    public var body: some View {
        let primaryColor: Color = isEmphasizedSelection ? .white : .primary
        let secondaryColor: Color = isEmphasizedSelection ? Color.white.opacity(0.84) : .secondary

        HStack(spacing: 9) {
            HStack(spacing: 4) {
                Circle()
                    .fill(conversation.unread ? (isEmphasizedSelection ? Color.white : Color.accentColor) : Color.clear)
                    .frame(width: 6.5, height: 6.5)

                AvatarView(
                    name: displayName,
                    phoneNumber: conversation.primaryPhoneNumber,
                    participantId: conversation.primaryOtherParticipant?.id,
                    hexColor: conversation.avatarHexColor,
                    isGroup: conversation.isGroupChat,
                    participants: conversation.otherParticipants,
                    size: 38,
                    api: api
                )
            }

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 4) {
                    Text(displayName)
                        .font(.system(size: 13.5, weight: conversation.unread ? .semibold : .medium))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)

                    if conversation.isRcs {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(isEmphasizedSelection ? Color.white.opacity(0.82) : Color.secondary.opacity(0.75))
                            .help("RCS encrypted chat")
                    }

                    Spacer(minLength: 4)

                    if conversation.isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(secondaryColor)
                            .help("Notifications muted")
                    }

                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(secondaryColor)
                    }

                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(Self.formatRelativeDate(conversation.lastMessageDate, now: context.date))
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryColor)
                            .fixedSize()
                    }
                }

                HStack(alignment: .top, spacing: 6) {
                    Group {
                        if let typingLabel {
                            Text(typingLabel.isEmpty ? "Typing…" : "\(typingLabel) is typing…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isEmphasizedSelection ? Color.white : Color.accentColor)
                                .lineLimit(2, reservesSpace: true)
                        } else if let draft, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let singleLineDraft = draft
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .replacingOccurrences(of: "\n", with: " ")
                            let draftPrefix = Text("Draft: ")
                                .font(.system(size: 12, weight: .medium).italic())
                                .foregroundColor(isEmphasizedSelection ? Color.white.opacity(0.95) : Color.primary.opacity(0.72))
                            let draftBody = Text(singleLineDraft)
                                .font(.system(size: 12))
                                .foregroundColor(secondaryColor)
                            (draftPrefix + draftBody)
                                .lineLimit(2, reservesSpace: true)
                        } else {
                            Text(conversation.previewText.isEmpty ? "No messages yet" : conversation.previewText)
                                .font(.system(size: 12))
                                .foregroundStyle(secondaryColor)
                                .lineLimit(2, reservesSpace: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // Fixed-width trailing slot so hovering to reveal "..." never shifts or reflows preview text.
                    ZStack(alignment: .trailing) {
                        if !isHovered && conversation.unread && conversation.unreadCount > 1 {
                            Text(conversation.unreadCount > 99 ? "99+" : "\(conversation.unreadCount)")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(isEmphasizedSelection ? Color.white.opacity(0.26) : Color.accentColor, in: Capsule())
                                .fixedSize()
                        }
                    }
                    .frame(minWidth: 30, minHeight: 18, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            if let onSelect {
                SidebarRowInteractionOverlay(
                    conversationId: conversation.id,
                    onSelect: onSelect,
                    onHoverChanged: { hovering in
                        isRowHovered = hovering
                    }
                )
            }
        }
        .overlay(alignment: .trailing) {
            if let onAction {
                // Keep the Menu mounted above the click overlay so clicking "..." opens the menu
                // cleanly and moving the pointer into the open popup never tears it down.
                VStack(alignment: .trailing, spacing: 2.5) {
                    Text(" ")
                        .font(.system(size: 13.5, weight: .medium))
                        .hidden()
                        .allowsHitTesting(false)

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
                            .foregroundStyle(secondaryColor)
                            .frame(width: 24, height: 18)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .frame(minWidth: 30, minHeight: 18, alignment: .trailing)
                    .opacity(isHovered ? 1 : 0)
                    .allowsHitTesting(isHovered)
                    .onHover { hovering in
                        isMenuHovered = hovering
                    }

                    Spacer(minLength: 0)
                        .allowsHitTesting(false)
                }
                .padding(.trailing, 8)
                .padding(.vertical, 6)
            }
        }
        .contentShape(Rectangle())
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

/// Native AppKit click & hover surface for a sidebar conversation row.
/// Sits above row text/avatars (and strictly below the hover "..." Menu) so:
/// - Left-clicks select immediately on mouseDown, including first click in an unfocused window
/// - Right-clicks / Ctrl-clicks fall through to SwiftUI's `.contextMenu`
/// - Trackpad scroll events fall through to the enclosing `ScrollView`
/// - AppKit `NSTrackingArea` clears hover cleanly on scroll/reorder (never leaves stale "..." menus)
private struct SidebarRowInteractionOverlay: NSViewRepresentable {
    let conversationId: String
    let onSelect: () -> Void
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> InteractionView {
        let view = InteractionView()
        view.identifier = NSUserInterfaceItemIdentifier("sidebar-row-\(conversationId)")
        view.onSelect = onSelect
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: InteractionView, context: Context) {
        nsView.identifier = NSUserInterfaceItemIdentifier("sidebar-row-\(conversationId)")
        nsView.onSelect = onSelect
        nsView.onHoverChanged = onHoverChanged
    }

    final class InteractionView: NSView {
        var onSelect: (() -> Void)?
        var onHoverChanged: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                onHoverChanged?(false)
            }
        }

        override func mouseEntered(with event: NSEvent) {
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChanged?(false)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                super.mouseDown(with: event)
            } else {
                onSelect?()
            }
        }
    }
}
