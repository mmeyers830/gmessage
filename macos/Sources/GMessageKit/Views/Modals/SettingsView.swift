import Contacts
import SwiftUI
import UserNotifications

public struct SettingsView: View {
    @Bindable public var state: AppState
    @Bindable private var updater = UpdateService.shared
    @Bindable private var otpService = OTPAutoFillService.shared
    @Bindable private var linkPreviewService = LinkPreviewService.shared
    @Bindable private var presence = PresenceMonitor.shared
    @Bindable private var contactsService = ContactsService.shared
    @State private var launchAtLogin: Bool = LoginItemService.shared.isEnabled
    @State private var loginItemError: String?
    @State private var confirmUnpair = false

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }

            integrationsTab
                .tabItem { Label("macOS", systemImage: "macwindow") }

            accountTab
                .tabItem { Label("Account & Sync", systemImage: "arrow.triangle.2.circlepath") }
        }
        .frame(width: 520, height: 520)
        .padding(16)
        .onAppear {
            launchAtLogin = LoginItemService.shared.isEnabled
            contactsService.refreshAuthorizationStatus()
        }
    }

    private var generalTab: some View {
        Form {
            Toggle("Keep syncing in menu bar when window is closed", isOn: $state.keepRunningInMenuBar)

            Toggle("Launch GMessage at login", isOn: $launchAtLogin)
                .disabled(!LoginItemService.shared.isSupported)
                .onChange(of: launchAtLogin) { _, newValue in
                    do {
                        try LoginItemService.shared.setEnabled(newValue)
                        loginItemError = nil
                    } catch {
                        loginItemError = error.localizedDescription
                        launchAtLogin = LoginItemService.shared.isEnabled
                    }
                }

            if let loginItemError {
                Text(loginItemError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if !LoginItemService.shared.isSupported {
                Text("Install GMessage.app into /Applications to enable Launch at Login.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("On Launch", selection: $state.startupBehavior) {
                ForEach(StartupSelectionBehavior.allCases) { behavior in
                    Text(behavior.title).tag(behavior)
                }
            }

            Toggle("Send RCS typing indicators", isOn: $state.sendTypingIndicators)

            Picker("Outgoing Bubble Colors", selection: $state.bubbleColorStyle) {
                Text("Apple Style (Blue RCS, Green SMS)").tag("apple")
                Text("Google Style (Deep Blue RCS, Soft Blue SMS)").tag("google")
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker("Rich Link Previews", selection: $linkPreviewService.mode) {
                    Text("Contacts Only (Recommended)").tag("contacts")
                    Text("All Messages").tag("all")
                    Text("Off").tag("off")
                }
                Text("Fetches static page titles & images with no cookies or JavaScript, and skips login/unsubscribe links.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Software Updates") {
                Toggle("Automatically check for updates", isOn: $updater.automaticallyCheckForUpdates)

                HStack {
                    Text("Version \(updater.currentVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Check for Updates…") {
                        state.bringMainWindowToFront()
                        Task { await updater.checkForUpdates(userInitiated: true) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var integrationsTab: some View {
        let notif = NotificationService.shared
        return Form {
            Toggle("Enable macOS notifications (with Quick Reply & OTP Copy)", isOn: $state.notificationsEnabled)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(notificationStatusLabel(notif))
                        .font(.caption)
                        .foregroundStyle(notif.authorizationStatus == .authorized ? Color.green : Color.orange)
                    if let err = notif.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if notif.authorizationStatus == .notDetermined {
                    Button("Allow Notifications") {
                        notif.requestAuthorization()
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Send Test") {
                    notif.sendTestNotification(unreadCount: max(state.unreadMessageCount, 1))
                }
                Button("System Settings…") {
                    notif.openSystemNotificationSettings()
                }
            }

            Section("2FA Verification Codes") {
                Toggle("Auto-copy incoming 2FA codes to clipboard", isOn: $otpService.autoCopyOTPCodes)
                Toggle("Show floating Auto-Fill pill for 2FA codes", isOn: $otpService.showOTPAutoFillHUD)
                Toggle("Mark conversation read after copying or auto-filling", isOn: $otpService.markReadOnOTPUse)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("1-Click Auto-Fill into Active Field")
                        Text(otpService.accessibilityGranted
                             ? "Accessibility granted — clicking Auto-Fill pastes directly into any app"
                             : "Grant Accessibility permission so Auto-Fill can paste into browsers & apps")
                            .font(.caption)
                            .foregroundStyle(otpService.accessibilityGranted ? Color.green : Color.secondary)
                    }
                    Spacer()
                    if !otpService.accessibilityGranted {
                        Button("Grant Access") {
                            otpService.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Test Pill") {
                        otpService.showTestHUD()
                    }
                }
            }

            Section("System Integrations") {
                Toggle("Index conversations in macOS Spotlight", isOn: $state.spotlightIndexingEnabled)

                let contactsGranted = contactsService.authorizationStatus == .authorized
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS Contacts")
                        Text(contactsGranted ? "Connected — showing real names & photos" : "Grant access to enrich phone numbers with names and photos")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if contactsGranted {
                        Button("Refresh") {
                            contactsService.refreshContacts()
                            state.showToast("Refreshed macOS Contacts")
                        }
                    } else {
                        Button("Connect") {
                            Task {
                                _ = await contactsService.requestAccessAndLoad()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var accountTab: some View {
        Form {
            Section("Connection") {
                LabeledContent("Connection Status") {
                    Text(state.status.state.displayTitle)
                        .foregroundStyle(
                            state.status.state.isHealthy
                                ? Color.green
                                : (state.status.state == .paused ? Color.blue : Color.orange)
                        )
                }
                if let msg = state.status.statusMessage, !msg.isEmpty, !state.status.state.isHealthy {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let sims = state.status.simCards, !sims.isEmpty {
                    LabeledContent("SIM Cards") {
                        Text(sims.map { $0.carrier ?? "SIM \($0.number)" }.joined(separator: ", "))
                    }
                }
                if let last = state.status.lastSyncAt, last > 0 {
                    LabeledContent("Last Synced") {
                        Text(Date(timeIntervalSince1970: Double(last) / 1000.0).formatted(date: .omitted, time: .standard))
                    }
                }

                HStack {
                    if state.status.paired {
                        Button(state.status.state == .paused ? "Resume Sync" : "Pause Sync") {
                            Task { await state.toggleManualPause() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(state.status.state == .paused ? .blue : nil)
                    }
                    Button("Force Sync") {
                        Task { await state.forceSync() }
                    }
                    Button("Reconnect") {
                        Task { await state.reconnectAndSync() }
                    }
                    Spacer()
                    if state.status.paired {
                        Button("Unpair", role: .destructive) {
                            confirmUnpair = true
                        }
                    } else {
                        Button("Pair Phone") {
                            state.bringMainWindowToFront()
                            state.showPairingSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }

            Section("Phone Alerts & Sync Presence") {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Connection Mode", selection: $presence.mode) {
                        ForEach(SyncPresenceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Text(presence.mode.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if presence.mode != .always {
                    Picker("Pause after Mac is idle for", selection: $presence.awayIdleMinutes) {
                        Text("1 minute").tag(1)
                        Text("2 minutes").tag(2)
                        Text("3 minutes").tag(3)
                        Text("5 minutes").tag(5)
                        Text("10 minutes").tag(10)
                        Text("15 minutes").tag(15)
                    }
                }

                if presence.mode == .activeOnly {
                    Picker("Disconnect after switching away", selection: $presence.backgroundDisconnectSeconds) {
                        Text("5 seconds").tag(5)
                        Text("15 seconds").tag(15)
                        Text("30 seconds").tag(30)
                        Text("1 minute").tag(60)
                    }
                }

                Toggle("Pause sync when Mac locks or display sleeps", isOn: $presence.pauseOnScreenLock)

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Only auto-mark messages read while active at Mac", isOn: $presence.preventIdleAutoRead)
                    Text("Prevents open threads from silently clearing phone notifications when you step away.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if presence.preventIdleAutoRead {
                    Picker("Auto-read idle threshold", selection: $presence.autoReadIdleSeconds) {
                        Text("30 seconds").tag(30)
                        Text("1 minute").tag(60)
                        Text("2 minutes").tag(120)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Unpair Google Messages?", isPresented: $confirmUnpair) {
            Button("Unpair & Clear Local Cache", role: .destructive) {
                Task { await state.unpair() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func notificationStatusLabel(_ notif: NotificationService) -> String {
        switch notif.authorizationStatus {
        case .authorized:
            return notif.badgeSetting == .enabled
                ? "macOS notifications & Dock badges enabled"
                : "Notifications allowed (Dock badge using icon fallback)"
        case .denied:
            return "macOS notifications disabled — Dock badge still active via icon overlay"
        case .notDetermined:
            return "Notification permission not yet granted — Dock badge still active"
        default:
            return "Dock badge active"
        }
    }
}
