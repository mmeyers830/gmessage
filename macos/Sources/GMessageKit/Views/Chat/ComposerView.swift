import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
public final class EmojiAutocompleteState {
    public var activeShortcode: ActiveEmojiShortcode?
    public var suggestions: [EmojiEntry] = []
    public var selectedIndex: Int = 0
    @ObservationIgnored public var dismissedColonLocation: Int?
    @ObservationIgnored public var onAccept: ((EmojiEntry) -> Void)?

    public init() {}

    public func clear() {
        activeShortcode = nil
        suggestions = []
        selectedIndex = 0
        dismissedColonLocation = nil
    }
}

public struct ComposerView: View {
    @Bindable public var state: AppState
    public let conversation: Conversation
    @Bindable public var emojiAutocomplete: EmojiAutocompleteState

    @State private var showGifPicker = false
    @State private var showEmojiPicker = false
    @State private var showFileImporter = false
    @State private var showGooglePhotosSheet = false
    @State private var isLoadingGif = false
    @State private var textHeight: CGFloat = 20
    @State private var textViewBox = ComposerTextViewBox()

    public init(state: AppState, conversation: Conversation, emojiAutocomplete: EmojiAutocompleteState) {
        self.state = state
        self.conversation = conversation
        self.emojiAutocomplete = emojiAutocomplete
    }

    private var stagedAttachments: [PendingAttachment] {
        state.pendingAttachments[conversation.id] ?? []
    }

    private let minTextHeight: CGFloat = 20
    private let maxTextHeight: CGFloat = 118

    private var draftBinding: Binding<String> {
        Binding(
            get: { state.drafts[conversation.id] ?? "" },
            set: { state.updateDraft($0, for: conversation.id) }
        )
    }

    private var sendAccentColor: Color {
        if conversation.isRcs {
            return Color(red: 0.04, green: 0.52, blue: 1.0)
        }
        return state.bubbleColorStyle == "google"
            ? Color(red: 0.24, green: 0.56, blue: 0.96)
            : Color(red: 0.18, green: 0.78, blue: 0.35)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.6)

            // Reply preview banner
            if let replying = state.replyingTo, replying.conversationId == conversation.id {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Replying to \(state.resolvedSenderName(for: replying))")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(replying.text.isEmpty ? "Attachment" : replying.text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        state.replyingTo = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.03))
            }

            // Staged attachments preview tray (photos are additive; GIF replaces existing GIF; nothing sends until user clicks Send)
            if !stagedAttachments.isEmpty || isLoadingGif {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(stagedAttachments) { att in
                            stagedAttachmentCard(att)
                        }
                        if isLoadingGif {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: 68, height: 68)
                                .overlay(ProgressView().controlSize(.small))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background(Color.primary.opacity(0.03))
            }

            // Compact iMessage-style composer row
            HStack(alignment: .bottom, spacing: 8) {
                AttachmentMenuButton(
                    onUploadFile: { showFileImporter = true },
                    onGooglePhotos: { showGooglePhotosSheet = true },
                    onSearchGifs: { showGifPicker = true }
                )
                .padding(.bottom, 2)

                // Expanding pill text field
                HStack(alignment: .bottom, spacing: 4) {
                    ZStack(alignment: .topLeading) {
                        if draftBinding.wrappedValue.isEmpty {
                            Text(conversation.isRcs ? "RCS Message" : "Text Message • SMS")
                                .font(.system(size: 13.5))
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 11)
                                .padding(.top, 7)
                                .allowsHitTesting(false)
                        }

                        GrowingMessageTextView(
                            text: draftBinding,
                            measuredHeight: $textHeight,
                            minHeight: minTextHeight,
                            maxHeight: maxTextHeight,
                            textViewBox: textViewBox,
                            focusRequestId: state.composerFocusRequestId,
                            shouldAllowAutoFocus: state.selectedConversationId == conversation.id
                                && !state.showPairingSheet
                                && !state.showNewConversationSheet
                                && !state.showQuickSwitcher
                                && !state.showInThreadSearch
                                && !showEmojiPicker
                                && !showGifPicker,
                            onSubmit: { sendCurrent() },
                            onPasteImage: { data, fileName, mimeType in
                                state.addPendingImageData(data, fileName: fileName, mimeType: mimeType, to: conversation.id)
                            },
                            onPasteFile: { url in
                                state.addPendingFile(url, to: conversation.id)
                            },
                            onUserInteraction: {
                                state.handleExplicitChatInteraction(for: conversation.id)
                            },
                            onSelectionOrTextChange: { text, selection in
                                updateEmojiAutocomplete(text: text, selection: selection)
                            },
                            onSpecialKey: { event in
                                handleAutocompleteKeyDown(event)
                            }
                        )
                        .frame(height: min(max(textHeight, minTextHeight), maxTextHeight) + 12)
                    }

                    Button {
                        showGifPicker.toggle()
                    } label: {
                        if isLoadingGif {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 26, height: 26)
                        } else {
                            Text("GIF")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 2)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(Color.secondary.opacity(0.55), lineWidth: 1.1)
                                )
                                .frame(height: 26)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoadingGif)
                    .help("Add GIF")
                    .padding(.bottom, 3)
                    .popover(isPresented: $showGifPicker, arrowEdge: .top) {
                        GifPickerView { gif in
                            showGifPicker = false
                            stageSelectedGIF(gif)
                        }
                    }

                    Button {
                        showEmojiPicker.toggle()
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.system(size: 16))
                            .foregroundStyle(showEmojiPicker ? Color.accentColor : .secondary.opacity(0.85))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help("Emoji Picker")
                    .padding(.trailing, 4)
                    .padding(.bottom, 3)
                    .popover(isPresented: $showEmojiPicker, arrowEdge: .top) {
                        EmojiPickerView(
                            onSelect: { emoji in
                                insertEmojiIntoComposer(emoji, replacing: nil, restoreFocus: false)
                            },
                            onDismiss: {
                                showEmojiPicker = false
                            }
                        )
                    }

                    if canSend {
                        Button {
                            sendCurrent()
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(sendAccentColor, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Send (Return)")
                        .padding(.trailing, 4)
                        .padding(.bottom, 4)
                        .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                )
                .animation(.easeOut(duration: 0.14), value: canSend)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
        .onAppear {
            emojiAutocomplete.clear()
            emojiAutocomplete.onAccept = { entry in
                acceptEmojiSuggestion(entry)
            }
        }
        .onDisappear {
            emojiAutocomplete.clear()
        }
        .onChange(of: showEmojiPicker) { _, isShowing in
            if !isShowing {
                DispatchQueue.main.async {
                    if let tv = textViewBox.textView {
                        tv.window?.makeFirstResponder(tv)
                    }
                }
            }
        }
        .onChange(of: state.replyingTo?.id) { _, newId in
            if newId != nil, state.replyingTo?.conversationId == conversation.id {
                state.requestComposerFocus()
            }
        }
        .onChange(of: conversation.id) { _, _ in
            clearEmojiAutocomplete()
            if (state.drafts[conversation.id] ?? "").isEmpty {
                textHeight = minTextHeight
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.image, .movie, .gif, .pdf, .audio, .data],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                for url in urls {
                    state.addPendingFile(url, to: conversation.id)
                }
            }
        }
        .sheet(isPresented: $showGooglePhotosSheet) {
            GooglePhotosPickerSheet(api: state.api) { photos in
                for photo in photos {
                    state.addPendingImageData(
                        photo.data,
                        fileName: photo.fileName,
                        mimeType: photo.mimeType,
                        to: conversation.id
                    )
                }
            }
        }
    }

    private func stagedAttachmentCard(_ att: PendingAttachment) -> some View {
        ZStack(alignment: .topTrailing) {
            Group {
                switch att.kind {
                case .gif(let previewURL):
                    AnimatedGIFView(url: previewURL)
                        .frame(width: 84, height: 68)
                        .clipped()
                case .photo:
                    if let data = att.thumbnailData ?? att.data, let img = NSImage(data: data) {
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 68, height: 68)
                            .clipped()
                    } else {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 68, height: 68)
                            .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                    }
                case .file:
                    if att.mimeType.hasPrefix("video/"),
                       let thumb = att.thumbnailData,
                       let img = NSImage(data: thumb) {
                        ZStack {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 78, height: 68)
                                .clipped()
                            Color.black.opacity(0.22)
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.white.opacity(0.92))
                                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                        }
                        .frame(width: 78, height: 68)
                    } else {
                        let icon: String = {
                            if att.mimeType.hasPrefix("video/") { return "film" }
                            if att.mimeType.hasPrefix("audio/") { return "waveform" }
                            if att.mimeType == "application/pdf" { return "doc.richtext.fill" }
                            if att.mimeType.contains("vcard") { return "person.crop.circle.fill" }
                            if att.mimeType.contains("calendar") { return "calendar" }
                            return "doc.fill"
                        }()
                        VStack(spacing: 4) {
                            Image(systemName: icon)
                                .font(.title3)
                                .foregroundStyle(att.mimeType == "application/pdf" ? .red : Color.accentColor)
                            Text(att.fileName)
                                .font(.system(size: 10))
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                        }
                        .frame(width: 78, height: 68)
                        .background(Color.primary.opacity(0.07))
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .overlay(alignment: .bottomLeading) {
                if att.isGIF {
                    Text("GIF")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }

            Button {
                state.removePendingAttachment(att.id, from: conversation.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.white, Color.black.opacity(0.75))
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
            .help("Remove attachment")
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
    }

    private func stageSelectedGIF(_ gif: GIFItem) {
        isLoadingGif = true
        let convId = conversation.id
        Task {
            defer { isLoadingGif = false }
            do {
                let data = try await GifSearchService.shared.downloadGIFData(for: gif)
                state.setPendingGIF(gif, data: data, for: convId)
            } catch {
                state.showToast("Could not load GIF: \(error.localizedDescription)")
            }
        }
    }

    private var canSend: Bool {
        !draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !stagedAttachments.isEmpty
    }

    private func sendCurrent() {
        guard canSend else { return }
        clearEmojiAutocomplete()
        textHeight = minTextHeight
        Task { await state.sendComposedMessage(in: conversation.id) }
    }

    // MARK: - Emoji Picker & Slack-Style :shortcode: Autocomplete

    private func clearEmojiAutocomplete() {
        emojiAutocomplete.clear()
    }

    private func updateEmojiAutocomplete(text: String, selection: NSRange) {
        emojiAutocomplete.onAccept = { entry in
            acceptEmojiSuggestion(entry)
        }
        guard selection.length == 0 else {
            clearEmojiAutocomplete()
            return
        }

        // Auto-convert completed `:shortcode:` when the user types the closing colon (e.g. `:grimacing:`)
        if let exact = EmojiCatalog.exactShortcodeBeforeCursor(in: text, cursorUTF16: selection.location) {
            clearEmojiAutocomplete()
            insertEmojiIntoComposer(exact.entry.emoji, replacing: exact.rangeUTF16, restoreFocus: true, appendTrailingSpace: true)
            return
        }

        guard let match = EmojiCatalog.activeShortcodeQuery(in: text, cursorUTF16: selection.location) else {
            clearEmojiAutocomplete()
            return
        }

        if emojiAutocomplete.dismissedColonLocation == match.rangeUTF16.location {
            emojiAutocomplete.activeShortcode = nil
            emojiAutocomplete.suggestions = []
            return
        }
        emojiAutocomplete.dismissedColonLocation = nil

        let matches = EmojiCatalog.search(match.query, limit: 6)
        if matches.isEmpty {
            emojiAutocomplete.activeShortcode = nil
            emojiAutocomplete.suggestions = []
            emojiAutocomplete.selectedIndex = 0
            return
        }

        let previousSelectedID = emojiAutocomplete.suggestions.indices.contains(emojiAutocomplete.selectedIndex)
            ? emojiAutocomplete.suggestions[emojiAutocomplete.selectedIndex].id
            : nil
        emojiAutocomplete.activeShortcode = match
        emojiAutocomplete.suggestions = matches
        if let prevID = previousSelectedID, let newIdx = matches.firstIndex(where: { $0.id == prevID }) {
            emojiAutocomplete.selectedIndex = newIdx
        } else {
            emojiAutocomplete.selectedIndex = 0
        }
    }

    private func handleAutocompleteKeyDown(_ event: NSEvent) -> Bool {
        guard emojiAutocomplete.activeShortcode != nil, !emojiAutocomplete.suggestions.isEmpty else { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])

        switch event.keyCode {
        case 48: // Tab -> accept selected suggestion
            guard mods.isEmpty else { return false }
            let idx = min(max(emojiAutocomplete.selectedIndex, 0), emojiAutocomplete.suggestions.count - 1)
            acceptEmojiSuggestion(emojiAutocomplete.suggestions[idx])
            return true
        case 36, 76: // Return / Keypad Enter (without Shift) -> accept selected suggestion
            guard mods.isEmpty else { return false }
            let idx = min(max(emojiAutocomplete.selectedIndex, 0), emojiAutocomplete.suggestions.count - 1)
            acceptEmojiSuggestion(emojiAutocomplete.suggestions[idx])
            return true
        case 126: // Up Arrow
            emojiAutocomplete.selectedIndex = (emojiAutocomplete.selectedIndex - 1 + emojiAutocomplete.suggestions.count) % emojiAutocomplete.suggestions.count
            return true
        case 125: // Down Arrow
            emojiAutocomplete.selectedIndex = (emojiAutocomplete.selectedIndex + 1) % emojiAutocomplete.suggestions.count
            return true
        case 53: // Escape -> dismiss for this token
            emojiAutocomplete.dismissedColonLocation = emojiAutocomplete.activeShortcode?.rangeUTF16.location
            emojiAutocomplete.activeShortcode = nil
            emojiAutocomplete.suggestions = []
            emojiAutocomplete.selectedIndex = 0
            return true
        default:
            return false
        }
    }

    private func acceptEmojiSuggestion(_ entry: EmojiEntry) {
        let range = emojiAutocomplete.activeShortcode?.rangeUTF16
        clearEmojiAutocomplete()
        insertEmojiIntoComposer(entry.emoji, replacing: range, restoreFocus: true, appendTrailingSpace: true)
    }

    private func insertEmojiIntoComposer(_ emoji: String, replacing rangeUTF16: NSRange?, restoreFocus: Bool, appendTrailingSpace: Bool = false) {
        EmojiCatalog.recordRecent(emoji)
        if let tv = textViewBox.textView {
            let nsText = tv.string as NSString
            let currentLen = nsText.length
            let rawRange = rangeUTF16 ?? tv.selectedRange()
            let safeLoc = min(max(rawRange.location, 0), currentLen)
            let safeLen = min(max(rawRange.length, 0), currentLen - safeLoc)
            let safeRange = NSRange(location: safeLoc, length: safeLen)

            // Add a trailing space for autocomplete unless a space already follows the replaced token
            let afterIdx = safeLoc + safeLen
            let nextIsSpace = afterIdx < currentLen && nsText.character(at: afterIdx) == 32
            let insertion = (appendTrailingSpace && !nextIsSpace) ? "\(emoji) " : emoji

            if restoreFocus, tv.window?.firstResponder !== tv {
                tv.window?.makeFirstResponder(tv)
            }
            if tv.shouldChangeText(in: safeRange, replacementString: insertion) {
                tv.replaceCharacters(in: safeRange, with: insertion)
                tv.didChangeText()
                let caretPos = safeLoc + (insertion as NSString).length
                tv.setSelectedRange(NSRange(location: caretPos, length: 0))
            }
        } else {
            draftBinding.wrappedValue += appendTrailingSpace ? "\(emoji) " : emoji
        }
    }
}

public struct EmojiAutocompletePopup: View {
    public let query: String
    public let suggestions: [EmojiEntry]
    public let selectedIndex: Int
    public let onHover: (Int) -> Void
    public let onSelect: (EmojiEntry) -> Void

    public init(
        query: String,
        suggestions: [EmojiEntry],
        selectedIndex: Int,
        onHover: @escaping (Int) -> Void,
        onSelect: @escaping (EmojiEntry) -> Void
    ) {
        self.query = query
        self.suggestions = suggestions
        self.selectedIndex = selectedIndex
        self.onHover = onHover
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { idx, entry in
                let isSelected = idx == selectedIndex
                Button {
                    onSelect(entry)
                } label: {
                    HStack(spacing: 10) {
                        Text(entry.emoji)
                            .font(.system(size: 19))
                            .frame(width: 24, alignment: .center)

                        highlightedShortcode(entry.shortcode, query: query)
                            .font(.system(size: 13))
                            .lineLimit(1)

                        Spacer(minLength: 12)

                        if isSelected {
                            Text("Tab")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color.primary.opacity(0.08))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                                )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        onHover(idx)
                    }
                }
            }
        }
        .padding(6)
        .frame(width: 310)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        .background(PopupWindowAnchorView(identifier: "emoji-autocomplete-popup"))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("emoji-autocomplete-popup")
    }

    private func highlightedShortcode(_ shortcode: String, query: String) -> Text {
        let lowerCode = shortcode.lowercased()
        let lowerQuery = query.lowercased().replacingOccurrences(of: "-", with: "_")
        let altQuery = query.lowercased().replacingOccurrences(of: "_", with: "-")

        let matchRange = lowerCode.range(of: lowerQuery) ?? lowerCode.range(of: altQuery)
        guard let matchRange else {
            return Text(":\(shortcode):").foregroundColor(.primary)
        }
        let prefix = String(shortcode[..<matchRange.lowerBound])
        let matched = String(shortcode[matchRange])
        let suffix = String(shortcode[matchRange.upperBound...])

        return Text(":\(prefix)")
            .foregroundColor(.primary)
            + Text(matched)
            .foregroundColor(.orange)
            .bold()
            + Text("\(suffix):")
            .foregroundColor(.primary)
    }
}

private struct PopupWindowAnchorView: NSViewRepresentable {
    let identifier: String

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.identifier = NSUserInterfaceItemIdentifier(identifier)
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        nsView.identifier = NSUserInterfaceItemIdentifier(identifier)
    }
}

private final class ComposerTextViewBox {
    weak var textView: NSTextView?
}

/// Auto-growing NSTextView inside NSScrollView that starts at a compact single line (20pt)
/// and grows smoothly up to maxHeight as the user types or inserts Shift+Return newlines.
private struct GrowingMessageTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let textViewBox: ComposerTextViewBox
    let focusRequestId: UInt64
    let shouldAllowAutoFocus: Bool
    var onSubmit: () -> Void
    var onPasteImage: (Data, String, String) -> Void
    var onPasteFile: (URL) -> Void
    var onUserInteraction: () -> Void
    var onSelectionOrTextChange: (String, NSRange) -> Void
    var onSpecialKey: (NSEvent) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = PasteAwareTextView()
        tv.delegate = context.coordinator
        tv.onSubmit = { context.coordinator.parent.onSubmit() }
        tv.onPasteImage = { data, fileName, mimeType in
            context.coordinator.parent.onPasteImage(data, fileName, mimeType)
        }
        tv.onPasteFile = { url in
            context.coordinator.parent.onPasteFile(url)
        }
        tv.onLayoutWidthChange = { [weak coordinator = context.coordinator, weak tv] in
            if let tv { coordinator?.recalculateHeight(for: tv) }
        }
        tv.onMovedToWindow = { [weak coordinator = context.coordinator, weak tv] in
            if let tv { coordinator?.applyPendingFocusIfNeeded(for: tv) }
        }
        tv.onUserInteraction = {
            context.coordinator.parent.onUserInteraction()
        }
        tv.onSpecialKey = { event in
            context.coordinator.parent.onSpecialKey(event)
        }
        textViewBox.textView = tv

        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: 13.5)
        tv.textColor = .labelColor
        tv.insertionPointColor = .controlAccentColor
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.lineFragmentPadding = 5
        tv.string = text

        scroll.documentView = tv
        context.coordinator.scrollView = scroll
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight(for: tv)
            context.coordinator.applyPendingFocusIfNeeded(for: tv)
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = nsView.documentView as? PasteAwareTextView else { return }
        textViewBox.textView = tv
        if tv.string != text {
            context.coordinator.isUpdatingFromSwiftUI = true
            tv.string = text
            context.coordinator.isUpdatingFromSwiftUI = false
            context.coordinator.recalculateHeight(for: tv)
        }
        context.coordinator.applyPendingFocusIfNeeded(for: tv)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingMessageTextView
        weak var scrollView: NSScrollView?
        var isUpdatingFromSwiftUI = false
        var lastHandledFocusRequestId: UInt64 = 0

        init(_ parent: GrowingMessageTextView) {
            self.parent = parent
        }

        func applyPendingFocusIfNeeded(for tv: NSTextView, attemptsRemaining: Int = 15) {
            let reqId = parent.focusRequestId
            guard reqId > 0, reqId != lastHandledFocusRequestId else { return }
            guard parent.shouldAllowAutoFocus else {
                // Consume the request so dismissing a sheet later doesn't unexpectedly yank focus
                lastHandledFocusRequestId = reqId
                return
            }
            guard let win = tv.window, win.isVisible else {
                if attemptsRemaining > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self, weak tv] in
                        guard let self, let tv else { return }
                        self.applyPendingFocusIfNeeded(for: tv, attemptsRemaining: attemptsRemaining - 1)
                    }
                }
                return
            }
            if win.attachedSheet != nil || NSEvent.pressedMouseButtons != 0 {
                if attemptsRemaining > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak tv] in
                        guard let self, let tv else { return }
                        self.applyPendingFocusIfNeeded(for: tv, attemptsRemaining: attemptsRemaining - 1)
                    }
                }
                return
            }
            lastHandledFocusRequestId = reqId
            DispatchQueue.main.async { [weak self, weak tv] in
                guard let self, let tv, let win = tv.window, win.isVisible else { return }
                guard self.parent.shouldAllowAutoFocus,
                      win.attachedSheet == nil,
                      NSEvent.pressedMouseButtons == 0 else { return }
                if win.firstResponder !== tv {
                    win.makeFirstResponder(tv)
                    let len = (tv.string as NSString).length
                    tv.setSelectedRange(NSRange(location: len, length: 0))
                }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI, let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
            recalculateHeight(for: tv)
            parent.onSelectionOrTextChange(tv.string, tv.selectedRange())
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI, let tv = notification.object as? NSTextView else { return }
            DispatchQueue.main.async { [weak self, weak tv] in
                guard let self, let tv, !self.isUpdatingFromSwiftUI else { return }
                self.parent.onSelectionOrTextChange(tv.string, tv.selectedRange())
            }
        }

        func recalculateHeight(for tv: NSTextView) {
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            let width = tv.bounds.width
            if width > 20 {
                tc.containerSize = NSSize(width: width - tv.textContainerInset.width * 2, height: .greatestFiniteMagnitude)
            }
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            // Account for trailing newline so Shift+Return immediately expands a line
            var contentHeight = ceil(used.height)
            if tv.string.hasSuffix("\n") {
                contentHeight += ceil(tv.font?.boundingRectForFont.height ?? 17)
            }
            let clamped = min(max(contentHeight, parent.minHeight), parent.maxHeight)
            scrollView?.hasVerticalScroller = contentHeight > parent.maxHeight
            if abs(parent.measuredHeight - clamped) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

private final class PasteAwareTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onPasteImage: ((Data, String, String) -> Void)?
    var onPasteFile: ((URL) -> Void)?
    var onLayoutWidthChange: (() -> Void)?
    var onMovedToWindow: (() -> Void)?
    var onUserInteraction: (() -> Void)?
    var onSpecialKey: ((NSEvent) -> Bool)?
    private var lastWidth: CGFloat = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onMovedToWindow?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        onUserInteraction?()
        super.mouseDown(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastWidth) > 1 {
            lastWidth = newSize.width
            onLayoutWidthChange?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), onSpecialKey?(event) == true {
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76),
           !event.modifierFlags.contains(.shift),
           !hasMarkedText() {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general

        // 1. Pasted local file URLs from Finder (photos, videos, PDFs, GIFs, etc.)
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let regularFiles = urls.filter { url in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
            }
            if !regularFiles.isEmpty {
                for url in regularFiles {
                    onPasteFile?(url)
                }
                return
            }
        }

        // 2. Preserve raw animated GIF bytes before flattening through NSImage/TIFF
        let gifType = NSPasteboard.PasteboardType("com.compuserve.gif")
        if let gifData = pb.data(forType: gifType), !gifData.isEmpty {
            onPasteImage?(gifData, "clipboard.gif", "image/gif")
            return
        }

        // 3. Explicit raster image types on pasteboard (works even when browsers also put a URL/filename string)
        let types = pb.types ?? []
        let jpegType = NSPasteboard.PasteboardType("public.jpeg")
        let hasExplicitImage = types.contains(.png) || types.contains(.tiff) || types.contains(jpegType)
        if hasExplicitImage {
            if let pngData = pb.data(forType: .png), !pngData.isEmpty {
                onPasteImage?(pngData, "clipboard.png", "image/png")
                return
            }
            if let jpgData = pb.data(forType: jpegType), !jpgData.isEmpty {
                onPasteImage?(jpgData, "clipboard.jpg", "image/jpeg")
                return
            }
            if let img = NSImage(pasteboard: pb),
               let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                onPasteImage?(png, "clipboard.png", "image/png")
                return
            }
        }

        super.paste(sender)
    }
}

/// Pure SwiftUI circular "+" button backed by a native `NSMenu` popup.
/// Avoids AppKit `NSPopUpButtonCell` (`.menuStyle(.borderlessButton)` / `.menuStyle(.button)`)
/// stripping the circular background or drawing stray bezel/divider artifacts on macOS.
private struct AttachmentMenuButton: View {
    let onUploadFile: () -> Void
    let onGooglePhotos: () -> Void
    let onSearchGifs: () -> Void

    @State private var isHovered = false
    @State private var anchorBox = WeakNSViewBox()

    var body: some View {
        Button {
            popUpMenu()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(isHovered ? 0.14 : 0.09), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(box: anchorBox))
        .onHover { isHovered = $0 }
        .help("Attachments, Photos & GIFs")
    }

    private func popUpMenu() {
        guard let view = anchorBox.view else { return }
        let target = MenuActionTarget(
            onUploadFile: onUploadFile,
            onGooglePhotos: onGooglePhotos,
            onSearchGifs: onSearchGifs
        )
        let menu = NSMenu()
        menu.autoenablesItems = false

        let uploadItem = NSMenuItem(title: "Upload from Mac…", action: #selector(MenuActionTarget.uploadFile), keyEquivalent: "")
        uploadItem.target = target
        uploadItem.image = NSImage(systemSymbolName: "arrow.up.doc", accessibilityDescription: nil)
        menu.addItem(uploadItem)

        let photosItem = NSMenuItem(title: "Google Photos…", action: #selector(MenuActionTarget.googlePhotos), keyEquivalent: "")
        photosItem.target = target
        photosItem.image = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: nil)
        menu.addItem(photosItem)

        let gifsItem = NSMenuItem(title: "Search GIFs…", action: #selector(MenuActionTarget.searchGifs), keyEquivalent: "")
        gifsItem.target = target
        gifsItem.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        menu.addItem(gifsItem)

        // Retain `target` for the duration of the synchronous modal menu tracking loop.
        _ = withExtendedLifetime(target) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.minY - 4), in: view)
        }
        isHovered = false
    }

    private final class WeakNSViewBox {
        weak var view: NSView?
    }

    private final class MenuActionTarget: NSObject {
        let onUploadFile: () -> Void
        let onGooglePhotos: () -> Void
        let onSearchGifs: () -> Void

        init(onUploadFile: @escaping () -> Void, onGooglePhotos: @escaping () -> Void, onSearchGifs: @escaping () -> Void) {
            self.onUploadFile = onUploadFile
            self.onGooglePhotos = onGooglePhotos
            self.onSearchGifs = onSearchGifs
        }

        @objc func uploadFile() { onUploadFile() }
        @objc func googlePhotos() { onGooglePhotos() }
        @objc func searchGifs() { onSearchGifs() }
    }

    private struct MenuAnchorView: NSViewRepresentable {
        let box: WeakNSViewBox

        func makeNSView(context: Context) -> AnchorView {
            let v = AnchorView()
            v.identifier = NSUserInterfaceItemIdentifier("composer-attachment-button")
            box.view = v
            return v
        }

        func updateNSView(_ nsView: AnchorView, context: Context) {
            box.view = nsView
        }

        final class AnchorView: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}
