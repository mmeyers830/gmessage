import AppKit
import AVFoundation
import AVKit
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import GMessageKit

@Suite("GMessageKit Unit Tests", .serialized)
struct GMessageTests {
    @Test("Phone number normalization strips punctuation and leading US country code")
    func phoneNormalization() {
        #expect(PhoneNormalizer.digitsOnly("+1 (415) 555-0142") == "4155550142")
        #expect(PhoneNormalizer.digitsOnly("415-555-0142") == "4155550142")
        #expect(PhoneNormalizer.digitsOnly("22000") == "22000")
    }

    @Test("Initials generation handles names, single words, phone numbers, and empty strings")
    func initialsGeneration() {
        #expect(PhoneNormalizer.initials(for: "Alex Rivera") == "AR")
        #expect(PhoneNormalizer.initials(for: "Google") == "GO")
        #expect(PhoneNormalizer.initials(for: "+14155550142") == "#")
        #expect(PhoneNormalizer.initials(for: "") == "?")
    }

    @Test("SSE event decoding parses incoming message with OTP code")
    func sseEventDecoding() throws {
        let json = """
        {
          "type": "message",
          "timestamp": 1700000001000,
          "conversationId": "c1",
          "isNewIncoming": true,
          "message": {
            "id": "m1",
            "conversationId": "c1",
            "senderName": "Google",
            "isFromMe": false,
            "timestamp": 1700000001000,
            "text": "G-482910 is your Google verification code.",
            "status": "incoming",
            "isRcs": false,
            "isSystem": false,
            "otpCode": "482910"
          }
        }
        """
        let evt = try JSONDecoder().decode(SSEEvent.self, from: Data(json.utf8))
        #expect(evt.type == "message")
        #expect(evt.isNewIncoming == true)
        #expect(evt.message?.otpCode == "482910")
        #expect(evt.message?.isFromMe == false)
    }

    @Test("Phone-only contact detection identifies numbers and short codes")
    func phoneOnlyDetection() {
        #expect(AvatarView.looksLikePhoneNumber("+14155550199") == true)
        #expect(AvatarView.looksLikePhoneNumber("41646") == true)
        #expect(AvatarView.looksLikePhoneNumber("(415) 555-0142") == true)
        #expect(AvatarView.looksLikePhoneNumber("Alex Rivera") == false)
        #expect(AvatarView.looksLikePhoneNumber("Jamie") == false)
    }

    @Test("Pending attachments replace GIFs while photos remain additive")
    @MainActor
    func pendingAttachmentStagingRules() {
        let state = AppState()
        let convId = "test-conv"
        let gif1 = GIFItem(id: "g1", title: "First", previewURL: URL(string: "https://example.com/1.gif")!, fullURL: URL(string: "https://example.com/1.gif")!, width: 100, height: 100)
        let gif2 = GIFItem(id: "g2", title: "Second", previewURL: URL(string: "https://example.com/2.gif")!, fullURL: URL(string: "https://example.com/2.gif")!, width: 100, height: 100)

        state.addPendingImageData(Data([1, 2]), fileName: "p1.png", to: convId)
        state.addPendingImageData(Data([3, 4]), fileName: "p2.png", to: convId)
        state.setPendingGIF(gif1, data: Data([5]), for: convId)
        #expect(state.pendingAttachments[convId]?.count == 3)

        // Selecting a second GIF replaces the first GIF while keeping both photos
        state.setPendingGIF(gif2, data: Data([6]), for: convId)
        let staged = state.pendingAttachments[convId] ?? []
        #expect(staged.count == 3)
        #expect(staged.filter(\.isGIF).count == 1)
        #expect(staged.first(where: \.isGIF)?.data == Data([6]))
    }

    @Test("MIME type mapping maps common media extensions")
    func mimeTypeMapping() {
        #expect(APIClient.mimeType(for: "jpg") == "image/jpeg")
        #expect(APIClient.mimeType(for: "PNG") == "image/png")
        #expect(APIClient.mimeType(for: "mp4") == "video/mp4")
        #expect(APIClient.mimeType(for: "pdf") == "application/pdf")
    }

    @Test("Media URL falls back to thumbnail mediaId when full mediaId is empty")
    func mediaURLThumbnailFallback() {
        let client = APIClient(endpoint: CoreEndpoint(baseURL: URL(string: "http://127.0.0.1:41234")!, token: "secret-token"))
        let thumbOnly = MediaAttachment(
            mediaId: "",
            thumbnailMediaId: "thumb_abc",
            fileName: "pic.jpg",
            mimeType: "image/jpeg",
            size: 1234,
            width: 400,
            height: 300,
            decryptionKeyB64: "",
            thumbKeyB64: "dGh1bWJrZXk=",
            localPath: "",
            actionMessageId: "act-1"
        )
        let url = client.mediaURL(for: thumbOnly, thumbnail: false)
        #expect(url != nil)
        #expect(url?.query?.contains("id=thumb_abc") == true)
        #expect(url?.query?.contains("key=dGh1bWJrZXk") == true)

        // Slash-containing Google mediaIds must be encoded safely as query parameters
        let slashMedia = MediaAttachment(
            mediaId: "0cb666a6-910d-46ab-9999/abc_123",
            thumbnailMediaId: nil,
            fileName: "IMG_7978.HEIC",
            mimeType: "image/heic",
            size: 1000,
            width: 3024,
            height: 4032,
            decryptionKeyB64: "a2V5",
            thumbKeyB64: nil,
            localPath: nil,
            actionMessageId: nil
        )
        let slashURL = client.mediaURL(for: slashMedia, thumbnail: false)
        #expect(slashURL?.path == "/api/media")
        let comps = slashURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        #expect(comps?.queryItems?.first(where: { $0.name == "id" })?.value == "0cb666a6-910d-46ab-9999/abc_123")

        // Base64 decryption keys containing '+' must percent-encode '+' as '%2B' so Go doesn't turn it into a space
        let plusKeyMedia = MediaAttachment(
            mediaId: "abc/def",
            thumbnailMediaId: nil,
            fileName: "photo.jpg",
            mimeType: "image/jpeg",
            size: 1000,
            width: 100,
            height: 100,
            decryptionKeyB64: "abc+def+ghi=",
            thumbKeyB64: nil,
            localPath: nil,
            actionMessageId: nil
        )
        let plusURL = client.mediaURL(for: plusKeyMedia, thumbnail: false)
        #expect(plusURL?.absoluteString.contains("key=abc%2Bdef%2Bghi") == true)
    }

    @Test("Self participant ID resolution includes defaultOutgoingId and isMe participants")
    @MainActor
    func selfParticipantMatching() {
        let state = AppState()
        let conv = Conversation(
            id: "c-self",
            name: "Group",
            previewText: "",
            lastMessageId: "",
            lastMessageTimestamp: 0,
            unread: false,
            unreadCount: 0,
            isGroupChat: true,
            isRcs: true,
            isArchived: false,
            isSpam: false,
            isPinned: false,
            isMuted: false,
            readOnly: false,
            avatarHexColor: "",
            groupAvatarUrl: "",
            defaultOutgoingId: "42",
            simNumber: 0,
            participants: [
                Participant(id: "42", firstName: "Me", fullName: "Me", phoneNumber: "", formattedNumber: "", avatarHexColor: "", contactId: "", isMe: true),
                Participant(id: "99", firstName: "Other", fullName: "Other", phoneNumber: "", formattedNumber: "", avatarHexColor: "", contactId: "", isMe: false),
            ],
            draft: ""
        )
        state.conversations = [conv]
        let selfIDs = state.selfParticipantIDs(for: conv.id)
        #expect(selfIDs.contains("42"))
        #expect(selfIDs.contains("me"))
        #expect(!selfIDs.contains("99"))
    }

    @Test("UpdateService compares semantic versions and parses SHA256 manifests accurately")
    func updateServiceHelpers() {
        #expect(UpdateService.isNewer(remote: "1.0.1", than: "1.0.0") == true)
        #expect(UpdateService.isNewer(remote: "v1.2.0", than: "1.1.9") == true)
        #expect(UpdateService.isNewer(remote: "2.0.0", than: "1.9.9") == true)
        #expect(UpdateService.isNewer(remote: "1.0.0", than: "1.0.0") == false)
        #expect(UpdateService.isNewer(remote: "0.9.9", than: "1.0.0") == false)

        let manifest = """
        e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  GMessage-1.0.1-universal.zip
        1111111111111111111111111111111111111111111111111111111111111111  GMessage-1.0.1.dmg
        """
        #expect(UpdateService.parseSHA256(from: manifest, forAsset: "GMessage-1.0.1-universal.zip") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(UpdateService.sha256Hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let rawNotes = """
        ### What's New
        - Added 2FA Auto-Fill pill
        - Faster update downloads

        <details>
        <summary>Installation</summary>
        ```bash
        brew install --cask mmeyers830/tap/gmessage
        ```
        </details>
        """
        let blocks = UpdateService.formattedReleaseNotes(from: rawNotes)
        #expect(blocks == [
            .heading("What's New"),
            .bullet("Added 2FA Auto-Fill pill"),
            .bullet("Faster update downloads"),
        ])
    }

    @Test("OTPAutoFillService ignores muted threads and auto-copies unmuted codes")
    @MainActor
    func otpAutoFillMuteAndCopy() {
        let svc = OTPAutoFillService.shared
        let origCopy = svc.autoCopyOTPCodes
        let origHUD = svc.showOTPAutoFillHUD
        let origPasteboard = NSPasteboard.general.string(forType: .string)
        defer {
            svc.autoCopyOTPCodes = origCopy
            svc.showOTPAutoFillHUD = origHUD
            if let origPasteboard {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(origPasteboard, forType: .string)
            }
        }

        svc.autoCopyOTPCodes = true
        svc.showOTPAutoFillHUD = false

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("before-otp", forType: .string)

        // Muted thread must not overwrite clipboard
        svc.handleIncomingOTP(code: "111222", sender: "Muted", conversationId: "c1", isMuted: true)
        #expect(NSPasteboard.general.string(forType: .string) == "before-otp")

        // Unmuted thread auto-copies the verification code
        svc.handleIncomingOTP(code: "948201", sender: "Google", conversationId: "c2", isMuted: false)
        #expect(NSPasteboard.general.string(forType: .string) == "948201")
    }

    @Test("LinkPreviewService enforces privacy safeguards and parses OpenGraph metadata")
    func linkPreviewPrivacyAndParsing() {
        let article = URL(string: "https://example.com/news/story-1")!
        let unsub = URL(string: "https://example.com/email/unsubscribe?id=99")!
        let verify = URL(string: "https://example.com/auth/verify?token=abc123")!
        let local = URL(string: "http://192.168.1.10/admin")!

        // Contacts mode: allow known contact & outgoing; block unknown sender
        #expect(LinkPreviewService.shouldPrefetch(url: article, isFromMe: false, isKnownContact: true, mode: "contacts") == true)
        #expect(LinkPreviewService.shouldPrefetch(url: article, isFromMe: true, isKnownContact: false, mode: "contacts") == true)
        #expect(LinkPreviewService.shouldPrefetch(url: article, isFromMe: false, isKnownContact: false, mode: "contacts") == false)
        #expect(LinkPreviewService.shouldPrefetch(url: article, isFromMe: true, isKnownContact: true, mode: "off") == false)

        // Sensitive & private network URLs are always blocked
        #expect(LinkPreviewService.shouldPrefetch(url: unsub, isFromMe: true, isKnownContact: true, mode: "all") == false)
        #expect(LinkPreviewService.shouldPrefetch(url: verify, isFromMe: true, isKnownContact: true, mode: "all") == false)
        #expect(LinkPreviewService.shouldPrefetch(url: local, isFromMe: true, isKnownContact: true, mode: "all") == false)

        // OpenGraph HTML extraction & HTML entity decoding
        let html = """
        <html><head>
        <meta property="og:title" content="Mac &amp; Cheese &#39;Recipe&#39;">
        <meta content="Creamy stovetop classic" property="og:description">
        <meta property="og:image" content="/images/hero.jpg">
        <meta property="og:site_name" content="Kitchen Daily">
        </head></html>
        """
        let parsed = LinkPreviewService.parseOpenGraphHTML(html, baseURL: article)
        #expect(parsed.title == "Mac & Cheese 'Recipe'")
        #expect(parsed.description == "Creamy stovetop classic")
        #expect(parsed.siteName == "Kitchen Daily")
        #expect(parsed.imageURL?.absoluteString == "https://example.com/images/hero.jpg")

        // URL detection
        #expect(LinkPreviewService.extractFirstWebURL(from: "Check out https://apple.com/mac right now!")?.absoluteString == "https://apple.com/mac")
    }

    @Test("Jump-to-message selects target conversation, queues jump target, and highlights message")
    @MainActor
    func jumpToMessageState() {
        let state = AppState()
        state.jumpToMessage(id: "msg-42", in: "conv-7")
        #expect(state.selectedConversationId == "conv-7")
        #expect(state.pendingJumpTarget?.conversationId == "conv-7")
        #expect(state.pendingJumpTarget?.messageId == "msg-42")

        state.flashHighlight(messageId: "msg-42")
        #expect(state.highlightedMessageId == "msg-42")
    }

    @Test("PresenceMonitor evaluates Always, Pause When Away, Active Only, screen lock, and manual pause")
    func presenceMonitorDesiredStateRules() {
        // Manual pause overrides all modes
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .always,
            isManuallyPaused: true,
            isScreenLocked: false,
            isDisplayAsleep: false,
            isAppFocused: true,
            idleSeconds: 0,
            awayIdleMinutes: 3,
            pauseOnScreenLock: false,
            backgroundElapsedSeconds: 0,
            backgroundDisconnectSeconds: 15
        ) == .paused(reason: "manual"))

        // Screen lock pauses when enabled, even in Always mode
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .always,
            isManuallyPaused: false,
            isScreenLocked: true,
            isDisplayAsleep: false,
            isAppFocused: true,
            idleSeconds: 0,
            awayIdleMinutes: 3,
            pauseOnScreenLock: true,
            backgroundElapsedSeconds: 0,
            backgroundDisconnectSeconds: 15
        ) == .paused(reason: "screen_locked"))

        // Always mode stays connected when idle if screen lock pause is off
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .always,
            isManuallyPaused: false,
            isScreenLocked: false,
            isDisplayAsleep: false,
            isAppFocused: false,
            idleSeconds: 900,
            awayIdleMinutes: 3,
            pauseOnScreenLock: true,
            backgroundElapsedSeconds: 600,
            backgroundDisconnectSeconds: 15
        ) == .connected)

        // Pause When Away stays connected while active, pauses after idle threshold
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .pauseWhenAway,
            isManuallyPaused: false,
            isScreenLocked: false,
            isDisplayAsleep: false,
            isAppFocused: false,
            idleSeconds: 120,
            awayIdleMinutes: 3,
            pauseOnScreenLock: true,
            backgroundElapsedSeconds: 600,
            backgroundDisconnectSeconds: 15
        ) == .connected)
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .pauseWhenAway,
            isManuallyPaused: false,
            isScreenLocked: false,
            isDisplayAsleep: false,
            isAppFocused: true,
            idleSeconds: 185,
            awayIdleMinutes: 3,
            pauseOnScreenLock: true,
            backgroundElapsedSeconds: 0,
            backgroundDisconnectSeconds: 15
        ) == .paused(reason: "away"))

        // Active Only stays connected while focused or within grace period, then pauses in background
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .activeOnly,
            isManuallyPaused: false,
            isScreenLocked: false,
            isDisplayAsleep: false,
            isAppFocused: false,
            idleSeconds: 2,
            awayIdleMinutes: 3,
            pauseOnScreenLock: true,
            backgroundElapsedSeconds: 8,
            backgroundDisconnectSeconds: 15
        ) == .connected)
        #expect(PresenceMonitor.evaluateDesiredState(
            mode: .activeOnly,
            isManuallyPaused: false,
            isScreenLocked: false,
            isDisplayAsleep: false,
            isAppFocused: false,
            idleSeconds: 2,
            awayIdleMinutes: 3,
            pauseOnScreenLock: true,
            backgroundElapsedSeconds: 16,
            backgroundDisconnectSeconds: 15
        ) == .paused(reason: "background"))
    }

    @Test("Selecting a searched conversation upserts it so detail and right sidebar resolve it")
    @MainActor
    func selectingSearchedConversationResolvesSelectedConversation() {
        let state = AppState()
        let searched = Conversation(
            id: "old-conv-999",
            name: "Jordan Lee",
            previewText: "See you soon",
            lastMessageId: "m-1",
            lastMessageTimestamp: 1_700_000_000_000,
            unread: false,
            unreadCount: 0,
            isGroupChat: false,
            isRcs: true,
            isArchived: true,
            isSpam: false,
            isPinned: false,
            isMuted: false,
            readOnly: false,
            avatarHexColor: nil,
            groupAvatarUrl: nil,
            defaultOutgoingId: nil,
            simNumber: nil,
            participants: [],
            draft: nil
        )
        #expect(state.selectedConversation == nil)
        state.selectConversation(searched)
        #expect(state.selectedConversationId == "old-conv-999")
        #expect(state.selectedConversation?.id == "old-conv-999")
        #expect(state.selectedConversation?.name == "Jordan Lee")
    }

    @Test("Photo bubble sizing preserves portrait and landscape aspect ratios and Google Photos URLs upgrade to high-res")
    func photoSizingAndGooglePhotosURLUpgrade() {
        let portrait = MessageBubbleView.fittedMediaSize(width: 900, height: 1200, maxWidth: 300, maxHeight: 340)
        #expect(portrait.height == 340)
        #expect(portrait.width == 255)

        let landscape = MessageBubbleView.fittedMediaSize(width: 1600, height: 900, maxWidth: 300, maxHeight: 340)
        #expect(landscape.width == 300)
        #expect(landscape.height == 169)

        let thumb = "https://lh3.googleusercontent.com/pw/AP1GczTest123=w240-h240-no"
        #expect(GooglePhotosWebController.upgradeGooglePhotoURL(thumb) == "https://lh3.googleusercontent.com/pw/AP1GczTest123=s2048-no")
        #expect(GooglePhotosWebController.upgradeGooglePhotoURL("https://example.com/photo.jpg") == "https://example.com/photo.jpg")
    }

    @Test("Startup conversation selection remembers last chat, respects none, and picks newest ignoring pins")
    func startupSelectionBehaviorRules() {
        let pinnedOld = Conversation(
            id: "pinned-1", name: "Pinned Group", previewText: "Old", lastMessageId: nil,
            lastMessageTimestamp: 1_700_000_000_000, unread: false, unreadCount: 0,
            isGroupChat: true, isRcs: true, isArchived: false, isSpam: false,
            isPinned: true, isMuted: false, readOnly: false, avatarHexColor: nil,
            groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil, participants: [], draft: nil
        )
        let recentUnpinned = Conversation(
            id: "recent-2", name: "Alex", previewText: "Just now", lastMessageId: nil,
            lastMessageTimestamp: 1_700_000_500_000, unread: true, unreadCount: 1,
            isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
            isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
            groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil, participants: [], draft: nil
        )
        let list = [pinnedOld, recentUnpinned]

        // Remember Last restores the saved conversation if it still exists, otherwise nil (never falls back to pinned!)
        #expect(AppState.resolveStartupConversationId(behavior: .rememberLast, lastSelectedId: "recent-2", conversations: list) == "recent-2")
        #expect(AppState.resolveStartupConversationId(behavior: .rememberLast, lastSelectedId: "deleted-id", conversations: list) == nil)
        #expect(AppState.resolveStartupConversationId(behavior: .rememberLast, lastSelectedId: nil, conversations: list) == nil)

        // None always starts unselected
        #expect(AppState.resolveStartupConversationId(behavior: .none, lastSelectedId: "recent-2", conversations: list) == nil)

        // Most Recent picks the newest message by timestamp, ignoring pinned ordering
        #expect(AppState.resolveStartupConversationId(behavior: .mostRecent, lastSelectedId: "pinned-1", conversations: list) == "recent-2")
    }

    @Test("Sidebar relative date shows Now, elapsed minutes even across midnight, today's time, and short weekday")
    func sidebarRelativeDateFormatting() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        // Monday Dec 7, 2026 at 00:23:00 (23 minutes past midnight)
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 0, minute: 23, second: 0))!

        // 20 seconds ago -> Now
        #expect(ConversationRowView.formatRelativeDate(now.addingTimeInterval(-20), now: now) == "Now")
        // 37 minutes ago (11:46 PM the previous calendar day!) -> "37 min", NOT "Yesterday"
        #expect(ConversationRowView.formatRelativeDate(now.addingTimeInterval(-37 * 60), now: now) == "37 min")
        // 50 minutes ago -> "50 min"
        #expect(ConversationRowView.formatRelativeDate(now.addingTimeInterval(-50 * 60), now: now) == "50 min")
        // 3 hours ago (previous day) -> short weekday ("Sun" / localized weekday, never "Yesterday")
        let threeHoursAgo = ConversationRowView.formatRelativeDate(now.addingTimeInterval(-3 * 3600), now: now)
        #expect(threeHoursAgo != "Yesterday" && !threeHoursAgo.isEmpty)
    }

    @Test("Security and utility hardening: shellQuote, IPv6 SSRF, Google Photos query URLs, extensionless files, and SMS deep links")
    @MainActor
    func securityAndUtilityHardening() {
        // UpdateService.shellQuote neutralizes $, backticks, and single quotes
        let malicious = "/Applications/GMessage$(touch /tmp/pwn)`id`'test'.app"
        let quoted = UpdateService.shellQuote(malicious)
        #expect(quoted == "'/Applications/GMessage$(touch /tmp/pwn)`id`'\\''test'\\''.app'")

        // LinkPreviewService blocks IPv6 private/link-local/loopback/mapped/NAT64 & IPv4 octal/hex/CGNAT & trailing dots while allowing public hosts
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[::1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[0:0:0:0:0:0:0:1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[::0:1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[fe80::1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[fe90::1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[febf::1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[fc00::1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[fd12::1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[::ffff:127.0.0.1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[0:0:0:0:0:ffff:7f00:1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[::127.0.0.1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://[64:ff9b::a00:1]/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://localhost./")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://printer.local./")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://0177.0.0.1/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://0x7f.0.0.1/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "http://100.64.0.1/")!) == false)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "https://[2606:4700:4700::1111]/")!) == true)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "https://fcbarcelona.com/news")!) == true)
        #expect(LinkPreviewService.isSafePublicHTTPURL(URL(string: "https://fdic.gov/resources")!) == true)

        // Google Photos URL upgrade preserves query params like ?authuser=0
        let withQuery = "https://lh3.googleusercontent.com/pw/AP1GczTest123=w240-h240-no?authuser=0"
        #expect(GooglePhotosWebController.upgradeGooglePhotoURL(withQuery) == "https://lh3.googleusercontent.com/pw/AP1GczTest123=s2048-no?authuser=0")

        // Extensionless filenames fall back to MIME type extension rather than returning the whole filename
        #expect(APIClient.fileExtension(for: "image/png", fallbackName: "photo") == "png")
        #expect(APIClient.fileExtension(for: "image/jpeg", fallbackName: "IMG_001.jpg") == "jpg")

        // Multipart filenames escape quotes & backslashes and strip CR/LF
        #expect(APIClient.sanitizeMultipartFilename("6\" Pipe\\test\r\n.jpg") == "6\\\" Pipe\\\\test.jpg")
        #expect(APIClient.sanitizeHeaderValue("image/png\r\nX-Injected: 1") == "image/pngX-Injected: 1")

        // Incoming SMS URL with uppercase scheme & body pre-fills matching conversation draft
        let state = AppState()
        state.conversations = [
            Conversation(
                id: "c-sms", name: "Alex", previewText: "", lastMessageId: nil,
                lastMessageTimestamp: 1_700_000_000_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p1", firstName: "Alex", fullName: "Alex", phoneNumber: "+14155550199", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            )
        ]
        state.handleIncomingURL(URL(string: "SMS:+14155550199?body=Hello%20World")!)
        #expect(state.selectedConversationId == "c-sms")
        #expect(state.drafts["c-sms"] == "Hello World")
    }

    @Test("New Message contact search includes active conversation contacts and group participants")
    @MainActor
    func conversationContactsSearchableInNewMessage() {
        let state = AppState()
        state.conversations = [
            Conversation(
                id: "c-wifey", name: "Wifey", previewText: "See you soon", lastMessageId: "m1",
                lastMessageTimestamp: 1_700_000_200_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
                isPinned: true, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-me", firstName: "Me", fullName: "Me", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true),
                    Participant(id: "p-wifey", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+14155551234", formattedNumber: "(415) 555-1234", avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            ),
            Conversation(
                id: "c-group", name: "Family", previewText: "Dinner?", lastMessageId: "m2",
                lastMessageTimestamp: 1_700_000_100_000, unread: false, unreadCount: 0,
                isGroupChat: true, isRcs: true, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-me", firstName: "Me", fullName: "Me", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true),
                    Participant(id: "p-mom", firstName: "Mom", fullName: "Mom", phoneNumber: "+14155559876", formattedNumber: "(415) 555-9876", avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            ),
            Conversation(
                id: "c-spam", name: "Wifey Spam", previewText: "Buy now", lastMessageId: "m3",
                lastMessageTimestamp: 1_700_000_050_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: false, isArchived: false, isSpam: true,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-spam", firstName: "Wifey Spam", fullName: "Wifey Spam", phoneNumber: "+14155559999", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            )
        ]

        let wifeyHits = state.searchableConversationContacts(matching: "wifey")
        #expect(wifeyHits.count == 1)
        #expect(wifeyHits.first?.name == "Wifey")
        #expect(wifeyHits.first?.phoneNumber == "+14155551234")

        let momHits = state.searchableConversationContacts(matching: "mom")
        #expect(momHits.count == 1)
        #expect(momHits.first?.name == "Mom")

        // Typing indicator resolves raw phone numbers to conversation/participant names instead of showing raw numbers
        let wifeyTyping = state.resolvedTypingName(for: TypingEventPayload(
            conversationId: "c-wifey", participantId: nil, participant: "+14155551234", isTyping: true
        ))
        #expect(wifeyTyping == "Wifey")

        let momGroupTyping = state.resolvedTypingName(for: TypingEventPayload(
            conversationId: "c-group", participantId: nil, participant: "+14155559876", isTyping: true
        ))
        #expect(momGroupTyping == "Mom")

        let unknownTyping = state.resolvedTypingName(for: TypingEventPayload(
            conversationId: "c-unknown", participantId: nil, participant: "+18015550000", isTyping: true
        ))
        #expect(unknownTyping == "")
    }

    @Test("Live AppKit UI: clicking sidebar conversations selects them and moves keyboard focus to composer")
    @MainActor
    func sidebarClickSelectsAndFocusesComposerInLiveWindow() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()

        let state = AppState()
        state.isStartingCore = false
        state.conversations = [
            Conversation(
                id: "c-wifey", name: "Wifey", previewText: "See you soon", lastMessageId: "m1",
                lastMessageTimestamp: 1_700_000_300_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
                isPinned: true, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-me", firstName: "Me", fullName: "Me", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true),
                    Participant(id: "p-wifey", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+14155551234", formattedNumber: "(415) 555-1234", avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            ),
            Conversation(
                id: "c-alex", name: "Alex Chen", previewText: "Lunch tomorrow?", lastMessageId: "m2",
                lastMessageTimestamp: 1_700_000_200_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-me", firstName: "Me", fullName: "Me", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true),
                    Participant(id: "p-alex", firstName: "Alex", fullName: "Alex Chen", phoneNumber: "+14155552222", formattedNumber: "(415) 555-2222", avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            ),
            Conversation(
                id: "c-mom", name: "Mom", previewText: "Call me later", lastMessageId: "m3",
                lastMessageTimestamp: 1_700_000_100_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: false, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-me", firstName: "Me", fullName: "Me", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true),
                    Participant(id: "p-mom", firstName: "Mom", fullName: "Mom", phoneNumber: "+14155553333", formattedNumber: "(415) 555-3333", avatarHexColor: nil, contactId: nil, isMe: false)
                ],
                draft: nil
            )
        ]

        final class KeyableTestWindow: NSWindow {
            override var canBecomeKey: Bool { true }
            override var canBecomeMain: Bool { true }
            override var isKeyWindow: Bool { true }
            override var isMainWindow: Bool { true }
        }

        let window = KeyableTestWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1080, height: 720),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(rootView: MainSplitView(state: state))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        func pump(_ duration: TimeInterval = 0.12) async {
            let ms = Int(duration * 1000)
            try? await Task.sleep(for: .milliseconds(max(ms, 20)))
            drainRunLoopSync()
        }

        func allDescendants(of view: NSView) -> [NSView] {
            var out: [NSView] = [view]
            for sub in view.subviews {
                out.append(contentsOf: allDescendants(of: sub))
            }
            return out
        }

        func findRowAnchor(_ convId: String) -> NSView? {
            allDescendants(of: hosting).first(where: { $0.identifier?.rawValue == "sidebar-row-\(convId)" })
        }

        func rowFrameInWindow(_ convId: String) -> NSRect? {
            guard let anchor = findRowAnchor(convId) else { return nil }
            return anchor.convert(anchor.bounds, to: nil)
        }

        func findComposerTextView() -> NSTextView? {
            allDescendants(of: hosting)
                .compactMap { $0 as? NSTextView }
                .first(where: { !$0.isFieldEditor && $0.isEditable })
        }

        func clickRow(_ convId: String) {
            guard let rect = rowFrameInWindow(convId) else {
                Issue.record("Sidebar row anchor not found for \(convId)")
                return
            }
            let ptInWindow = NSPoint(x: rect.midX, y: rect.midY)
            let ts = ProcessInfo.processInfo.systemUptime
            guard let down = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: ptInWindow,
                modifierFlags: [],
                timestamp: ts,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            ), let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: ptInWindow,
                modifierFlags: [],
                timestamp: ts + 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0.0
            ) else { return }

            let hit = window.contentView?.hitTest(ptInWindow)
            #expect(hit != nil)
            window.sendEvent(down)
            window.sendEvent(up)
        }

        func assertNoSidebarRowOverlap(_ orderedIds: [String], label: String) {
            var prev: (id: String, rect: NSRect)?
            for id in orderedIds {
                guard let rect = rowFrameInWindow(id) else {
                    Issue.record("[\(label)] Missing rendered sidebar row for \(id)")
                    return
                }
                #expect(rect.height >= 48 && rect.height <= 80, "[\(label)] Unexpected row height \(rect.height) for \(id)")
                if let p = prev {
                    // In AppKit window coords (y=0 at bottom), each subsequent row sits strictly BELOW the previous row.
                    #expect(rect.maxY <= p.rect.minY + 0.5, "[\(label)] Row \(id) (maxY=\(rect.maxY)) overlaps above row \(p.id) (minY=\(p.rect.minY))!")
                }
                prev = (id, rect)
            }
        }

        await pump(0.25)
        assertNoSidebarRowOverlap(["c-wifey", "c-alex", "c-mom"], label: "initial")

        // 1. Click first conversation ("Wifey") — must select AND focus composer
        let wifeyRowHeightBeforeDraft = rowFrameInWindow("c-wifey")?.height ?? 0
        clickRow("c-wifey")
        await pump(0.25)
        #expect(state.selectedConversationId == "c-wifey")
        let composer1 = findComposerTextView()
        #expect(composer1 != nil)
        #expect(window.firstResponder === composer1)

        // Type directly into the focused composer without clicking it — row height must NOT shift
        composer1?.insertText("Hey love", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pump(0.1)
        #expect(state.drafts["c-wifey"] == "Hey love")
        let wifeyRowHeightWithDraft = rowFrameInWindow("c-wifey")?.height ?? 0
        #expect(abs(wifeyRowHeightBeforeDraft - wifeyRowHeightWithDraft) < 0.5)

        // 2. Click second conversation ("Alex Chen") — must switch selection AND focus Alex's composer
        clickRow("c-alex")
        await pump(0.25)
        #expect(state.selectedConversationId == "c-alex")
        let composer2 = findComposerTextView()
        #expect(composer2 != nil)
        #expect(window.firstResponder === composer2)

        composer2?.insertText("Sure, noon works", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pump(0.05)
        #expect(state.drafts["c-alex"] == "Sure, noon works")
        #expect(state.drafts["c-wifey"] == "Hey love")

        // 3. Click third conversation ("Mom") — must switch selection AND focus Mom's composer
        clickRow("c-mom")
        await pump(0.25)
        #expect(state.selectedConversationId == "c-mom")
        let composer3 = findComposerTextView()
        #expect(composer3 != nil)
        #expect(window.firstResponder === composer3)

        // 4. Move focus away from composer, then re-click the already-selected row ("Mom")
        window.makeFirstResponder(nil)
        await pump(0.05)
        #expect(window.firstResponder !== composer3)
        clickRow("c-mom")
        await pump(0.25)
        #expect(state.selectedConversationId == "c-mom")
        #expect(window.firstResponder === composer3)

        // 5. Click back to first conversation ("Wifey") — draft preserved, composer focused, caret at end
        clickRow("c-wifey")
        await pump(0.25)
        #expect(state.selectedConversationId == "c-wifey")
        let composer1Again = findComposerTextView()
        #expect(composer1Again != nil)
        #expect(window.firstResponder === composer1Again)
        #expect(composer1Again?.string == "Hey love")
        #expect(composer1Again?.selectedRange() == NSRange(location: 8, length: 0))

        // 6. Clicking Reply on a message moves focus back into the composer
        window.makeFirstResponder(nil)
        await pump(0.05)
        state.replyingTo = Message(
            id: "m1", tmpId: nil, conversationId: "c-wifey",
            senderId: "p-wifey", senderName: "Wifey", senderNumber: "+14155551234",
            isFromMe: false, timestamp: 1_700_000_300_000, text: "See you soon",
            subject: nil, status: "incoming", statusText: nil, isRcs: true,
            isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
            linkPreview: nil, otpCode: nil
        )
        await pump(0.2)
        #expect(window.firstResponder === composer1Again)
        state.replyingTo = nil

        // 7. When in-thread search or a modal sheet is open, composer must NOT steal focus
        state.showInThreadSearch = true
        await pump(0.15)
        state.requestComposerFocus()
        await pump(0.15)
        #expect(window.firstResponder !== composer1Again)
        state.showInThreadSearch = false

        state.showNewConversationSheet = true
        window.makeFirstResponder(nil)
        await pump(0.05)
        state.requestComposerFocus()
        await pump(0.15)
        #expect(window.firstResponder !== composer1Again)
        state.showNewConversationSheet = false

        // 8. Sidebar filter switching (Unread -> All) keeps conversations intact and selectable
        state.sidebarFilter = .unread
        await pump(0.1)
        #expect(state.filteredConversations.isEmpty)
        state.sidebarFilter = .inbox
        await pump(0.15)
        #expect(state.filteredConversations.count == 3)
        clickRow("c-alex")
        await pump(0.25)
        #expect(state.selectedConversationId == "c-alex")
        let composerAlexAfterFilter = findComposerTextView()
        #expect(composerAlexAfterFilter != nil)
        #expect(window.firstResponder === composerAlexAfterFilter)
        #expect(composerAlexAfterFilter?.string == "Sure, noon works")

        // 9. Typing in composer of an unread conversation marks it read
        if let idx = state.conversations.firstIndex(where: { $0.id == "c-alex" }) {
            state.conversations[idx].unread = true
            state.conversations[idx].unreadCount = 2
        }
        composerAlexAfterFilter?.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pump(0.1)
        #expect(state.conversations.first(where: { $0.id == "c-alex" })?.unread == false)
        #expect(state.conversations.first(where: { $0.id == "c-alex" })?.unreadCount == 0)

        // 10. Explicit chat interaction marks an unread thread read (and clears manual unread protection)
        if let idx = state.conversations.firstIndex(where: { $0.id == "c-alex" }) {
            state.conversations[idx].unread = true
            state.conversations[idx].unreadCount = 1
        }
        state.handleExplicitChatInteraction(for: "c-alex")
        await pump(0.1)
        #expect(state.conversations.first(where: { $0.id == "c-alex" })?.unread == false)
        #expect(state.conversations.first(where: { $0.id == "c-alex" })?.unreadCount == 0)

        // 11. Dynamic reorder stress test (regression for NSOutlineView -16pt row overlap bug):
        // Add more conversations with 2-line previews, then bump the bottom one to the top of Messages.
        let extraConvs: [Conversation] = [
            Conversation(
                id: "c-34698", name: "34698", previewText: "Intermountain Health: Action Needed. This is a reminder about your payment.",
                lastMessageId: "m4", lastMessageTimestamp: 1_700_000_090_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: false, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: "#F97316",
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil, participants: [], draft: nil
            ),
            Conversation(
                id: "c-gotham", name: "Gotham City", previewText: "He's doing well! I'm sitting across from him right now and he says hi.",
                lastMessageId: "m5", lastMessageTimestamp: 1_700_000_080_000, unread: false, unreadCount: 0,
                isGroupChat: true, isRcs: true, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: "#22C55E",
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil, participants: [], draft: nil
            ),
            Conversation(
                id: "c-gemini", name: "Gemini", previewText: "Intermountain Health payment reminder for your upcoming visit",
                lastMessageId: "m6", lastMessageTimestamp: 1_700_000_050_000, unread: false, unreadCount: 0,
                isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
                isPinned: false, isMuted: false, readOnly: false, avatarHexColor: "#3B82F6",
                groupAvatarUrl: nil, defaultOutgoingId: nil, simNumber: nil, participants: [], draft: nil
            ),
        ]
        state.conversations.append(contentsOf: extraConvs)
        await pump(0.15)
        assertNoSidebarRowOverlap(["c-wifey", "c-alex", "c-mom", "c-34698", "c-gotham", "c-gemini"], label: "before-reorder")

        // Simulate Gemini receiving a brand-new message and jumping to the very top of Messages
        if let idx = state.conversations.firstIndex(where: { $0.id == "c-gemini" }) {
            state.conversations[idx].lastMessageTimestamp = 1_700_000_400_000
            state.conversations[idx].previewText = "Intermountain Health payment reminder — just arrived!"
        }
        state.conversations.sort {
            if $0.isPinned != $1.isPinned { return $0.isPinned && !$1.isPinned }
            return $0.lastMessageTimestamp > $1.lastMessageTimestamp
        }
        state.selectConversation("c-gemini")
        await pump(0.2)
        assertNoSidebarRowOverlap(["c-wifey", "c-gemini", "c-alex", "c-mom", "c-34698", "c-gotham"], label: "after-reorder")

        // 12. Hovering a row reveals the "..." menu above the click overlay without leaking hover to neighbors
        if let row34698 = findRowAnchor("c-34698"),
           let enterEvent = NSEvent.enterExitEvent(
                with: .mouseEntered,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 10,
                trackingNumber: 1,
                userData: nil
           ) {
            row34698.mouseEntered(with: enterEvent)
            await pump(0.1)
            if let rect = rowFrameInWindow("c-34698") {
                // Click point over the bottom-right "..." menu slot should hit the menu button (not InteractionView)
                let menuPt = NSPoint(x: rect.maxX - 18, y: rect.minY + 22)
                let menuHit = window.contentView?.hitTest(menuPt)
                #expect(menuHit !== row34698, "Hover '...' menu must sit above the row click overlay")
            }
        }

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            let sidebarCrop = NSRect(x: 0, y: 0, width: 315, height: 720)
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: sidebarCrop) {
                hosting.cacheDisplay(in: sidebarCrop, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("sidebar-reorder.png"))
                }
            }
        }
    }

    @Test("Reaction hover attribution resolves You, group participants, sender fallback, 1:1 fallback, and hides raw IDs")
    @MainActor
    func reactionAttributionResolvesParticipantsAndTooltipSummary() {
        let state = AppState()
        let groupConv = Conversation(
            id: "c-fam", name: "Family", previewText: "Sounds grand", lastMessageId: "m1",
            lastMessageTimestamp: 1_700_000_200_000, unread: false, unreadCount: 0,
            isGroupChat: true, isRcs: false, isArchived: false, isSpam: false,
            isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
            groupAvatarUrl: nil, defaultOutgoingId: "p-me", simNumber: nil,
            participants: [
                Participant(id: "p-me", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true),
                Participant(id: "p-mike", firstName: "Mike", fullName: "Mike Meyers", phoneNumber: "+14155551111", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false),
                Participant(id: "p-wifey", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+14155552222", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false)
            ],
            draft: nil
        )
        let dmConv = Conversation(
            id: "c-dm", name: "Alex Chen", previewText: "Hi", lastMessageId: "m2",
            lastMessageTimestamp: 1_700_000_100_000, unread: false, unreadCount: 0,
            isGroupChat: false, isRcs: true, isArchived: false, isSpam: false,
            isPinned: false, isMuted: false, readOnly: false, avatarHexColor: nil,
            groupAvatarUrl: nil, defaultOutgoingId: "p-me", simNumber: nil,
            participants: [
                Participant(id: "p-me", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+14155550000", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: true)
            ],
            draft: nil
        )
        state.conversations = [groupConv, dmConv]
        // Message sender fallback for a participant missing from conversation.participants
        state.messagesByConversation["c-fam"] = [
            Message(
                id: "m-missy", tmpId: nil, conversationId: "c-fam",
                senderId: "p-missy", senderName: "Missy Miller", senderNumber: "+14155553333",
                isFromMe: false, timestamp: 1_700_000_150_000, text: "Hi",
                subject: nil, status: "incoming", statusText: nil, isRcs: false,
                isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
                linkPreview: nil, otpCode: nil
            )
        ]

        let qReaction = Reaction(emoji: "❓", participantIds: ["p-mike"])
        #expect(state.resolvedReactorNames(for: qReaction, in: groupConv) == ["Mike Meyers"])

        let multiReaction = Reaction(emoji: "❤️", participantIds: ["p-wifey", "p-me", "p-missy", "p-wifey"])
        #expect(state.resolvedReactorNames(for: multiReaction, in: groupConv) == ["You", "Wifey", "Missy Miller"])

        let unknownGroupReaction = Reaction(emoji: "👍", participantIds: ["987654"])
        #expect(state.resolvedReactorNames(for: unknownGroupReaction, in: groupConv) == ["Someone"])

        let dmReaction = Reaction(emoji: "😂", participantIds: ["999"])
        #expect(state.resolvedReactorNames(for: dmReaction, in: dmConv) == ["Alex Chen"])

        let summary = state.reactionTooltipSummary(for: [qReaction, multiReaction], in: groupConv)
        #expect(summary == "❓ Mike Meyers\n❤️ You, Wifey, Missy Miller")
    }

    @Test("Inline blur preview paths yield to remote media/thumbnail IDs while real local files stay local")
    func inlinePreviewDetectionPrefersRemoteMedia() {
        let inlineWithRemoteThumb = MediaAttachment(
            mediaId: "",
            thumbnailMediaId: "d92a4188/thumb123",
            fileName: "IMG_3557.heic",
            mimeType: "image/heic",
            size: 2_353_561,
            width: 4284,
            height: 5712,
            decryptionKeyB64: nil,
            thumbKeyB64: "abc==",
            localPath: "/tmp/media/inline_a6dcee6454d6e2e51899f480.heic",
            actionMessageId: "110540"
        )
        #expect(inlineWithRemoteThumb.isInlinePreviewPath == true)
        #expect(inlineWithRemoteThumb.hasRemoteMedia == true)

        let inlineOnly = MediaAttachment(
            mediaId: "inline_a6dcee6454d6e2e51899f480",
            thumbnailMediaId: nil,
            fileName: "photo.jpg",
            mimeType: "image/jpeg",
            size: 2800,
            width: 60,
            height: 80,
            decryptionKeyB64: nil,
            thumbKeyB64: nil,
            localPath: "/tmp/media/inline_a6dcee6454d6e2e51899f480.jpg",
            actionMessageId: nil
        )
        #expect(inlineOnly.isInlinePreviewPath == true)
        #expect(inlineOnly.hasRemoteMedia == false)

        let outgoingLocalPhoto = MediaAttachment(
            mediaId: "",
            thumbnailMediaId: nil,
            fileName: "vacation.jpg",
            mimeType: "image/jpeg",
            size: 1_200_000,
            width: 2048,
            height: 1536,
            decryptionKeyB64: nil,
            thumbKeyB64: nil,
            localPath: "/tmp/media/sent_12345.jpg",
            actionMessageId: nil
        )
        #expect(outgoingLocalPhoto.isInlinePreviewPath == false)
        #expect(outgoingLocalPhoto.hasRemoteMedia == false)
    }

    @Test("EmojiCatalog search, Slack :shortcode: detection, and exact auto-conversion")
    func emojiCatalogAndShortcodeAutocomplete() {
        // 1. :grim ranks grimacing first and includes pouting variants
        let grimMatches = EmojiCatalog.search("grim", limit: 6)
        #expect(grimMatches.first?.emoji == "😬")
        #expect(grimMatches.first?.shortcode == "grimacing")
        #expect(grimMatches.contains(where: { $0.shortcode == "woman-pouting" }))

        // 2. Slack aliases (+1, thumbs-up, thumbs_up, tada) all resolve cleanly
        #expect(EmojiCatalog.search("+1", limit: 3).first?.emoji == "👍")
        #expect(EmojiCatalog.search("thumbs-up", limit: 3).first?.emoji == "👍")
        #expect(EmojiCatalog.search("tada", limit: 3).first?.emoji == "🎉")

        // 3. Active :shortcode detection handles word boundaries and ignores URLs / times / 1-char queries
        let startMatch = EmojiCatalog.activeShortcodeQuery(in: ":grim", cursorUTF16: 5)
        #expect(startMatch?.query == "grim")
        #expect(startMatch?.rangeUTF16 == NSRange(location: 0, length: 5))

        let midMatch = EmojiCatalog.activeShortcodeQuery(in: "uh oh :grim", cursorUTF16: 11)
        #expect(midMatch?.query == "grim")
        #expect(midMatch?.rangeUTF16 == NSRange(location: 6, length: 5))

        let parenMatch = EmojiCatalog.activeShortcodeQuery(in: "(:joy", cursorUTF16: 5)
        #expect(parenMatch?.query == "joy")
        #expect(parenMatch?.rangeUTF16 == NSRange(location: 1, length: 4))

        #expect(EmojiCatalog.activeShortcodeQuery(in: ":g", cursorUTF16: 2) == nil)
        #expect(EmojiCatalog.activeShortcodeQuery(in: "https://example", cursorUTF16: 15) == nil)
        #expect(EmojiCatalog.activeShortcodeQuery(in: "at 4:30pm", cursorUTF16: 9) == nil)
        #expect(EmojiCatalog.activeShortcodeQuery(in: "hello :grim ", cursorUTF16: 12) == nil)

        // 4. Completed :shortcode: auto-conversion
        let exact = EmojiCatalog.exactShortcodeBeforeCursor(in: "well :grimacing:", cursorUTF16: 16)
        #expect(exact?.entry.emoji == "😬")
        #expect(exact?.rangeUTF16 == NSRange(location: 5, length: 11))

        let exactAlias = EmojiCatalog.exactShortcodeBeforeCursor(in: ":+1:", cursorUTF16: 4)
        #expect(exactAlias?.entry.emoji == "👍")
        #expect(exactAlias?.rangeUTF16 == NSRange(location: 0, length: 4))

        #expect(EmojiCatalog.exactShortcodeBeforeCursor(in: "10:30:00", cursorUTF16: 6) == nil)
        #expect(EmojiCatalog.exactShortcodeBeforeCursor(in: ":not_a_real_emoji:", cursorUTF16: 18) == nil)
    }

    @Test("Live AppKit UI: :shortcode: autocomplete renders above composer without clipping and accepts Tab/Down/Up/closing colon")
    @MainActor
    func liveAppKitEmojiAutocompleteLayoutAndTabInsert() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let state = AppState()
        let conv = Conversation(
            id: "c-emoji",
            name: "Alex Chen",
            previewText: "See you soon",
            lastMessageId: "m-1",
            lastMessageTimestamp: 1_700_000_200_000,
            unread: false,
            unreadCount: 0,
            isGroupChat: false,
            isRcs: true,
            isArchived: false,
            isSpam: false,
            isPinned: false,
            isMuted: false,
            readOnly: false,
            avatarHexColor: "#3B82F6",
            groupAvatarUrl: nil,
            defaultOutgoingId: nil,
            simNumber: nil,
            participants: [
                Participant(id: "p-alex", firstName: "Alex", fullName: "Alex Chen", phoneNumber: "+14155551234", formattedNumber: "(415) 555-1234", avatarHexColor: nil, contactId: nil, isMe: false)
            ],
            draft: nil
        )
        state.conversations = [conv]
        state.selectedConversationId = conv.id
        state.messagesByConversation[conv.id] = [
            Message(
                id: "m-1", tmpId: nil, conversationId: conv.id,
                senderId: "p-alex", senderName: "Alex Chen", senderNumber: "+14155551234",
                isFromMe: false, timestamp: 1_700_000_200_000, text: "Hey! Ready for lunch?",
                subject: nil, status: "incoming", statusText: nil, isRcs: true,
                isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
                linkPreview: nil, otpCode: nil
            )
        ]

        let rootView = ChatDetailView(state: state, conversation: conv)
            .frame(width: 760, height: 520)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 760, height: 520)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 760, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        func pump(_ duration: TimeInterval = 0.12) async {
            let ms = Int(duration * 1000)
            try? await Task.sleep(for: .milliseconds(max(ms, 20)))
            drainRunLoopSync()
        }

        func findView<T: NSView>(in root: NSView, matching predicate: (T) -> Bool = { _ in true }) -> T? {
            if let match = root as? T, predicate(match) { return match }
            for sub in root.subviews {
                if let found: T = findView(in: sub, matching: predicate) { return found }
            }
            return nil
        }

        func findPopupWindowFrame() -> NSRect? {
            guard let anchor: NSView = findView(in: hosting, matching: { $0.identifier?.rawValue == "emoji-autocomplete-popup" }) else {
                return nil
            }
            return anchor.convert(anchor.bounds, to: nil)
        }

        await pump(0.2)

        guard let composer: NSTextView = findView(in: hosting, matching: { !$0.isFieldEditor }) else {
            Issue.record("Composer NSTextView not found")
            return
        }
        window.makeFirstResponder(composer)
        await pump(0.05)

        // 1. Type "uh oh :grim" into the live composer
        composer.insertText("uh oh :grim", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pump(0.2)

        let composerRect = composer.convert(composer.bounds, to: nil)
        let plusButton: NSView? = findView(in: hosting, matching: { $0.identifier?.rawValue == "composer-attachment-button" })
        #expect(plusButton != nil, "Attachment '+' button anchor should be present in composer")
        if let plusButton {
            let plusRect = plusButton.convert(plusButton.bounds, to: nil)
            #expect(abs(plusRect.width - 28) < 0.5 && abs(plusRect.height - 28) < 0.5, "Attachment '+' button must stay 28x28, got \(plusRect.size)")
            #expect(abs(plusRect.midY - composerRect.midY) <= 2.5, "Attachment '+' button (midY=\(plusRect.midY)) must vertically align with composer pill (midY=\(composerRect.midY))")
        }
        let popupRect = findPopupWindowFrame()
        #expect(popupRect != nil, "Emoji autocomplete popup should appear when typing :grim")
        if let popupRect {
            // In AppKit window coordinates (origin bottom-left), popup must sit STRICTLY ABOVE composer
            // and completely inside the window bounds (never clipped off the bottom!).
            #expect(popupRect.minY >= composerRect.maxY, "Popup minY (\(popupRect.minY)) must be >= composer maxY (\(composerRect.maxY))")
            #expect(popupRect.maxY <= window.contentLayoutRect.height, "Popup must fit inside window height")
            #expect(popupRect.minX >= 0 && popupRect.maxX <= window.contentLayoutRect.width)
            #expect(popupRect.height > 100, "Popup should render all matching rows without clipping (height=\(popupRect.height))")
        }

        // Optional visual verification snapshot when GMESSAGE_TEST_SCREENSHOT_DIR is set
        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("emoji-autocomplete.png"))
                }
            }
            let composerCrop = NSRect(x: 0, y: hosting.bounds.height - 76, width: hosting.bounds.width, height: 76)
            if let cRep = hosting.bitmapImageRepForCachingDisplay(in: composerCrop) {
                hosting.cacheDisplay(in: composerCrop, to: cRep)
                if let png = cRep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("composer-bar.png"))
                }
            }
            // Also render EmojiPickerView snapshot on a realistic dark popover surface
            let pickerRoot = EmojiPickerView(onSelect: { _ in })
                .background(Color(nsColor: .windowBackgroundColor))
            let pickerHost = NSHostingView(rootView: pickerRoot)
            pickerHost.frame = NSRect(x: 0, y: 0, width: 344, height: 396)
            let pickerWin = NSWindow(
                contentRect: pickerHost.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            pickerWin.appearance = NSAppearance(named: .darkAqua)
            pickerWin.backgroundColor = .windowBackgroundColor
            pickerWin.contentView = pickerHost
            pickerWin.orderFront(nil)
            await pump(0.15)
            if let pRep = pickerHost.bitmapImageRepForCachingDisplay(in: pickerHost.bounds) {
                pickerHost.cacheDisplay(in: pickerHost.bounds, to: pRep)
                if let png = pRep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("emoji-picker.png"))
                }
            }
            pickerWin.orderOut(nil)
        }

        // 2. Send a real Tab NSEvent through NSWindow.sendEvent — must replace :grim with 😬 + space (NOT insert \t!)
        let tabEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        ))
        window.sendEvent(tabEvent)
        for _ in 0..<10 {
            await pump(0.05)
            if composer.string == "uh oh 😬 " && findPopupWindowFrame() == nil {
                break
            }
        }
        #expect(composer.string == "uh oh 😬 ", "Tab must replace :grim with 😬 + space, got: \(composer.string)")
        #expect(findPopupWindowFrame() == nil, "Popup must dismiss after accepting suggestion")

        // 3. Typing a completed :+1: auto-converts immediately on closing colon with trailing space
        composer.insertText(":+1:", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pump(0.12)
        #expect(composer.string == "uh oh 😬 👍 ", "Completed :+1: must auto-convert to 👍 + space, got: \(composer.string)")
    }

    @Test("Live AppKit UI: video attachments extract poster frames, format duration, build .mp4 URLs, and render inline video preview")
    @MainActor
    func liveAppKitVideoPreviewAndInlinePlayback() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        // 1. Duration formatting & video media URL container extension
        #expect(VideoPreviewLoader.formatDuration(2.1) == "0:02")
        #expect(VideoPreviewLoader.formatDuration(65) == "1:05")
        #expect(VideoPreviewLoader.formatDuration(3723) == "1:02:03")

        let ep = CoreEndpoint(baseURL: URL(string: "http://127.0.0.1:45555")!, token: "tok")
        let api = APIClient(endpoint: ep)
        let remoteVid = MediaAttachment(
            mediaId: "c304a538/737AAZit",
            thumbnailMediaId: nil,
            fileName: "IMG_3644.mp4",
            mimeType: "video/mp4",
            size: 40_806_847,
            width: 720,
            height: 1280,
            decryptionKeyB64: "abc+def=",
            thumbKeyB64: nil,
            localPath: nil,
            actionMessageId: "111052"
        )
        let vidURL = try #require(api.mediaURL(for: remoteVid, thumbnail: false))
        #expect(vidURL.path.hasSuffix("/api/media/video.mp4"), "Video URL must include .mp4 path extension for AVURLAsset, got \(vidURL.absoluteString)")

        // 2. Synthesize a real portrait H.264 MP4 clip on disk (360x640, 2 seconds) with a vivid gradient + sun scene
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("GMessageVideoTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let mp4URL = tmpDir.appendingPathComponent("IMG_3644.mp4")

        try await Self.writeSampleMP4(to: mp4URL, width: 360, height: 640, frames: 30, fps: 15)

        // 3. Extract poster preview & verify real frame, duration, and portrait dimensions
        VideoPreviewCache.shared.clear()
        let extracted = try #require(await VideoPreviewLoader.extractPreview(from: mp4URL))
        #expect(extracted.thumbnail.size.width > 100 && extracted.thumbnail.size.height > 100)
        #expect(extracted.naturalSize?.width == 360 && extracted.naturalSize?.height == 640)
        let dur = try #require(extracted.durationSeconds)
        #expect(dur >= 1.5 && dur <= 2.5)

        // 4. Render a live ChatDetailView with the portrait video attachment (matching Wifey chat)
        let state = AppState()
        let videoAtt = MediaAttachment(
            mediaId: "local-vid-test-1",
            thumbnailMediaId: nil,
            fileName: "IMG_3644.mp4",
            mimeType: "video/mp4",
            size: 2_548_573,
            width: 360,
            height: 640,
            decryptionKeyB64: nil,
            thumbKeyB64: nil,
            localPath: mp4URL.path,
            actionMessageId: nil
        )
        let conv = Conversation(
            id: "c-wifey-vid",
            name: "Wifey",
            previewText: "🎥 Video",
            lastMessageId: "m-vid-2",
            lastMessageTimestamp: 1_700_000_250_000,
            unread: false,
            unreadCount: 0,
            isGroupChat: false,
            isRcs: true,
            isArchived: false,
            isSpam: false,
            isPinned: true,
            isMuted: false,
            readOnly: false,
            avatarHexColor: "#EAB308",
            groupAvatarUrl: nil,
            defaultOutgoingId: nil,
            simNumber: nil,
            participants: [
                Participant(id: "p-wifey", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+14155551234", formattedNumber: "(415) 555-1234", avatarHexColor: nil, contactId: nil, isMe: false)
            ],
            draft: nil
        )
        state.conversations = [conv]
        state.selectedConversationId = conv.id
        state.messagesByConversation[conv.id] = [
            Message(
                id: "m-vid-1", tmpId: nil, conversationId: conv.id,
                senderId: "p-wifey", senderName: "Wifey", senderNumber: "+14155551234",
                isFromMe: false, timestamp: 1_700_000_200_000, text: "",
                subject: nil, status: "incoming", statusText: nil, isRcs: true,
                isSystem: false, attachments: [videoAtt], reactions: nil, replyTo: nil,
                linkPreview: nil, otpCode: nil
            ),
            Message(
                id: "m-vid-2", tmpId: nil, conversationId: conv.id,
                senderId: "p-wifey", senderName: "Wifey", senderNumber: "+14155551234",
                isFromMe: false, timestamp: 1_700_000_250_000, text: "Look how cute this video is!",
                subject: nil, status: "incoming", statusText: nil, isRcs: true,
                isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
                linkPreview: nil, otpCode: nil
            ),
        ]

        let rootView = ChatDetailView(state: state, conversation: conv)
            .frame(width: 640, height: 560)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 560)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func findView<T: NSView>(in root: NSView, matching predicate: (T) -> Bool = { _ in true }) -> T? {
            if let match = root as? T, predicate(match) { return match }
            for sub in root.subviews {
                if let found: T = findView(in: sub, matching: predicate) { return found }
            }
            return nil
        }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.02) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        // Wait for async thumbnail load & SwiftUI layout
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(50))
            drainRunLoopSync(0.02)
            if VideoPreviewCache.shared.entry(for: VideoPreviewLoader.cacheKey(for: videoAtt)) != nil {
                break
            }
        }
        try? await Task.sleep(for: .milliseconds(150))
        drainRunLoopSync(0.03)

        let videoCard: NSView? = findView(in: hosting, matching: { $0.identifier?.rawValue == "video-card-\(videoAtt.id)" })
        #expect(videoCard != nil, "Video preview card must render in chat timeline")
        if let videoCard {
            let rect = videoCard.convert(videoCard.bounds, to: nil)
            // Portrait 360x640 fitted to max 300x340 -> 191x340
            #expect(rect.height > rect.width, "Portrait video card must preserve portrait aspect ratio, got \(rect.size)")
            #expect(rect.height >= 300 && rect.height <= 345, "Expected fitted portrait height ~340, got \(rect.height)")
            #expect(rect.width >= 180 && rect.width <= 205, "Expected fitted portrait width ~191, got \(rect.width)")
        }

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("video-preview.png"))
                }
            }
        }
    }

    private static func writeSampleMP4(to url: URL, width: Int, height: Int, frames: Int, fps: Int32) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let cs = CGColorSpaceCreateDeviceRGB()
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, nil, &pb)
            guard let pixelBuffer = pb else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer),
               let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: cs,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
               ) {
                // Vivid sunset sky gradient + golden sun + horizon hills so the extracted poster frame is unmistakably rich
                let colors = [
                    CGColor(red: 0.14, green: 0.25, blue: 0.56, alpha: 1.0),
                    CGColor(red: 0.85, green: 0.42, blue: 0.28, alpha: 1.0),
                    CGColor(red: 0.98, green: 0.78, blue: 0.36, alpha: 1.0),
                ] as CFArray
                if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.55, 1.0]) {
                    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: 0, y: 0), options: [])
                }
                let sunY = CGFloat(height) * 0.48 + CGFloat(i) * 1.5
                ctx.setFillColor(CGColor(red: 1.0, green: 0.94, blue: 0.72, alpha: 1.0))
                ctx.fillEllipse(in: CGRect(x: CGFloat(width) * 0.5 - 48, y: sunY - 48, width: 96, height: 96))
                ctx.setFillColor(CGColor(red: 0.10, green: 0.18, blue: 0.24, alpha: 1.0))
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: Int(Double(height) * 0.26)))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let err = writer.error {
            throw err
        }
    }

    @Test("Live AppKit UI: rich attachments render PDF previews, vCards, calendar invites, audio players, and filter RCS bot stubs")
    @MainActor
    func liveAppKitRichAttachmentPreviewsAndClassification() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        // 1. Extension-aware classification & RCS/Apple metadata stub filtering
        let cafAudio = MediaAttachment(
            mediaId: "m-caf", thumbnailMediaId: nil, fileName: "Audio Message.caf",
            mimeType: "application/octet-stream", size: 178_242, width: nil, height: nil,
            decryptionKeyB64: "abc=", thumbKeyB64: nil, localPath: nil, actionMessageId: nil
        )
        #expect(cafAudio.isAudio, "Audio Message.caf with application/octet-stream must classify as audio")
        #expect(!cafAudio.isImage && !cafAudio.isVideo)

        let ep = CoreEndpoint(baseURL: URL(string: "http://127.0.0.1:45555")!, token: "tok")
        let api = APIClient(endpoint: ep)
        let cafURL = try #require(api.mediaURL(for: cafAudio, thumbnail: false))
        #expect(cafURL.path.hasSuffix("/api/media/audio.caf"), "Expected audio.caf URL path, got \(cafURL.absoluteString)")

        let botStub = MediaAttachment(
            mediaId: "", thumbnailMediaId: nil, fileName: nil,
            mimeType: "application/vnd.gsma.botmessage.v1.0+json", size: 0, width: nil, height: nil,
            decryptionKeyB64: nil, thumbKeyB64: nil, localPath: nil, actionMessageId: "110345"
        )
        #expect(!botStub.isRenderable, "Empty GSMA bot stub must not render as a file pill")

        let zipAtt = MediaAttachment(
            mediaId: "m-zip", thumbnailMediaId: nil, fileName: "photos.zip",
            mimeType: "application/zip", size: 1024, width: nil, height: nil,
            decryptionKeyB64: nil, thumbKeyB64: nil, localPath: nil, actionMessageId: nil
        )
        #expect(zipAtt.fileIconName == "doc.zipper")

        // 2. Write real PDF, vCard (.vcf), Calendar (.ics), and WAV audio files to temp dir
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("GMessageRichAttTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let pdfURL = tmpDir.appendingPathComponent("Intermountain_Statement.pdf")
        Self.writeSamplePDF(to: pdfURL)

        let vcfURL = tmpDir.appendingPathComponent("Summit Lighting.vcf")
        let vcfText = """
        BEGIN:VCARD
        VERSION:3.0
        N:;Summit Lighting;;;
        FN:Summit Lighting
        ORG:Summit Lighting Co.
        TEL;TYPE=WORK,VOICE:(801) 555-0199
        END:VCARD
        """
        try vcfText.write(to: vcfURL, atomically: true, encoding: .utf8)

        let icsURL = tmpDir.appendingPathComponent("Holiday_Program.ics")
        let icsText = """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        SUMMARY:Avondale Preschool Christmas Program
        DTSTART:20261218T093000
        LOCATION:Avondale Auditorium
        END:VEVENT
        END:VCALENDAR
        """
        try icsText.write(to: icsURL, atomically: true, encoding: .utf8)

        let wavURL = tmpDir.appendingPathComponent("Audio Message.wav")
        try Self.writeSampleWAV(to: wavURL, durationSeconds: 2.0)

        // Verify pure parsers
        let parsedVCard = try #require(VCardSummary.parse(from: Data(contentsOf: vcfURL), fallbackFileName: "Summit Lighting.vcf"))
        #expect(parsedVCard.displayName == "Summit Lighting")
        #expect(parsedVCard.subtitle == "(801) 555-0199")

        let parsedCal = try #require(CalendarEventSummary.parse(from: Data(contentsOf: icsURL), fallbackFileName: "Holiday_Program.ics"))
        #expect(parsedCal.title == "Avondale Preschool Christmas Program")
        #expect(parsedCal.startDate != nil)

        // 3. Render all 4 rich attachment types inside a live ChatDetailView NSWindow
        RichAttachmentCache.shared.clear()
        let state = AppState()
        let pdfAtt = MediaAttachment(
            mediaId: "att-pdf-1", thumbnailMediaId: nil, fileName: "Intermountain_Statement.pdf",
            mimeType: "application/pdf", size: 48_210, width: nil, height: nil,
            decryptionKeyB64: nil, thumbKeyB64: nil, localPath: pdfURL.path, actionMessageId: nil
        )
        let vcfAtt = MediaAttachment(
            mediaId: "att-vcf-1", thumbnailMediaId: nil, fileName: "Summit Lighting.vcf",
            mimeType: "text/vcard", size: 151, width: nil, height: nil,
            decryptionKeyB64: nil, thumbKeyB64: nil, localPath: vcfURL.path, actionMessageId: nil
        )
        let icsAtt = MediaAttachment(
            mediaId: "att-ics-1", thumbnailMediaId: nil, fileName: "Holiday_Program.ics",
            mimeType: "text/calendar", size: 220, width: nil, height: nil,
            decryptionKeyB64: nil, thumbKeyB64: nil, localPath: icsURL.path, actionMessageId: nil
        )
        let audioAtt = MediaAttachment(
            mediaId: "att-aud-1", thumbnailMediaId: nil, fileName: "Audio Message.wav",
            mimeType: "application/octet-stream", size: 64_044, width: nil, height: nil,
            decryptionKeyB64: nil, thumbKeyB64: nil, localPath: wavURL.path, actionMessageId: nil
        )

        let conv = Conversation(
            id: "c-rich", name: "Wifey", previewText: "PDF document",
            lastMessageId: "m-r4", lastMessageTimestamp: 1_700_000_400_000,
            unread: false, unreadCount: 0, isGroupChat: false, isRcs: true,
            isArchived: false, isSpam: false, isPinned: true, isMuted: false,
            readOnly: false, avatarHexColor: "#EAB308", groupAvatarUrl: nil,
            defaultOutgoingId: nil, simNumber: nil,
            participants: [
                Participant(id: "p-wifey", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+14155551234", formattedNumber: "(415) 555-1234", avatarHexColor: nil, contactId: nil, isMe: false)
            ],
            draft: nil
        )
        state.conversations = [conv]
        state.selectedConversationId = conv.id
        state.messagesByConversation[conv.id] = [
            Message(id: "m-r1", tmpId: nil, conversationId: conv.id, senderId: "p-wifey", senderName: "Wifey", senderNumber: "+14155551234", isFromMe: false, timestamp: 1_700_000_100_000, text: "", subject: nil, status: "incoming", statusText: nil, isRcs: true, isSystem: false, attachments: [pdfAtt, botStub], reactions: nil, replyTo: nil, linkPreview: nil, otpCode: nil),
            Message(id: "m-r2", tmpId: nil, conversationId: conv.id, senderId: "p-wifey", senderName: "Wifey", senderNumber: "+14155551234", isFromMe: false, timestamp: 1_700_000_120_000, text: "", subject: nil, status: "incoming", statusText: nil, isRcs: true, isSystem: false, attachments: [audioAtt], reactions: nil, replyTo: nil, linkPreview: nil, otpCode: nil),
            Message(id: "m-r3", tmpId: nil, conversationId: conv.id, senderId: "p-wifey", senderName: "Wifey", senderNumber: "+14155551234", isFromMe: false, timestamp: 1_700_000_140_000, text: "", subject: nil, status: "incoming", statusText: nil, isRcs: true, isSystem: false, attachments: [vcfAtt], reactions: nil, replyTo: nil, linkPreview: nil, otpCode: nil),
            Message(id: "m-r4", tmpId: nil, conversationId: conv.id, senderId: "p-me", senderName: "Me", senderNumber: "+14155550000", isFromMe: true, timestamp: 1_700_000_160_000, text: "", subject: nil, status: "delivered", statusText: nil, isRcs: true, isSystem: false, attachments: [icsAtt], reactions: nil, replyTo: nil, linkPreview: nil, otpCode: nil),
        ]

        let rootView = ChatDetailView(state: state, conversation: conv)
            .frame(width: 640, height: 640)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 640)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func findView<T: NSView>(in root: NSView, matching predicate: (T) -> Bool = { _ in true }) -> T? {
            if let match = root as? T, predicate(match) { return match }
            for sub in root.subviews {
                if let found: T = findView(in: sub, matching: predicate) { return found }
            }
            return nil
        }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.02) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(40))
            drainRunLoopSync(0.02)
            if RichAttachmentCache.shared.pdf(for: "pdf:\(pdfAtt.id)") != nil,
               RichAttachmentCache.shared.vcard(for: "vcf:\(vcfAtt.id)") != nil,
               RichAttachmentCache.shared.calendar(for: "ics:\(icsAtt.id)") != nil {
                break
            }
        }
        try? await Task.sleep(for: .milliseconds(120))
        drainRunLoopSync(0.03)

        #expect(findView(in: hosting, matching: { $0.identifier?.rawValue == "pdf-card-\(pdfAtt.id)" }) != nil)
        #expect(findView(in: hosting, matching: { $0.identifier?.rawValue == "audio-card-\(audioAtt.id)" }) != nil)
        #expect(findView(in: hosting, matching: { $0.identifier?.rawValue == "vcard-card-\(vcfAtt.id)" }) != nil)
        #expect(findView(in: hosting, matching: { $0.identifier?.rawValue == "calendar-card-\(icsAtt.id)" }) != nil)

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("rich-attachments.png"))
                }
            }
        }
    }

    private static func writeSamplePDF(to url: URL) {
        var mediaBox = CGRect(x: 0, y: 0, width: 420, height: 540)
        guard let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else { return }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)
        // Header band + document layout blocks so thumbnail looks like a real crisp PDF
        ctx.setFillColor(CGColor(red: 0.14, green: 0.36, blue: 0.72, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 468, width: 420, height: 72))
        ctx.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 28, y: 375, width: 364, height: 64))
        ctx.setFillColor(CGColor(red: 0.25, green: 0.27, blue: 0.32, alpha: 0.85))
        for row in 0..<7 {
            let y = CGFloat(330 - row * 34)
            let w: CGFloat = row % 3 == 2 ? 230 : 340
            ctx.fill(CGRect(x: 28, y: y, width: w, height: 11))
        }
        ctx.endPDFPage()
        ctx.closePDF()
    }

    private static func writeSampleWAV(to url: URL, durationSeconds: Double) throws {
        let sampleRate: UInt32 = 16_000
        let numSamples = UInt32(Double(sampleRate) * durationSeconds)
        let dataSize = numSamples * 2
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + dataSize))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        for i in 0..<numSamples {
            let sample = Int16(sin(2.0 * .pi * 440.0 * Double(i) / Double(sampleRate)) * 4000.0)
            appendLE(sample)
        }
        try data.write(to: url)
    }

    @Test("Live AppKit UI: inline links and preview cards show crisp hover highlight, pointing hand cursor, and URL tooltip")
    @MainActor
    func liveAppKitLinkHoverStateAndCursor() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let state = AppState()
        let conv = Conversation(
            id: "c-links", name: "Gemini", previewText: "Check this out",
            lastMessageId: "m-l2", lastMessageTimestamp: 1_700_000_200_000,
            unread: false, unreadCount: 0, isGroupChat: false, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#3B82F6", groupAvatarUrl: nil,
            defaultOutgoingId: nil, simNumber: nil,
            participants: [
                Participant(id: "p-gem", firstName: "Gemini", fullName: "Gemini", phoneNumber: "+14155551234", formattedNumber: "(415) 555-1234", avatarHexColor: nil, contactId: nil, isMe: false)
            ],
            draft: nil
        )
        state.conversations = [conv]
        state.selectedConversationId = conv.id
        state.messagesByConversation[conv.id] = [
            Message(
                id: "m-l1", tmpId: nil, conversationId: conv.id,
                senderId: "p-gem", senderName: "Gemini", senderNumber: "+14155551234",
                isFromMe: false, timestamp: 1_700_000_100_000,
                text: "Dutch Bros tracking confirmation\nhttps://mail.google.com/mail/u/0/#inbox",
                subject: nil, status: "incoming", statusText: nil, isRcs: true,
                isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
                linkPreview: LinkPreview(
                    url: "https://mail.google.com/mail/u/0/#inbox",
                    title: "Dutch Bros Order Tracking",
                    description: "Track your recent order status and delivery estimate.",
                    imageUrl: nil,
                    domain: "mail.google.com"
                ),
                otpCode: nil
            ),
            Message(
                id: "m-l2", tmpId: nil, conversationId: conv.id,
                senderId: "p-me", senderName: "Me", senderNumber: "+14155550000",
                isFromMe: true, timestamp: 1_700_000_200_000,
                text: "Awesome, also check https://apple.com/macos when you get a sec",
                subject: nil, status: "delivered", statusText: nil, isRcs: true,
                isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
                linkPreview: nil, otpCode: nil
            ),
        ]

        let rootView = ChatDetailView(state: state, conversation: conv)
            .frame(width: 640, height: 480)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 480)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.02) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        func collectViews<T: NSView>(in root: NSView, as type: T.Type = T.self) -> [T] {
            var out: [T] = []
            if let match = root as? T { out.append(match) }
            for sub in root.subviews {
                out.append(contentsOf: collectViews(in: sub, as: type))
            }
            return out
        }

        try? await Task.sleep(for: .milliseconds(200))
        drainRunLoopSync(0.05)

        let linkTextViews: [SelectableLinkTextView.LinkAwareTextView] = collectViews(in: hosting)
        #expect(linkTextViews.count == 2, "Expected 2 LinkAwareTextViews for incoming & outgoing link messages, got \(linkTextViews.count)")

        // Multi-line incoming link text must measure full 2-line height (>= 32pt) & natural width (>= 200pt)
        if let incomingTV = linkTextViews.first(where: { $0.string.contains("Dutch Bros") }) {
            #expect(incomingTV.bounds.height >= 32 && incomingTV.bounds.height <= 46, "2-line incoming link text height must be ~34pt, got \(incomingTV.bounds.height)")
            #expect(incomingTV.bounds.width >= 200, "2-line incoming link text width must not collapse, got \(incomingTV.bounds.width)")
        }
        // Single-line outgoing link text must fit tightly on 1 line (width >= 280, height <= 26)
        if let outgoingTV = linkTextViews.first(where: { $0.string.contains("apple.com") }) {
            #expect(outgoingTV.bounds.width >= 280, "Outgoing link text width must not collapse, got \(outgoingTV.bounds.width)")
            #expect(outgoingTV.bounds.height >= 16 && outgoingTV.bounds.height <= 26, "Single-line outgoing link text height must be ~19pt, got \(outgoingTV.bounds.height)")
        }

        // Trigger hover on the inline link inside each LinkAwareTextView and assert hover pill + tooltip + pointing hand cursor
        for tv in linkTextViews {
            let cursor = tv.linkTextAttributes?[.cursor] as? NSCursor
            #expect(cursor === NSCursor.pointingHand, "Link text view must use pointingHand cursor on links")
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { continue }
            let ranges = LinkPreviewService.detectedLinkRanges(in: tv.string)
            let first = try #require(ranges.first)
            // First verify plain text at origin (0, 6) clears hover
            tv.updateHover(at: NSPoint(x: 4, y: 6))
            #expect(tv.hoveredLinkRange == nil)
            #expect(tv.toolTip == nil)

            // Now hover the center of the link glyph rect
            let glyphRange = lm.glyphRange(forCharacterRange: first.range, actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let mid = NSPoint(x: rect.midX + tv.textContainerOrigin.x, y: rect.midY + tv.textContainerOrigin.y)
            tv.updateHover(at: mid)
            #expect(tv.hoveredLinkRange == first.range, "Hovering link must highlight exact link range")
            #expect(tv.toolTip == first.url.absoluteString, "Hovering link must show destination URL tooltip")
        }

        drainRunLoopSync(0.03)
        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("link-hover.png"))
                }
            }
        }
    }

    @Test("Group participant count deduplicates duplicate self-profile entries and preserves ID attribution")
    @MainActor
    func groupParticipantDeduplication() throws {
        // Exact Gotham City structure: primary self (2974, isMe=true) + 10 others + duplicate self profile (2971, isMe=false)
        let gotham = Conversation(
            id: "1749", name: "Gotham City", previewText: "See you there",
            lastMessageId: "m1", lastMessageTimestamp: 1_700_000_000_000,
            unread: false, unreadCount: 0, isGroupChat: true, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#5BB974", groupAvatarUrl: nil,
            defaultOutgoingId: "2974", simNumber: 1,
            participants: [
                Participant(id: "2974", firstName: nil, fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "(385) 233-7597", avatarHexColor: "#5BB974", contactId: nil, isMe: true),
                Participant(id: "21", firstName: "Sam", fullName: "Sam Staples", phoneNumber: "+14253673670", formattedNumber: "(425) 367-3670", avatarHexColor: "#5BB974", contactId: "c1", isMe: false),
                Participant(id: "277", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+18017072792", formattedNumber: "(801) 707-2792", avatarHexColor: "#FCC934", contactId: "c2", isMe: false),
                Participant(id: "1134", firstName: "Sean", fullName: "Sean", phoneNumber: "+18016041054", formattedNumber: "(801) 604-1054", avatarHexColor: "#4ECDE6", contactId: "c3", isMe: false),
                Participant(id: "1688", firstName: "Hamid", fullName: "Hamid", phoneNumber: "+18014486636", formattedNumber: "(801) 448-6636", avatarHexColor: "#AF5CF7", contactId: "c4", isMe: false),
                Participant(id: "1689", firstName: "Pete", fullName: "Pete", phoneNumber: "+18602277665", formattedNumber: "(860) 227-7665", avatarHexColor: "#AF5CF7", contactId: "c5", isMe: false),
                Participant(id: "1692", firstName: "Brandon", fullName: "Brandon", phoneNumber: "+17604158004", formattedNumber: "(760) 415-8004", avatarHexColor: "#FF63B8", contactId: "c6", isMe: false),
                Participant(id: "1942", firstName: "Caitlin", fullName: "Caitlin", phoneNumber: "+15033583555", formattedNumber: "(503) 358-3555", avatarHexColor: "#FCC934", contactId: "c7", isMe: false),
                Participant(id: "2541", firstName: "Emily", fullName: "Emily Benson", phoneNumber: "+18018399829", formattedNumber: "(801) 839-9829", avatarHexColor: "#FA903E", contactId: "c8", isMe: false),
                Participant(id: "2883", firstName: "Elise", fullName: "Elise", phoneNumber: "+17604584047", formattedNumber: "(760) 458-4047", avatarHexColor: "#FA903E", contactId: "c9", isMe: false),
                Participant(id: "2948", firstName: nil, fullName: nil, phoneNumber: "+12184648826", formattedNumber: "(218) 464-8826", avatarHexColor: "#FCC934", contactId: nil, isMe: false),
                Participant(id: "2971", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "+13852337597", avatarHexColor: "#5BB974", contactId: "profile", isMe: false),
            ],
            draft: nil
        )

        #expect(gotham.participants.count == 12)
        #expect(gotham.otherParticipants.count == 10)
        #expect(gotham.uniqueParticipants.count == 11)
        #expect(gotham.participantCount == 11)
        #expect(gotham.selfParticipant?.id == "2974")
        #expect(gotham.selfParticipantIDs == Set(["2974", "2971"]))
        #expect(!gotham.otherParticipants.contains(where: { $0.id == "2971" || $0.id == "2974" }))

        // Reaction from duplicate self ID ("2971") must attribute to "You"
        let state = AppState()
        state.conversations = [gotham]
        #expect(state.selfParticipantIDs(for: gotham.id).contains("2971"))
        let reaction = Reaction(emoji: "❤️", participantIds: ["2971", "21"])
        #expect(state.resolvedReactorNames(for: reaction, in: gotham) == ["You", "Sam Staples"])

        // Extra phone-less profile record (2973) + duplicate non-self phone number must also deduplicate
        let multiDup = Conversation(
            id: "1289", name: "Camon, Logan", previewText: "Hi",
            lastMessageId: "m2", lastMessageTimestamp: 1_700_000_000_000,
            unread: false, unreadCount: 0, isGroupChat: true, isRcs: false,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#5BB974", groupAvatarUrl: nil,
            defaultOutgoingId: "2974", simNumber: 1,
            participants: [
                Participant(id: "2974", firstName: nil, fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "(385) 233-7597", avatarHexColor: "#5BB974", contactId: nil, isMe: true),
                Participant(id: "140", firstName: nil, fullName: nil, phoneNumber: "+18013720226", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false),
                Participant(id: "140-named", firstName: "Camon", fullName: "Camon Schneider", phoneNumber: "801-372-0226", formattedNumber: "(801) 372-0226", avatarHexColor: "#5BB974", contactId: "c10", isMe: false),
                Participant(id: "342", firstName: "Logan", fullName: "Logan Schneider", phoneNumber: "+18013600588", formattedNumber: "(801) 360-0588", avatarHexColor: "#AF5CF7", contactId: "c11", isMe: false),
                Participant(id: "2971", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "+13852337597", avatarHexColor: "#5BB974", contactId: "profile", isMe: false),
                Participant(id: "2973", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: nil, formattedNumber: nil, avatarHexColor: "#EE675C", contactId: "profile", isMe: false),
            ],
            draft: nil
        )
        #expect(multiDup.otherParticipants.count == 2)
        #expect(multiDup.otherParticipants.first?.fullName == "Camon Schneider")
        #expect(multiDup.participantCount == 3)

        // 1:1 Note-to-Self keeps primaryOtherParticipant pointing to self rather than nil
        let selfChat = Conversation(
            id: "34", name: "Matt Meyers", previewText: "Note",
            lastMessageId: "m3", lastMessageTimestamp: 1_700_000_000_000,
            unread: false, unreadCount: 0, isGroupChat: false, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#5BB974", groupAvatarUrl: nil,
            defaultOutgoingId: "1", simNumber: 1,
            participants: [
                Participant(id: "2974", firstName: nil, fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "(385) 233-7597", avatarHexColor: "#5BB974", contactId: nil, isMe: true),
                Participant(id: "3", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "+13852337597", avatarHexColor: "#5BB974", contactId: "c-self", isMe: false),
                Participant(id: "2971", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "+13852337597", avatarHexColor: "#5BB974", contactId: "profile", isMe: false),
                Participant(id: "2972", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "mmeyers830@gmail.com", formattedNumber: "mmeyers830@gmail.com", avatarHexColor: "#FCC934", contactId: "profile", isMe: false),
            ],
            draft: nil
        )
        #expect(selfChat.otherParticipants.isEmpty)
        #expect(selfChat.participantCount == 1)
        #expect(selfChat.primaryOtherParticipant?.id == "2974")
    }

    @Test("Live AppKit UI: Gotham City header and inspector show 11 participants without duplicate self")
    @MainActor
    func liveAppKitGroupParticipantCountAndInspector() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let state = AppState()
        let gotham = Conversation(
            id: "1749", name: "Gotham City", previewText: "He's doing well!",
            lastMessageId: "m1", lastMessageTimestamp: 1_700_000_000_000,
            unread: false, unreadCount: 0, isGroupChat: true, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#5BB974", groupAvatarUrl: nil,
            defaultOutgoingId: "2974", simNumber: 1,
            participants: [
                Participant(id: "2974", firstName: nil, fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "(385) 233-7597", avatarHexColor: "#5BB974", contactId: nil, isMe: true),
                Participant(id: "21", firstName: "Sam", fullName: "Sam Staples", phoneNumber: "+14253673670", formattedNumber: "(425) 367-3670", avatarHexColor: "#5BB974", contactId: "c1", isMe: false),
                Participant(id: "277", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+18017072792", formattedNumber: "(801) 707-2792", avatarHexColor: "#FCC934", contactId: "c2", isMe: false),
                Participant(id: "1134", firstName: "Sean", fullName: "Sean", phoneNumber: "+18016041054", formattedNumber: "(801) 604-1054", avatarHexColor: "#4ECDE6", contactId: "c3", isMe: false),
                Participant(id: "1688", firstName: "Hamid", fullName: "Hamid", phoneNumber: "+18014486636", formattedNumber: "(801) 448-6636", avatarHexColor: "#AF5CF7", contactId: "c4", isMe: false),
                Participant(id: "1689", firstName: "Pete", fullName: "Pete", phoneNumber: "+18602277665", formattedNumber: "(860) 227-7665", avatarHexColor: "#AF5CF7", contactId: "c5", isMe: false),
                Participant(id: "1692", firstName: "Brandon", fullName: "Brandon", phoneNumber: "+17604158004", formattedNumber: "(760) 415-8004", avatarHexColor: "#FF63B8", contactId: "c6", isMe: false),
                Participant(id: "1942", firstName: "Caitlin", fullName: "Caitlin", phoneNumber: "+15033583555", formattedNumber: "(503) 358-3555", avatarHexColor: "#FCC934", contactId: "c7", isMe: false),
                Participant(id: "2541", firstName: "Emily", fullName: "Emily Benson", phoneNumber: "+18018399829", formattedNumber: "(801) 839-9829", avatarHexColor: "#FA903E", contactId: "c8", isMe: false),
                Participant(id: "2883", firstName: "Elise", fullName: "Elise", phoneNumber: "+17604584047", formattedNumber: "(760) 458-4047", avatarHexColor: "#FA903E", contactId: "c9", isMe: false),
                Participant(id: "2948", firstName: nil, fullName: nil, phoneNumber: "+12184648826", formattedNumber: "(218) 464-8826", avatarHexColor: "#FCC934", contactId: nil, isMe: false),
                Participant(id: "2971", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "+13852337597", avatarHexColor: "#5BB974", contactId: "profile", isMe: false),
            ],
            draft: nil
        )
        state.conversations = [gotham]
        state.selectedConversationId = gotham.id
        state.showInspector = true

        let preview = VStack(spacing: 0) {
            // Mirror MainSplitView toolbar header subtitle
            HStack(spacing: 8) {
                AvatarView(
                    name: gotham.name,
                    phoneNumber: gotham.primaryPhoneNumber,
                    participantId: gotham.primaryOtherParticipant?.id,
                    hexColor: gotham.avatarHexColor,
                    isGroup: gotham.isGroupChat,
                    participants: gotham.otherParticipants,
                    size: 28,
                    api: nil
                )
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(gotham.name)
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("RCS")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Text("\(gotham.participantCount) people")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            ConversationInfoView(state: state, conversation: gotham)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 340, height: 820)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: preview)
        hosting.frame = NSRect(x: 0, y: 0, width: 340, height: 820)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 80, width: 340, height: 820),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.05) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        try? await Task.sleep(for: .milliseconds(200))
        drainRunLoopSync()

        #expect(gotham.participantCount == 11)
        #expect(gotham.uniqueParticipants.count == 11)

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("gotham-participants.png"))
                }
            }
        }
    }

    @Test("Live AppKit UI: delivered GIF ignores tiny inline_*.jpg blur preview and loads full animated GIF from remote URL")
    @MainActor
    func liveAppKitDeliveredGIFLoadsRemoteInsteadOfInlineBlur() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gmessage-gif-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Create a tiny 61x55 pixelated inline blur JPEG (matching Google Messages' 896-byte inline_*.jpg)
        let inlinePath = tmpDir.appendingPathComponent("inline_3062a66e87836a8ad291b5cf.jpg")
        let blurRep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 61, pixelsHigh: 55,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: blurRep)
        NSColor(red: 0.25, green: 0.35, blue: 0.45, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 61, height: 55).fill()
        NSColor(red: 0.72, green: 0.56, blue: 0.38, alpha: 1).setFill()
        NSRect(x: 12, y: 10, width: 37, height: 30).fill()
        NSGraphicsContext.restoreGraphicsState()
        let jpegData = try #require(blurRep.representation(using: .jpeg, properties: [.compressionFactor: 0.2]))
        try jpegData.write(to: inlinePath)

        // 2. Create a crisp 2-frame 245x220 animated GIF file to serve from a local file URL (simulating remote media download)
        let gifPath = tmpDir.appendingPathComponent("remote_animation.gif")
        func makeFrame(accent: NSColor, label: String) throws -> CGImage {
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 245, pixelsHigh: 220,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(red: 0.08, green: 0.12, blue: 0.22, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 245, height: 220).fill()
            accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: 16, y: 16, width: 213, height: 188), xRadius: 18, yRadius: 18).fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            NSString(string: label).draw(at: NSPoint(x: 42, y: 92), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
            return try #require(rep.cgImage)
        }
        let dest = try #require(CGImageDestinationCreateWithURL(gifPath as CFURL, UTType.gif.identifier as CFString, 2, nil))
        let gifProps: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        let frameProps: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.25]]
        CGImageDestinationSetProperties(dest, gifProps as CFDictionary)
        CGImageDestinationAddImage(dest, try makeFrame(accent: NSColor(red: 0.14, green: 0.56, blue: 0.96, alpha: 1), label: "CRISP GIF"), frameProps as CFDictionary)
        CGImageDestinationAddImage(dest, try makeFrame(accent: NSColor(red: 0.18, green: 0.72, blue: 0.52, alpha: 1), label: "FRAME 2"), frameProps as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        // 3. Verify MediaAttachment.usableLocalPath behavior
        let deliveredGif = MediaAttachment(
            mediaId: "f92e68d1-5a84-4e0a-97e2-f76d39308193/a89AAZjO28cDL5vFQDNGxaRdg",
            thumbnailMediaId: "f92e68d1-5a84-4e0a-97e2-f76d39308193/a89AAZjO28cDL5vFQDNGxaRdg",
            fileName: "animation.gif",
            mimeType: "image/gif",
            size: 1_111_522,
            width: 245,
            height: 220,
            decryptionKeyB64: "abc",
            thumbKeyB64: "abc",
            localPath: inlinePath.path,
            actionMessageId: "111556"
        )
        #expect(deliveredGif.isGIF)
        #expect(deliveredGif.isInlinePreviewPath)
        #expect(deliveredGif.hasRemoteMedia)
        #expect(deliveredGif.usableLocalPath == nil, "Delivered GIF with remote mediaId must NOT treat inline_*.jpg as usableLocalPath")

        let optimisticLocalGif = MediaAttachment(
            mediaId: "local_3bc72f3c",
            thumbnailMediaId: nil,
            fileName: "animation.gif",
            mimeType: "image/gif",
            size: 1_111_522,
            width: 245,
            height: 220,
            decryptionKeyB64: nil,
            thumbKeyB64: nil,
            localPath: gifPath.path,
            actionMessageId: nil
        )
        #expect(optimisticLocalGif.usableLocalPath == gifPath.path)

        // 4. Mount live AnimatedGIFView passing BOTH remote GIF URL and inline_*.jpg localPath (testing defense in depth)
        let preview = HStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Before (inline_*.jpg 61×55)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let blurImg = NSImage(contentsOfFile: inlinePath.path) {
                    Image(nsImage: blurImg)
                        .resizable()
                        .frame(width: 245, height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            VStack(spacing: 6) {
                Text("After (AnimatedGIFView remote 245×220)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                AnimatedGIFView(
                    url: gifPath,
                    localPath: inlinePath.path,
                    placeholderPath: inlinePath.path,
                    retryToken: true
                )
                .frame(width: 245, height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .padding(20)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: preview)
        hosting.frame = NSRect(x: 0, y: 0, width: 560, height: 290)
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 560, height: 290),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.05) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        func collectImageViews(in root: NSView) -> [NSImageView] {
            var out: [NSImageView] = []
            if let iv = root as? NSImageView { out.append(iv) }
            for sub in root.subviews { out.append(contentsOf: collectImageViews(in: sub)) }
            return out
        }

        try? await Task.sleep(for: .milliseconds(250))
        drainRunLoopSync()

        let imageViews = collectImageViews(in: hosting)
        let animatedIV = try #require(imageViews.first(where: { $0.animates }), "Expected live NSImageView with animates == true")
        let loadedImg = try #require(animatedIV.image)
        let bmp = try #require(loadedImg.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        #expect(bmp.pixelsWide == 245 && bmp.pixelsHigh == 220, "Expected full 245x220 GIF instead of 61x55 inline blur, got \(bmp.pixelsWide)x\(bmp.pixelsHigh)")
        let frameCount = (bmp.value(forProperty: .frameCount) as? NSNumber)?.intValue ?? 0
        #expect(frameCount == 2, "Expected animated multi-frame GIF (2 frames), got \(frameCount)")

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("gif-inline-fix.png"))
                }
            }
        }
    }

    @Test("Live AppKit UI: SMS messages update sidebar preview, relative date, RCS/SMS badge, and sort order")
    @MainActor
    func liveAppKitSMSSidebarPreviewAndDateReconciliation() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let dec5Ms = nowMs - (17 * 24 * 60 * 60 * 1000)
        let earlierTodayMs = nowMs - (3 * 60 * 60 * 1000)
        let justNowMs = nowMs - (2 * 60 * 1000)

        let wifey = Conversation(
            id: "291", name: "Wifey", previewText: "Well now I can see the blue sky hahaha",
            lastMessageId: "114023", lastMessageTimestamp: earlierTodayMs,
            unread: false, unreadCount: 0, isGroupChat: false, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#FCC934", groupAvatarUrl: nil,
            defaultOutgoingId: "2974", simNumber: 1,
            participants: [
                Participant(id: "277", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+18017072792", formattedNumber: "(801) 707-2792", avatarHexColor: "#FCC934", contactId: nil, isMe: false)
            ],
            draft: nil
        )
        let meganBefore = Conversation(
            id: "470", name: "Megan Gardner", previewText: "Okay sounds good, just let me know when you want to stop by",
            lastMessageId: "112859", lastMessageTimestamp: dec5Ms,
            unread: false, unreadCount: 0, isGroupChat: false, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#FCC934", groupAvatarUrl: nil,
            defaultOutgoingId: "2974", simNumber: 1,
            participants: [
                Participant(id: "1554", firstName: "Megan", fullName: "Megan Gardner", phoneNumber: "+18018749393", formattedNumber: "(801) 874-9393", avatarHexColor: "#FCC934", contactId: nil, isMe: false)
            ],
            draft: nil
        )

        let beforeState = AppState()
        beforeState.conversations = [wifey, meganBefore]

        let afterState = AppState()
        afterState.conversations = [wifey, meganBefore]

        // Newer SMS arrives on Megan Gardner (switching thread from RCS -> SMS)
        let smsMsg = Message(
            id: "114040", tmpId: nil, conversationId: "470",
            senderId: "2974", senderName: "You", senderNumber: "+13852337597",
            isFromMe: true, timestamp: justNowMs,
            text: "That's perfect, thank you!",
            subject: nil, status: "sent", statusText: nil, isRcs: false,
            isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
            linkPreview: nil, otpCode: nil
        )
        afterState.reconcileConversationSummary(from: smsMsg)

        let updatedMegan = try #require(afterState.conversations.first)
        #expect(updatedMegan.id == "470", "Megan Gardner should sort to the top after newer SMS")
        #expect(updatedMegan.previewText == "That's perfect, thank you!")
        #expect(updatedMegan.lastMessageTimestamp == justNowMs)
        #expect(updatedMegan.isRcs == false, "Thread should switch from RCS to SMS")

        // Verify a newer reaction preview on the conversation is NOT clobbered by an older message
        var withReaction = updatedMegan
        withReaction.lastMessageId = "114041"
        withReaction.lastMessageTimestamp = justNowMs + 60_000
        withReaction.previewText = "❤️ to “That's perfect, thank you!”"
        let reactionState = AppState()
        reactionState.conversations = [withReaction]
        reactionState.reconcileConversationSummary(from: smsMsg)
        #expect(reactionState.conversations[0].previewText == "❤️ to “That's perfect, thank you!”")
        #expect(reactionState.conversations[0].lastMessageTimestamp == justNowMs + 60_000)

        // Render Before vs After sidebar rows in a live AppKit window for visual inspection
        let preview = HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Before (stuck on old RCS date/preview)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                ForEach(beforeState.conversations) { conv in
                    ConversationRowView(
                        conversation: conv,
                        isSelected: false,
                        displayName: conv.name,
                        draft: nil,
                        typingLabel: nil,
                        api: nil
                    )
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(width: 280)

            VStack(alignment: .leading, spacing: 6) {
                Text("After (SMS updates preview, date & order)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                ForEach(afterState.conversations) { conv in
                    ConversationRowView(
                        conversation: conv,
                        isSelected: conv.id == "470",
                        displayName: conv.name,
                        draft: nil,
                        typingLabel: nil,
                        api: nil
                    )
                    .background(
                        (conv.id == "470" ? Color.accentColor : Color.primary.opacity(0.04)),
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                }
            }
            .frame(width: 280)
        }
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: preview)
        hosting.frame = NSRect(x: 0, y: 0, width: 610, height: 195)
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 610, height: 195),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.05) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        try? await Task.sleep(for: .milliseconds(200))
        drainRunLoopSync()

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("sms-sidebar-preview-fix.png"))
                }
            }
        }
    }

    @Test("Live AppKit UI: group chat typing indicators show who is typing with avatar, name, and multi-typer support")
    @MainActor
    func liveAppKitGroupTypingIndicatorsShowWhoIsTyping() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let gotham = Conversation(
            id: "1749", name: "Gotham City", previewText: "See you Saturday!",
            lastMessageId: "m1", lastMessageTimestamp: Int64(Date().timeIntervalSince1970 * 1000) - 60_000,
            unread: false, unreadCount: 0, isGroupChat: true, isRcs: true,
            isArchived: false, isSpam: false, isPinned: false, isMuted: false,
            readOnly: false, avatarHexColor: "#5BB974", groupAvatarUrl: nil,
            defaultOutgoingId: "2974", simNumber: 1,
            participants: [
                Participant(id: "2974", firstName: "Matt", fullName: "Matt Meyers", phoneNumber: "+13852337597", formattedNumber: "(385) 233-7597", avatarHexColor: "#5BB974", contactId: nil, isMe: true),
                Participant(id: "21", firstName: "Sam", fullName: "Sam Staples", phoneNumber: "+14253673670", formattedNumber: "(425) 367-3670", avatarHexColor: "#5BB974", contactId: "c1", isMe: false),
                Participant(id: "277", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+18017072792", formattedNumber: "(801) 707-2792", avatarHexColor: "#FCC934", contactId: "c2", isMe: false),
                Participant(id: "1134", firstName: "Sean", fullName: "Sean", phoneNumber: "+18016041054", formattedNumber: "(801) 604-1054", avatarHexColor: "#4ECDE6", contactId: "c3", isMe: false),
                Participant(id: "2948", firstName: nil, fullName: nil, phoneNumber: "+12184648826", formattedNumber: "(218) 464-8826", avatarHexColor: "#FA903E", contactId: nil, isMe: false),
            ],
            draft: nil
        )

        let state = AppState()
        state.conversations = [gotham]
        state.selectedConversationId = gotham.id

        // 1. Self-typing echo is ignored
        state.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "2974", participant: "+13852337597", isTyping: true))
        #expect(state.typingParticipantsByConversation["1749"] == nil)
        #expect(state.typingByConversation["1749"] == nil)

        // 2. Single group typer resolves full name + avatar metadata
        state.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "21", participant: "+14253673670", isTyping: true))
        #expect(state.typingParticipantsByConversation["1749"]?.count == 1)
        #expect(state.typingParticipantsByConversation["1749"]?.first?.displayName == "Sam Staples")
        #expect(state.typingByConversation["1749"] == "Sam Staples is typing…")

        // 3. Second simultaneous typer joins without clobbering Sam
        state.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "277", participant: "+18017072792", isTyping: true))
        #expect(state.typingParticipantsByConversation["1749"]?.count == 2)
        #expect(state.typingByConversation["1749"] == "Sam Staples and Wifey are typing…")

        // 4. Third simultaneous typer formats as "Sam Staples, Wifey, and 1 other are typing…"
        state.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "1134", participant: "+18016041054", isTyping: true))
        #expect(state.typingByConversation["1749"] == "Sam Staples, Wifey, and 1 other are typing…")

        // 5. Stopping Sam removes ONLY Sam, leaving Wifey and Sean active
        state.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "21", participant: "+14253673670", isTyping: false))
        #expect(state.typingParticipantsByConversation["1749"]?.map(\.displayName) == ["Wifey", "Sean"])
        #expect(state.typingByConversation["1749"] == "Wifey and Sean are typing…")

        // 6. Unsaved group member shows formatted phone number rather than empty generic indicator
        let unsavedState = AppState()
        unsavedState.conversations = [gotham]
        unsavedState.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: nil, participant: "+12184648826", isTyping: true))
        #expect(unsavedState.typingByConversation["1749"] == "(218) 464-8826 is typing…")

        // 7. Live AppKit render of single-typer & multi-typer group chat timelines + sidebar row
        let singleState = AppState()
        singleState.conversations = [gotham]
        singleState.selectedConversationId = gotham.id
        singleState.messagesByConversation[gotham.id] = [
            Message(
                id: "m-1", tmpId: nil, conversationId: gotham.id,
                senderId: "277", senderName: "Wifey", senderNumber: "+18017072792",
                isFromMe: false, timestamp: Int64(Date().timeIntervalSince1970 * 1000) - 90_000,
                text: "Who's bringing snacks for Saturday?",
                subject: nil, status: "incoming", statusText: nil, isRcs: true,
                isSystem: false, attachments: nil, reactions: nil, replyTo: nil,
                linkPreview: nil, otpCode: nil
            )
        ]
        singleState.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "21", participant: "+14253673670", isTyping: true))

        let multiState = AppState()
        multiState.conversations = [gotham]
        multiState.selectedConversationId = gotham.id
        multiState.messagesByConversation[gotham.id] = singleState.messagesByConversation[gotham.id]
        multiState.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "21", participant: "+14253673670", isTyping: true))
        multiState.handleTypingEvent(TypingEventPayload(conversationId: "1749", participantId: "277", participant: "+18017072792", isTyping: true))

        let preview = VStack(spacing: 14) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Single typer in group chat")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ChatDetailView(state: singleState, conversation: gotham)
                        .frame(width: 340, height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Multiple typers in group chat")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ChatDetailView(state: multiState, conversation: gotham)
                        .frame(width: 340, height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
                }
            }
            HStack(spacing: 14) {
                ConversationRowView(
                    conversation: gotham,
                    isSelected: false,
                    displayName: gotham.name,
                    draft: nil,
                    typingLabel: singleState.typingByConversation[gotham.id],
                    api: nil
                )
                .frame(width: 340)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))

                ConversationRowView(
                    conversation: gotham,
                    isSelected: false,
                    displayName: gotham.name,
                    draft: nil,
                    typingLabel: multiState.typingByConversation[gotham.id],
                    api: nil
                )
                .frame(width: 340)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: preview)
        hosting.frame = NSRect(x: 0, y: 0, width: 726, height: 350)
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 726, height: 350),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.05) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        try? await Task.sleep(for: .milliseconds(250))
        drainRunLoopSync()

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("group-typing-indicator.png"))
                }
            }
        }
    }

    @Test("Live AppKit UI: link preview rejects bare JS-shell stubs and preserves Google Messages rich previews")
    @MainActor
    func liveAppKitLinkPreviewRejectsShellStubsAndPreservesRichServerPreview() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        // 1. Bare shell stub detection
        #expect(LinkPreviewService.isBareShellStub(title: "X", description: nil, imageLocalPath: nil, domain: "x.com") == true)
        #expect(LinkPreviewService.isBareShellStub(title: "Just a moment...", description: nil, imageLocalPath: nil, domain: "example.com") == true)
        #expect(LinkPreviewService.isBareShellStub(title: "Instagram", description: nil, imageLocalPath: nil, domain: "www.instagram.com") == true)
        #expect(LinkPreviewService.isBareShellStub(title: "How Swift 6 Concurrency Works", description: nil, imageLocalPath: nil, domain: "swift.org") == false)
        #expect(LinkPreviewService.isBareShellStub(title: "X", description: "Stop chat gpt!!", imageLocalPath: nil, domain: "x.com") == false)

        // 2. Resolution prefers rich server preview over bare "X" local stub
        let urlStr = "https://x.com/Meytrullers17/status/254231749758943233?Ow=EBnmB8i3TTqwLewekWs&s=20"
        let serverLP = LinkPreview(
            url: urlStr,
            title: "Marieanne (@Meytrullers17)\n441.4K likes · 6.7K replies",
            description: "Stop chat gpt!!",
            imageUrl: "https://pbs.twimg.com/profile_images/example_400x400.jpeg",
            domain: "x.com"
        )
        let bareCached = CachedLinkPreview(
            url: urlStr,
            title: "X",
            description: nil,
            siteName: nil,
            domain: "x.com",
            imageLocalPath: nil,
            failed: false
        )

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gmessage-lp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let thumbPath = tmpDir.appendingPathComponent("tweet_thumb.png")
        let bmp = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 220,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bmp)
        NSGradient(colors: [
            NSColor(red: 0.11, green: 0.16, blue: 0.28, alpha: 1),
            NSColor(red: 0.18, green: 0.36, blue: 0.62, alpha: 1),
        ])?.draw(in: NSRect(x: 0, y: 0, width: 400, height: 220), angle: 30)
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 44, weight: .bold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        NSString(string: "𝕏  Post").draw(at: NSPoint(x: 112, y: 84), withAttributes: badgeAttrs)
        NSGraphicsContext.restoreGraphicsState()
        let pngData = try #require(bmp.representation(using: .png, properties: [:]))
        try pngData.write(to: thumbPath)

        let resolved = try #require(LinkPreviewService.resolveDisplayPreview(
            server: serverLP,
            cached: bareCached,
            cachedServerImagePath: thumbPath.path
        ))
        #expect(resolved.title == serverLP.title)
        #expect(resolved.description == "Stop chat gpt!!")
        #expect(resolved.imageLocalPath == thumbPath.path)
        #expect(resolved.domain == "x.com")

        // When server is nil and local is only a bare "X" stub, return nil rather than a broken stub card
        #expect(LinkPreviewService.resolveDisplayPreview(server: nil, cached: bareCached, cachedServerImagePath: nil) == nil)

        // When local OG fetch is richer than a title-only server preview, local OG wins
        let sparseServer = LinkPreview(url: "https://example.com/article", title: "Example Article", description: nil, imageUrl: nil, domain: "example.com")
        let richLocal = CachedLinkPreview(url: "https://example.com/article", title: "Example Article — Full Title", description: "Deep dive summary", siteName: "Example", domain: "example.com", imageLocalPath: thumbPath.path, failed: false)
        let merged = try #require(LinkPreviewService.resolveDisplayPreview(server: sparseServer, cached: richLocal, cachedServerImagePath: nil))
        #expect(merged.title == "Example Article — Full Title")
        #expect(merged.description == "Deep dive summary")
        #expect(merged.imageLocalPath == thumbPath.path)

        // 3. Live AppKit render comparing Before (bare "X" stub) vs After (full resolved X preview)
        let preview = HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Before (bare local stub overwrote server)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text(urlStr)
                        .font(.system(size: 13.5))
                        .foregroundStyle(Color.accentColor)
                        .underline()
                        .lineLimit(2)
                    RichLinkPreviewCard(
                        urlString: urlStr,
                        title: "X",
                        description: nil,
                        domain: "x.com",
                        imageLocalPath: nil,
                        isFromMe: false
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(white: 0.22), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(width: 294, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("After (rich server preview preserved)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text(urlStr)
                        .font(.system(size: 13.5))
                        .foregroundStyle(Color.accentColor)
                        .underline()
                        .lineLimit(2)
                    RichLinkPreviewCard(
                        urlString: resolved.url,
                        title: resolved.title,
                        description: resolved.description,
                        domain: resolved.domain,
                        imageLocalPath: resolved.imageLocalPath,
                        isFromMe: false
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(white: 0.22), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(width: 294, alignment: .leading)
            }
        }
        .padding(18)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: preview)
        hosting.frame = NSRect(x: 0, y: 0, width: 642, height: 350)
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 642, height: 350),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.05) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        try? await Task.sleep(for: .milliseconds(200))
        drainRunLoopSync()

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("link-preview-fix.png"))
                }
            }
        }
    }

    @Test("Bundle Info.plist opts out of implicit macOS OTP AutoFill and sidebar launch has no stray AutoFill popover")
    @MainActor
    func noImplicitOTPAutoFillPopoverOnSidebarLaunch() async throws {
        // 1. Verify scripts/bundle-app.sh declares NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac = true
        // so macOS 26+ SafariPlatformSupport never spawns an empty SPRoundedWindow (332x265) under Search messages.
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // GMessageTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // repo root
        let bundleScriptURL = repoRoot.appendingPathComponent("scripts/bundle-app.sh")
        let scriptContents = try String(contentsOf: bundleScriptURL, encoding: .utf8)
        #expect(
            scriptContents.contains("<key>NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac</key>\n    <true/>"),
            "scripts/bundle-app.sh must set NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac = true in Info.plist"
        )

        // 2. Render ConversationListView inside a live dark AppKit window and verify launch focus clears cleanly
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)

        let state = AppState()
        state.isStartingCore = false
        state.status = StatusResponse(
            state: .connected,
            paired: true,
            connected: true,
            syncing: false,
            phoneBatteryLow: false,
            phoneConnection: "wifi",
            rcsEnabled: true,
            statusMessage: nil,
            lastSyncAt: nil,
            unreadTotal: 0,
            pendingOutbox: 0,
            accountGen: 1,
            activePairing: nil,
            simCards: nil
        )
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let convs: [Conversation] = [
            Conversation(
                id: "c-pin-1", name: "Wifey", previewText: "See you at dinner!",
                lastMessageId: "m-1", lastMessageTimestamp: nowMs - 120_000,
                unread: false, unreadCount: 0, isGroupChat: false, isRcs: true,
                isArchived: false, isSpam: false, isPinned: true, isMuted: false,
                readOnly: false, avatarHexColor: "#EAB308", groupAvatarUrl: nil,
                defaultOutgoingId: nil, simNumber: nil,
                participants: [Participant(id: "p-1", firstName: "Wifey", fullName: "Wifey", phoneNumber: "+14155551111", formattedNumber: "(415) 555-1111", avatarHexColor: nil, contactId: nil, isMe: false)],
                draft: nil
            ),
            Conversation(
                id: "c-msg-2", name: "Brayden Schneider, Erik Olson", previewText: "You are a kind soul!",
                lastMessageId: "m-2", lastMessageTimestamp: nowMs - 600_000,
                unread: false, unreadCount: 0, isGroupChat: true, isRcs: true,
                isArchived: false, isSpam: false, isPinned: false, isMuted: false,
                readOnly: false, avatarHexColor: "#22C55E", groupAvatarUrl: nil,
                defaultOutgoingId: nil, simNumber: nil,
                participants: [
                    Participant(id: "p-2", firstName: "Brayden", fullName: "Brayden Schneider", phoneNumber: "+14155552222", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false),
                    Participant(id: "p-3", firstName: "Erik", fullName: "Erik Olson", phoneNumber: "+14155553333", formattedNumber: nil, avatarHexColor: nil, contactId: nil, isMe: false),
                ],
                draft: nil
            ),
        ]
        state.conversations = convs
        state.selectedConversationId = convs[1].id

        let rootView = MainSplitView(state: state)
            .frame(width: 860, height: 560)
            .preferredColorScheme(.dark)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 860, height: 560)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 860, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        func drainRunLoopSync(_ seconds: TimeInterval = 0.02) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(50))
            drainRunLoopSync(0.02)
        }

        // Verify sidebar search field editor is not left focused on launch
        let focusedFieldEditor = (window.firstResponder as? NSTextView)?.isFieldEditor ?? false
        #expect(!focusedFieldEditor, "Sidebar Search messages field editor should not stay focused on window open")

        // Verify no visible SPRoundedWindow (SafariPlatformSupport OTP AutoFill overlay) is onscreen
        let visibleAutoFillWindows = NSApp.windows.filter {
            NSStringFromClass(type(of: $0)) == "SPRoundedWindow" && $0.isVisible
        }
        #expect(visibleAutoFillWindows.isEmpty, "No visible SPRoundedWindow AutoFill overlay should appear on launch")

        if let shotDir = ProcessInfo.processInfo.environment["GMESSAGE_TEST_SCREENSHOT_DIR"], !shotDir.isEmpty {
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shotDir).appendingPathComponent("sidebar-launch-clean.png"))
                }
            }
        }
    }
}
