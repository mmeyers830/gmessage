import AppKit
import SwiftUI

/// Native AppKit cursor rect overlay (`resetCursorRects`) that shows a pointing-hand cursor
/// without using `NSCursor.push()`/`pop()`, so the cursor can never get stuck on scroll or dismiss.
struct PointingHandCursorOverlay: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ nsView: CursorView, context: Context) {}

    final class CursorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }
}

/// Selectable message text view with first-class macOS link hover UX:
/// - `NSCursor.pointingHand` over links and `NSCursor.iBeam` over surrounding text
/// - Rounded-pill hover highlight and brighter link color on the hovered link only
/// - Exact destination URL tooltip when hovering a link (instead of bubble metadata)
/// - Native text selection, drag-to-copy, and single-click link opening
struct SelectableLinkTextView: NSViewRepresentable {
    let text: String
    let isFromMe: Bool
    let colorScheme: ColorScheme
    var onHoverChange: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onHoverChange: onHoverChange)
    }

    func makeNSView(context: Context) -> LinkAwareTextView {
        // Explicitly construct with TextKit 1 (NSLayoutManager) so layout measurement,
        // per-link hit-testing, and rounded hover-pill drawing never switch mid-flight from TextKit 2.
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        let tv = LinkAwareTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 20), textContainer: textContainer)
        tv.delegate = context.coordinator
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.drawsBackground = false
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainerInset = NSSize(width: 3, height: 1)
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.focusRingType = .none
        tv.onHoverChange = { hovering in
            context.coordinator.onHoverChange?(hovering)
        }
        applyContent(to: tv)
        return tv
    }

    func updateNSView(_ nsView: LinkAwareTextView, context: Context) {
        context.coordinator.onHoverChange = onHoverChange
        nsView.onHoverChange = { hovering in
            context.coordinator.onHoverChange?(hovering)
        }
        applyContent(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LinkAwareTextView, context: Context) -> CGSize? {
        let insetX = nsView.textContainerInset.width * 2
        let insetY = nsView.textContainerInset.height * 2
        let proposedWidth: CGFloat = {
            guard let w = proposal.width, w.isFinite else { return 420 }
            return w
        }()
        if proposedWidth <= 0 {
            return CGSize(width: 1, height: 18)
        }
        let maxTextWidth = max(proposedWidth - insetX, 20)
        let rect = nsView.attributedString().boundingRect(
            with: NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return CGSize(
            width: ceil(min(max(rect.width, 1) + insetX + 2, proposedWidth)),
            height: ceil(max(rect.height, 16) + insetY + 1)
        )
    }

    private func applyContent(to tv: LinkAwareTextView) {
        let isDark = colorScheme == .dark
        let baseColor: NSColor = isFromMe ? .white : .labelColor
        let linkColor: NSColor = {
            if isFromMe {
                return NSColor.white.withAlphaComponent(0.95)
            }
            return isDark
                ? NSColor(red: 0.38, green: 0.74, blue: 1.0, alpha: 1.0)
                : NSColor.linkColor
        }()
        let hoveredLinkColor: NSColor = {
            if isFromMe {
                return .white
            }
            return isDark
                ? NSColor(red: 0.56, green: 0.84, blue: 1.0, alpha: 1.0)
                : NSColor(red: 0.0, green: 0.36, blue: 0.86, alpha: 1.0)
        }()
        let hoverPillColor: NSColor = {
            if isFromMe {
                return NSColor.white.withAlphaComponent(0.22)
            }
            return isDark
                ? NSColor(red: 0.38, green: 0.74, blue: 1.0, alpha: 0.20)
                : NSColor.controlAccentColor.withAlphaComponent(0.14)
        }()

        tv.configure(
            text: text,
            font: .systemFont(ofSize: 13.5),
            baseColor: baseColor,
            linkColor: linkColor,
            hoveredLinkColor: hoveredLinkColor,
            hoverPillColor: hoverPillColor
        )
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onHoverChange: ((Bool) -> Void)?

        init(onHoverChange: ((Bool) -> Void)?) {
            self.onHoverChange = onHoverChange
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let u = link as? URL {
                url = u
            } else if let s = link as? String {
                url = URL(string: s)
            } else {
                url = nil
            }
            guard let url,
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto", "tel"].contains(scheme) else {
                return false
            }
            NSWorkspace.shared.open(url)
            return true
        }
    }

    final class LinkAwareTextView: NSTextView {
        var onHoverChange: ((Bool) -> Void)?
        private(set) var hoveredLinkRange: NSRange?
        private var trackingArea: NSTrackingArea?

        private var lastText: String = ""
        private var baseColor: NSColor = .labelColor
        private var linkColor: NSColor = .linkColor
        private var hoveredLinkColor: NSColor = .linkColor
        private var hoverPillColor: NSColor = NSColor.controlAccentColor.withAlphaComponent(0.18)
        private var linkFont: NSFont = .systemFont(ofSize: 13.5)
        private var linkRanges: [(range: NSRange, url: URL)] = []

        func configure(
            text: String,
            font: NSFont,
            baseColor: NSColor,
            linkColor: NSColor,
            hoveredLinkColor: NSColor,
            hoverPillColor: NSColor
        ) {
            let needsRebuild = text != lastText
                || self.baseColor != baseColor
                || self.linkColor != linkColor
                || self.hoveredLinkColor != hoveredLinkColor
                || self.hoverPillColor != hoverPillColor
            self.linkFont = font
            self.baseColor = baseColor
            self.linkColor = linkColor
            self.hoveredLinkColor = hoveredLinkColor
            self.hoverPillColor = hoverPillColor

            // Keep AppKit's link attributes aligned so hovered & non-hovered links never turn default dark blue
            self.linkTextAttributes = [
                .cursor: NSCursor.pointingHand,
            ]

            guard needsRebuild else { return }
            self.lastText = text
            self.linkRanges = LinkPreviewService.detectedLinkRanges(in: text)
            self.hoveredLinkRange = nil
            rebuildAttributedString()
        }

        private func rebuildAttributedString() {
            let attr = NSMutableAttributedString(
                string: lastText,
                attributes: [
                    .font: linkFont,
                    .foregroundColor: baseColor,
                ]
            )
            for item in linkRanges {
                let isHovered = hoveredLinkRange == item.range
                attr.addAttributes([
                    .link: item.url,
                    .foregroundColor: isHovered ? hoveredLinkColor : linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: (isHovered ? hoveredLinkColor : linkColor.withAlphaComponent(0.72)),
                ], range: item.range)
            }
            textStorage?.setAttributedString(attr)
            needsDisplay = true
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            let contentWidth = max(newSize.width - textContainerInset.width * 2, 1)
            if let tc = textContainer, abs(tc.containerSize.width - contentWidth) > 0.5 {
                tc.containerSize = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                clearHoveredLink()
                onHoverChange?(false)
            }
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            onHoverChange?(true)
            updateHover(at: convert(event.locationInWindow, from: nil))
        }

        override func mouseMoved(with event: NSEvent) {
            super.mouseMoved(with: event)
            updateHover(at: convert(event.locationInWindow, from: nil))
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            clearHoveredLink()
            onHoverChange?(false)
        }

        /// Exposed for live AppKit hover verification tests.
        func updateHover(at point: NSPoint) {
            guard let hit = linkHit(at: point) else {
                clearHoveredLink()
                return
            }
            if hoveredLinkRange != hit.range {
                hoveredLinkRange = hit.range
                toolTip = hit.url.absoluteString
                rebuildAttributedString()
            }
        }

        func clearHoveredLink() {
            guard hoveredLinkRange != nil || toolTip != nil else { return }
            hoveredLinkRange = nil
            toolTip = nil
            rebuildAttributedString()
        }

        private func linkHit(at point: NSPoint) -> (range: NSRange, url: URL)? {
            guard let lm = layoutManager, let tc = textContainer, !linkRanges.isEmpty else { return nil }
            let adjusted = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            guard lm.usedRect(for: tc).insetBy(dx: -4, dy: -2).contains(adjusted) else { return nil }
            var fraction: CGFloat = 0
            let idx = lm.characterIndex(for: adjusted, in: tc, fractionOfDistanceBetweenInsertionPoints: &fraction)
            guard idx < (lastText as NSString).length else { return nil }
            for item in linkRanges where NSLocationInRange(idx, item.range) {
                let glyphRange = lm.glyphRange(forCharacterRange: item.range, actualCharacterRange: nil)
                var insideGlyphRect = false
                lm.enumerateEnclosingRects(forGlyphRange: glyphRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { rect, stop in
                    if rect.insetBy(dx: -2, dy: -1).contains(adjusted) {
                        insideGlyphRect = true
                        stop.pointee = true
                    }
                }
                if insideGlyphRect {
                    return item
                }
            }
            return nil
        }

        override func drawBackground(in rect: NSRect) {
            super.drawBackground(in: rect)
            guard let hoveredRange = hoveredLinkRange,
                  let lm = layoutManager,
                  let tc = textContainer else { return }
            let glyphRange = lm.glyphRange(forCharacterRange: hoveredRange, actualCharacterRange: nil)
            hoverPillColor.setFill()
            lm.enumerateEnclosingRects(forGlyphRange: glyphRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { lineRect, _ in
                var pill = lineRect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
                pill = pill.insetBy(dx: -3, dy: -1)
                let path = NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4)
                path.fill()
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let pt = convert(event.locationInWindow, from: nil)
            if let hit = linkHit(at: pt) {
                let menu = NSMenu()
                let openItem = NSMenuItem(title: "Open Link", action: #selector(openContextLink(_:)), keyEquivalent: "")
                openItem.representedObject = hit.url
                openItem.target = self
                menu.addItem(openItem)

                let copyItem = NSMenuItem(title: "Copy Link", action: #selector(copyContextLink(_:)), keyEquivalent: "")
                copyItem.representedObject = hit.url
                copyItem.target = self
                menu.addItem(copyItem)
                return menu
            }
            // Fall through to SwiftUI's bubble `.contextMenu` when right-clicking non-link text without a selection
            if selectedRange().length == 0 {
                return nil
            }
            return super.menu(for: event)
        }

        @objc private func openContextLink(_ sender: NSMenuItem) {
            if let url = sender.representedObject as? URL {
                NSWorkspace.shared.open(url)
            }
        }

        @objc private func copyContextLink(_ sender: NSMenuItem) {
            if let url = sender.representedObject as? URL {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
        }
    }
}

/// Interactive rich link preview card with smooth hover highlight, border glow,
/// external-link cue, pointing-hand cursor, and URL tooltip.
struct RichLinkPreviewCard: View {
    let urlString: String
    let title: String?
    let description: String?
    let domain: String
    let imageLocalPath: String?
    let isFromMe: Bool

    @State private var isHovered = false

    var body: some View {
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
                        .overlay(Color.white.opacity(isHovered ? 0.05 : 0))
                }

                VStack(alignment: .leading, spacing: 3) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(isFromMe ? .white : .primary)
                            .underline(isHovered, color: isFromMe ? .white.opacity(0.8) : .primary.opacity(0.6))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 11.5))
                            .foregroundStyle(isFromMe ? .white.opacity(0.86) : .secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "safari")
                            .font(.system(size: 10))
                        Text(domain)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .opacity(isHovered ? 0.95 : 0.45)
                            .offset(x: isHovered ? 1 : 0, y: isHovered ? -1 : 0)
                    }
                    .foregroundStyle(isFromMe ? .white.opacity(isHovered ? 0.96 : 0.80) : Color.accentColor)
                    .padding(.top, 1)
                }
                .padding(9)
            }
            .frame(maxWidth: 270, alignment: .leading)
            .background(
                cardFill,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(cardBorder, lineWidth: isHovered ? 1.0 : 0.75)
            )
            .background(PointingHandCursorOverlay())
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .help(urlString)
    }

    private var cardFill: Color {
        if isFromMe {
            return Color.black.opacity(isHovered ? 0.24 : 0.16)
        }
        return Color.primary.opacity(isHovered ? 0.11 : 0.06)
    }

    private var cardBorder: Color {
        if isFromMe {
            return Color.white.opacity(isHovered ? 0.30 : 0.14)
        }
        return isHovered ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08)
    }
}
