import AppKit
import SwiftUI

public struct AvatarView: View {
    public let name: String
    public let phoneNumber: String?
    public let participantId: String?
    public let hexColor: String?
    public let isGroup: Bool
    public let participants: [Participant]
    public let size: CGFloat
    public let api: APIClient?

    public init(
        name: String,
        phoneNumber: String? = nil,
        participantId: String? = nil,
        hexColor: String? = nil,
        isGroup: Bool = false,
        participants: [Participant] = [],
        size: CGFloat = 40,
        api: APIClient? = nil
    ) {
        self.name = name
        self.phoneNumber = phoneNumber
        self.participantId = participantId
        self.hexColor = hexColor
        self.isGroup = isGroup
        self.participants = participants
        self.size = size
        self.api = api
    }

    private var otherMembers: [Participant] {
        participants.filter { !$0.isMe }
    }

    public var body: some View {
        if isGroup && otherMembers.count >= 2 {
            groupCollageView
                .frame(width: size, height: size)
        } else {
            singleAvatarView(
                name: name,
                phoneNumber: phoneNumber,
                participantId: participantId,
                hexColor: hexColor,
                diameter: size
            )
        }
    }

    /// Google Messages-style multi-avatar cluster for group chats (2 or 3 overlapping mini circles).
    private var groupCollageView: some View {
        let members = Array(otherMembers.prefix(3))
        return ZStack {
            if members.count == 2 {
                let mini = size * 0.64
                memberAvatar(members[0], diameter: mini)
                    .offset(x: -size * 0.16, y: -size * 0.14)
                memberAvatar(members[1], diameter: mini)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: size * 0.16, y: size * 0.16)
            } else {
                let mini = size * 0.56
                memberAvatar(members[0], diameter: mini)
                    .offset(x: 0, y: -size * 0.20)
                memberAvatar(members[1], diameter: mini)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: -size * 0.21, y: size * 0.17)
                memberAvatar(members[2], diameter: mini)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: size * 0.21, y: size * 0.17)
            }
        }
    }

    private func memberAvatar(_ p: Participant, diameter: CGFloat) -> some View {
        let resolved = ContactsService.shared.resolvedName(forPhone: p.phoneNumber, fallback: p.displayName)
        return singleAvatarView(
            name: resolved,
            phoneNumber: p.phoneNumber,
            participantId: p.id,
            hexColor: p.avatarHexColor,
            diameter: diameter
        )
    }

    private func singleAvatarView(
        name: String,
        phoneNumber: String?,
        participantId: String?,
        hexColor: String?,
        diameter: CGFloat
    ) -> some View {
        ZStack {
            if let contactImg = ContactsService.shared.avatarImage(forPhone: phoneNumber) {
                Image(nsImage: contactImg)
                    .resizable()
                    .scaledToFill()
            } else if let participantId, !participantId.isEmpty, let url = api?.avatarURL(participantId: participantId) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        fallbackCircle(name: name, seed: phoneNumber ?? name, hexColor: hexColor, diameter: diameter)
                    }
                }
            } else {
                fallbackCircle(name: name, seed: phoneNumber ?? name, hexColor: hexColor, diameter: diameter)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
    }

    private func fallbackCircle(name: String, seed: String, hexColor: String?, diameter: CGFloat) -> some View {
        let base = Self.resolvedColor(hex: hexColor, seed: seed)
        let isPhoneOnly = Self.looksLikePhoneNumber(name)
        return ZStack {
            Circle().fill(base)
            if isGroup && otherMembers.count < 2 {
                Image(systemName: "person.2.fill")
                    .font(.system(size: diameter * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            } else if isPhoneOnly {
                // Clean Google Messages-style person silhouette for unsaved numbers & short codes
                Image(systemName: "person.fill")
                    .font(.system(size: diameter * 0.48, weight: .medium))
                    .foregroundStyle(.white.opacity(0.95))
            } else {
                Text(Self.cleanInitials(for: name))
                    .font(.system(size: diameter * 0.40, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
    }

    public static func looksLikePhoneNumber(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return !trimmed.contains(where: \.isLetter)
    }

    private static func cleanInitials(for name: String) -> String {
        let parts = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" })
            .filter { !$0.isEmpty }
        guard let first = parts.first else { return "?" }
        if parts.count == 1 {
            return String(first.prefix(1)).uppercased()
        }
        let a = first.first.map(String.init) ?? ""
        let b = parts.last?.first.map(String.init) ?? ""
        return (a + b).uppercased()
    }

    public static func resolvedColor(hex: String?, seed: String) -> Color {
        if let parsed = colorFromHex(hex) {
            return parsed
        }
        // Vibrant Google Messages-inspired avatar palette
        let palette: [Color] = [
            Color(red: 0.96, green: 0.72, blue: 0.16), // warm amber
            Color(red: 0.92, green: 0.44, blue: 0.24), // coral orange
            Color(red: 0.28, green: 0.72, blue: 0.42), // emerald green
            Color(red: 0.90, green: 0.25, blue: 0.56), // magenta pink
            Color(red: 0.25, green: 0.52, blue: 0.96), // google blue
            Color(red: 0.62, green: 0.36, blue: 0.90), // violet
            Color(red: 0.16, green: 0.66, blue: 0.78), // teal
            Color(red: 0.88, green: 0.34, blue: 0.34)  // warm red
        ]
        let hash = seed.unicodeScalars.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    private static func colorFromHex(_ hex: String?) -> Color? {
        guard var s = hex?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let val = UInt64(s, radix: 16) else { return nil }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}
