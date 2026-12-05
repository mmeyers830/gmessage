import SwiftUI

public struct ConversationInfoView: View {
    @Bindable public var state: AppState
    public let conversation: Conversation

    @State private var editingGroupName = false
    @State private var newGroupName = ""
    @State private var showDeleteConfirm = false

    public var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                // Header avatar + name
                VStack(spacing: 8) {
                    AvatarView(
                        name: state.resolvedConversationName(conversation),
                        phoneNumber: conversation.primaryPhoneNumber,
                        participantId: conversation.primaryOtherParticipant?.id,
                        hexColor: conversation.avatarHexColor,
                        isGroup: conversation.isGroupChat,
                        participants: conversation.participants,
                        size: 68,
                        api: state.api
                    )

                    if editingGroupName {
                        HStack {
                            TextField("Group Name", text: $newGroupName)
                                .textFieldStyle(.roundedBorder)
                            Button("Save") {
                                let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !name.isEmpty {
                                    Task { await state.performConversationAction("rename", conversationId: conversation.id, name: name) }
                                }
                                editingGroupName = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(.horizontal)
                    } else {
                        Text(state.resolvedConversationName(conversation))
                            .font(.title3.weight(.semibold))
                            .multilineTextAlignment(.center)
                    }

                    HStack(spacing: 6) {
                        Image(systemName: conversation.isRcs ? "lock.shield.fill" : "message.fill")
                            .font(.caption)
                            .foregroundStyle(conversation.isRcs ? Color.accentColor : Color.green)
                        Text(conversation.isRcs ? "RCS Chat (End-to-End Encrypted)" : "SMS / MMS Text Message")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 14)

                // Quick action buttons
                HStack(spacing: 10) {
                    quickAction(
                        title: conversation.isMuted ? "Unmute" : "Mute",
                        icon: conversation.isMuted ? "bell.fill" : "bell.slash.fill"
                    ) {
                        Task { await state.performConversationAction(conversation.isMuted ? "unmute" : "mute", conversationId: conversation.id) }
                    }
                    quickAction(
                        title: conversation.isPinned ? "Unpin" : "Pin",
                        icon: conversation.isPinned ? "pin.slash.fill" : "pin.fill"
                    ) {
                        Task { await state.performConversationAction(conversation.isPinned ? "unpin" : "pin", conversationId: conversation.id) }
                    }
                    quickAction(
                        title: conversation.isArchived ? "Inbox" : "Archive",
                        icon: conversation.isArchived ? "tray.and.arrow.up.fill" : "archivebox.fill"
                    ) {
                        Task { await state.performConversationAction(conversation.isArchived ? "unarchive" : "archive", conversationId: conversation.id) }
                    }
                    if conversation.isGroupChat {
                        quickAction(title: "Rename", icon: "pencil") {
                            newGroupName = conversation.name
                            editingGroupName.toggle()
                        }
                    }
                }
                .padding(.horizontal, 12)

                Divider()

                // Participants
                VStack(alignment: .leading, spacing: 10) {
                    Text(conversation.isGroupChat ? "Participants (\(conversation.participants.count))" : "Contact Details")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)

                    ForEach(conversation.participants.filter { !$0.isMe }) { p in
                        HStack(spacing: 10) {
                            AvatarView(
                                name: ContactsService.shared.resolvedName(forPhone: p.phoneNumber, fallback: p.displayName),
                                phoneNumber: p.phoneNumber,
                                participantId: p.id,
                                hexColor: p.avatarHexColor,
                                size: 32,
                                api: state.api
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ContactsService.shared.resolvedName(forPhone: p.phoneNumber, fallback: p.displayName))
                                    .font(.system(size: 13, weight: .medium))
                                if let num = p.formattedNumber ?? p.phoneNumber, !num.isEmpty {
                                    Text(num)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let num = p.phoneNumber, !num.isEmpty {
                                Button {
                                    state.copyToClipboard(num, label: "Copied \(num)")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help("Copy Number")
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }

                // Shared media
                let mediaAttachments = (state.messagesByConversation[conversation.id] ?? [])
                    .flatMap { $0.attachments ?? [] }
                if !mediaAttachments.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Shared Media (\(mediaAttachments.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 8)], spacing: 8) {
                            ForEach(mediaAttachments) { att in
                                Button {
                                    state.openQuickLook(for: att)
                                } label: {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.secondary.opacity(0.12))
                                        .frame(height: 68)
                                        .overlay {
                                            if att.isImage, let url = state.api?.mediaURL(for: att, thumbnail: true) {
                                                AsyncImage(url: url) { img in
                                                    img.resizable().scaledToFill()
                                                } placeholder: {
                                                    Image(systemName: "photo").foregroundStyle(.secondary)
                                                }
                                            } else {
                                                Image(systemName: att.isVideo ? "film" : att.isAudio ? "waveform" : "doc.fill")
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }

                Divider()

                // Danger actions
                VStack(spacing: 8) {
                    if conversation.isGroupChat && conversation.isRcs {
                        Button("Leave RCS Group", role: .destructive) {
                            Task { try? await state.api?.leaveGroup(conversationId: conversation.id) }
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                    }

                    Button("Delete Conversation", role: .destructive) {
                        showDeleteConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 20)
            }
        }
        .frame(minWidth: 250, idealWidth: 280)
        .confirmationDialog("Delete this conversation?", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                Task { await state.performConversationAction("delete", conversationId: conversation.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the thread from GMessage and your paired Android phone.")
        }
    }

    private func quickAction(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                Text(title)
                    .font(.system(size: 10.5))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }
}
