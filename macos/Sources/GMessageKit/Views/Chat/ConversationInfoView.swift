import AppKit
import SwiftUI

public struct ConversationInfoView: View {
    @Bindable public var state: AppState
    public let conversation: Conversation

    @State private var editingGroupName = false
    @State private var newGroupName = ""
    @State private var showDeleteConfirm = false
    @State private var showLeaveConfirm = false

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Details")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    state.showInspector = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close Details (⌘I)")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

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
                            participants: conversation.otherParticipants,
                            size: 68,
                            api: state.api
                        )

                        if editingGroupName {
                            HStack {
                                TextField("Group Name", text: $newGroupName)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { saveGroupName() }
                                Button("Save") {
                                    saveGroupName()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .padding(.horizontal)
                        } else {
                            Text(state.resolvedConversationName(conversation))
                                .font(.title3.weight(.semibold))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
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
                    HStack(spacing: 8) {
                        quickAction(
                            title: conversation.isMuted ? "Unmute" : "Mute",
                            icon: conversation.isMuted ? "bell.fill" : "bell.slash.fill",
                            isActive: conversation.isMuted
                        ) {
                            Task { await state.performConversationAction(conversation.isMuted ? "unmute" : "mute", conversationId: conversation.id) }
                        }
                        quickAction(
                            title: conversation.isPinned ? "Unpin" : "Pin",
                            icon: conversation.isPinned ? "pin.slash.fill" : "pin.fill",
                            isActive: conversation.isPinned
                        ) {
                            Task { await state.performConversationAction(conversation.isPinned ? "unpin" : "pin", conversationId: conversation.id) }
                        }
                        quickAction(
                            title: conversation.isArchived ? "Inbox" : "Archive",
                            icon: conversation.isArchived ? "tray.and.arrow.up.fill" : "archivebox.fill",
                            isActive: conversation.isArchived
                        ) {
                            Task { await state.performConversationAction(conversation.isArchived ? "unarchive" : "archive", conversationId: conversation.id) }
                        }
                        if conversation.isGroupChat {
                            quickAction(title: "Rename", icon: "pencil", isActive: editingGroupName) {
                                newGroupName = conversation.name
                                editingGroupName.toggle()
                            }
                        }
                    }
                    .padding(.horizontal, 12)

                    Divider()

                    // Participants
                    let displayedParticipants: [Participant] = conversation.isGroupChat
                        ? conversation.uniqueParticipants
                        : (conversation.otherParticipants.isEmpty ? conversation.uniqueParticipants : conversation.otherParticipants)

                    VStack(alignment: .leading, spacing: 10) {
                        Text(conversation.isGroupChat ? "Participants (\(conversation.participantCount))" : "Contact Details")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)

                        ForEach(displayedParticipants) { p in
                            let isSelf = conversation.isSelfParticipant(p)
                            let resolvedName = ContactsService.shared.resolvedName(forPhone: p.phoneNumber, fallback: p.displayName)
                            HStack(spacing: 10) {
                                AvatarView(
                                    name: resolvedName,
                                    phoneNumber: p.phoneNumber,
                                    participantId: p.id,
                                    hexColor: p.avatarHexColor,
                                    size: 32,
                                    api: state.api
                                )
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(resolvedName)
                                            .font(.system(size: 13, weight: .medium))
                                            .lineLimit(1)
                                        if isSelf && conversation.isGroupChat {
                                            Text("You")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Color.primary.opacity(0.08), in: Capsule())
                                        }
                                    }
                                    if let num = p.formattedNumber ?? p.phoneNumber, !num.isEmpty {
                                        Text(num)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if !(isSelf && conversation.isGroupChat),
                                   let num = p.phoneNumber, !num.isEmpty {
                                    Button {
                                        state.copyToClipboard(num, label: "Copied \(num)")
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption)
                                            .frame(width: 24, height: 24)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Copy Number")
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                    }

                    // Shared media
                    let mediaItems: [(messageId: String, attachment: MediaAttachment)] = (state.messagesByConversation[conversation.id] ?? [])
                        .flatMap { msg in
                            (msg.attachments ?? [])
                                .filter(\.isRenderable)
                                .map { (messageId: msg.id, attachment: $0) }
                        }
                    if !mediaItems.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Shared Media (\(mediaItems.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 8)], spacing: 8) {
                                ForEach(mediaItems, id: \.attachment.id) { item in
                                    let att = item.attachment
                                    let needsPhoneFetch = att.localPath == nil
                                        && state.api?.mediaURL(for: att, thumbnail: false) == nil
                                        && state.api?.mediaURL(for: att, thumbnail: true) == nil
                                        && !(att.actionMessageId?.isEmpty ?? true)
                                    Button {
                                        if needsPhoneFetch, let actionId = att.actionMessageId {
                                            Task { await state.requestFullSizeMedia(messageId: item.messageId, actionMessageId: actionId) }
                                        } else {
                                            state.openQuickLook(for: att)
                                        }
                                    } label: {
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(Color.secondary.opacity(0.12))
                                            .frame(height: 68)
                                            .overlay {
                                                if att.isImage {
                                                    if let local = att.usableLocalPath, let img = NSImage(contentsOfFile: local) {
                                                        Image(nsImage: img)
                                                            .resizable()
                                                            .scaledToFill()
                                                    } else if state.api?.mediaURL(for: att, thumbnail: true) != nil || state.api?.mediaURL(for: att, thumbnail: false) != nil {
                                                        RemoteMediaImageView(
                                                            attachment: att,
                                                            api: state.api,
                                                            contentMode: .fill,
                                                            placeholderSize: nil,
                                                            inlinePlaceholderPath: att.isInlinePreviewPath ? att.localPath : nil,
                                                            retryToken: state.status.connected
                                                        ) {
                                                            Image(systemName: "photo").foregroundStyle(.secondary)
                                                        }
                                                    } else if needsPhoneFetch {
                                                        Image(systemName: "arrow.down.circle").foregroundStyle(Color.accentColor)
                                                    } else {
                                                        Image(systemName: "photo").foregroundStyle(.secondary)
                                                    }
                                                } else if att.isVideo {
                                                    if needsPhoneFetch {
                                                        Image(systemName: "arrow.down.circle").foregroundStyle(Color.accentColor)
                                                    } else {
                                                        VideoThumbnailTile(
                                                            attachment: att,
                                                            api: state.api,
                                                            retryToken: state.status.connected
                                                        )
                                                    }
                                                } else {
                                                    VStack(spacing: 3) {
                                                        Image(systemName: att.fileIconName)
                                                            .font(.system(size: 18))
                                                            .foregroundStyle(att.isPDF ? .red : .secondary)
                                                        if !att.fileExtension.isEmpty {
                                                            Text(att.fileExtension.uppercased())
                                                                .font(.system(size: 9, weight: .semibold))
                                                                .foregroundStyle(.secondary)
                                                        }
                                                    }
                                                }
                                            }
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                            .contentShape(RoundedRectangle(cornerRadius: 8))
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
                                showLeaveConfirm = true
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
        }
        .alert("Delete this conversation?", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                Task { await state.performConversationAction("delete", conversationId: conversation.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the thread from GMessage and your paired Android phone.")
        }
        .alert("Leave RCS Group?", isPresented: $showLeaveConfirm) {
            Button("Leave Group", role: .destructive) {
                Task { await state.leaveGroup(conversationId: conversation.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You will stop receiving new messages from this group chat.")
        }
    }

    private func saveGroupName() {
        let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            Task { await state.performConversationAction("rename", conversationId: conversation.id, name: name) }
        }
        editingGroupName = false
    }

    private func quickAction(title: String, icon: String, isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(isActive ? Color.accentColor : .primary)
                Text(title)
                    .font(.system(size: 10.5, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? Color.accentColor : .primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                (isActive ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.1)),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }
}
