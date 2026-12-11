import SwiftUI

public struct ReactionPickerView: View {
    public let onSelect: (String) -> Void
    @State private var showFullPicker = false
    private let quickEmojis = ["❤️", "👍", "👎", "😂", "😮", "😢", "🔥", "🎉"]

    public init(onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
    }

    public var body: some View {
        if showFullPicker {
            EmojiPickerView(
                onSelect: { emoji in
                    onSelect(emoji)
                },
                onDismiss: {
                    showFullPicker = false
                }
            )
        } else {
            HStack(spacing: 6) {
                ForEach(quickEmojis, id: \.self) { emoji in
                    Button {
                        EmojiCatalog.recordRecent(emoji)
                        onSelect(emoji)
                    } label: {
                        Text(emoji)
                            .font(.system(size: 20))
                            .padding(4)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                Button {
                    showFullPicker = true
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .padding(4)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("More emojis…")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }
}
