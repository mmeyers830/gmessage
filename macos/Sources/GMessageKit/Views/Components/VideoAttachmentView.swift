import AppKit
import AVFoundation
import AVKit
import CryptoKit
import SwiftUI

public final class VideoPreviewEntry: @unchecked Sendable {
    public let thumbnail: NSImage
    public let durationSeconds: Double?
    public let naturalSize: CGSize?

    public init(thumbnail: NSImage, durationSeconds: Double? = nil, naturalSize: CGSize? = nil) {
        self.thumbnail = thumbnail
        self.durationSeconds = durationSeconds
        self.naturalSize = naturalSize
    }
}

/// In-memory + temp-disk cache for extracted video poster frames so scrolling and
/// reopening conversations renders crisp thumbnails immediately.
@MainActor
public final class VideoPreviewCache {
    public static let shared = VideoPreviewCache()
    private let memory = NSCache<NSString, VideoPreviewEntry>()
    private let diskDir: URL

    private init() {
        memory.countLimit = 80
        diskDir = FileManager.default.temporaryDirectory.appendingPathComponent("GMessageVideoThumbs", isDirectory: true)
    }

    public func entry(for key: String) -> VideoPreviewEntry? {
        if let hit = memory.object(forKey: key as NSString) {
            return hit
        }
        let path = diskURL(for: key)
        if let img = NSImage(contentsOf: path) {
            let meta = readMeta(for: key)
            let entry = VideoPreviewEntry(thumbnail: img, durationSeconds: meta?.duration, naturalSize: meta?.size)
            memory.setObject(entry, forKey: key as NSString)
            return entry
        }
        return nil
    }

    public func store(_ entry: VideoPreviewEntry, for key: String) {
        memory.setObject(entry, forKey: key as NSString)
        let dir = diskDir
        let jpgURL = diskURL(for: key)
        let metaURL = metaDiskURL(for: key)
        let img = entry.thumbnail
        let duration = entry.durationSeconds
        let size = entry.naturalSize
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
                try? jpg.write(to: jpgURL, options: .atomic)
            }
            if duration != nil || size != nil {
                var dict: [String: Double] = [:]
                if let duration { dict["duration"] = duration }
                if let size {
                    dict["width"] = size.width
                    dict["height"] = size.height
                }
                if let data = try? JSONSerialization.data(withJSONObject: dict) {
                    try? data.write(to: metaURL, options: .atomic)
                }
            }
        }
    }

    public func clear() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: diskDir)
    }

    private func hashedKey(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func diskURL(for key: String) -> URL {
        diskDir.appendingPathComponent("\(hashedKey(key)).jpg")
    }

    private func metaDiskURL(for key: String) -> URL {
        diskDir.appendingPathComponent("\(hashedKey(key)).json")
    }

    private func readMeta(for key: String) -> (duration: Double?, size: CGSize?)? {
        guard let data = try? Data(contentsOf: metaDiskURL(for: key)),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Double] else {
            return nil
        }
        let duration = dict["duration"]
        let size: CGSize? = {
            if let w = dict["width"], let h = dict["height"], w > 0, h > 0 {
                return CGSize(width: w, height: h)
            }
            return nil
        }()
        return (duration, size)
    }
}

/// Limits concurrent remote video downloads/thumbnail extractions so scrolling a thread
/// with multiple large videos stays smooth without flooding gmessage-core.
private actor VideoThumbnailThrottle {
    static let shared = VideoThumbnailThrottle()
    private let maxConcurrent = 2
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withPermit<T>(_ operation: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if active < maxConcurrent {
            active += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

public enum VideoPreviewLoader {
    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    public static func cacheKey(for attachment: MediaAttachment) -> String {
        if !attachment.mediaId.isEmpty {
            return "vid:\(attachment.mediaId)"
        }
        if let local = attachment.localPath, !local.isEmpty {
            return "local:\(local)"
        }
        return "att:\(attachment.id)"
    }

    /// Resolves the playable URL (local video file if present, otherwise range-capable HTTP media URL).
    public static func playbackURL(for attachment: MediaAttachment, api: APIClient?) -> URL? {
        if let localPath = attachment.localPath,
           !attachment.isInlinePreviewPath,
           FileManager.default.fileExists(atPath: localPath) {
            return URL(fileURLWithPath: localPath)
        }
        return api?.mediaURL(for: attachment, thumbnail: false)
    }

    /// Extracts a properly-oriented poster frame, duration, and natural video dimensions from a local or HTTP video URL.
    public static func extractPreview(from url: URL, maxDimension: CGFloat = 720) async -> VideoPreviewEntry? {
        let asset = AVURLAsset(url: url)

        var durationSeconds: Double?
        if let dur = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(dur)
            if secs.isFinite && secs > 0 {
                durationSeconds = secs
            }
        }

        var orientedSize: CGSize?
        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = natural.applying(transform)
                let size = CGSize(width: abs(transformed.width), height: abs(transformed.height))
                if size.width > 0 && size.height > 0 {
                    orientedSize = size
                }
            }
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)

        let candidateTimes: [CMTime] = [
            CMTime(seconds: 0.1, preferredTimescale: 600),
            .zero,
        ]
        for time in candidateTimes {
            guard !Task.isCancelled else { return nil }
            if let cgImage = try? await generator.image(at: time).image {
                let size = orientedSize ?? CGSize(width: cgImage.width, height: cgImage.height)
                let nsImage = NSImage(cgImage: cgImage, size: size)
                return VideoPreviewEntry(thumbnail: nsImage, durationSeconds: durationSeconds, naturalSize: size)
            }
        }
        return nil
    }

    /// Loads (or retrieves from cache) the poster preview for a video attachment.
    public static func loadPreview(for attachment: MediaAttachment, api: APIClient?) async -> VideoPreviewEntry? {
        let key = cacheKey(for: attachment)
        if let cached = await MainActor.run(body: { VideoPreviewCache.shared.entry(for: key) }) {
            return cached
        }

        // 1. Fast path: explicit remote video thumbnail image if Google Messages provided one
        if let thumbId = attachment.thumbnailMediaId, !thumbId.isEmpty,
           let thumbURL = api?.mediaURL(for: attachment, thumbnail: true) {
            if let (data, resp) = try? await URLSession.shared.data(from: thumbURL),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let img = NSImage(data: data) {
                let entry = VideoPreviewEntry(thumbnail: img, durationSeconds: nil, naturalSize: img.size)
                await MainActor.run { VideoPreviewCache.shared.store(entry, for: key) }
                return entry
            }
        }

        // 2. Local video file or remote byte-range-served video via AVAssetImageGenerator
        guard let url = playbackURL(for: attachment, api: api) else {
            return nil
        }

        let extracted: VideoPreviewEntry?
        if url.isFileURL {
            extracted = await extractPreview(from: url)
        } else {
            extracted = await VideoThumbnailThrottle.shared.withPermit {
                guard !Task.isCancelled else { return nil }
                return await extractPreview(from: url)
            }
        }

        if let extracted {
            await MainActor.run { VideoPreviewCache.shared.store(extracted, for: key) }
        }
        return extracted
    }
}

/// Rich inline video preview card with poster frame, duration pill, play button,
/// and native inline `AVPlayerView` playback with fullscreen & Quick Look support.
public struct VideoAttachmentCard: View {
    public let attachment: MediaAttachment
    public let messageId: String
    public let api: APIClient?
    public let retryToken: Bool
    public let onRequestFullMedia: ((String) -> Void)?
    public let onOpenQuickLook: () -> Void

    @State private var preview: VideoPreviewEntry?
    @State private var isLoadingPreview = true
    @State private var isPlaying = false
    @State private var isHovered = false
    @State private var playbackFailed = false
    @State private var player: AVPlayer?
    @State private var statusObservation: NSKeyValueObservation?

    public init(
        attachment: MediaAttachment,
        messageId: String,
        api: APIClient?,
        retryToken: Bool = true,
        onRequestFullMedia: ((String) -> Void)? = nil,
        onOpenQuickLook: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.messageId = messageId
        self.api = api
        self.retryToken = retryToken
        self.onRequestFullMedia = onRequestFullMedia
        self.onOpenQuickLook = onOpenQuickLook
    }

    private var playableURL: URL? {
        VideoPreviewLoader.playbackURL(for: attachment, api: api)
    }

    private var inlinePlaceholderImage: NSImage? {
        guard let path = attachment.localPath,
              attachment.isInlinePreviewPath,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return NSImage(contentsOfFile: path)
    }

    private var cardSize: CGSize {
        let w = preview?.naturalSize?.width ?? attachment.width.map(CGFloat.init)
        let h = preview?.naturalSize?.height ?? attachment.height.map(CGFloat.init)
        return MessageBubbleView.fittedMediaSize(
            width: w,
            height: h,
            maxWidth: 300,
            maxHeight: 340,
            fallback: CGSize(width: 260, height: 190)
        )
    }

    private var badgeText: String? {
        if let secs = preview?.durationSeconds {
            return VideoPreviewLoader.formatDuration(secs)
        }
        if attachment.size > 0 {
            return ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file)
        }
        return nil
    }

    public var body: some View {
        Group {
            if playableURL == nil, let actionId = attachment.actionMessageId, !actionId.isEmpty, let onRequestFullMedia {
                Button {
                    onRequestFullMedia(actionId)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 18))
                        Text("Load video from phone")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Request video download from your paired phone")
            } else {
                ZStack {
                    if isPlaying, let player {
                        InlineAVPlayerRepresentable(player: player)
                            .background(Color.black)

                        if playbackFailed {
                            VStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.yellow)
                                Text("Couldn't play video inline")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.white)
                                HStack(spacing: 8) {
                                    Button("Retry") {
                                        startPlayback()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    Button("Quick Look") {
                                        stopPlayback()
                                        onOpenQuickLook()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.black.opacity(0.72))
                        }
                    } else {
                        posterContent
                    }
                }
                .frame(width: cardSize.width, height: cardSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if isHovered || isPlaying {
                        HStack(spacing: 5) {
                            Button {
                                stopPlayback()
                                onOpenQuickLook()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 24, height: 24)
                                    .background(Color.black.opacity(0.58), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Open in Quick Look")

                            if isPlaying {
                                Button {
                                    stopPlayback()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 24, height: 24)
                                        .background(Color.black.opacity(0.58), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Close video player")
                            }
                        }
                        .padding(8)
                        .transition(.opacity)
                    }
                }
                .background(VideoCardAnchorView(id: attachment.id))
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.14)) {
                        isHovered = hovering
                    }
                }
                .task(id: "\(attachment.mediaId)-\(attachment.localPath ?? "")-\(retryToken)") {
                    await loadPoster()
                }
                .onDisappear {
                    stopPlayback()
                }
            }
        }
    }

    @ViewBuilder
    private var posterContent: some View {
        Button {
            startPlayback()
        } label: {
            ZStack {
                if let img = preview?.thumbnail {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: cardSize.width, height: cardSize.height)
                        .clipped()
                } else if let inlineImg = inlinePlaceholderImage {
                    Image(nsImage: inlineImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: cardSize.width, height: cardSize.height)
                        .blur(radius: 4)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color(white: 0.16), Color(white: 0.10)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                // Subtle vignette so the centered Play button and bottom-right duration stay legible
                LinearGradient(
                    colors: [Color.black.opacity(0.05), Color.black.opacity(0.32)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                // Center Play button (or loading spinner when no thumbnail yet)
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(isHovered ? 0.66 : 0.52))
                        .frame(width: 48, height: 48)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.35), radius: 8, y: 2)

                    if isLoadingPreview && preview == nil && inlinePlaceholderImage == nil {
                        ProgressView()
                            .controlSize(.small)
                            .colorScheme(.dark)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                            .offset(x: 1.5)
                    }
                }
                .scaleEffect(isHovered ? 1.06 : 1.0)
                .animation(.easeOut(duration: 0.14), value: isHovered)

                // Bottom-right duration / file size pill
                VStack {
                    Spacer()
                    HStack {
                        if isLoadingPreview && preview == nil {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                    .colorScheme(.dark)
                                Text("Loading…")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.92))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.56), in: Capsule())
                        }
                        Spacer()
                        if let badge = badgeText {
                            Text(badge)
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.62), in: Capsule())
                        }
                    }
                    .padding(8)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click to play video")
    }

    private func loadPoster() async {
        if let existing = VideoPreviewCache.shared.entry(for: VideoPreviewLoader.cacheKey(for: attachment)) {
            preview = existing
            isLoadingPreview = false
            return
        }
        isLoadingPreview = true
        let loaded = await VideoPreviewLoader.loadPreview(for: attachment, api: api)
        guard !Task.isCancelled else { return }
        if let loaded {
            preview = loaded
        }
        isLoadingPreview = false
    }

    private func startPlayback() {
        guard let url = playableURL else {
            onOpenQuickLook()
            return
        }
        stopPlayback()
        playbackFailed = false
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        statusObservation = item.observe(\.status, options: [.new]) { observedItem, _ in
            if observedItem.status == .failed {
                Task { @MainActor in
                    playbackFailed = true
                }
            }
        }
        player = newPlayer
        isPlaying = true
        newPlayer.play()
    }

    private func stopPlayback() {
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        playbackFailed = false
    }
}

/// Compact square video thumbnail tile for the Shared Media inspector grid.
public struct VideoThumbnailTile: View {
    public let attachment: MediaAttachment
    public let api: APIClient?
    public let retryToken: Bool

    @State private var preview: VideoPreviewEntry?

    public init(attachment: MediaAttachment, api: APIClient?, retryToken: Bool = true) {
        self.attachment = attachment
        self.api = api
        self.retryToken = retryToken
    }

    public var body: some View {
        ZStack {
            if let img = preview?.thumbnail {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.secondary.opacity(0.14)
            }

            Color.black.opacity(0.22)

            Image(systemName: "play.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.white.opacity(0.92))
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)

            if let secs = preview?.durationSeconds {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(VideoPreviewLoader.formatDuration(secs))
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(Color.black.opacity(0.64), in: Capsule())
                            .padding(4)
                    }
                }
            }
        }
        .task(id: "\(attachment.mediaId)-\(attachment.localPath ?? "")-\(retryToken)") {
            if let cached = VideoPreviewCache.shared.entry(for: VideoPreviewLoader.cacheKey(for: attachment)) {
                preview = cached
                return
            }
            preview = await VideoPreviewLoader.loadPreview(for: attachment, api: api)
        }
    }
}

/// Native AppKit `AVPlayerView` wrapper with standard inline controls and fullscreen support.
private struct InlineAVPlayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

private struct VideoCardAnchorView: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> AnchorView {
        let v = AnchorView()
        v.identifier = NSUserInterfaceItemIdentifier("video-card-\(id)")
        return v
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.identifier = NSUserInterfaceItemIdentifier("video-card-\(id)")
    }

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
