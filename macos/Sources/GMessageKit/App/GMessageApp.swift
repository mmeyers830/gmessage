import AppKit
import SwiftUI

public struct GMessageApp: App {
    @NSApplicationDelegateAdaptor(GMessageAppDelegate.self) private var appDelegate
    @State private var state = AppState()

    public init() {}

    public var body: some Scene {
        WindowGroup("GMessage") {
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
                    Task { await UpdateService.shared.checkForUpdates(userInitiated: true) }
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("New Message") {
                    state.showNewConversationSheet = true
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Quick Switcher…") {
                    state.showQuickSwitcher = true
                }
                .keyboardShortcut("k", modifiers: .command)
            }

            CommandMenu("Conversation") {
                Button("Previous Conversation") {
                    state.stepConversation(delta: -1)
                }
                .keyboardShortcut(.upArrow, modifiers: .option)

                Button("Next Conversation") {
                    state.stepConversation(delta: 1)
                }
                .keyboardShortcut(.downArrow, modifiers: .option)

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

                Button("Mark Unread") {
                    if let conv = state.selectedConversation {
                        Task { await state.performConversationAction("mark_unread", conversationId: conv.id) }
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

                Divider()

                ForEach(1...9, id: \.self) { num in
                    Button("Conversation \(num)") {
                        state.selectConversationByIndex(num - 1)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(num)")), modifiers: .command)
                }
            }

            CommandMenu("Sync") {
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
                    state.showPairingSheet = true
                }
            }
        }

        MenuBarExtra {
            MenuBarContentView(state: state)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: state.unreadMessageCount > 0 ? "message.badge.filled.fill" : "message.fill")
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
