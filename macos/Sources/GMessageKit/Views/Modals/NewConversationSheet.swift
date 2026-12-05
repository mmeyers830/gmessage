import SwiftUI

public struct NewConversationSheet: View {
    @Bindable public var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var query: String = ""
    @State private var selectedNumbers: [String] = []
    @State private var groupName: String = ""

    private var mergedContacts: [Contact] {
        let mac = ContactsService.shared.macContacts(matching: query)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let google = state.googleContacts.filter { c in
            q.isEmpty || c.name.lowercased().contains(q) || c.phoneNumber.lowercased().contains(q)
        }
        var seen = Set<String>()
        var combined: [Contact] = []
        for c in mac + google {
            let key = PhoneNormalizer.digitsOnly(c.phoneNumber)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            combined.append(c)
        }
        return Array(combined.prefix(40))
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
            .padding(16)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                // Selected recipient chips
                if !selectedNumbers.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(selectedNumbers, id: \.self) { num in
                                HStack(spacing: 4) {
                                    Text(ContactsService.shared.resolvedName(forPhone: num, fallback: num))
                                        .font(.caption.weight(.medium))
                                    Button {
                                        selectedNumbers.removeAll(where: { $0 == num })
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                HStack {
                    TextField("Name or phone number (e.g. +14155550199)", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            addTypedNumberIfValid()
                        }

                    Button("Add") {
                        addTypedNumberIfValid()
                    }
                    .disabled(PhoneNormalizer.digitsOnly(query).count < 3)
                }

                if selectedNumbers.count > 1 {
                    TextField("Group name (optional)", text: $groupName)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(14)

            List(mergedContacts) { contact in
                Button {
                    if !selectedNumbers.contains(contact.phoneNumber) {
                        selectedNumbers.append(contact.phoneNumber)
                    }
                    query = ""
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
                                .font(.system(size: 13, weight: .medium))
                            Text(contact.formattedNumber ?? contact.phoneNumber)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if contact.fromMacContacts == true {
                            Text("macOS")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            Divider()

            HStack {
                if ContactsService.shared.authorizationStatus != .authorized {
                    Button("Connect macOS Contacts") {
                        Task { _ = await ContactsService.shared.requestAccessAndLoad() }
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("Start Chat") {
                    addTypedNumberIfValid()
                    let nums = selectedNumbers
                    let gName = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        await state.createConversation(numbers: nums, groupName: gName.isEmpty ? nil : gName)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedNumbers.isEmpty && PhoneNormalizer.digitsOnly(query).count < 3)
            }
            .padding(14)
        }
        .frame(width: 440, height: 480)
    }

    private func addTypedNumberIfValid() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if PhoneNormalizer.digitsOnly(trimmed).count >= 3, !selectedNumbers.contains(trimmed) {
            selectedNumbers.append(trimmed)
            query = ""
        }
    }
}
