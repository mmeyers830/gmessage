package protocol

import "time"

type ConnectionState string

const (
	StateUnpaired       ConnectionState = "unpaired"
	StatePairing        ConnectionState = "pairing"
	StateConnecting     ConnectionState = "connecting"
	StateSyncing        ConnectionState = "syncing"
	StateConnected      ConnectionState = "connected"
	StatePhoneOffline    ConnectionState = "phone_offline"
	StateBrowserTakeover ConnectionState = "browser_takeover"
	StateReconnecting    ConnectionState = "reconnecting"
	StatePaused          ConnectionState = "paused"
	StateAuthExpired     ConnectionState = "auth_expired"
)

type PauseSessionRequest struct {
	Reason string `json:"reason,omitempty"` // "manual" | "away" | "screen_locked" | "background"
}

type StatusResponse struct {
	State            ConnectionState `json:"state"`
	Paired           bool            `json:"paired"`
	Connected        bool            `json:"connected"`
	Syncing          bool            `json:"syncing"`
	PhoneBatteryLow  bool            `json:"phoneBatteryLow"`
	PhoneConnection  string          `json:"phoneConnection,omitempty"` // "wifi", "mobile", ""
	RCSEnabled       bool            `json:"rcsEnabled"`
	StatusMessage    string          `json:"statusMessage,omitempty"`
	LastSyncAt       int64           `json:"lastSyncAt,omitempty"` // unix ms
	UnreadTotal      int             `json:"unreadTotal"`
	PendingOutbox    int             `json:"pendingOutbox"`
	AccountGen       uint64          `json:"accountGen"`
	ActivePairing    *PairingStatus  `json:"activePairing,omitempty"`
	SIMCards         []SIMInfo       `json:"simCards,omitempty"`
}

type SIMInfo struct {
	Number      int32  `json:"number"`
	Carrier     string `json:"carrier,omitempty"`
	PhoneNumber string `json:"phoneNumber,omitempty"`
	RCSEnabled  bool   `json:"rcsEnabled"`
}

type PairingStatus struct {
	Mode      string `json:"mode"` // "gaia" | "qr"
	Stage     string `json:"stage"` // "starting" | "awaiting_emoji" | "awaiting_qr" | "paired" | "failed" | "cancelled"
	Emoji     string `json:"emoji,omitempty"`
	EmojiURL  string `json:"emojiUrl,omitempty"`
	QRData    string `json:"qrData,omitempty"`
	Error     string `json:"error,omitempty"`
	StartedAt int64  `json:"startedAt,omitempty"`
}

type Participant struct {
	ID              string `json:"id"`
	FirstName       string `json:"firstName,omitempty"`
	FullName        string `json:"fullName,omitempty"`
	PhoneNumber     string `json:"phoneNumber,omitempty"`
	FormattedNumber string `json:"formattedNumber,omitempty"`
	AvatarHexColor  string `json:"avatarHexColor,omitempty"`
	ContactID       string `json:"contactId,omitempty"`
	IsMe            bool   `json:"isMe"`
}

type Conversation struct {
	ID                   string        `json:"id"`
	Name                 string        `json:"name"`
	PreviewText          string        `json:"previewText"`
	LastMessageID        string        `json:"lastMessageId,omitempty"`
	LastMessageTimestamp int64         `json:"lastMessageTimestamp"` // unix ms
	Unread               bool          `json:"unread"`
	UnreadCount          int           `json:"unreadCount"`
	IsGroupChat          bool          `json:"isGroupChat"`
	IsRCS                bool          `json:"isRcs"`
	IsArchived           bool          `json:"isArchived"`
	IsSpam               bool          `json:"isSpam"`
	IsPinned             bool          `json:"isPinned"`
	IsMuted              bool          `json:"isMuted"`
	ReadOnly             bool          `json:"readOnly"`
	AvatarHexColor       string        `json:"avatarHexColor,omitempty"`
	GroupAvatarURL       string        `json:"groupAvatarUrl,omitempty"`
	DefaultOutgoingID    string        `json:"defaultOutgoingId,omitempty"`
	SIMNumber            int32         `json:"simNumber,omitempty"`
	Participants         []Participant `json:"participants"`
	Draft                string        `json:"draft,omitempty"`
}

type MediaAttachment struct {
	MediaID          string `json:"mediaId"`
	ThumbnailMediaID string `json:"thumbnailMediaId,omitempty"`
	FileName         string `json:"fileName,omitempty"`
	MimeType         string `json:"mimeType"`
	Size             int64  `json:"size"`
	Width            int64  `json:"width,omitempty"`
	Height           int64  `json:"height,omitempty"`
	DecryptionKeyB64 string `json:"decryptionKeyB64,omitempty"`
	ThumbKeyB64      string `json:"thumbKeyB64,omitempty"`
	LocalPath        string `json:"localPath,omitempty"`
	ActionMessageID  string `json:"actionMessageId,omitempty"`
}

type Reaction struct {
	Emoji          string   `json:"emoji"`
	ParticipantIDs []string `json:"participantIds"`
}

type LinkPreview struct {
	URL         string `json:"url"`
	Title       string `json:"title,omitempty"`
	Description string `json:"description,omitempty"`
	ImageURL    string `json:"imageUrl,omitempty"`
	Domain      string `json:"domain,omitempty"`
}

type ReplyInfo struct {
	MessageID string `json:"messageId"`
	Sender    string `json:"sender,omitempty"`
	Preview   string `json:"preview,omitempty"`
}

type Message struct {
	ID             string            `json:"id"`
	TmpID          string            `json:"tmpId,omitempty"`
	ConversationID string            `json:"conversationId"`
	SenderID       string            `json:"senderId,omitempty"`
	SenderName     string            `json:"senderName,omitempty"`
	SenderNumber   string            `json:"senderNumber,omitempty"`
	IsFromMe       bool              `json:"isFromMe"`
	Timestamp      int64             `json:"timestamp"` // unix ms
	Text           string            `json:"text"`
	Subject        string            `json:"subject,omitempty"`
	Status         string            `json:"status"` // "sending" | "sent" | "delivered" | "read" | "failed" | "incoming" | "system" | "queued"
	StatusText     string            `json:"statusText,omitempty"`
	IsRCS          bool              `json:"isRcs"`
	IsSystem       bool              `json:"isSystem"`
	Attachments    []MediaAttachment `json:"attachments,omitempty"`
	Reactions      []Reaction        `json:"reactions,omitempty"`
	ReplyTo        *ReplyInfo        `json:"replyTo,omitempty"`
	LinkPreview    *LinkPreview      `json:"linkPreview,omitempty"`
	OTPCode        string            `json:"otpCode,omitempty"`
}

type Contact struct {
	ParticipantID   string `json:"participantId,omitempty"`
	ContactID       string `json:"contactId,omitempty"`
	Name            string `json:"name"`
	PhoneNumber     string `json:"phoneNumber"`
	FormattedNumber string `json:"formattedNumber,omitempty"`
	AvatarHexColor  string `json:"avatarHexColor,omitempty"`
}

type SearchResult struct {
	Conversations []Conversation `json:"conversations"`
	Messages      []Message      `json:"messages"`
}

type OutboxItem struct {
	TmpID          string `json:"tmpId"`
	ConversationID string `json:"conversationId"`
	Text           string `json:"text"`
	ReplyToID      string `json:"replyToId,omitempty"`
	SIMNumber      int32  `json:"simNumber,omitempty"`
	MediaPath      string `json:"mediaPath,omitempty"`
	MediaMime      string `json:"mediaMime,omitempty"`
	MediaName      string `json:"mediaName,omitempty"`
	Attempts       int    `json:"attempts"`
	CreatedAt      int64  `json:"createdAt"`
	LastError      string `json:"lastError,omitempty"`
}

// Requests

type GaiaPairRequest struct {
	RawCookies string            `json:"rawCookies,omitempty"`
	Cookies    map[string]string `json:"cookies,omitempty"`
}

type SendMessageRequest struct {
	ConversationID string `json:"conversationId"`
	Text           string `json:"text"`
	TmpID          string `json:"tmpId,omitempty"`
	ReplyToID      string `json:"replyToId,omitempty"`
	ForceRCS       bool   `json:"forceRcs,omitempty"`
	SIMNumber      int32  `json:"simNumber,omitempty"`
	PreserveDraft  bool   `json:"preserveDraft,omitempty"`
	DraftSeq       uint64 `json:"draftSeq,omitempty"`
}

type ReactionRequest struct {
	ConversationID string `json:"conversationId"`
	MessageID      string `json:"messageId"`
	Emoji          string `json:"emoji"`
	Action         string `json:"action"` // "add" | "remove" | "switch"
}

type TypingRequest struct {
	ConversationID string `json:"conversationId"`
	Typing         bool   `json:"typing"`
}

type MarkReadRequest struct {
	ConversationID string `json:"conversationId"`
	MessageID      string `json:"messageId,omitempty"`
}

type UpdateConversationRequest struct {
	Action string `json:"action"` // "archive" | "unarchive" | "mute" | "unmute" | "pin" | "unpin" | "mark_unread" | "rename" | "delete"
	Name   string `json:"name,omitempty"`
}

type CreateConversationRequest struct {
	Numbers        []string `json:"numbers"`
	GroupName      string   `json:"groupName,omitempty"`
	CreateRCSGroup bool     `json:"createRcsGroup,omitempty"`
}

type GroupParticipantRequest struct {
	PhoneNumber string `json:"phoneNumber"`
}

type DraftRequest struct {
	Text string `json:"text"`
	Seq  uint64 `json:"seq,omitempty"`
}

// SSE Event Envelope

type Event struct {
	Type           string        `json:"type"` // "status" | "conversation" | "message" | "typing" | "pairing" | "sync_complete" | "conversation_deleted" | "message_deleted"
	Timestamp      int64         `json:"timestamp"`
	Status         *StatusResponse `json:"status,omitempty"`
	Conversation   *Conversation   `json:"conversation,omitempty"`
	Message        *Message        `json:"message,omitempty"`
	ConversationID string          `json:"conversationId,omitempty"`
	MessageID      string          `json:"messageId,omitempty"`
	Typing         *TypingEventPayload `json:"typing,omitempty"`
	Pairing        *PairingStatus  `json:"pairing,omitempty"`
	IsNewIncoming  bool            `json:"isNewIncoming,omitempty"`
}

type TypingEventPayload struct {
	ConversationID string `json:"conversationId"`
	ParticipantID  string `json:"participantId,omitempty"`
	Participant    string `json:"participant,omitempty"`
	IsTyping       bool   `json:"isTyping"`
}

func NowMs() int64 {
	return time.Now().UnixMilli()
}
