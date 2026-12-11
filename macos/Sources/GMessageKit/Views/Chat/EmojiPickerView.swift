import SwiftUI

/// Google Messages-style popout emoji picker with instant search, category tabs,
/// recently used tracking, and hover shortcode previews.
public struct EmojiPickerView: View {
    public let onSelect: (String) -> Void
    public var onDismiss: (() -> Void)?

    @State private var query: String = ""
    @State private var selectedCategory: EmojiCategory = .smileys
    @State private var hoveredEntry: EmojiEntry?
    @State private var recentEntries: [EmojiEntry] = EmojiCatalog.recentEmojis()
    @FocusState private var isSearchFocused: Bool

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 9)

    public init(onSelect: @escaping (String) -> Void, onDismiss: (() -> Void)? = nil) {
        self.onSelect = onSelect
        self.onDismiss = onDismiss
    }

    private var visibleCategories: [EmojiCategory] {
        recentEntries.isEmpty ? EmojiCategory.browsableCategories : EmojiCategory.allCases
    }

    private var searchResults: [EmojiEntry] {
        EmojiCatalog.search(query, limit: 81)
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Pill search bar (matches Google Messages popout style)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                TextField("Search emoji", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($isSearchFocused)
                    .focusEffectDisabled()
                    .onSubmit {
                        if let first = searchResults.first {
                            select(first)
                        }
                    }
                    .onKeyPress(.escape) {
                        if !query.isEmpty {
                            query = ""
                        } else {
                            onDismiss?()
                        }
                        return .handled
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSearchFocused ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.12),
                        lineWidth: isSearchFocused ? 1.5 : 1
                    )
            )
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                // Category icon tab bar with active underline
                if !isSearching {
                    HStack(spacing: 0) {
                        ForEach(visibleCategories) { category in
                            let isActive = selectedCategory == category
                            Button {
                                selectedCategory = category
                                withAnimation(.easeOut(duration: 0.16)) {
                                    proxy.scrollTo(category.id, anchor: .top)
                                }
                            } label: {
                                VStack(spacing: 5) {
                                    Image(systemName: category.sfSymbol)
                                        .font(.system(size: 14, weight: isActive ? .semibold : .regular))
                                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                        .frame(height: 20)

                                    Capsule()
                                        .fill(isActive ? Color.accentColor : Color.clear)
                                        .frame(height: 2.5)
                                        .padding(.horizontal, 4)
                                }
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(category.title.capitalized)
                        }
                    }
                    .padding(.horizontal, 8)

                    Divider()
                        .opacity(0.7)
                }

                // Emoji grid
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if isSearching {
                            if searchResults.isEmpty {
                                VStack(spacing: 6) {
                                    Image(systemName: "face.smiling")
                                        .font(.system(size: 24))
                                        .foregroundStyle(.secondary)
                                    Text("No emoji found")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                            } else {
                                sectionHeader("SEARCH RESULTS")
                                emojiGrid(searchResults)
                            }
                        } else {
                            ForEach(visibleCategories) { category in
                                let items = category == .recent ? recentEntries : EmojiCatalog.entries(for: category)
                                if !items.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        sectionHeader(category.title)
                                        emojiGrid(items)
                                    }
                                    .id(category.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
                }
            }

            Divider()
                .opacity(0.6)

            // Compact bottom preview strip showing hovered emoji + Slack shortcode
            HStack(spacing: 8) {
                if let entry = hoveredEntry ?? (isSearching ? searchResults.first : nil) {
                    Text(entry.emoji)
                        .font(.system(size: 18))
                    Text(":\(entry.shortcode):")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("Tip: type :shortcode in chat and press Tab")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Color.primary.opacity(0.025))
        }
        .frame(width: 344, height: 396)
        .onAppear {
            recentEntries = EmojiCatalog.recentEmojis()
            selectedCategory = recentEntries.isEmpty ? .smileys : .recent
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private func emojiGrid(_ items: [EmojiEntry]) -> some View {
        LazyVGrid(columns: columns, spacing: 4) {
            ForEach(items) { entry in
                EmojiGridCell(
                    entry: entry,
                    isHovered: hoveredEntry?.id == entry.id,
                    onHover: { hovering in
                        if hovering {
                            hoveredEntry = entry
                        } else if hoveredEntry?.id == entry.id {
                            hoveredEntry = nil
                        }
                    },
                    onTap: {
                        select(entry)
                    }
                )
            }
        }
        .padding(.horizontal, 2)
    }

    private func select(_ entry: EmojiEntry) {
        EmojiCatalog.recordRecent(entry.emoji)
        recentEntries = EmojiCatalog.recentEmojis()
        onSelect(entry.emoji)
    }
}

private struct EmojiGridCell: View {
    let entry: EmojiEntry
    let isHovered: Bool
    let onHover: (Bool) -> Void
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(entry.emoji)
                .font(.system(size: 21))
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovered ? Color.primary.opacity(0.11) : Color.clear)
                )
                .scaleEffect(isHovered ? 1.12 : 1.0)
                .animation(.easeOut(duration: 0.1), value: isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: onHover)
        .help(":\(entry.shortcode):")
    }
}
