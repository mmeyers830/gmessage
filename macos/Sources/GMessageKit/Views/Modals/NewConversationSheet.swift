import SwiftUI

private struct SelectedRecipient: Identifiable, Equatable {
    let phoneNumber: String
    let displayName: String

    var id: String { PhoneNormalizer.digitsOnly(phoneNumber) }
}

public struct NewConversationSheet: View {
    @Bindable public var state: AppState
    @Bindable private var contactsService = ContactsService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var query: String = ""
    @State private var selectedRecipients: [SelectedRecipient] = []
    @State private var groupName: String = ""
    @State private var highlightedIndex: Int = 0
    @State private var isCreating: Bool = false
    @State private var errorMessage: String?
    @FocusState private var isQueryFocused: Bool

    private var selectedDigitsSet: Set<String> {
        Set(selectedRecipients.map(\.id))
    }

    private var mergedContacts: [Contact] {
        _ = contactsService.contactsVersion
        let convContacts = state.searchableConversationContacts(matching: query)
        let mac = contactsService.macContacts(matching: query)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let qDigits = PhoneNormalizer.digitsOnly(q)
        let google = state.googleContacts.filter { c in
            if q.isEmpty { return true }
            if c.name.lowercased().contains(q)
                || c.phoneNumber.lowercased().contains(q)
                || (c.formattedNumber?.lowercased().contains(q) == true) {
                return true
            }
            if !qDigits.isEmpty && PhoneNormalizer.digitsOnly(c.phoneNumber).contains(qDigits) {
                return true
            }
            return false
        }
        var seen = selectedDigitsSet
        var combined: [Contact] = []
        for c in convContacts + mac + google {
            let key = PhoneNormalizer.digitsOnly(c.phoneNumber)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            combined.append(c)
        }
        return Array(combined.prefix(40))
    }

    private var canStartChat: Bool {
        !isCreating && (!selectedRecipients.isEmpty || PhoneNormalizer.digitsOnly(query).count >= 3)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("New Message")
                    .font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                // Selected recipient chips (always showing real contact names)
                if !selectedRecipients.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(selectedRecipients) { recipient in
                                HStack(spacing: 5) {
                                    Text(recipient.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Button {
                                        removeRecipient(recipient)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 11.5))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                                .help(recipient.phoneNumber)
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("Type a name or phone number…", text: $query)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13.5))
                            .focused($isQueryFocused)
                            .onKeyPress(.downArrow) {
                                moveHighlight(by: 1)
                                return .handled
                            }
                            .onKeyPress(.upArrow) {
                                moveHighlight(by: -1)
                                return .handled
                            }
                            .onKeyPress(.tab) {
                                moveHighlight(by: 1)
                                return .handled
                            }
                            .onKeyPress(characters: CharacterSet(charactersIn: "n")) { press in
                                guard press.modifiers.contains(.control) else { return .ignored }
                                moveHighlight(by: 1)
                                return .handled
                            }
                            .onKeyPress(characters: CharacterSet(charactersIn: "p")) { press in
                                guard press.modifiers.contains(.control) else { return .ignored }
                                moveHighlight(by: -1)
                                return .handled
                            }
                            .onKeyPress(.delete) {
                                if query.isEmpty, let last = selectedRecipients.last {
                                    removeRecipient(last)
                                    return .handled
                                }
                                return .ignored
                            }
                            .onSubmit {
                                handleReturnKey()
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
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )

                    if PhoneNormalizer.digitsOnly(query).count >= 3 {
                        Button("Add") {
                            addTypedNumberIfValid()
                            isQueryFocused = true
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if selectedRecipients.count > 1 {
                    TextField("Group name (optional)", text: $groupName)
                        .textFieldStyle(.roundedBorder)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(8)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                }
            }
            .padding(14)

            Divider()

            // Snappy ScrollView + LazyVStack so the very first click always registers immediately
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let contacts = mergedContacts
                        if contacts.isEmpty {
                            VStack(spacing: 6) {
                                Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                     ? "No contacts loaded yet"
                                     : "No matching contacts")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                if PhoneNormalizer.digitsOnly(query).count >= 3 {
                                    Text("Press Return to add \(query.trimmingCharacters(in: .whitespacesAndNewlines))")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                        } else {
                            ForEach(Array(contacts.enumerated()), id: \.element.id) { index, contact in
                                let isHighlighted = index == highlightedIndex
                                Button {
                                    selectContact(contact)
                                } label: {
                                    HStack(spacing: 10) {
                                        AvatarView(
                                            name: contact.name,
                                            phoneNumber: contact.phoneNumber,
                                            participantId: contact.participantId,
                                            hexColor: contact.avatarHexColor,
                                            size: 32,
                                            api: state.api
                                        )
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(contact.name)
                                                .font(.system(size: 13.5, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(contact.formattedNumber ?? contact.phoneNumber)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if contact.fromMacContacts == true {
                                            Text("macOS")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isHighlighted ? Color.accentColor.opacity(0.18) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 8)
                                .id(contact.id)
                                .onHover { hovering in
                                    if hovering {
                                        highlightedIndex = index
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .onChange(of: highlightedIndex) { _, newIdx in
                    let contacts = mergedContacts
                    if contacts.indices.contains(newIdx) {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(contacts[newIdx].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                if contactsService.authorizationStatus != .authorized {
                    Button("Connect macOS Contacts") {
                        Task { _ = await contactsService.requestAccessAndLoad() }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Text("↑↓ Navigate  ·  ↵ Add  ·  ⌘↵ Start")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    startChat()
                } label: {
                    if isCreating {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Starting…")
                        }
                    } else {
                        Text(selectedRecipients.count > 1 ? "Start Group Chat" : "Start Chat")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canStartChat)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .frame(width: 460, height: 500)
        .onAppear {
            highlightedIndex = 0
            isQueryFocused = true
            Task { await state.refreshContacts() }
        }
        .onChange(of: query) { _, _ in
            highlightedIndex = 0
        }
        .onChange(of: selectedRecipients.count) { _, _ in
            let maxIdx = max(mergedContacts.count - 1, 0)
            if highlightedIndex > maxIdx {
                highlightedIndex = maxIdx
            }
        }
    }

    private func moveHighlight(by delta: Int) {
        let count = mergedContacts.count
        guard count > 0 else { return }
        highlightedIndex = (highlightedIndex + delta + count) % count
    }

    private func handleReturnKey() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let contacts = mergedContacts

        if trimmed.isEmpty {
            if !selectedRecipients.isEmpty {
                startChat()
            } else if contacts.indices.contains(highlightedIndex) {
                selectContact(contacts[highlightedIndex])
            }
            return
        }

        if contacts.indices.contains(highlightedIndex) {
            selectContact(contacts[highlightedIndex])
        } else {
            addTypedNumberIfValid()
        }
    }

    private func selectContact(_ contact: Contact) {
        let digits = PhoneNormalizer.digitsOnly(contact.phoneNumber)
        guard !digits.isEmpty, !selectedDigitsSet.contains(digits) else { return }
        let name = contact.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = name.isEmpty ? resolveDisplayName(for: contact.phoneNumber) : name
        selectedRecipients.append(SelectedRecipient(phoneNumber: contact.phoneNumber, displayName: resolvedName))
        query = ""
        highlightedIndex = 0
        isQueryFocused = true
    }

    private func removeRecipient(_ recipient: SelectedRecipient) {
        selectedRecipients.removeAll(where: { $0.id == recipient.id })
        isQueryFocused = true
    }

    private func addTypedNumberIfValid() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = PhoneNormalizer.digitsOnly(trimmed)
        guard digits.count >= 3, !selectedDigitsSet.contains(digits) else { return }
        let displayName = resolveDisplayName(for: trimmed)
        selectedRecipients.append(SelectedRecipient(phoneNumber: trimmed, displayName: displayName))
        query = ""
        highlightedIndex = 0
    }

    private func resolveDisplayName(for phoneNumber: String) -> String {
        let digits = PhoneNormalizer.digitsOnly(phoneNumber)
        let macName = ContactsService.shared.resolvedName(forPhone: phoneNumber, fallback: "")
        if !macName.isEmpty {
            return macName
        }
        if let gc = state.googleContacts.first(where: { PhoneNormalizer.digitsOnly($0.phoneNumber) == digits }),
           !gc.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return gc.name
        }
        if let conv = state.conversations.first(where: { !$0.isGroupChat && PhoneNormalizer.digitsOnly($0.primaryPhoneNumber ?? "") == digits }) {
            let resolved = state.resolvedConversationName(conv)
            if !resolved.isEmpty { return resolved }
        }
        return phoneNumber
    }

    private func startChat() {
        guard !isCreating else { return }
        addTypedNumberIfValid()
        let nums = selectedRecipients.map(\.phoneNumber)
        guard !nums.isEmpty else { return }
        let gName = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        isCreating = true
        errorMessage = nil
        Task {
            if let err = await state.createConversation(numbers: nums, groupName: gName.isEmpty ? nil : gName) {
                errorMessage = err
            }
            isCreating = false
        }
    }
}
