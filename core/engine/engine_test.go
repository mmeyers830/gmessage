package engine

import (
	"context"
	"io"
	"os"
	"strings"
	"testing"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"gmessage-core/protocol"
	"gmessage-core/store"
)

func TestParseCookiesFormats(t *testing.T) {
	cases := []struct {
		name string
		raw  string
	}{
		{
			name: "raw header",
			raw:  "SID=abc123; HSID=def456; SAPISID=sapi789; OSID=osid000",
		},
		{
			name: "curl command",
			raw:  `curl 'https://messages.google.com/web/config' -H 'cookie: SID=abc123; SAPISID=sapi789' -H 'accept: */*'`,
		},
		{
			name: "json object",
			raw:  `{"SID":"abc123","SAPISID":"sapi789"}`,
		},
		{
			name: "cookie editor json array",
			raw:  `[{"name":"SID","value":"abc123"},{"name":"SAPISID","value":"sapi789"}]`,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := ParseCookies(tc.raw)
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got["SID"] != "abc123" || got["SAPISID"] != "sapi789" {
				t.Fatalf("unexpected cookies: %+v", got)
			}
		})
	}
}

func TestExtractOTPCode(t *testing.T) {
	tests := []struct {
		text string
		want string
	}{
		{"G-482910 is your Google verification code.", "482910"},
		{"Your security code is 918273. Do not share it.", "918273"},
		{"Use OTP 542-819 to confirm your sign-in.", "542819"},
		{"Your 2026 receipt total is 1234", ""},
		{"Hey, meet me at 5551234 later!", ""},
	}
	for _, tc := range tests {
		if got := ExtractOTPCode(tc.text); got != tc.want {
			t.Errorf("ExtractOTPCode(%q) = %q, want %q", tc.text, got, tc.want)
		}
	}
}

func TestOfflineOutboxQueuing(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-1",
		Name:                 "Alex Rivera",
		LastMessageTimestamp: 1700000000000,
		IsRCS:                true,
	})

	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// Sending while disconnected should persist the message as queued in the outbox
	msg, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "Queued while offline",
	})
	if err != nil || msg == nil || msg.Status != "queued" {
		t.Fatalf("expected queued message while offline, got msg=%+v err=%v", msg, err)
	}
	if n, _ := st.CountOutbox(); n != 1 {
		t.Fatalf("expected 1 outbox item, got %d", n)
	}
}

func TestCheckSendResponseDetectsFailures(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	if reason := eng.checkSendResponse(&gmproto.SendMessageResponse{Status: gmproto.SendMessageResponse_SUCCESS}); reason != "" {
		t.Fatalf("expected empty failure reason on SUCCESS, got %q", reason)
	}
	reason := eng.checkSendResponse(&gmproto.SendMessageResponse{Status: gmproto.SendMessageResponse_FAILURE_2})
	if !strings.Contains(reason, "no active SIM") {
		t.Fatalf("expected no-SIM failure reason, got %q", reason)
	}
}

func TestConvertMessageInlineMediaLocationAndReply(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// Seed an original message to verify quoted reply resolution
	_, err = st.UpsertMessage(protocol.Message{
		ID:             "orig-1",
		ConversationID: "conv-1",
		SenderName:     "Sam",
		Text:           "Original message text",
		Timestamp:      1700000000000,
		Status:         "incoming",
	})
	if err != nil {
		t.Fatalf("UpsertMessage orig: %v", err)
	}

	actionID := "act-99"
	jpegBytes := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00}
	rm := &gmproto.Message{
		MessageID:      "msg-2",
		ConversationID: "conv-1",
		Timestamp:      1700000005000000, // microseconds
		MessageStatus:  &gmproto.MessageStatus{Status: gmproto.MessageStatusType_INCOMING_COMPLETE},
		ReplyMessage:   &gmproto.ReplyMessage{MessageID: "orig-1"},
		MessageInfo: []*gmproto.MessageInfo{
			{
				Data: &gmproto.MessageInfo_LocationContent{
					LocationContent: &gmproto.LocationContent{
						MessageContent: &gmproto.MessageContent{Content: "https://maps.google.com/?q=40.7,-111.9"},
					},
				},
			},
			{
				ActionMessageID: &actionID,
				Data: &gmproto.MessageInfo_MediaContent{
					MediaContent: &gmproto.MediaContent{
						Format:    gmproto.MediaFormats_IMAGE_JPEG,
						MediaData: jpegBytes,
						MediaName: "photo.jpg",
					},
				},
			},
		},
	}

	msg := eng.convertMessage(rm, nil)
	if !strings.Contains(msg.Text, "maps.google.com") {
		t.Fatalf("expected location content in text, got %q", msg.Text)
	}
	if msg.ReplyTo == nil || msg.ReplyTo.Sender != "Sam" || msg.ReplyTo.Preview != "Original message text" {
		t.Fatalf("expected resolved reply preview, got %+v", msg.ReplyTo)
	}
	if len(msg.Attachments) != 1 {
		t.Fatalf("expected 1 attachment, got %d", len(msg.Attachments))
	}
	att := msg.Attachments[0]
	if att.LocalPath == "" || att.MediaID == "" {
		t.Fatalf("expected inline media saved to disk with LocalPath & MediaID, got %+v", att)
	}
	if att.ActionMessageID != "act-99" {
		t.Fatalf("expected ActionMessageID act-99, got %q", att.ActionMessageID)
	}
}

func TestResolveSIMPayloadAndPreserveMutePin(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	eng.handleSettings(&gmproto.Settings{
		SIMCards: []*gmproto.SIMCard{
			{
				SIMParticipant: &gmproto.SIMParticipant{ID: "9001"},
				SIMData: &gmproto.SIMData{
					SIMPayload: &gmproto.SIMPayload{SIMNumber: 2, Two: 2},
				},
			},
		},
	})

	conv := &protocol.Conversation{
		ID:                "conv-sim",
		Name:              "Test",
		DefaultOutgoingID: "9001",
		IsMuted:           true,
		IsPinned:          true,
		Unread:            true,
		UnreadCount:       4,
	}
	_ = st.UpsertConversation(*conv)

	simPayload := eng.resolveSIMPayload(conv, 0)
	if simPayload == nil || simPayload.GetSIMNumber() != 2 {
		t.Fatalf("expected SIM payload with SIMNumber=2, got %+v", simPayload)
	}

	// Syncing a fresh proto without mute/pin must preserve local mute, pin, and higher unread count
	merged := eng.mergeExistingConversation(protocol.Conversation{
		ID:          "conv-sim",
		Name:        "Test",
		Unread:      true,
		UnreadCount: 1,
	})
	if !merged.IsMuted || !merged.IsPinned || merged.UnreadCount != 4 {
		t.Fatalf("expected preserved mute/pin/unreadCount=4, got %+v", merged)
	}
}

func TestSafeMediaCacheKeyHandlesSlashesAndHEIC(t *testing.T) {
	key := safeMediaCacheKey("0cb666a6-910d-46ab-9999/abc_123")
	if strings.Contains(key, "/") {
		t.Fatalf("expected flat cache key without slashes, got %q", key)
	}
	if safeMediaCacheKey("inline_123_0") != "inline_123_0" {
		t.Fatalf("expected inline cache key preserved")
	}
	if extForMimeType("image/heic") != ".heic" {
		t.Fatalf("expected .heic extension, got %q", extForMimeType("image/heic"))
	}

	// Base64 keys whose '+' was turned into space by URL query decoding must still decode
	decoded, err := decodeMediaKey(" //4AQID") // simulates "+//4AQID" after query '+' -> ' '
	if err != nil || len(decoded) != 6 || decoded[0] != 0xfb {
		t.Fatalf("expected leading space restored to '+', got decoded=%x err=%v", decoded, err)
	}
	keyWithSpace, err := decodeMediaKey("+/8 BA==")
	if err != nil || len(keyWithSpace) == 0 {
		t.Fatalf("expected decodeMediaKey to restore interior spaces to '+': %v", err)
	}
}

func TestPausePreservesPairedStateAndIgnoresUnpaired(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// When unpaired, Pause must leave state unpaired
	if err := eng.Pause("away"); err != nil {
		t.Fatalf("Pause unpaired: %v", err)
	}
	if got := eng.Status(); got.State != protocol.StateUnpaired {
		t.Fatalf("expected StateUnpaired when pausing unpaired engine, got %q", got.State)
	}

	// Simulate an active paired session on disk
	if err := os.WriteFile(eng.sessionPath(), []byte(`{"mobile":{}}`), 0o600); err != nil {
		t.Fatalf("write fake session: %v", err)
	}
	eng.setState(protocol.StateConnected, "Connected")

	if err := eng.Pause("away"); err != nil {
		t.Fatalf("Pause connected: %v", err)
	}
	status := eng.Status()
	if status.State != protocol.StatePaused {
		t.Fatalf("expected StatePaused, got %q", status.State)
	}
	if !status.Paired {
		t.Fatalf("expected Paired=true while paused with saved session")
	}
	if status.Connected {
		t.Fatalf("expected Connected=false while paused")
	}
	if !strings.Contains(status.StatusMessage, "phone alerts active") {
		t.Fatalf("expected phone alerts status message, got %q", status.StatusMessage)
	}
}

func TestDeletedMessagesConversationsAndPicturePreviews(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// Deleted statuses must NOT be classified as system messages
	for _, deletedStatus := range []gmproto.MessageStatusType{
		gmproto.MessageStatusType_MESSAGE_DELETED,
		gmproto.MessageStatusType_INCOMING_DELETED,
		gmproto.MessageStatusType_OUTGOING_DELETED,
	} {
		status, _, isSystem := mapMessageStatus(deletedStatus)
		if status != "deleted" || isSystem {
			t.Fatalf("expected deleted/non-system for %v, got status=%q isSystem=%v", deletedStatus, status, isSystem)
		}
	}

	// Real tombstone remains a system message
	if status, _, isSystem := mapMessageStatus(gmproto.MessageStatusType_TOMBSTONE_ONE_ON_ONE_SMS_CREATED); status != "system" || !isSystem {
		t.Fatalf("expected tombstone to remain system, got status=%q isSystem=%v", status, isSystem)
	}

	// Seed a conversation with an OTP message + normal message + misclassified system OTP
	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-otp",
		Name:                 "26096",
		LastMessageID:        "m-otp",
		LastMessageTimestamp: 1700000002000,
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-tomb",
		ConversationID: "conv-otp",
		Text:           "Texting with 26096 (SMS/MMS)",
		Status:         "system",
		IsSystem:       true,
		Timestamp:      1700000000000,
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-otp",
		ConversationID: "conv-otp",
		Text:           "Use verification code 855681 for my.orem.org authentication.",
		Status:         "incoming",
		Timestamp:      1700000002000,
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-corrupt-otp",
		ConversationID: "conv-otp",
		Text:           "Use verification code 999111 for login.",
		Status:         "system",
		IsSystem:       true,
		Timestamp:      1700000001000,
	})

	// Cleanup removes misclassified system OTP while preserving real tombstone
	eng.cleanupMisclassifiedDeletedOTPs()
	if m, _ := st.GetMessage("m-corrupt-otp"); m != nil {
		t.Fatalf("expected misclassified system OTP to be deleted")
	}
	if m, _ := st.GetMessage("m-tomb"); m == nil {
		t.Fatalf("expected real system tombstone to be preserved")
	}

	// Receiving a MESSAGE_DELETED event removes the message from SQLite
	eng.handleEvent(&libgm.WrappedMessage{
		Message: &gmproto.Message{
			MessageID:      "m-otp",
			ConversationID: "conv-otp",
			MessageStatus:  &gmproto.MessageStatus{Status: gmproto.MessageStatusType_MESSAGE_DELETED},
		},
	})
	if m, _ := st.GetMessage("m-otp"); m != nil {
		t.Fatalf("expected MESSAGE_DELETED event to delete message locally")
	}

	// Receiving a ConversationStatus_DELETED event removes the conversation from SQLite
	eng.handleEvent(&gmproto.Conversation{
		ConversationID: "conv-otp",
		Status:         gmproto.ConversationStatus_DELETED,
	})
	if c, _ := st.GetConversation("conv-otp"); c != nil {
		t.Fatalf("expected ConversationStatus_DELETED event to delete conversation locally")
	}

	// Picture preview must never fall back to sender's phone number in DisplayName
	outgoingPic := formatLatestMessagePreview(&gmproto.LatestMessage{
		DisplayContent: "",
		FromMe:         1,
		DisplayName:    "(385) 555-0199",
	}, true)
	if outgoingPic != "You: Picture" {
		t.Fatalf("expected 'You: Picture', got %q", outgoingPic)
	}
	incomingPic := formatLatestMessagePreview(&gmproto.LatestMessage{
		DisplayContent: "",
		FromMe:         0,
		DisplayName:    "(385) 555-0199",
	}, true)
	if incomingPic != "Picture" {
		t.Fatalf("expected 'Picture', got %q", incomingPic)
	}
}
