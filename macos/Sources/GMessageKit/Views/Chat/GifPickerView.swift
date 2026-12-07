import SwiftUI

public struct GifPickerView: View {
    public let onSelect: (GIFItem) -> Void

    @State private var query: String = ""
    @State private var gifs: [GIFItem] = []
    @State private var isLoading = true
    @State private var searchTask: Task<Void, Never>?

    private let quickCategories = ["Trending", "Haha", "Thumbs Up", "Yes", "No", "Celebrate", "Love", "Mind Blown"]

    public init(onSelect: @escaping (GIFItem) -> Void) {
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Search field
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 13))
                TextField("Search GIFs…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Quick chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickCategories, id: \.self) { cat in
                        let isSelected = (cat == "Trending" && query.isEmpty) || query.lowercased() == cat.lowercased()
                        Button {
                            query = (cat == "Trending") ? "" : cat
                        } label: {
                            Text(cat)
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected ? Color.accentColor : Color.primary.opacity(0.07),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.bottom, 8)

            Divider()

            if isLoading && gifs.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.regular)
                    Text("Loading GIFs…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if gifs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No GIFs found")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(gifs) { item in
                            Button {
                                onSelect(item)
                            } label: {
                                AnimatedGIFView(url: item.previewURL)
                                    .frame(height: 112)
                                    .frame(maxWidth: .infinity)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(item.title)
                        }
                    }
                    .padding(10)
                }
            }
        }
        .frame(width: 360, height: 390)
        .task {
            await performSearch("")
        }
        .onChange(of: query) { _, newValue in
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(for: .milliseconds(280))
                if !Task.isCancelled {
                    await performSearch(newValue)
                }
            }
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    private func performSearch(_ text: String) async {
        isLoading = true
        let results = await GifSearchService.shared.search(query: text, limit: 24)
        guard !Task.isCancelled, text == query else { return }
        gifs = results
        isLoading = false
    }
}
