import AppKit
import AVFoundation
import Contacts
import PDFKit
import SwiftUI

public struct VCardSummary: Sendable {
    public let displayName: String
    public let subtitle: String?
    public let initials: String

    public static func parse(from data: Data, fallbackFileName: String?) -> VCardSummary? {
        if let contacts = try? CNContactVCardSerialization.contacts(with: data),
           let first = contacts.first {
            let full = [first.givenName, first.familyName]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let org = first.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = !full.isEmpty ? full : (!org.isEmpty ? org : fallbackBaseName(fallbackFileName))
            let phone = first.phoneNumbers.first?.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = (first.emailAddresses.first?.value as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sub: String? = {
                if let phone, !phone.isEmpty { return phone }
                if let email, !email.isEmpty { return email }
                if !org.isEmpty && org != name { return org }
                return nil
            }()
            return VCardSummary(
                displayName: name,
                subtitle: sub,
                initials: PhoneNormalizer.initials(for: name)
            )
        }
        return nil
    }

    static func fallbackBaseName(_ fileName: String?) -> String {
        guard let fn = fileName?.trimmingCharacters(in: .whitespacesAndNewlines), !fn.isEmpty else {
            return "Contact"
        }
        let stem = URL(fileURLWithPath: fn).deletingPathExtension().lastPathComponent
        return stem.isEmpty ? fn : stem
    }
}

public struct CalendarEventSummary: Sendable {
    public let title: String
    public let startDate: Date?
    public let location: String?

    public static func parse(from data: Data, fallbackFileName: String?) -> CalendarEventSummary? {
        guard let raw = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        // Unfold RFC 5545 folded lines (CRLF/LF followed by space or tab)
        let unfolded = raw
            .replacingOccurrences(of: "\r\n ", with: "")
            .replacingOccurrences(of: "\r\n\t", with: "")
            .replacingOccurrences(of: "\n ", with: "")
            .replacingOccurrences(of: "\n\t", with: "")
        let lines = unfolded.components(separatedBy: .newlines)

        var inEvent = false
        var summary: String?
        var location: String?
        var dtStartRaw: String?
        var dtStartTZID: String?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "BEGIN:VEVENT" {
                inEvent = true
                continue
            }
            if trimmed == "END:VEVENT" {
                break
            }
            guard inEvent || summary == nil else { continue }
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let keyPart = String(trimmed[..<colonIdx])
            let keySegments = keyPart.split(separator: ";").map(String.init)
            let keyName = (keySegments.first ?? keyPart).uppercased()
            let value = String(trimmed[trimmed.index(after: colonIdx)...])
                .replacingOccurrences(of: "\\,", with: ",")
                .replacingOccurrences(of: "\\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            switch keyName {
            case "SUMMARY" where !value.isEmpty:
                summary = value
            case "LOCATION" where !value.isEmpty:
                location = value
            case "DTSTART" where !value.isEmpty:
                dtStartRaw = value
                for seg in keySegments.dropFirst() {
                    if seg.uppercased().hasPrefix("TZID=") {
                        dtStartTZID = String(seg.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                    }
                }
            default:
                break
            }
        }

        let fallback = VCardSummary.fallbackBaseName(fallbackFileName)
        let title = summary ?? (fallback == "Contact" ? "Calendar Event" : fallback)
        let startDate = dtStartRaw.flatMap { parseICSDate($0, tzid: dtStartTZID) }
        return CalendarEventSummary(title: title, startDate: startDate, location: location)
    }

    private static func parseICSDate(_ raw: String, tzid: String?) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if raw.hasSuffix("Z") {
            formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter.date(from: raw)
        }
        let tz = tzid.flatMap(TimeZone.init(identifier:)) ?? .current
        formatter.timeZone = tz
        if raw.contains("T") {
            formatter.dateFormat = "yyyyMMdd'T'HHmmss"
            return formatter.date(from: raw)
        }
        formatter.dateFormat = "yyyyMMdd"
        return formatter.date(from: raw)
    }
}

public final class PDFPreviewEntry: @unchecked Sendable {
    public let thumbnail: NSImage
    public let pageCount: Int

    public init(thumbnail: NSImage, pageCount: Int) {
        self.thumbnail = thumbnail
        self.pageCount = pageCount
    }
}

@MainActor
public final class RichAttachmentCache {
    public static let shared = RichAttachmentCache()
    private let pdfCache = NSCache<NSString, PDFPreviewEntry>()
    private var vcardCache: [String: VCardSummary] = [:]
    private var calendarCache: [String: CalendarEventSummary] = [:]

    private init() {
        pdfCache.countLimit = 40
    }

    public func pdf(for key: String) -> PDFPreviewEntry? { pdfCache.object(forKey: key as NSString) }
    public func storePDF(_ entry: PDFPreviewEntry, for key: String) { pdfCache.setObject(entry, forKey: key as NSString) }

    public func vcard(for key: String) -> VCardSummary? { vcardCache[key] }
    public func storeVCard(_ entry: VCardSummary, for key: String) { vcardCache[key] = entry }

    public func calendar(for key: String) -> CalendarEventSummary? { calendarCache[key] }
    public func storeCalendar(_ entry: CalendarEventSummary, for key: String) { calendarCache[key] = entry }

    public func clear() {
        pdfCache.removeAllObjects()
        vcardCache.removeAll()
        calendarCache.removeAll()
    }
}

/// Shared data loader for small document/card attachments (PDF, vCard, ICS) — reads local file first or fetches via APIClient media URL.
private enum AttachmentDataLoader {
    static func loadData(for attachment: MediaAttachment, api: APIClient?) async -> Data? {
        if let localPath = attachment.localPath,
           !attachment.isInlinePreviewPath,
           FileManager.default.fileExists(atPath: localPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: localPath)),
           !data.isEmpty {
            return data
        }
        guard let url = api?.mediaURL(for: attachment, thumbnail: false) else { return nil }
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        return data
    }
}

// MARK: - Audio / Voice Message Inline Player

public struct AudioAttachmentView: View {
    public let attachment: MediaAttachment
    public let isFromMe: Bool
    public let api: APIClient?
    public let retryToken: Bool
    public let onRequestFullMedia: ((String) -> Void)?
    public let onOpenQuickLook: () -> Void

    @State private var player: AVPlayer?
    @State private var isPlaying = false
    @State private var isLoading = false
    @State private var playbackFailed = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    @State private var statusObservation: NSKeyValueObservation?

    private static let waveformHeights: [CGFloat] = [
        0.28, 0.52, 0.78, 0.42, 0.95, 0.66, 0.36, 0.84, 0.58, 1.0,
        0.72, 0.44, 0.88, 0.62, 0.34, 0.76, 0.92, 0.48, 0.68, 0.38,
        0.82, 0.54, 0.30, 0.60
    ]

    public init(
        attachment: MediaAttachment,
        isFromMe: Bool,
        api: APIClient?,
        retryToken: Bool = true,
        onRequestFullMedia: ((String) -> Void)? = nil,
        onOpenQuickLook: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.isFromMe = isFromMe
        self.api = api
        self.retryToken = retryToken
        self.onRequestFullMedia = onRequestFullMedia
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var playableURL: URL? {
        if let localPath = attachment.localPath,
           !attachment.isInlinePreviewPath,
           FileManager.default.fileExists(atPath: localPath) {
            return URL(fileURLWithPath: localPath)
        }
        return api?.mediaURL(for: attachment, thumbnail: false)
    }

    private var titleLabel: String {
        let raw = attachment.fileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty || raw.lowercased().hasPrefix("audio message") || raw.lowercased().hasPrefix("voice") {
            return "Voice Message"
        }
        return raw
    }

    private var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    private var timeText: String {
        if isPlaying || currentTime > 0 {
            if duration > 0 {
                return "\(VideoPreviewLoader.formatDuration(currentTime)) / \(VideoPreviewLoader.formatDuration(duration))"
            }
            return VideoPreviewLoader.formatDuration(currentTime)
        }
        if duration > 0 {
            return VideoPreviewLoader.formatDuration(duration)
        }
        if attachment.size > 0 {
            return ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file)
        }
        return attachment.fileExtension.isEmpty ? "Audio" : attachment.fileExtension.uppercased()
    }

    public var body: some View {
        let fg: Color = isFromMe ? .white : .primary
        let mutedFg: Color = isFromMe ? .white.opacity(0.74) : .secondary
        let activeBar: Color = isFromMe ? .white : Color.accentColor
        let inactiveBar: Color = isFromMe ? .white.opacity(0.32) : Color.primary.opacity(0.18)

        Group {
            if playableURL == nil, let actionId = attachment.actionMessageId, !actionId.isEmpty, let onRequestFullMedia {
                Button {
                    onRequestFullMedia(actionId)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 18))
                        Text("Load audio from phone")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(isFromMe ? .white : Color.accentColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 10) {
                    Button {
                        togglePlayback()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(isFromMe ? Color.white.opacity(0.22) : Color.accentColor.opacity(0.14))
                                .frame(width: 34, height: 34)
                            if isLoading {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(isFromMe ? .white : Color.accentColor)
                                    .offset(x: isPlaying ? 0 : 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(isPlaying ? "Pause audio" : "Play audio")

                    VStack(alignment: .leading, spacing: 5) {
                        // Interactive waveform scrubber
                        GeometryReader { geo in
                            HStack(alignment: .center, spacing: 2.5) {
                                ForEach(Array(Self.waveformHeights.enumerated()), id: \.offset) { idx, level in
                                    let frac = Double(idx + 1) / Double(Self.waveformHeights.count)
                                    Capsule()
                                        .fill(frac <= progress ? activeBar : inactiveBar)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: max(4, level * 18))
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onEnded { value in
                                        let ratio = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                                        seek(toFraction: ratio)
                                    }
                            )
                        }
                        .frame(height: 20)

                        HStack(spacing: 6) {
                            Text(playbackFailed ? "Open in Quick Look" : titleLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(fg)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(timeText)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(mutedFg)
                        }
                    }

                    Button {
                        stopPlayback()
                        onOpenQuickLook()
                    } label: {
                        Image(systemName: "eye")
                            .font(.system(size: 11.5))
                            .foregroundStyle(mutedFg)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help("Open in Quick Look")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(width: 248)
                .background(
                    (isFromMe ? Color.black.opacity(0.14) : Color.primary.opacity(0.05)),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .background(RichCardAnchorView(id: "audio-card-\(attachment.id)"))
                .task(id: "\(attachment.mediaId)-\(attachment.localPath ?? "")-\(retryToken)") {
                    await preloadDuration()
                }
                .onDisappear {
                    stopPlayback()
                }
            }
        }
    }

    private func preloadDuration() async {
        guard duration == 0, let url = playableURL, url.isFileURL else { return }
        let asset = AVURLAsset(url: url)
        if let dur = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(dur)
            if secs.isFinite && secs > 0 {
                duration = secs
            }
        }
    }

    private func togglePlayback() {
        if playbackFailed {
            onOpenQuickLook()
            return
        }
        if isPlaying {
            player?.pause()
            isPlaying = false
            return
        }
        if let player {
            if duration > 0 && currentTime >= duration - 0.15 {
                player.seek(to: .zero)
                currentTime = 0
            }
            player.play()
            isPlaying = true
            return
        }
        guard let url = playableURL else {
            onOpenQuickLook()
            return
        }
        isLoading = true
        playbackFailed = false
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        statusObservation = item.observe(\.status, options: [.new]) { observedItem, _ in
            Task { @MainActor in
                isLoading = false
                if observedItem.status == .readyToPlay {
                    let secs = CMTimeGetSeconds(observedItem.duration)
                    if secs.isFinite && secs > 0 {
                        duration = secs
                    }
                } else if observedItem.status == .failed {
                    playbackFailed = true
                    isPlaying = false
                }
            }
        }
        timeObserver = newPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { time in
            Task { @MainActor in
                let secs = CMTimeGetSeconds(time)
                if secs.isFinite && secs >= 0 {
                    currentTime = secs
                }
                if duration == 0, let itemDur = newPlayer.currentItem?.duration {
                    let total = CMTimeGetSeconds(itemDur)
                    if total.isFinite && total > 0 {
                        duration = total
                    }
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                isPlaying = false
                currentTime = duration
            }
        }
        player = newPlayer
        isPlaying = true
        newPlayer.play()
    }

    private func seek(toFraction fraction: Double) {
        guard let player, duration > 0 else { return }
        let target = fraction * duration
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    private func stopPlayback() {
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let end = endObserver {
            NotificationCenter.default.removeObserver(end)
        }
        endObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        isLoading = false
    }
}

// MARK: - Contact Card (vCard / .vcf)

public struct VCardAttachmentView: View {
    public let attachment: MediaAttachment
    public let isFromMe: Bool
    public let api: APIClient?
    public let retryToken: Bool
    public let onOpenQuickLook: () -> Void

    @State private var summary: VCardSummary?

    public init(
        attachment: MediaAttachment,
        isFromMe: Bool,
        api: APIClient?,
        retryToken: Bool = true,
        onOpenQuickLook: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.isFromMe = isFromMe
        self.api = api
        self.retryToken = retryToken
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var cacheKey: String { "vcf:\(attachment.id)" }

    public var body: some View {
        let display = summary?.displayName ?? VCardSummary.fallbackBaseName(attachment.fileName)
        let initials = summary?.initials ?? PhoneNormalizer.initials(for: display)
        let fg: Color = isFromMe ? .white : .primary
        let subFg: Color = isFromMe ? .white.opacity(0.78) : .secondary

        Button {
            onOpenQuickLook()
        } label: {
            HStack(spacing: 11) {
                Circle()
                    .fill(isFromMe ? Color.white.opacity(0.24) : Color.accentColor.opacity(0.16))
                    .frame(width: 38, height: 38)
                    .overlay(
                        Text(initials)
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(isFromMe ? .white : Color.accentColor)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(display)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fg)
                        .lineLimit(1)
                    Text(summary?.subtitle ?? "Contact Card")
                        .font(.system(size: 11.5))
                        .foregroundStyle(subFg)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(subFg)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(width: 248)
            .background(
                (isFromMe ? Color.black.opacity(0.15) : Color.primary.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .background(RichCardAnchorView(id: "vcard-card-\(attachment.id)"))
        .help("Open contact card in Quick Look")
        .task(id: "\(attachment.id)-\(retryToken)") {
            if let cached = RichAttachmentCache.shared.vcard(for: cacheKey) {
                summary = cached
                return
            }
            if let data = await AttachmentDataLoader.loadData(for: attachment, api: api),
               let parsed = VCardSummary.parse(from: data, fallbackFileName: attachment.fileName) {
                RichAttachmentCache.shared.storeVCard(parsed, for: cacheKey)
                summary = parsed
            }
        }
    }
}

// MARK: - PDF Document Preview Card (PDFKit)

public struct PDFAttachmentView: View {
    public let attachment: MediaAttachment
    public let api: APIClient?
    public let retryToken: Bool
    public let onOpenQuickLook: () -> Void

    @State private var preview: PDFPreviewEntry?

    public init(
        attachment: MediaAttachment,
        api: APIClient?,
        retryToken: Bool = true,
        onOpenQuickLook: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.api = api
        self.retryToken = retryToken
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var cacheKey: String { "pdf:\(attachment.id)" }

    private var displayTitle: String {
        if let fn = attachment.fileName, !fn.isEmpty { return fn }
        return "Document.pdf"
    }

    private var subtitle: String {
        var parts: [String] = []
        if let pages = preview?.pageCount, pages > 0 {
            parts.append(pages == 1 ? "1 page" : "\(pages) pages")
        } else {
            parts.append("PDF")
        }
        if attachment.size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }

    public var body: some View {
        Button {
            onOpenQuickLook()
        } label: {
            VStack(spacing: 0) {
                ZStack {
                    if let thumb = preview?.thumbnail {
                        Image(nsImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 244, height: 156, alignment: .top)
                            .clipped()
                    } else {
                        Color(nsColor: .controlBackgroundColor)
                            .frame(width: 244, height: 120)
                            .overlay(
                                Image(systemName: "doc.richtext.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(.red.opacity(0.75))
                            )
                    }
                }
                .background(Color.white)

                HStack(spacing: 9) {
                    Image(systemName: "doc.richtext.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.red)
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(displayTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "eye")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(width: 244)
                .background(Color(nsColor: .controlBackgroundColor))
            }
            .frame(width: 244)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .background(RichCardAnchorView(id: "pdf-card-\(attachment.id)"))
        .help("Open PDF in Quick Look")
        .task(id: "\(attachment.id)-\(retryToken)") {
            if let cached = RichAttachmentCache.shared.pdf(for: cacheKey) {
                preview = cached
                return
            }
            guard let data = await AttachmentDataLoader.loadData(for: attachment, api: api) else { return }
            let rendered: PDFPreviewEntry? = await Task.detached(priority: .utility) {
                guard let doc = PDFDocument(data: data), let page = doc.page(at: 0) else { return nil }
                let img = page.thumbnail(of: CGSize(width: 488, height: 340), for: .cropBox)
                return PDFPreviewEntry(thumbnail: img, pageCount: doc.pageCount)
            }.value
            if let rendered {
                RichAttachmentCache.shared.storePDF(rendered, for: cacheKey)
                preview = rendered
            }
        }
    }
}

// MARK: - Calendar Invite Card (.ics / .vcs)

public struct CalendarAttachmentView: View {
    public let attachment: MediaAttachment
    public let isFromMe: Bool
    public let api: APIClient?
    public let retryToken: Bool
    public let onOpenQuickLook: () -> Void

    @State private var event: CalendarEventSummary?

    public init(
        attachment: MediaAttachment,
        isFromMe: Bool,
        api: APIClient?,
        retryToken: Bool = true,
        onOpenQuickLook: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.isFromMe = isFromMe
        self.api = api
        self.retryToken = retryToken
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var cacheKey: String { "ics:\(attachment.id)" }

    public var body: some View {
        let fg: Color = isFromMe ? .white : .primary
        let subFg: Color = isFromMe ? .white.opacity(0.78) : .secondary
        let title = event?.title ?? VCardSummary.fallbackBaseName(attachment.fileName)
        let dateLine: String = {
            if let dt = event?.startDate {
                return dt.formatted(date: .abbreviated, time: .shortened)
            }
            return "Calendar Invite"
        }()

        Button {
            onOpenQuickLook()
        } label: {
            HStack(spacing: 11) {
                VStack(spacing: 0) {
                    Text(event?.startDate?.formatted(.dateTime.month(.abbreviated)).uppercased() ?? "CAL")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .background(Color.red)
                    Text(event?.startDate?.formatted(.dateTime.day()) ?? "••")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .controlBackgroundColor))
                }
                .frame(width: 36, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fg)
                        .lineLimit(1)
                    Text(dateLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(subFg)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(subFg)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(width: 252)
            .background(
                (isFromMe ? Color.black.opacity(0.15) : Color.primary.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .background(RichCardAnchorView(id: "calendar-card-\(attachment.id)"))
        .help("Open calendar invite in Quick Look")
        .task(id: "\(attachment.id)-\(retryToken)") {
            if let cached = RichAttachmentCache.shared.calendar(for: cacheKey) {
                event = cached
                return
            }
            if let data = await AttachmentDataLoader.loadData(for: attachment, api: api),
               let parsed = CalendarEventSummary.parse(from: data, fallbackFileName: attachment.fileName) {
                RichAttachmentCache.shared.storeCalendar(parsed, for: cacheKey)
                event = parsed
            }
        }
    }
}

private struct RichCardAnchorView: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> AnchorView {
        let v = AnchorView()
        v.identifier = NSUserInterfaceItemIdentifier(id)
        return v
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.identifier = NSUserInterfaceItemIdentifier(id)
    }

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
