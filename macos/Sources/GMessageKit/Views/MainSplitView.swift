import SwiftUI

public struct MainSplitView: View {
    @Bindable public var state: AppState
    @Bindable private var updater = UpdateService.shared
    @Environment(\.openWindow) private var openWindow

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        NavigationSplitView {
            ConversationListView(state: state)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        } detail: {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    connectionIssueBanner
                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if state.showInspector, let conv = state.selectedConversation {
                    Divider()
                    ConversationInfoView(state: state, conversation: conv)
                        .id(conv.id)
                        .frame(width: 280)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
        .navigationTitle("")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    state.showNewConversationSheet = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .help("New Message (⌘N)")
            }

            ToolbarItem(placement: .principal) {
                if let conv = state.selectedConversation {
                    Button {
                        state.showInspector.toggle()
                    } label: {
                        HStack(spacing: 8) {
                            AvatarView(
                                name: state.resolvedConversationName(conv),
                                phoneNumber: conv.primaryPhoneNumber,
                                participantId: conv.primaryOtherParticipant?.id,
                                hexColor: conv.avatarHexColor,
                                isGroup: conv.isGroupChat,
                                participants: conv.otherParticipants,
                                size: 26,
                                api: state.api
                            )

                            VStack(alignment: .leading, spacing: 0.5) {
                                HStack(spacing: 5) {
                                    Text(state.resolvedConversationName(conv))
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    Text(conv.isRcs ? "RCS" : "SMS")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            (conv.isRcs ? Color.accentColor : Color.green).opacity(0.16),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(conv.isRcs ? Color.accentColor : Color.green)
                                }

                                if let typing = state.typingByConversation[conv.id] {
                                    Text(typing.isEmpty ? "Typing…" : "\(typing) is typing…")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color.accentColor)
                                } else if conv.isGroupChat {
                                    Text("\(conv.participantCount) people")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                } else if let phone = conv.primaryPhoneNumber, phone != state.resolvedConversationName(conv) {
                                    Text(phone)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Click for conversation details (⌘I)")
                }
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if state.status.state == .browserTakeover {
                    Button {
                        Task { await state.takeoverSession() }
                    } label: {
                        Label("Use Here", systemImage: "iphone.and.arrow.forward")
                    }
                    .buttonStyle(.borderedProminent)
                } else if state.status.state == .unpaired || state.status.state == .authExpired {
                    Button {
                        state.showPairingSheet = true
                    } label: {
                        Label("Pair Phone", systemImage: "link.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    state.showQuickSwitcher = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help("Quick Switcher (⌘P)")

                if let conv = state.selectedConversation {
                    Button {
                        Task {
                            await state.performConversationAction(conv.isMuted ? "unmute" : "mute", conversationId: conv.id)
                        }
                    } label: {
                        Image(systemName: conv.isMuted ? "bell.slash.fill" : "bell")
                            .foregroundStyle(conv.isMuted ? .orange : .primary)
                    }
                    .help(conv.isMuted ? "Unmute Notifications (⌘⇧M)" : "Mute Notifications (⌘⇧M)")

                    Button {
                        Task { await state.loadMessages(for: conv.id, refresh: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh conversation from phone")

                    Button {
                        state.showInspector.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .help("Conversation Info (⌘I)")
                }
            }
        }
        .overlay(alignment: .top) {
            if let toast = state.toastMessage {
                Text(toast)
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.25), value: state.toastMessage)
        .overlay {
            if state.showQuickSwitcher {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.showQuickSwitcher = false
                        }

                    QuickSwitcherView(state: state) {
                        state.showQuickSwitcher = false
                    }
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 24, y: 12)
                    .padding(.top, 56)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: state.showQuickSwitcher)
        .sheet(isPresented: $state.showPairingSheet) {
            PairingSheetView(state: state)
        }
        .sheet(isPresented: $state.showNewConversationSheet) {
            NewConversationSheet(state: state)
        }
        .sheet(isPresented: $updater.showUpdateSheet) {
            UpdateSheetView(updater: updater)
        }
        .onAppear {
            state.openMainWindow = { openWindow(id: "main") }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if state.isStartingCore {
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text("Starting GMessage Sync Engine…")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        } else if let err = state.startupError {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.orange)
                Text("Sync Engine Failed to Start")
                    .font(.title3.weight(.semibold))
                Text(err)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("Retry") {
                    Task { await state.boot(force: true) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if let conv = state.selectedConversation {
            ChatDetailView(state: state, conversation: conv)
        } else {
            welcomeEmptyState
        }
    }

    @ViewBuilder
    private var connectionIssueBanner: some View {
        if state.status.state == .phoneOffline {
            HStack(spacing: 10) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.red)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Couldn't connect to your phone")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(state.status.statusMessage ?? "Open Google Messages on your Android phone and check its internet connection.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                Button("Retry") {
                    Task { await state.reconnectAndSync() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.red.opacity(0.10))
            .overlay(alignment: .bottom) {
                Divider()
            }
        } else if state.status.state == .authExpired {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Google Messages session expired")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(state.status.statusMessage ?? "Sign in again to reconnect your phone.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                Button("Pair Phone") {
                    state.showPairingSheet = true
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.orange.opacity(0.10))
            .overlay(alignment: .bottom) {
                Divider()
            }
        }
    }

    private var welcomeEmptyState: some View {
        let needsPairing = state.status.state == .unpaired || state.status.state == .authExpired
        let unreadCount = state.unreadConversations.count

        return VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        needsPairing
                            ? LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                            : LinearGradient(colors: [Color.secondary.opacity(0.16), Color.secondary.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 68, height: 68)
                Image(systemName: needsPairing ? "message.fill" : "bubble.left.and.bubble.right")
                    .font(.system(size: 30))
                    .foregroundStyle(needsPairing ? Color.white : Color.secondary)
            }

            if needsPairing {
                Text("GMessage for macOS")
                    .font(.title2.weight(.semibold))
                Text("Pair your Android phone to sync SMS, MMS & RCS natively on your Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)

                Button("Pair Google Messages") {
                    state.showPairingSheet = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Text(unreadCount > 0 ? "\(unreadCount) Unread \(unreadCount == 1 ? "Conversation" : "Conversations")" : "No Conversation Selected")
                    .font(.title3.weight(.semibold))

                Text("Choose a conversation from the sidebar, or jump straight in with a shortcut.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)

                HStack(spacing: 10) {
                    if unreadCount > 0 {
                        Button {
                            state.selectNextUnreadConversation()
                        } label: {
                            Label("Next Unread", systemImage: "envelope.badge")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }

                    Button {
                        state.showQuickSwitcher = true
                    } label: {
                        Label("Quick Switcher", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        state.showNewConversationSheet = true
                    } label: {
                        Label("New Message", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                Text("⌘P Quick Switcher  ·  ⌘N New Message  ·  ⌥⌘U Next Unread")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}
