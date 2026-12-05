import SwiftUI

public struct ReactionPickerView: View {
    public let onSelect: (String) -> Void
    private let quickEmojis = ["❤️", "👍", "👎", "😂", "😮", "😢", "🔥", "🎉"]

    public init(onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
    }

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(quickEmojis, id: \.self) { emoji in
                Button {
                    onSelect(emoji)
                } label: {
                    Text(emoji)
                        .font(.system(size: 20))
                        .padding(4)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}
