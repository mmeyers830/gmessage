import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct ComposerView: View {
    @Bindable public var state: AppState
    public let conversation: Conversation

    @State private var showGifPicker = false
    @State private var showFileImporter = false
    @State private var showGooglePhotosSheet = false
    @State private var isLoadingGif = false
    @State private var textHeight: CGFloat = 20
    @State private var textViewBox = ComposerTextViewBox()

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
                Menu {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Upload from Mac…", systemImage: "arrow.up.doc")
                    }

                    Button {
                        showGooglePhotosSheet = true
                    } label: {
                        Label("Google Photos…", systemImage: "photo.stack")
                    }

                    Button {
                        showGifPicker = true
                    } label: {
                        Label("Search GIFs…", systemImage: "magnifyingglass")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Attachments, Photos & GIFs")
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
                                && !state.showInThreadSearch,
                            onSubmit: { sendCurrent() },
                            onPasteImage: { data, fileName, mimeType in
                                state.addPendingImageData(data, fileName: fileName, mimeType: mimeType, to: conversation.id)
                            },
                            onPasteFile: { url in
                                state.addPendingFile(url, to: conversation.id)
                            },
                            onUserInteraction: {
                                state.handleExplicitChatInteraction(for: conversation.id)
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
                        if let tv = textViewBox.textView {
                            tv.window?.makeFirstResponder(tv)
                        }
                        NSApp.orderFrontCharacterPalette(nil)
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary.opacity(0.85))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help("Emoji Picker (⌃⌘Space)")
                    .padding(.trailing, 4)
                    .padding(.bottom, 3)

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
        .onChange(of: state.replyingTo?.id) { _, newId in
            if newId != nil, state.replyingTo?.conversationId == conversation.id {
                state.requestComposerFocus()
            }
        }
        .onChange(of: conversation.id) { _, _ in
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
                    VStack(spacing: 4) {
                        Image(systemName: "doc.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        Text(att.fileName)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                    }
                    .frame(width: 78, height: 68)
                    .background(Color.primary.opacity(0.07))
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
        textHeight = minTextHeight
        Task { await state.sendComposedMessage(in: conversation.id) }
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
