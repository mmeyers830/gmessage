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
    public let localPath: String?
    public let retryToken: Bool

    @State private var image: NSImage?
    @State private var failed = false

    public init(url: URL? = nil, localPath: String? = nil, retryToken: Bool = true) {
        self.url = url
        self.localPath = localPath
        self.retryToken = retryToken
    }

    public var body: some View {
        ZStack {
            if let image {
                NSAnimatedImageRepresentable(image: image)
            } else if failed {
                Color.secondary.opacity(0.14)
                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            } else {
                Color.secondary.opacity(0.12)
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .task(id: "\(localPath ?? url?.absoluteString ?? "")-\(retryToken)") {
            await loadImage()
        }
    }

    private func loadImage() async {
        failed = false
        if let localPath, let img = NSImage(contentsOfFile: localPath) {
            self.image = img
            return
        }
        guard let url else {
            failed = true
            return
        }
        if let cached = GIFImageCache.shared.image(for: url) {
            self.image = cached
            return
        }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                failed = true
                return
            }
            if let img = NSImage(data: data) {
                GIFImageCache.shared.store(img, for: url, cost: data.count)
                self.image = img
            } else {
                failed = true
            }
        } catch {
            failed = true
        }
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
