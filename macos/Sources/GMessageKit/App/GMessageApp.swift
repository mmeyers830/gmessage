import AppKit
import SwiftUI

public struct GMessageApp: App {
    @NSApplicationDelegateAdaptor(GMessageAppDelegate.self) private var appDelegate
    @State private var state = AppState()

    public init() {}

    public var body: some Scene {
        Window("GMessage", id: "main") {
            MainSplitView(state: state)
                .frame(minWidth: 820, minHeight: 540)
                .task {
                    appDelegate.appState = state
                    await state.boot()
                }
                .onOpenURL { url in
                    state.handleIncomingURL(url)
                }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    state.bringMainWindowToFront()
                    Task { await UpdateService.shared.checkForUpdates(userInitiated: true) }
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("New Message") {
                    state.bringMainWindowToFront()
                    state.showNewConversationSheet = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            // Free ⌘P from default macOS Print so Quick Switcher owns ⌘P cleanly
            CommandGroup(replacing: .printItem) {}

            CommandMenu("Conversation") {
                Button("Quick Switcher…") {
                    state.showQuickSwitcher = true
                }
                .keyboardShortcut("p", modifiers: .command)

                Button("Find in Conversation…") {
                    state.showInThreadSearch.toggle()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(state.selectedConversation == nil)

                Button("Next Unread Conversation") {
                    state.selectNextUnreadConversation()
                }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(state.unreadConversations.isEmpty)

                Button("Previous Conversation") {
                    state.stepConversation(delta: -1)
                }
                .keyboardShortcut(.upArrow, modifiers: [.control, .command])

                Button("Next Conversation") {
                    state.stepConversation(delta: 1)
                }
                .keyboardShortcut(.downArrow, modifiers: [.control, .command])

                Divider()

                Button("Toggle Pin") {
                    if let conv = state.selectedConversation {
                        Task { await state.performConversationAction(conv.isPinned ? "unpin" : "pin", conversationId: conv.id) }
                    }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(state.selectedConversation == nil)

                Button("Toggle Mute") {
                    if let conv = state.selectedConversation {
                        Task { await state.performConversationAction(conv.isMuted ? "unmute" : "mute", conversationId: conv.id) }
                    }
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(state.selectedConversation == nil)

                Button(state.selectedConversation?.unread == true ? "Mark as Read" : "Mark as Unread") {
                    if let conv = state.selectedConversation {
                        Task {
                            if conv.unread {
                                await state.markConversationRead(conv.id)
                            } else {
                                await state.performConversationAction("mark_unread", conversationId: conv.id)
                            }
                        }
                    }
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(state.selectedConversation == nil)

                Button("Archive / Unarchive") {
                    if let conv = state.selectedConversation {
                        Task { await state.performConversationAction(conv.isArchived ? "unarchive" : "archive", conversationId: conv.id) }
                    }
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(state.selectedConversation == nil)

                Divider()

                Button("Toggle Info Inspector") {
                    state.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(state.selectedConversation == nil)

                let recentConvs = Array(state.filteredConversations.prefix(9))
                if !recentConvs.isEmpty {
                    Divider()

                    Menu("Jump to Recent") {
                        ForEach(Array(recentConvs.enumerated()), id: \.element.id) { idx, conv in
                            let rawName = state.resolvedConversationName(conv)
                            let shortName = rawName.count > 34 ? String(rawName.prefix(33)) + "…" : rawName
                            let label = conv.unread ? "● \(shortName)" : shortName
                            Button(label) {
                                state.selectConversation(conv.id)
                            }
                            .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                        }
                    }
                }
            }

            CommandMenu("Sync") {
                Button(state.status.state == .paused ? "Resume Sync" : "Pause Sync (Phone Alerts)") {
                    Task { await state.toggleManualPause() }
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(!state.status.paired)

                Divider()

                Button("Sync Now") {
                    Task { await state.forceSync() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Reconnect to Phone") {
                    Task { await state.reconnectAndSync() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Divider()

                Button("Pair Google Messages…") {
                    state.bringMainWindowToFront()
                    state.showPairingSheet = true
                }
            }
        }

        MenuBarExtra {
            MenuBarContentView(state: state)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: state.unreadMessageCount > 0 ? "message.badge.filled.fill" : (state.status.state == .paused ? "message" : "message.fill"))
                if state.unreadMessageCount > 0 {
                    Text("\(state.unreadMessageCount)")
                }
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(state: state)
        }
    }
}
