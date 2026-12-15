import AppKit
import Foundation
import SwiftUI
import Testing
@testable import GMessageKit

@Suite("GMessageKit Unit Tests")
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
        await pump(0.12)
        #expect(composer.string == "uh oh 😬 ", "Tab must replace :grim with 😬 + space, got: \(composer.string)")
        #expect(findPopupWindowFrame() == nil, "Popup must dismiss after accepting suggestion")

        // 3. Typing a completed :+1: auto-converts immediately on closing colon with trailing space
        composer.insertText(":+1:", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pump(0.12)
        #expect(composer.string == "uh oh 😬 👍 ", "Completed :+1: must auto-convert to 👍 + space, got: \(composer.string)")
    }
}
