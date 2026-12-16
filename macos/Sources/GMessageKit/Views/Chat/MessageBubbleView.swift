import AppKit
import SwiftUI

public struct MessageBubbleView: View {
    public let message: Message
    public let conversation: Conversation
    public let showSenderName: Bool
    public let showAvatar: Bool
    public let connectTop: Bool
    public let connectBottom: Bool
    public let isLastFromMe: Bool
    public let state: AppState
    public var onReactionHoverChange: ((Bool) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Bindable private var linkPreviewService = LinkPreviewService.shared
    @State private var isHovered = false
    @State private var isHoveringReactions = false
    @State private var hoveredReactionEmoji: String?
    @State private var showReactionPopover = false

    private var detectedURL: URL? {
        LinkPreviewService.extractFirstWebURL(from: message.text)
    }

    private var hasReactions: Bool {
        !(message.reactions?.isEmpty ?? true)
    }

    private var renderableAttachments: [MediaAttachment] {
        (message.attachments ?? []).filter(\.isRenderable)
    }

    public var body: some View {
        if message.isSystem {
            systemPill
        } else {
            messageRow
        }
    }

    private var systemPill: some View {
        Text(message.text.isEmpty ? (message.statusText ?? "Chat updated") : message.text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.1), in: Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }

    private var bubbleShape: UnevenRoundedRectangle {
        let big: CGFloat = 18
        let small: CGFloat = 6
        if message.isFromMe {
            return UnevenRoundedRectangle(
                topLeadingRadius: big,
                bottomLeadingRadius: big,
                bottomTrailingRadius: connectBottom ? small : big,
                topTrailingRadius: connectTop ? small : big,
                style: .continuous
            )
        } else {
            return UnevenRoundedRectangle(
                topLeadingRadius: connectTop ? small : big,
                bottomLeadingRadius: connectBottom ? small : big,
                bottomTrailingRadius: big,
                topTrailingRadius: big,
                style: .continuous
            )
        }
    }

    private var senderParticipantColor: Color {
        let hex = conversation.participants.first(where: { $0.id == message.senderId })?.avatarHexColor
        return AvatarView.resolvedColor(hex: hex, seed: message.senderNumber ?? state.resolvedSenderName(for: message))
    }

    private var isHighlighted: Bool {
        state.highlightedMessageId == message.id
    }

    private var messageRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.isFromMe {
                Spacer(minLength: 48)
            } else if conversation.isGroupChat {
                if showAvatar {
                    let hex = conversation.participants.first(where: { $0.id == message.senderId })?.avatarHexColor
                    AvatarView(
                        name: state.resolvedSenderName(for: message),
                        phoneNumber: message.senderNumber,
                        participantId: message.senderId,
                        hexColor: hex,
                        size: 28,
                        api: state.api
                    )
                    .padding(.bottom, hasReactions ? 16 : 0)
                } else {
                    Color.clear.frame(width: 28, height: 28)
                }
            }

            VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 3) {
                if showSenderName && !message.isFromMe && conversation.isGroupChat {
                    Text(state.resolvedSenderName(for: message))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(senderParticipantColor)
                        .padding(.leading, 10)
                }

                HStack(alignment: .center, spacing: 6) {
                    if message.isFromMe {
                        hoverActions
                    }

                    MaxWidthLayout(maxWidth: 460) {
                        bubbleContent
                    }
                    .overlay(
                        Group {
                            if isHighlighted {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.accentColor, lineWidth: 2.5)
                            }
                        }
                    )
                    .scaleEffect(isHighlighted ? 1.02 : 1.0)
                    // Google Messages-style reactions sitting cleanly on the bottom-trailing edge without covering text
                    .overlay(alignment: .bottomTrailing) {
                        if let reactions = message.reactions, !reactions.isEmpty {
                            reactionsBadgeOverlay(reactions)
                                .offset(x: -2, y: 17)
                        }
                    }
                    .padding(.bottom, hasReactions ? 18 : 0)
                    .contextMenu { contextMenuItems }

                    if !message.isFromMe {
                        hoverActions
                    }
                }

                if let otp = message.otpCode, !otp.isEmpty {
                    otpCopyButton(otp)
                }

                if let delivery = message.deliveryLabel,
                   (isLastFromMe || message.status == "failed" || message.status == "queued" || message.status == "sending" || message.status == "scheduled") {
                    readReceiptFooter(delivery)
                }
            }

            if !message.isFromMe {
                Spacer(minLength: 48)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, isHighlighted ? 4 : 0)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHighlighted ? Color.accentColor.opacity(0.16) : Color.clear)
                .padding(.horizontal, 8)
        )
        .animation(.easeInOut(duration: 0.24), value: isHighlighted)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private func readReceiptFooter(_ delivery: String) -> some View {
        HStack(spacing: 4) {
            switch message.status {
            case "read":
                HStack(spacing: -4) {
                    Image(systemName: "checkmark")
                    Image(systemName: "checkmark")
                }
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color.accentColor)
                Text("Read")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            case "delivered":
                HStack(spacing: -4) {
                    Image(systemName: "checkmark")
                    Image(systemName: "checkmark")
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                Text("Delivered")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            case "sent":
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("Sent")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            case "failed":
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.system(size: 10.5))
                Text(delivery)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.red)
                Button("Retry") {
                    Task { await state.retryFailedMessage(message) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.leading, 4)
            case "queued":
                Image(systemName: "clock.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 10))
                Text(delivery)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange)
            case "scheduled":
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 10))
                Text(delivery)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            default:
                Text(delivery)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.trailing, 4)
        .padding(.top, 1)
    }

    private var visualMediaAttachments: [MediaAttachment] {
        renderableAttachments.filter { $0.isImage || $0.isVideo || $0.isPDF }
    }

    private var nonVisualAttachments: [MediaAttachment] {
        renderableAttachments.filter { !$0.isImage && !$0.isVideo && !$0.isPDF }
    }

    private var hasTextBubbleContent: Bool {
        message.replyTo != nil
            || !nonVisualAttachments.isEmpty
            || !(message.subject?.isEmpty ?? true)
            || !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || detectedURL != nil
            || message.linkPreview != nil
    }

    private var bubbleContent: some View {
        VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 5) {
            if !visualMediaAttachments.isEmpty {
                ForEach(visualMediaAttachments) { att in
                    attachmentView(att)
                }
            }

            if hasTextBubbleContent {
                textBubbleCard
            }
        }
        .task(id: "\(detectedURL?.absoluteString ?? "")-\(message.linkPreview?.imageUrl ?? "")-\(linkPreviewService.mode)") {
            let known = state.isKnownContact(for: message, in: conversation)
            if let url = detectedURL {
                await linkPreviewService.fetchIfAllowed(url: url, isFromMe: message.isFromMe, isKnownContact: known)
            }
            if let lp = message.linkPreview,
               let imgStr = lp.imageUrl,
               let imgURL = URL(string: imgStr),
               let pageURL = URL(string: lp.url) {
                await linkPreviewService.fetchImageIfAllowed(
                    imageURL: imgURL,
                    pageURL: pageURL,
                    isFromMe: message.isFromMe,
                    isKnownContact: known
                )
            }
        }
        .help("\(message.isRcs ? "RCS" : "SMS") • \(message.deliveryLabel ?? "Received") • \(message.date.formatted(date: .abbreviated, time: .shortened))")
    }

    private var textBubbleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reply = message.replyTo {
                let referenced = state.messagesByConversation[conversation.id]?.first(where: { $0.id == reply.messageId })
                let resolvedSender: String? = {
                    if let s = reply.sender, !s.isEmpty { return s }
                    if let ref = referenced { return state.resolvedSenderName(for: ref) }
                    return nil
                }()
                let resolvedPreview: String = {
                    if let p = reply.preview, !p.isEmpty { return p }
                    if let ref = referenced {
                        if !ref.text.isEmpty { return ref.text }
                        if let att = ref.attachments?.first(where: \.isRenderable) {
                            if att.isGIF { return "GIF" }
                            if att.isImage { return "📷 Photo" }
                            if att.isVideo { return "🎥 Video" }
                            if att.isAudio { return "🎤 Voice message" }
                            if att.isPDF { return "📄 PDF" }
                            if att.isVCard { return "👤 Contact" }
                            if att.isCalendar { return "📅 Calendar invite" }
                            return "📎 Attachment"
                        }
                    }
                    return "Replied message"
                }()

                Button {
                    state.jumpToMessage(id: reply.messageId, in: conversation.id)
                } label: {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(message.isFromMe ? Color.white.opacity(0.75) : Color.accentColor)
                            .frame(width: 2.5)
                        VStack(alignment: .leading, spacing: 1) {
                            if let sender = resolvedSender, !sender.isEmpty {
                                Text(sender)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(message.isFromMe ? .white.opacity(0.92) : .primary)
                            }
                            Text(resolvedPreview)
                                .font(.system(size: 11.5))
                                .foregroundStyle(message.isFromMe ? .white.opacity(0.8) : .secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        (message.isFromMe ? Color.black.opacity(0.14) : Color.primary.opacity(0.06)),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Jump to original message")
            }

            if !nonVisualAttachments.isEmpty {
                ForEach(nonVisualAttachments) { att in
                    attachmentView(att)
                }
            }

            if let subject = message.subject, !subject.isEmpty {
                Text(subject)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(message.isFromMe ? .white : .primary)
            }

            if !message.text.isEmpty {
                Text(LinkPreviewService.attributedText(from: message.text, isFromMe: message.isFromMe))
                    .font(.system(size: 13.5))
                    .foregroundStyle(message.isFromMe ? .white : .primary)
                    .tint(message.isFromMe ? .white : Color.accentColor)
                    .textSelection(.enabled)
            }

            if let cached = detectedURL.flatMap({ linkPreviewService.preview(for: $0.absoluteString) }) {
                richLinkPreviewCard(
                    urlString: cached.url,
                    title: cached.title,
                    description: cached.description,
                    domain: cached.siteName ?? cached.domain,
                    imageLocalPath: cached.imageLocalPath
                )
            } else if let lp = message.linkPreview {
                let safeImagePath = lp.imageUrl.flatMap { linkPreviewService.cachedImagePath(for: $0) }
                richLinkPreviewCard(
                    urlString: lp.url,
                    title: lp.title,
                    description: lp.description,
                    domain: lp.domain ?? lp.url,
                    imageLocalPath: safeImagePath
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
        .background(bubbleBackground)
        .clipShape(bubbleShape)
    }

    @ViewBuilder
    private var bubbleBackground: some View {
        if message.isFromMe {
            if message.isRcs {
                LinearGradient(
                    colors: [Color(red: 0.08, green: 0.52, blue: 1.0), Color(red: 0.03, green: 0.44, blue: 0.96)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else if state.bubbleColorStyle == "google" {
                LinearGradient(
                    colors: [Color(red: 0.30, green: 0.58, blue: 0.94), Color(red: 0.24, green: 0.51, blue: 0.88)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    colors: [Color(red: 0.20, green: 0.78, blue: 0.35), Color(red: 0.15, green: 0.72, blue: 0.30)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        } else {
            if colorScheme == .dark {
                Color(white: 0.22)
            } else {
                Color(red: 0.91, green: 0.91, blue: 0.93)
            }
        }
    }

    @ViewBuilder
    private func attachmentView(_ att: MediaAttachment) -> some View {
        if att.isGIF {
            let gifSize = Self.fittedMediaSize(
                width: att.width.map(CGFloat.init),
                height: att.height.map(CGFloat.init),
                maxWidth: 280,
                maxHeight: 240,
                fallback: CGSize(width: 240, height: 180)
            )
            AnimatedGIFView(
                url: state.api?.mediaURL(for: att, thumbnail: false),
                localPath: att.localPath,
                retryToken: state.status.connected
            )
            .frame(width: gifSize.width, height: gifSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .onTapGesture {
                state.openQuickLook(for: att)
            }
            .help("Click to open GIF in Quick Look")
        } else if att.isImage {
            if att.hasRemoteMedia, state.api?.mediaURL(for: att, thumbnail: false) != nil {
                RemoteMediaImageView(
                    attachment: att,
                    api: state.api,
                    contentMode: .fill,
                    maxFittedSize: CGSize(width: 300, height: 340),
                    inlinePlaceholderPath: att.isInlinePreviewPath ? att.localPath : nil,
                    retryToken: state.status.connected
                ) {
                    if let local = att.localPath, let img = NSImage(contentsOfFile: local) {
                        let fitted = Self.fittedMediaSize(
                            width: att.width.map(CGFloat.init) ?? img.size.width,
                            height: att.height.map(CGFloat.init) ?? img.size.height,
                            maxWidth: 300,
                            maxHeight: 340
                        )
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: fitted.width, height: fitted.height)
                            .clipped()
                    } else {
                        mediaFileRow(att, icon: "photo", onBubble: false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                )
                .onTapGesture {
                    state.openQuickLook(for: att)
                }
                .help("Click to open in Quick Look")
            } else if let local = att.localPath, let img = NSImage(contentsOfFile: local) {
                let fitted = Self.fittedMediaSize(
                    width: att.width.map(CGFloat.init) ?? img.size.width,
                    height: att.height.map(CGFloat.init) ?? img.size.height,
                    maxWidth: 300,
                    maxHeight: 340
                )
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: fitted.width, height: fitted.height)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                    )
                    .onTapGesture {
                        state.openQuickLook(for: att)
                    }
                    .help("Click to open in Quick Look")
            } else if let actionId = att.actionMessageId, !actionId.isEmpty {
                Button {
                    Task { await state.requestFullSizeMedia(messageId: message.id, actionMessageId: actionId) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 18))
                        Text("Load photo from phone")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Request photo download from your paired phone")
            } else {
                mediaFileRow(att, icon: "photo", onBubble: false)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                    )
                    .onTapGesture {
                        state.openQuickLook(for: att)
                    }
                    .help("Click to open in Quick Look")
            }
        } else if att.isVideo {
            VideoAttachmentCard(
                attachment: att,
                messageId: message.id,
                api: state.api,
                retryToken: state.status.connected,
                onRequestFullMedia: { actionId in
                    Task { await state.requestFullSizeMedia(messageId: message.id, actionMessageId: actionId) }
                },
                onOpenQuickLook: {
                    state.openQuickLook(for: att)
                }
            )
        } else if att.isPDF {
            PDFAttachmentView(
                attachment: att,
                api: state.api,
                retryToken: state.status.connected,
                onOpenQuickLook: {
                    state.openQuickLook(for: att)
                }
            )
        } else if att.isAudio {
            AudioAttachmentView(
                attachment: att,
                isFromMe: message.isFromMe,
                api: state.api,
                retryToken: state.status.connected,
                onRequestFullMedia: { actionId in
                    Task { await state.requestFullSizeMedia(messageId: message.id, actionMessageId: actionId) }
                },
                onOpenQuickLook: {
                    state.openQuickLook(for: att)
                }
            )
        } else if att.isVCard {
            VCardAttachmentView(
                attachment: att,
                isFromMe: message.isFromMe,
                api: state.api,
                retryToken: state.status.connected,
                onOpenQuickLook: {
                    state.openQuickLook(for: att)
                }
            )
        } else if att.isCalendar {
            CalendarAttachmentView(
                attachment: att,
                isFromMe: message.isFromMe,
                api: state.api,
                retryToken: state.status.connected,
                onOpenQuickLook: {
                    state.openQuickLook(for: att)
                }
            )
        } else if !att.hasRemoteMedia && (att.localPath?.isEmpty ?? true),
                  let actionId = att.actionMessageId, !actionId.isEmpty {
            Button {
                Task { await state.requestFullSizeMedia(messageId: message.id, actionMessageId: actionId) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 16))
                    Text("Load \(att.fileName?.isEmpty == false ? att.fileName! : "attachment") from phone")
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(message.isFromMe ? .white : Color.accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .buttonStyle(.plain)
        } else {
            mediaFileRow(att, icon: att.fileIconName)
                .onTapGesture {
                    state.openQuickLook(for: att)
                }
        }
    }

    private func mediaFileRow(_ att: MediaAttachment, icon: String, onBubble: Bool = true) -> some View {
        let onColoredBubble = onBubble && message.isFromMe
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(onColoredBubble ? .white : Color.accentColor)
                .frame(width: 32, height: 32)
                .background((onColoredBubble ? Color.white.opacity(0.18) : Color.accentColor.opacity(0.12)), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(att.fileName?.isEmpty == false ? att.fileName! : att.mimeType)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(onColoredBubble ? .white : .primary)
                    .lineLimit(1)
                if att.size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: att.size, countStyle: .file))
                        .font(.system(size: 10.5))
                        .foregroundStyle(onColoredBubble ? .white.opacity(0.75) : .secondary)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "eye")
                .font(.system(size: 12))
                .foregroundStyle(onColoredBubble ? .white.opacity(0.8) : .secondary)
        }
        .padding(8)
        .frame(maxWidth: 260)
        .background((onColoredBubble ? Color.black.opacity(0.12) : Color.primary.opacity(0.06)), in: RoundedRectangle(cornerRadius: 10))
    }

    private func richLinkPreviewCard(
        urlString: String,
        title: String?,
        description: String?,
        domain: String,
        imageLocalPath: String?
    ) -> some View {
        Button {
            if let url = URL(string: urlString),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                NSWorkspace.shared.open(url)
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                if let path = imageLocalPath, let img = NSImage(contentsOfFile: path) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: 270, maxHeight: 145)
                        .clipped()
                }

                VStack(alignment: .leading, spacing: 3) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(message.isFromMe ? .white : .primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 11.5))
                            .foregroundStyle(message.isFromMe ? .white.opacity(0.84) : .secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "safari")
                            .font(.system(size: 10))
                        Text(domain)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(message.isFromMe ? .white.opacity(0.78) : Color.accentColor)
                    .padding(.top, 1)
                }
                .padding(9)
            }
            .frame(maxWidth: 270, alignment: .leading)
            .background(
                (message.isFromMe ? Color.black.opacity(0.16) : Color.primary.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(message.isFromMe ? Color.white.opacity(0.14) : Color.primary.opacity(0.08), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private func otpCopyButton(_ code: String) -> some View {
        Button {
            state.copyToClipboard(code, label: "Copied verification code \(code)")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "key.fill")
                    .font(.system(size: 10.5))
                Text("Copy \(code)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
            .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }

    private func reactionsBadgeOverlay(_ reactions: [Reaction]) -> some View {
        let myIds = state.selfParticipantIDs(for: conversation.id)
        let totalCount = reactions.reduce(0) { $0 + $1.participantIds.count }
        let isSingleBadge = reactions.count == 1 && totalCount == 1
        let pillBg = colorScheme == .dark ? Color(white: 0.16) : Color.white
        let anyMine = reactions.contains(where: { !Set($0.participantIds).isDisjoint(with: myIds) })
        let tooltipSummary = state.reactionTooltipSummary(for: reactions, in: conversation)
        let tooltipAlignment: Alignment = {
            if message.isFromMe { return .bottomTrailing }
            let isShortIncoming = message.text.count < 24 && visualMediaAttachments.isEmpty && message.linkPreview == nil
            return isShortIncoming ? .bottomLeading : .bottomTrailing
        }()

        return HStack(spacing: 3) {
            ForEach(reactions) { r in
                Button {
                    Task { await state.react(to: message, emoji: r.emoji) }
                } label: {
                    HStack(spacing: 2) {
                        Text(r.emoji)
                            .font(.system(size: 12))
                        if r.participantIds.count > 1 {
                            Text("\(r.participantIds.count)")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        hoveredReactionEmoji = r.emoji
                    } else if hoveredReactionEmoji == r.emoji {
                        hoveredReactionEmoji = nil
                    }
                }
            }
        }
        .padding(.horizontal, isSingleBadge ? 4.5 : 6.5)
        .padding(.vertical, 2)
        .frame(minWidth: 22, minHeight: 22)
        .background(anyMine ? Color.accentColor.opacity(colorScheme == .dark ? 0.35 : 0.14) : pillBg, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color(nsColor: .textBackgroundColor), lineWidth: 2)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 3, y: 1)
        .onHover { hovering in
            isHoveringReactions = hovering
            if !hovering {
                hoveredReactionEmoji = nil
            }
            onReactionHoverChange?(hovering)
        }
        .overlay(alignment: tooltipAlignment) {
            if isHoveringReactions {
                reactionTooltipCard(reactions)
                    .offset(y: -26)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHoveringReactions)
        .help(tooltipSummary)
    }

    private func reactionTooltipCard(_ reactions: [Reaction]) -> some View {
        let displayReactions: [Reaction] = {
            if let emoji = hoveredReactionEmoji,
               let match = reactions.first(where: { $0.emoji == emoji }) {
                return [match]
            }
            return reactions
        }()

        return VStack(alignment: .leading, spacing: 4) {
            ForEach(displayReactions) { r in
                let names = state.resolvedReactorNames(for: r, in: conversation)
                HStack(alignment: .top, spacing: 6) {
                    Text(r.emoji)
                        .font(.system(size: 12))
                    if names.count <= 2 {
                        Text(names.joined(separator: ", "))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                    } else {
                        VStack(alignment: .leading, spacing: 1.5) {
                            ForEach(names, id: \.self) { name in
                                Text(name)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .fixedSize()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.16), radius: 6, y: 2)
        .allowsHitTesting(false)
    }

    private var hoverActions: some View {
        HStack(spacing: 3) {
            Button {
                showReactionPopover.toggle()
            } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Add Reaction")
            .popover(isPresented: $showReactionPopover, arrowEdge: .top) {
                ReactionPickerView { emoji in
                    showReactionPopover = false
                    Task { await state.react(to: message, emoji: emoji) }
                }
            }

            Button {
                state.replyingTo = message
            } label: {
                Image(systemName: "arrowshape.turn.up.left")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Reply")
        }
        .padding(.bottom, hasReactions ? 18 : 0)
        .opacity(isHovered || showReactionPopover ? 1 : 0)
        .allowsHitTesting(isHovered || showReactionPopover)
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if message.isFromMe && message.status == "failed" {
            Button("Retry Sending") {
                Task { await state.retryFailedMessage(message) }
            }
            Divider()
        }
        Button("Reply") {
            state.replyingTo = message
        }
        Menu("React") {
            ForEach(["❤️", "👍", "👎", "😂", "😮", "😢", "🔥"], id: \.self) { emoji in
                Button(emoji) {
                    Task { await state.react(to: message, emoji: emoji) }
                }
            }
        }
        if !message.text.isEmpty {
            Button("Copy Text") {
                state.copyToClipboard(message.text, label: "Copied message text")
            }
        }
        if let otp = message.otpCode, !otp.isEmpty {
            Button("Copy Verification Code (\(otp))") {
                state.copyToClipboard(otp, label: "Copied code \(otp)")
            }
        }
        if let firstAtt = renderableAttachments.first {
            Button("Quick Look Attachment") {
                state.openQuickLook(for: firstAtt)
            }
        }
        Divider()
        Button("Delete Message", role: .destructive) {
            Task { await state.deleteMessage(message) }
        }
    }
}

/// Constrains a bubble's maximum width without greedily expanding short bubbles to that width.
private struct MaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cappedWidth = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        return child.sizeThatFits(ProposedViewSize(width: cappedWidth, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let cappedWidth = min(bounds.width, maxWidth)
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: cappedWidth, height: bounds.height)
        )
    }
}

enum RemoteMediaImageCache {
    static let shared: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 120
        return c
    }()

    static func clear() {
        shared.removeAllObjects()
    }
}

extension MessageBubbleView {
    static func fittedMediaSize(
        width: CGFloat?,
        height: CGFloat?,
        maxWidth: CGFloat = 300,
        maxHeight: CGFloat = 340,
        fallback: CGSize = CGSize(width: 240, height: 180)
    ) -> CGSize {
        guard let w = width, let h = height, w > 0, h > 0 else {
            return fallback
        }
        let scale = min(maxWidth / w, maxHeight / h, 1.0)
        return CGSize(
            width: max(84, round(w * scale)),
            height: max(84, round(h * scale))
        )
    }
}

/// Loads remote image attachments (including HEIC/HEIF/JPEG/PNG/WebP) natively via AppKit NSImage,
/// with automatic fallback to thumbnailMediaId and in-memory caching.
struct RemoteMediaImageView<Fallback: View>: View {
    let attachment: MediaAttachment
    let api: APIClient?
    var contentMode: ContentMode = .fit
    var placeholderSize: CGSize? = CGSize(width: 220, height: 150)
    var maxFittedSize: CGSize? = nil
    var inlinePlaceholderPath: String? = nil
    var retryToken: Bool = true
    @ViewBuilder let fallback: () -> Fallback

    @State private var loadedImage: NSImage?
    @State private var failed = false

    private var loadingFrameSize: CGSize? {
        if let maxFittedSize {
            return MessageBubbleView.fittedMediaSize(
                width: attachment.width.map(CGFloat.init),
                height: attachment.height.map(CGFloat.init),
                maxWidth: maxFittedSize.width,
                maxHeight: maxFittedSize.height,
                fallback: CGSize(width: 220, height: 165)
            )
        }
        return placeholderSize
    }

    var body: some View {
        Group {
            if let img = loadedImage {
                if let maxFittedSize {
                    let fitted = MessageBubbleView.fittedMediaSize(
                        width: img.size.width,
                        height: img.size.height,
                        maxWidth: maxFittedSize.width,
                        maxHeight: maxFittedSize.height
                    )
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .frame(width: fitted.width, height: fitted.height)
                        .clipped()
                } else {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            } else if failed {
                fallback()
            } else {
                let sz = loadingFrameSize
                ZStack {
                    if let path = inlinePlaceholderPath, let preview = NSImage(contentsOfFile: path) {
                        Image(nsImage: preview)
                            .resizable()
                            .aspectRatio(contentMode: contentMode)
                            .frame(width: sz?.width, height: sz?.height)
                            .blur(radius: 4)
                            .clipped()
                    } else {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.secondary.opacity(0.14))
                            .frame(width: sz?.width, height: sz?.height)
                    }
                    ProgressView().controlSize(.small)
                }
            }
        }
        .task(id: "\(attachment.mediaId)-\(attachment.thumbnailMediaId ?? "")-\(retryToken)") {
            await load()
        }
    }

    private func load() async {
        failed = false

        let candidates = [
            api?.mediaURL(for: attachment, thumbnail: false),
            api?.mediaURL(for: attachment, thumbnail: true),
        ].compactMap { $0 }

        var seen = Set<String>()
        for url in candidates {
            guard !Task.isCancelled else { return }
            guard seen.insert(url.absoluteString).inserted else { continue }
            let cacheKey = url.absoluteString as NSString
            if let cached = RemoteMediaImageCache.shared.object(forKey: cacheKey) {
                loadedImage = cached
                failed = false
                return
            }
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled else { return }
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let img = NSImage(data: data) else {
                    continue
                }
                RemoteMediaImageCache.shared.setObject(img, forKey: cacheKey)
                loadedImage = img
                failed = false
                return
            } catch {
                if Task.isCancelled { return }
                continue
            }
        }
        guard !Task.isCancelled else { return }
        failed = true
    }
}
