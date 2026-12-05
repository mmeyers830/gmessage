import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

public final class SpotlightService: @unchecked Sendable {
    public static let shared = SpotlightService()
    private let domainID = "com.gmessage.conversations"

    private init() {}

    public func index(conversations: [Conversation]) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let items: [CSSearchableItem] = conversations.prefix(100).map { conv in
            let attrs = CSSearchableItemAttributeSet(contentType: .message)
            attrs.title = conv.name
            attrs.contentDescription = conv.previewText
            attrs.contentModificationDate = conv.lastMessageDate
            attrs.keywords = conv.participants.compactMap { $0.phoneNumber } + [conv.name, "Google Messages", "SMS", "RCS"]
            return CSSearchableItem(
                uniqueIdentifier: "gmessage:conversation:\(conv.id)",
                domainIdentifier: domainID,
                attributeSet: attrs
            )
        }
        CSSearchableIndex.default().indexSearchableItems(items)
    }

    public func clearAll() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domainID])
    }
}
