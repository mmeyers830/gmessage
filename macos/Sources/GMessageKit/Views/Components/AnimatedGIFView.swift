import AppKit
import SwiftUI

/// In-memory cache for fetched animated GIF NSImage objects so scrolling stays silky-smooth.
@MainActor
final class GIFImageCache {
    static let shared = GIFImageCache()
    private let cache = NSCache<NSURL, NSImage>()

    private init() {
        cache.countLimit = 80
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func image(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: NSImage, for url: URL, cost: Int) {
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }

    func clear() {
        cache.removeAllObjects()
    }
}

/// Native NSImageView wrapper that actually animates GIFs (`animates = true`),
/// unlike SwiftUI's Image(nsImage:) which only draws the first frame.
public struct AnimatedGIFView: View {
    public let url: URL?
    public let fallbackURL: URL?
    public let localPath: String?
    public let placeholderPath: String?
    public let retryToken: Bool

    @State private var image: NSImage?
    @State private var failed = false

    public init(
        url: URL? = nil,
        fallbackURL: URL? = nil,
        localPath: String? = nil,
        placeholderPath: String? = nil,
        retryToken: Bool = true
    ) {
        self.url = url
        self.fallbackURL = fallbackURL
        self.localPath = localPath
        self.placeholderPath = placeholderPath
        self.retryToken = retryToken
    }

    private var hasRemoteURL: Bool {
        url != nil || fallbackURL != nil
    }

    private var isInlineLocalPreview: Bool {
        guard let localPath, !localPath.isEmpty else { return false }
        return URL(fileURLWithPath: localPath).lastPathComponent.hasPrefix("inline_")
    }

    /// Authoritative full-res local file (never short-circuits to a tiny `inline_*` blur preview when a remote URL exists).
    private var authoritativeLocalPath: String? {
        guard let localPath, !localPath.isEmpty else { return nil }
        if isInlineLocalPreview && hasRemoteURL { return nil }
        return localPath
    }

    private var effectivePlaceholderPath: String? {
        if let placeholderPath, !placeholderPath.isEmpty { return placeholderPath }
        if isInlineLocalPreview && hasRemoteURL { return localPath }
        return nil
    }

    private var taskKey: String {
        "\(authoritativeLocalPath ?? "")|\(url?.absoluteString ?? "")|\(fallbackURL?.absoluteString ?? "")|\(retryToken)"
    }

    public var body: some View {
        ZStack {
            if let image {
                NSAnimatedImageRepresentable(image: image)
            } else if failed {
                if let path = effectivePlaceholderPath, let preview = NSImage(contentsOfFile: path) {
                    Image(nsImage: preview)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color.secondary.opacity(0.14)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
            } else {
                if let path = effectivePlaceholderPath, let preview = NSImage(contentsOfFile: path) {
                    Image(nsImage: preview)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 4)
                } else {
                    Color.secondary.opacity(0.12)
                }
                ProgressView().controlSize(.small)
            }
        }
        .task(id: taskKey) {
            await loadImage()
        }
    }

    private func loadImage() async {
        failed = false
        if let local = authoritativeLocalPath, let img = NSImage(contentsOfFile: local) {
            self.image = img
            return
        }

        let candidates = [url, fallbackURL].compactMap { $0 }
        guard !candidates.isEmpty else {
            failed = true
            return
        }

        var seen = Set<String>()
        for candidate in candidates {
            guard !Task.isCancelled else { return }
            guard seen.insert(candidate.absoluteString).inserted else { continue }
            if let cached = GIFImageCache.shared.image(for: candidate) {
                self.image = cached
                self.failed = false
                return
            }
            do {
                let (data, resp) = try await URLSession.shared.data(from: candidate)
                guard !Task.isCancelled else { return }
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    continue
                }
                if let img = NSImage(data: data) {
                    GIFImageCache.shared.store(img, for: candidate, cost: data.count)
                    self.image = img
                    self.failed = false
                    return
                }
            } catch {
                if Task.isCancelled { return }
                continue
            }
        }
        guard !Task.isCancelled else { return }
        failed = true
    }
}

private struct NSAnimatedImageRepresentable: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let iv = NSImageView()
        iv.animates = true
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.canDrawSubviewsIntoLayer = true
        iv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iv.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        iv.image = image
        return iv
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        if nsView.image !== image {
            nsView.image = image
        }
        nsView.animates = true
    }
}
