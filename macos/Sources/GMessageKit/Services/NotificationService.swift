import AppKit
import Foundation
import Observation
@preconcurrency import UserNotifications

@MainActor
@Observable
public final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationService()

    public static let categoryMessage = "GMESSAGE_MESSAGE"
    public static let categoryOTP = "GMESSAGE_OTP"
    public static let actionReply = "GMESSAGE_REPLY"
    public static let actionMarkRead = "GMESSAGE_MARK_READ"
    public static let actionCopyOTP = "GMESSAGE_COPY_OTP"

    @ObservationIgnored public var onSelectConversation: ((String, String?) -> Void)?
    @ObservationIgnored public var onQuickReply: ((String, String) -> Void)?
    @ObservationIgnored public var onMarkRead: ((String, String?) -> Void)?

    public private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    public private(set) var badgeSetting: UNNotificationSetting = .notSupported
    public private(set) var lastError: String?

    @ObservationIgnored private var lastBadgeCount: Int = 0

    private var isAvailable: Bool {
        // UNUserNotificationCenter requires a proper .app bundle identifier on macOS
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private override init() {
        super.init()
    }

    public func configure() {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let replyAction = UNTextInputNotificationAction(
            identifier: Self.actionReply,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply…"
        )
        let markReadAction = UNNotificationAction(
            identifier: Self.actionMarkRead,
            title: "Mark as Read",
            options: []
        )
        let copyOTPAction = UNNotificationAction(
            identifier: Self.actionCopyOTP,
            title: "Copy Code",
            options: []
        )

        let msgCategory = UNNotificationCategory(
            identifier: Self.categoryMessage,
            actions: [replyAction, markReadAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        let otpCategory = UNNotificationCategory(
            identifier: Self.categoryOTP,
            actions: [copyOTPAction, markReadAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([msgCategory, otpCategory])

        requestAuthorization()
    }

    public func requestAuthorization() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, error in
            Task { @MainActor in
                self?.lastError = error?.localizedDescription
                await self?.refreshAuthorizationStatus()
            }
        }
    }

    public func refreshAuthorizationStatus() async {
        guard isAvailable else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        badgeSetting = settings.badgeSetting
        applyDockBadge(lastBadgeCount)
    }

    public func sendTestNotification(unreadCount: Int) {
        guard isAvailable else { return }
        if unreadCount > 0 {
            setBadgeCount(unreadCount)
        }
        let content = UNMutableNotificationContent()
        content.title = "GMessage"
        content.body = "Notifications, Quick Reply, and unread badges are enabled."
        content.sound = .default
        content.interruptionLevel = .active
        content.categoryIdentifier = Self.categoryMessage
        if unreadCount > 0 {
            content.badge = NSNumber(value: unreadCount)
        }
        content.userInfo = ["messageId": "test-\(UUID().uuidString)"]
        let req = UNNotificationRequest(identifier: "test-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { [weak self] error in
            if let error {
                Task { @MainActor in
                    self?.lastError = error.localizedDescription
                }
            }
        }
    }

    public func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public func postIncomingMessage(_ message: Message, conversation: Conversation?, activeConversationId: String?, unreadCount: Int, notificationsEnabled: Bool) {
        guard notificationsEnabled, isAvailable else { return }
        if conversation?.isMuted == true { return }

        // Don't interrupt only if the main window is actually visible & focused on this exact conversation
        // AND the user is genuinely present at an unlocked Mac.
        let windowVisible = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized }
        if NSApp.isActive && windowVisible && activeConversationId == message.conversationId && PresenceMonitor.shared.isUserActivelyPresentForAutoRead() {
            return
        }

        let content = UNMutableNotificationContent()
        let senderDisplay: String
        if let conv = conversation, conv.isGroupChat {
            let sender = ContactsService.shared.resolvedName(forPhone: message.senderNumber, fallback: message.senderName ?? "Member")
            content.title = conv.name
            content.subtitle = sender
            senderDisplay = sender
        } else {
            let title = ContactsService.shared.resolvedName(
                forPhone: conversation?.primaryPhoneNumber ?? message.senderNumber,
                fallback: conversation?.name ?? message.senderName ?? "New Message"
            )
            content.title = title
            senderDisplay = title
        }

        if !message.text.isEmpty {
            content.body = message.text
        } else if let att = message.attachments?.first(where: \.isRenderable) {
            if att.isGIF { content.body = "Sent a GIF" }
            else if att.isImage { content.body = "Sent a photo" }
            else if att.isVideo { content.body = "Sent a video" }
            else if att.isAudio { content.body = "Sent a voice message" }
            else if att.isPDF { content.body = "Sent a PDF" }
            else if att.isVCard { content.body = "Sent a contact card" }
            else if att.isCalendar { content.body = "Sent a calendar invite" }
            else { content.body = "Sent an attachment" }
        } else {
            content.body = "New message from \(senderDisplay)"
        }

        content.sound = .default
        content.interruptionLevel = .active
        content.relevanceScore = 1.0
        content.threadIdentifier = message.conversationId
        if unreadCount > 0 {
            content.badge = NSNumber(value: unreadCount)
        }
        var info: [String: Any] = [
            "conversationId": message.conversationId,
            "messageId": message.id
        ]
        if let otp = message.otpCode, !otp.isEmpty {
            info["otpCode"] = otp
            content.categoryIdentifier = Self.categoryOTP
        } else {
            content.categoryIdentifier = Self.categoryMessage
        }
        content.userInfo = info

        // Attach contact thumbnail if available from macOS Contacts
        if let img = ContactsService.shared.avatarImage(forPhone: message.senderNumber ?? conversation?.primaryPhoneNumber),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("gm-notif-\(UUID().uuidString).png")
            if (try? png.write(to: tempURL)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "avatar", url: tempURL) {
                content.attachments = [attachment]
            }
        }

        let request = UNNotificationRequest(
            identifier: "msg-\(message.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error {
                Task { @MainActor in
                    self?.lastError = error.localizedDescription
                }
            }
        }
    }

    public func setBadgeCount(_ count: Int) {
        let clamped = max(0, count)
        lastBadgeCount = clamped
        applyDockBadge(clamped)
    }

    private func applyDockBadge(_ count: Int) {
        guard let app = NSApp else { return }
        let dockTile = app.dockTile
        let systemBadgeAuthorized = isAvailable && authorizationStatus == .authorized && badgeSetting == .enabled

        if systemBadgeAuthorized {
            // Use native macOS Notification Center + Dock badge when authorized
            if dockTile.contentView != nil {
                dockTile.contentView = nil
            }
            dockTile.showsApplicationBadge = true
            dockTile.badgeLabel = count > 0 ? "\(count)" : nil
            dockTile.display()
            UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
        } else {
            // macOS 14+ silently hides NSDockTile.badgeLabel when UNUserNotificationCenter badge
            // authorization isn't granted (common with ad-hoc signed local builds). Draw a native-style
            // red badge directly onto the Dock tile so unread counts are always visible!
            dockTile.badgeLabel = nil
            if count > 0 {
                let tileSize = dockTile.size.width > 0 ? dockTile.size : NSSize(width: 128, height: 128)
                let label = count > 99 ? "99+" : "\(count)"
                dockTile.contentView = DockBadgeIconView(
                    frame: NSRect(origin: .zero, size: tileSize),
                    icon: app.applicationIconImage,
                    badgeText: label
                )
            } else {
                dockTile.contentView = nil
            }
            dockTile.display()
        }
    }

    public func clearNotifications(forConversation conversationId: String) {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let ids = list
                .filter { ($0.request.content.userInfo["conversationId"] as? String) == conversationId }
                .map { $0.request.identifier }
            if !ids.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    public func clearAllNotifications() {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
    }

    // MARK: - UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let convId = userInfo["conversationId"] as? String
        let msgId = userInfo["messageId"] as? String
        let otp = userInfo["otpCode"] as? String
        let actionId = response.actionIdentifier
        let replyText = (response as? UNTextInputNotificationResponse)?.userText

        Task { @MainActor in
            switch actionId {
            case Self.actionReply:
                if let convId, let text = replyText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.onQuickReply?(convId, text)
                }
            case Self.actionMarkRead:
                if let convId {
                    self.onMarkRead?(convId, msgId)
                }
            case Self.actionCopyOTP:
                if let otp {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(otp, forType: .string)
                    if let convId, OTPAutoFillService.shared.markReadOnOTPUse {
                        self.onMarkRead?(convId, msgId)
                    }
                }
            case UNNotificationDefaultActionIdentifier:
                if let convId {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onSelectConversation?(convId, msgId)
                }
            default:
                break
            }
            completionHandler()
        }
    }
}

/// Renders the app icon with a native macOS-style red unread badge pill in the top-right corner.
private final class DockBadgeIconView: NSView {
    private let icon: NSImage?
    private let badgeText: String

    init(frame: NSRect, icon: NSImage?, badgeText: String) {
        self.icon = icon
        self.badgeText = badgeText
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        icon?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)

        let fontSize: CGFloat = badgeText.count >= 3 ? bounds.height * 0.165 : bounds.height * 0.205
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let textSize = (badgeText as NSString).size(withAttributes: attrs)

        let badgeHeight = round(bounds.height * 0.31)
        let horizontalPad = round(badgeHeight * 0.34)
        let badgeWidth = max(badgeHeight, ceil(textSize.width) + horizontalPad * 2)

        let insetRight = round(bounds.width * 0.025)
        let insetTop = round(bounds.height * 0.035)
        let badgeRect = NSRect(
            x: bounds.width - badgeWidth - insetRight,
            y: bounds.height - badgeHeight - insetTop,
            width: badgeWidth,
            height: badgeHeight
        )

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 4
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.set()

        let pillPath = NSBezierPath(roundedRect: badgeRect, xRadius: badgeHeight / 2, yRadius: badgeHeight / 2)
        NSColor(srgbRed: 1.0, green: 0.231, blue: 0.188, alpha: 1.0).setFill()
        pillPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        // Crisp subtle inner edge highlight
        NSColor.white.withAlphaComponent(0.18).setStroke()
        pillPath.lineWidth = 1.0
        pillPath.stroke()

        // Center text cleanly inside the pill
        let textRect = NSRect(
            x: badgeRect.midX - textSize.width / 2,
            y: badgeRect.midY - textSize.height / 2 + 0.5,
            width: textSize.width,
            height: textSize.height
        )
        (badgeText as NSString).draw(in: textRect, withAttributes: attrs)
    }
}
