import AppKit
import Foundation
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
    }
}
