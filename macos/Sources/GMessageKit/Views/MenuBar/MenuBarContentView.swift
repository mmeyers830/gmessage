import AppKit
import SwiftUI

public struct MenuBarContentView: View {
    @Bindable public var state: AppState
    @Environment(\.openWindow) private var openWindow

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(
                        state.status.state.isHealthy
                            ? Color.green
                            : (state.status.state == .paused ? Color.blue : Color.orange)
                    )
                    .frame(width: 8, height: 8)
                Text("GMessage — \(state.status.state.displayTitle)")
                    .font(.caption.weight(.semibold))
                Spacer()
                if state.unreadMessageCount > 0 {
                    Text("\(state.unreadMessageCount) unread")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            Divider()

            if state.unreadConversations.isEmpty {
                Text("No unread messages")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            } else {
                ForEach(state.unreadConversations.prefix(5)) { conv in
                    Button {
                        state.selectConversation(conv.id)
                        state.bringMainWindowToFront()
                    } label: {
                        HStack(spacing: 8) {
                            AvatarView(
                                name: state.resolvedConversationName(conv),
                                phoneNumber: conv.primaryPhoneNumber,
                                participantId: conv.primaryOtherParticipant?.id,
                                hexColor: conv.avatarHexColor,
                                isGroup: conv.isGroupChat,
                                participants: conv.otherParticipants,
                                size: 24,
                                api: state.api
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(state.resolvedConversationName(conv))
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                Text(conv.previewText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Group {
                Button("Open GMessage") {
                    state.bringMainWindowToFront()
                }
                Button("New Message…") {
                    state.bringMainWindowToFront()
                    state.showNewConversationSheet = true
                }
                if state.status.state == .browserTakeover {
                    Button("Use Google Messages Here") {
                        Task { await state.takeoverSession() }
                    }
                } else {
                    if state.status.paired {
                        Button(state.status.state == .paused ? "Resume Sync" : "Pause Sync (Phone Alerts)") {
                            Task { await state.toggleManualPause() }
                        }
                    }
                    Button("Sync Now") {
                        Task { await state.forceSync() }
                    }
                }
                Divider()
                Button("Quit GMessage") {
                    state.shutdown()
                    NSApp.terminate(nil)
                }
            }
            .padding(.horizontal, 6)
        }
        .padding(.bottom, 6)
        .frame(width: 280)
        .onAppear {
            state.openMainWindow = { openWindow(id: "main") }
        }
    }
}
