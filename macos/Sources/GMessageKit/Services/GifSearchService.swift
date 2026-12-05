import Foundation

public struct GIFItem: Identifiable, Sendable, Hashable {
    public let id: String
    public let title: String
    public let previewURL: URL
    public let fullURL: URL
    public let width: CGFloat
    public let height: CGFloat

    public var aspectRatio: CGFloat {
        guard height > 0 else { return 1.33 }
        return max(0.65, min(2.2, width / height))
    }
}

public actor GifSearchService {
    public static let shared = GifSearchService()

    // Public Giphy web SDK key used for lightweight search; users can also override in Settings.
    private static let defaultGiphyKey = "GlVGYHkr3WSBnllca54iNt0yFbjz7L65"
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        self.session = URLSession(configuration: cfg)
    }

    public func fetchTrending(limit: Int = 24) async -> [GIFItem] {
        if let giphy = await fetchGiphy(endpoint: "trending", query: nil, limit: limit), !giphy.isEmpty {
            return giphy
        }
        return await fetchTenorWeb(query: "trending reaction", limit: limit)
    }

    public func search(query: String, limit: Int = 24) async -> [GIFItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return await fetchTrending(limit: limit)
        }
        if let giphy = await fetchGiphy(endpoint: "search", query: trimmed, limit: limit), !giphy.isEmpty {
            return giphy
        }
        return await fetchTenorWeb(query: trimmed, limit: limit)
    }

    public func downloadGIFData(for item: GIFItem) async throws -> Data {
        // Prefer fullURL; fall back to previewURL if needed
        if let (data, resp) = try? await session.data(from: item.fullURL),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty {
            return data
        }
        let (data, _) = try await session.data(from: item.previewURL)
        return data
    }

    // MARK: - Giphy API

    private func fetchGiphy(endpoint: String, query: String?, limit: Int) async -> [GIFItem]? {
        var comps = URLComponents(string: "https://api.giphy.com/v1/gifs/\(endpoint)")!
        var items = [
            URLQueryItem(name: "api_key", value: Self.defaultGiphyKey),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "rating", value: "pg-13")
        ]
        if let query {
            items.append(URLQueryItem(name: "q", value: query))
        }
        comps.queryItems = items
        guard let url = comps.url else { return nil }

        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(GiphyResponse.self, from: data)
            return decoded.data.compactMap { entry -> GIFItem? in
                let previewStr = entry.images.fixed_width_small?.url ?? entry.images.fixed_width?.url
                let fullStr = entry.images.downsized?.url ?? entry.images.fixed_width?.url ?? previewStr
                guard let pStr = previewStr, let fStr = fullStr,
                      let pURL = URL(string: pStr), let fURL = URL(string: fStr) else {
                    return nil
                }
                let w = CGFloat(Double(entry.images.fixed_width?.width ?? "200") ?? 200)
                let h = CGFloat(Double(entry.images.fixed_width?.height ?? "150") ?? 150)
                return GIFItem(id: entry.id, title: entry.title ?? "GIF", previewURL: pURL, fullURL: fURL, width: w, height: h)
            }
        } catch {
            return nil
        }
    }

    // MARK: - Tenor Web Fallback

    private func fetchTenorWeb(query: String, limit: Int) async -> [GIFItem] {
        let slug = query
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "reaction"
        guard let url = URL(string: "https://tenor.com/search/\(slug)-gifs") else { return [] }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15", forHTTPHeaderField: "User-Agent")

        guard let (data, _) = try? await session.data(for: req),
              let html = String(data: data, encoding: .utf8) else {
            return []
        }

        let pattern = #"https://media\.tenor\.com/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+\.gif"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var seen = Set<String>()
        var results: [GIFItem] = []
        for m in matches {
            guard let range = Range(m.range, in: html) else { continue }
            let urlStr = String(html[range])
            guard !seen.contains(urlStr), let gifURL = URL(string: urlStr) else { continue }
            seen.insert(urlStr)
            results.append(GIFItem(
                id: urlStr,
                title: query,
                previewURL: gifURL,
                fullURL: gifURL,
                width: 200,
                height: 150
            ))
            if results.count >= limit { break }
        }
        return results
    }
}

private struct GiphyResponse: Decodable {
    let data: [GiphyEntry]
}

private struct GiphyEntry: Decodable {
    let id: String
    let title: String?
    let images: GiphyImages
}

private struct GiphyImages: Decodable {
    let fixed_width: GiphyImageVariant?
    let fixed_width_small: GiphyImageVariant?
    let downsized: GiphyImageVariant?
}

private struct GiphyImageVariant: Decodable {
    let url: String?
    let width: String?
    let height: String?
}
