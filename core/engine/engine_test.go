package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/util/exhttp"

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

	// Unpaired engine must reject SendMessage without writing to messages or outbox
	if msg, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "Should not queue while unpaired",
	}); err == nil || msg != nil {
		t.Fatalf("expected error sending while unpaired, got msg=%+v err=%v", msg, err)
	}
	if n, _ := st.CountOutbox(); n != 0 {
		t.Fatalf("expected 0 outbox items while unpaired, got %d", n)
	}

	// Simulate paired-but-offline engine (reconnecting) — sending should queue in persistent outbox
	// with a live SSE subscriber marshaling events concurrently (guards against &optimistic data race under -race).
	eng.mu.Lock()
	eng.state = protocol.StateReconnecting
	eng.mu.Unlock()

	subCh := eng.Subscribe()
	doneSub := make(chan struct{})
	go func() {
		defer close(doneSub)
		for evt := range subCh {
			_, _ = json.Marshal(evt)
		}
	}()

	msg, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "Queued while offline",
	})
	eng.Unsubscribe(subCh)
	<-doneSub
	if err != nil || msg == nil || msg.Status != "queued" {
		t.Fatalf("expected queued message while offline, got msg=%+v err=%v", msg, err)
	}
	if n, _ := st.CountOutbox(); n != 1 {
		t.Fatalf("expected 1 outbox item, got %d", n)
	}

	// Verify OUTGOING_FAILED_TO_ENCRYPT (27) maps to failed outgoing, while non-failure outgoing statuses never map to failed
	status, isFromMe, isSystem := mapMessageStatus(gmproto.MessageStatusType_OUTGOING_FAILED_TO_ENCRYPT)
	if status != "failed" || !isFromMe || isSystem {
		t.Fatalf("expected OUTGOING_FAILED_TO_ENCRYPT -> (failed, true, false), got (%q, %v, %v)", status, isFromMe, isSystem)
	}
	if st2, fromMe2, _ := mapMessageStatus(gmproto.MessageStatusType_OUTGOING_NOT_DELIVERED_YET); st2 != "sent" || !fromMe2 {
		t.Fatalf("expected OUTGOING_NOT_DELIVERED_YET -> (sent, true), got (%q, %v)", st2, fromMe2)
	}
	if st3, fromMe3, _ := mapMessageStatus(gmproto.MessageStatusType_OUTGOING_SCHEDULED); st3 != "scheduled" || !fromMe3 {
		t.Fatalf("expected OUTGOING_SCHEDULED -> (scheduled, true), got (%q, %v)", st3, fromMe3)
	}
	if st4, fromMe4, _ := mapMessageStatus(gmproto.MessageStatusType_OUTGOING_REVOCATION_PENDING); st4 != "sending" || !fromMe4 {
		t.Fatalf("expected OUTGOING_REVOCATION_PENDING -> (sending, true), got (%q, %v)", st4, fromMe4)
	}

	// Verify server-ID scheduled/sending rows ARE pruned when absent from phone window, while local tmp rows are preserved
	_, _ = st.UpsertMessage(protocol.Message{ID: "srv-sched", ConversationID: "conv-1", Timestamp: 1700000001000, Text: "Scheduled", Status: "scheduled", IsFromMe: true})
	_, _ = st.UpsertMessage(protocol.Message{ID: "srv-rev", ConversationID: "conv-1", Timestamp: 1700000002000, Text: "Unsending", Status: "sending", IsFromMe: true})
	_, _ = st.UpsertMessage(protocol.Message{ID: "tmp_local_send", TmpID: "tmp_local_send", ConversationID: "conv-1", Timestamp: 1700000003000, Text: "Local", Status: "sending", IsFromMe: true})
	pruned, err := st.DeleteMessagesNotInWindow("conv-1", 0, 0, map[string]bool{})
	if err != nil {
		t.Fatalf("DeleteMessagesNotInWindow: %v", err)
	}
	if m, _ := st.GetMessage("srv-sched"); m != nil {
		t.Fatalf("expected server-ID scheduled message to be pruned, pruned=%v", pruned)
	}
	if m, _ := st.GetMessage("srv-rev"); m != nil {
		t.Fatalf("expected server-ID sending message to be pruned, pruned=%v", pruned)
	}
	if m, _ := st.GetMessage("tmp_local_send"); m == nil {
		t.Fatalf("expected local tmp sending message to be preserved")
	}

	// Verify Store.RunIfEpoch fences stale writes after ClearAll
	oldEpoch := st.Epoch()
	if err := st.ClearAll(); err != nil {
		t.Fatalf("ClearAll: %v", err)
	}
	ran := st.RunIfEpoch(oldEpoch, func() {
		_ = st.UpsertConversation(protocol.Conversation{ID: "stale-conv", Name: "Stale"})
	})
	if ran {
		t.Fatalf("expected RunIfEpoch to reject stale epoch after ClearAll")
	}
	if stale, _ := st.GetConversation("stale-conv"); stale != nil {
		t.Fatalf("stale conversation should not have been inserted after ClearAll")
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

func TestSecurityCacheKeysOfflineGuardsAndDeletePreview(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// Avatar cache keys must never allow path traversal
	avatarKey := safeAvatarCacheKey("../../etc/passwd")
	if strings.Contains(avatarKey, "/") || strings.Contains(avatarKey, "..") {
		t.Fatalf("unsafe avatar cache key: %q", avatarKey)
	}
	// Media cache keys with glob metacharacters must be hashed, not passed through raw
	globKey := safeMediaCacheKey("local_[a-z]*")
	if strings.ContainsAny(globKey, "[]*?") {
		t.Fatalf("media cache key contains glob metacharacters: %q", globKey)
	}

	// Empty rename must be rejected
	if err := eng.UpdateConversation(context.Background(), "conv-1", protocol.UpdateConversationRequest{
		Action: "rename",
		Name:   "   ",
	}); err == nil {
		t.Fatalf("expected empty rename to fail")
	}

	// Offline SendReaction must fail without mutating stored reactions
	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-1",
		Name:                 "Alex",
		PreviewText:          "Hello",
		LastMessageID:        "m-1",
		LastMessageTimestamp: 1700000001000,
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-1",
		ConversationID: "conv-1",
		Text:           "Hello",
		Timestamp:      1700000001000,
		Status:         "incoming",
	})
	if err := eng.SendReaction(context.Background(), protocol.ReactionRequest{
		ConversationID: "conv-1",
		MessageID:      "m-1",
		Emoji:          "👍",
		Action:         "add",
	}); err == nil {
		t.Fatalf("expected offline SendReaction to return error")
	}
	if m, _ := st.GetMessage("m-1"); m == nil || len(m.Reactions) != 0 {
		t.Fatalf("expected offline SendReaction not to mutate stored message reactions, got %+v", m)
	}

	// Offline SendMedia must fail without inserting phantom failed message rows
	if _, err := eng.SendMedia(context.Background(), "conv-1", "", "", "test.jpg", "image/jpeg", []byte{1, 2, 3}, false, 0); err == nil {
		t.Fatalf("expected offline SendMedia to return error")
	}
	if msgs, _ := st.ListMessages("conv-1", 20, 0); len(msgs) != 1 {
		t.Fatalf("expected offline SendMedia not to create phantom DB rows, got %d messages", len(msgs))
	}

	// Offline DeleteMessage on a real server message must return an error without mutating SQLite
	if err := eng.DeleteMessage(context.Background(), "conv-1", "m-1"); err == nil {
		t.Fatalf("expected offline DeleteMessage on server message m-1 to fail")
	}
	if m, _ := st.GetMessage("m-1"); m == nil {
		t.Fatalf("expected m-1 to remain in SQLite after failed offline delete")
	}

	// Offline UpdateConversation for remote actions (archive/delete) must fail without mutating SQLite; local pin succeeds
	if err := eng.UpdateConversation(context.Background(), "conv-1", protocol.UpdateConversationRequest{Action: "archive"}); err == nil {
		t.Fatalf("expected offline archive to fail")
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.IsArchived {
		t.Fatalf("expected conv-1 not to be archived locally after failed offline archive, got %+v", c)
	}
	if err := eng.UpdateConversation(context.Background(), "conv-1", protocol.UpdateConversationRequest{Action: "pin"}); err != nil {
		t.Fatalf("expected local pin to succeed offline, got %v", err)
	}

	// Simulate paired-but-offline engine (reconnecting) for queued local send/delete checks
	eng.mu.Lock()
	eng.state = protocol.StateReconnecting
	eng.mu.Unlock()

	// Deleting a queued local tmp_* message succeeds offline, clears outbox, and restores preview to m-1
	queued, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "Queued text",
	})
	if err != nil {
		t.Fatalf("SendMessage queued: %v", err)
	}
	if err := eng.DeleteMessage(context.Background(), "conv-1", queued.ID); err != nil {
		t.Fatalf("DeleteMessage queued: %v", err)
	}
	if n, _ := st.CountOutbox(); n != 0 {
		t.Fatalf("expected outbox to be cleared when deleting queued message, got %d", n)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.LastMessageID != "m-1" || c.PreviewText != "Hello" {
		t.Fatalf("expected conversation preview restored to m-1 after deleting queued msg, got %+v", c)
	}

	// Deleting the sole local tmp_* message in a fresh conversation clears its preview cleanly
	_ = st.UpsertConversation(protocol.Conversation{ID: "conv-empty", Name: "Solo"})
	sole, _ := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-empty",
		Text:           "Only msg",
	})
	if err := eng.DeleteMessage(context.Background(), "conv-empty", sole.ID); err != nil {
		t.Fatalf("DeleteMessage sole tmp: %v", err)
	}
	if c, _ := st.GetConversation("conv-empty"); c == nil || c.PreviewText != "" || c.LastMessageID != "" {
		t.Fatalf("expected conversation preview cleared after deleting sole tmp message, got %+v", c)
	}

	// FetchMessagesPageFromPhone offline must preserve beforeID same-millisecond pagination
	for _, id := range []string{"p1", "p2"} {
		_, _ = st.UpsertMessage(protocol.Message{
			ID:             id,
			ConversationID: "conv-1",
			Timestamp:      1700000010000,
			Text:           "same-ms " + id,
			Status:         "incoming",
		})
	}
	paged, err := eng.FetchMessagesPageFromPhone(context.Background(), "conv-1", 10, "p2", 1700000010000)
	if err != nil || len(paged) != 2 || paged[0].ID != "m-1" || paged[1].ID != "p1" {
		t.Fatalf("expected FetchMessagesPageFromPhone to preserve beforeID tie-break and return [m-1, p1], got %+v err=%v", paged, err)
	}

	// Status().Paired must be false in StateAuthExpired, and Resume()/Reconnect() must be no-ops during StatePairing/StateAuthExpired
	eng.setState(protocol.StateAuthExpired, "Expired")
	if eng.Status().Paired {
		t.Fatalf("expected Paired=false during StateAuthExpired")
	}
	if err := eng.Reconnect(context.Background()); err != nil || eng.Status().State != protocol.StateAuthExpired {
		t.Fatalf("expected Reconnect() during StateAuthExpired to be a no-op, got state=%q err=%v", eng.Status().State, err)
	}
	eng.setState(protocol.StatePairing, "Pairing")
	if err := eng.Resume(context.Background()); err != nil {
		t.Fatalf("Resume during pairing: %v", err)
	}
	if err := eng.Reconnect(context.Background()); err != nil {
		t.Fatalf("Reconnect during pairing: %v", err)
	}
	if eng.Status().State != protocol.StatePairing {
		t.Fatalf("expected Resume()/Reconnect() during StatePairing to be no-ops, got %q", eng.Status().State)
	}

	// isAuthExpiredError must recognize invalid credentials, entity-not-found, and HTTP 401/403/404, but not 503
	if !isAuthExpiredError(events.ErrInvalidCredentials) || !isAuthExpiredError(events.ErrRequestedEntityNotFound) {
		t.Fatalf("expected ErrInvalidCredentials and ErrRequestedEntityNotFound to be treated as auth expired")
	}
	if !isAuthExpiredError(events.HTTPError{Action: "polling", Resp: &http.Response{StatusCode: 401}}) ||
		!isAuthExpiredError(events.HTTPError{Action: "polling", Resp: &http.Response{StatusCode: 403}}) ||
		!isAuthExpiredError(events.HTTPError{Action: "polling", Resp: &http.Response{StatusCode: 404}}) {
		t.Fatalf("expected HTTP 401/403/404 to be treated as auth expired")
	}
	if isAuthExpiredError(events.HTTPError{Action: "polling", Resp: &http.Response{StatusCode: 503}}) {
		t.Fatalf("expected HTTP 503 NOT to be treated as auth expired")
	}

	// saveSession must not deadlock with libgm's AuthData.MarshalJSON internal CookiesLock
	auth := libgm.NewAuthData()
	auth.SetCookies(map[string]string{"SID": "abc"})
	if err := eng.saveSession(auth); err != nil {
		t.Fatalf("saveSession failed: %v", err)
	}

	// Regression: deleting a "sending" unconfirmed tmp row must be rejected instead of silently deleting locally
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_in_flight_1",
		TmpID:          "tmp_in_flight_1",
		ConversationID: "conv-1",
		IsFromMe:       true,
		Timestamp:      1700000020000,
		Text:           "In flight",
		Status:         "sending",
	})
	if err := eng.DeleteMessage(context.Background(), "conv-1", "tmp_in_flight_1"); err == nil || !strings.Contains(err.Error(), "still sending") {
		t.Fatalf("expected 'still sending' error when deleting in-flight sending msg, got %v", err)
	}
	if m, _ := st.GetMessage("tmp_in_flight_1"); m == nil {
		t.Fatalf("expected in-flight sending message not to be deleted locally")
	}

	// Regression: connection/phone events during StatePairing or StateAuthExpired must NOT overwrite state,
	// and Status().Paired must stay false (and saveSessionForClient must refuse to write) during StatePairing
	// even if libgm's half-handshaked Gaia pairing client already reports IsLoggedIn() == true.
	eng.removeSessionFiles()
	halfAuth := libgm.NewAuthData()
	halfAuth.SetCookies(map[string]string{"SID": "fake"})
	halfAuth.Browser = &gmproto.Device{SourceID: "browser-1"}
	halfClient := libgm.NewClient(halfAuth, nil, zerolog.New(io.Discard), exhttp.ClientSettings{})
	eng.mu.Lock()
	eng.client = halfClient
	eng.state = protocol.StatePairing
	eng.mu.Unlock()
	if eng.Status().Paired {
		t.Fatalf("expected Status().Paired == false during StatePairing even when half-handshaked client.IsLoggedIn() is true")
	}
	_ = eng.saveSessionForClient(halfClient)
	if eng.hasSavedSession() {
		t.Fatalf("expected saveSessionForClient to refuse writing session.json during StatePairing")
	}
	eng.mu.Lock()
	eng.client = nil
	eng.mu.Unlock()

	eng.setState(protocol.StatePairing, "Pairing")
	eng.handleEvent(&events.ListenTemporaryError{})
	eng.handleEvent(&events.ListenRecovered{})
	eng.handleEvent(&events.PhoneNotResponding{})
	eng.handleEvent(&events.BrowserActive{})
	if eng.Status().State != protocol.StatePairing {
		t.Fatalf("expected StatePairing to survive transient connection events, got %q", eng.Status().State)
	}

	// Regression: ListenRecovered only means Google's long-poll stream opened — it must NOT falsely report StateConnected.
	// Only an actual phone confirmation (e.g., BROWSER_ACTIVE or PhoneRespondingAgain) may set StateConnected, close readyCh, and clear activePairing.
	eng.mu.Lock()
	eng.state = protocol.StateConnecting
	eng.paused = false
	eng.client = nil
	eng.activePairing = &protocol.PairingStatus{Mode: "gaia", Stage: "paired"}
	eng.readyCh = make(chan struct{})
	readyCh := eng.readyCh
	eng.mu.Unlock()
	eng.handleEvent(&events.ListenRecovered{})
	if stResp := eng.Status(); stResp.State != protocol.StateConnecting || stResp.Connected {
		t.Fatalf("expected ListenRecovered to keep StateConnecting (Connected=false), got %+v", stResp)
	}
	eng.handleEvent(&gmproto.UserAlertEvent{AlertType: gmproto.AlertType_BROWSER_ACTIVE})
	select {
	case <-readyCh:
	default:
		t.Fatalf("expected BROWSER_ACTIVE phone confirmation to close readyCh immediately")
	}
	if stResp := eng.Status(); stResp.State != protocol.StateConnected || !stResp.Connected || stResp.ActivePairing != nil {
		t.Fatalf("expected StateConnected (Connected=true) and nil ActivePairing after BROWSER_ACTIVE, got %+v", stResp)
	}

	// Regression: stale sessionGen passed to connectWithAuthGuarded must not overwrite StateUnpaired
	eng.mu.Lock()
	staleGen := eng.sessionGen
	eng.sessionGen++
	eng.state = protocol.StateUnpaired
	eng.mu.Unlock()
	_ = eng.connectWithAuthGuarded(libgm.NewAuthData(), true, staleGen)
	if eng.Status().State != protocol.StateUnpaired {
		t.Fatalf("expected stale connectWithAuthGuarded not to overwrite StateUnpaired, got %q", eng.Status().State)
	}

	// Regression: superseded clientCtx on the still-active client must NOT mark client retired
	activeClient := libgm.NewClient(libgm.NewAuthData(), nil, zerolog.New(io.Discard), exhttp.ClientSettings{})
	eng.mu.Lock()
	eng.client = activeClient
	eng.paused = false
	eng.state = protocol.StateReconnecting
	supersededCtx, cancelSuperseded := context.WithCancel(context.Background())
	eng.mu.Unlock()
	cancelSuperseded()
	if eng.isClientRetired(activeClient) {
		t.Fatalf("expected active client with superseded ctx NOT to be retired")
	}
	if err := eng.reconnectClient(activeClient, supersededCtx); err != context.Canceled {
		t.Fatalf("expected reconnectClient with superseded ctx to return context.Canceled, got %v", err)
	}
	eng.mu.Lock()
	eng.client = nil
	// Regression: restoreOrFailPairingLocked must return to StateAuthExpired (no restore loop) when prePairingState was StateAuthExpired
	eng.prePairingState = protocol.StateAuthExpired
	eng.state = protocol.StatePairing
	_, shouldRestore := eng.restoreOrFailPairingLocked("Auth expired")
	if shouldRestore || eng.state != protocol.StateAuthExpired {
		eng.mu.Unlock()
		t.Fatalf("expected StateAuthExpired without restore, got state=%q shouldRestore=%v", eng.state, shouldRestore)
	}
	eng.mu.Unlock()

	// Regression: SendMessage with PreserveDraft=true keeps existing conversation draft intact
	eng.setState(protocol.StateReconnecting, "Offline")
	_ = st.SetDraft("conv-1", "unsent draft")
	if _, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "Quick reply from notification",
		PreserveDraft:  true,
	}); err != nil {
		t.Fatalf("SendMessage PreserveDraft: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Draft != "unsent draft" {
		t.Fatalf("expected draft preserved when PreserveDraft=true, got %+v", c)
	}

	// Regression: Draft sequence ordering prevents stale in-flight saveDraft from resurrecting a sent or cleared draft
	if err := eng.SetDraft("conv-1", "hello world", 10); err != nil {
		t.Fatalf("SetDraft seq 10: %v", err)
	}
	if _, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "hello world",
		DraftSeq:       11,
	}); err != nil {
		t.Fatalf("SendMessage DraftSeq 11: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Draft != "" {
		t.Fatalf("expected draft cleared after SendMessage DraftSeq 11, got %+v", c)
	}
	// Stale seq 10 arriving late after SendMessage seq 11 must be ignored
	if err := eng.SetDraft("conv-1", "hello world", 10); err != nil {
		t.Fatalf("stale SetDraft seq 10: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Draft != "" {
		t.Fatalf("stale SetDraft seq 10 resurrected sent draft: %+v", c)
	}
	// Newer follow-up draft seq 12 saved BEFORE an older SendMessage seq 11 lands must NOT be wiped
	if err := eng.SetDraft("conv-1", "follow up", 12); err != nil {
		t.Fatalf("SetDraft seq 12: %v", err)
	}
	if _, err := eng.SendMessage(context.Background(), protocol.SendMessageRequest{
		ConversationID: "conv-1",
		Text:           "earlier message",
		DraftSeq:       11,
	}); err != nil {
		t.Fatalf("SendMessage older DraftSeq 11: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Draft != "follow up" {
		t.Fatalf("older SendMessage DraftSeq 11 clobbered newer draft seq 12: %+v", c)
	}
	// Clearing with seq 13 wins over stale seq 12
	if err := eng.SetDraft("conv-1", "", 13); err != nil {
		t.Fatalf("SetDraft clear seq 13: %v", err)
	}
	if err := eng.SetDraft("conv-1", "follow up", 12); err != nil {
		t.Fatalf("stale SetDraft seq 12: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Draft != "" {
		t.Fatalf("stale SetDraft seq 12 resurrected cleared draft: %+v", c)
	}
	// Unpaired state ignores SetDraft writes
	eng.setState(protocol.StateUnpaired, "Unpaired")
	if err := eng.SetDraft("conv-1", "should not write", 99); err != nil {
		t.Fatalf("SetDraft while unpaired: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Draft != "" {
		t.Fatalf("SetDraft while unpaired mutated SQLite: %+v", c)
	}

	// Regression: MarkRead while paused/reconnecting queues pendingMarkRead with a non-tmp server message ID
	eng.setState(protocol.StatePaused, "Paused")
	tr := true
	_ = st.SetConversationFlags("conv-1", nil, nil, nil, &tr, nil)
	if err := eng.MarkRead(context.Background(), protocol.MarkReadRequest{
		ConversationID: "conv-1",
	}); err != nil {
		t.Fatalf("MarkRead while paused: %v", err)
	}
	if c, _ := st.GetConversation("conv-1"); c == nil || c.Unread {
		t.Fatalf("expected conv-1 marked read locally while paused, got %+v", c)
	}
	eng.mu.RLock()
	queuedMsgID := eng.pendingMarkRead["conv-1"]
	eng.mu.RUnlock()
	if queuedMsgID != "p2" {
		t.Fatalf("expected pendingMarkRead[conv-1] == 'p2' (newest non-optimistic server message), got %q", queuedMsgID)
	}
	// Mark as unread clears pendingMarkRead
	_ = eng.UpdateConversation(context.Background(), "conv-1", protocol.UpdateConversationRequest{Action: "mark_unread"})
	eng.mu.RLock()
	_, stillQueued := eng.pendingMarkRead["conv-1"]
	eng.mu.RUnlock()
	if stillQueued {
		t.Fatalf("expected mark_unread to clear pendingMarkRead")
	}
}

func TestSyncHelpersAndReactionChangeDetection(t *testing.T) {
	if !isIncomingDownloadingStatus(gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING) {
		t.Fatalf("expected INCOMING_AUTO_DOWNLOADING to be recognized as downloading")
	}
	if isIncomingDownloadingStatus(gmproto.MessageStatusType_INCOMING_COMPLETE) {
		t.Fatalf("expected INCOMING_COMPLETE not to be treated as downloading")
	}
	emptyMMS := protocol.Message{
		ID:             "m-empty",
		ConversationID: "c-1",
		IsFromMe:       false,
		Text:           "   ",
		Status:         "incoming",
	}
	if !isEmptyIncomingMessage(emptyMMS) {
		t.Fatalf("expected whitespace-only incoming message without media to be empty placeholder")
	}
	filledMMS := emptyMMS
	filledMMS.Text = "That was my understanding too."
	if isEmptyIncomingMessage(filledMMS) {
		t.Fatalf("expected message with text not to be empty placeholder")
	}
	if !messageMateriallyChanged(emptyMMS, filledMMS) {
		t.Fatalf("expected empty -> text update to be detected as material change")
	}
	if messageMateriallyChanged(filledMMS, filledMMS) {
		t.Fatalf("expected identical messages not to report material change")
	}
	withReaction := filledMMS
	withReaction.Reactions = []protocol.Reaction{{Emoji: "❓", ParticipantIDs: []string{"p-mike"}}}
	if !messageMateriallyChanged(filledMMS, withReaction) {
		t.Fatalf("expected new reaction to be detected as material change")
	}
	switchedReactor := filledMMS
	switchedReactor.Reactions = []protocol.Reaction{{Emoji: "❓", ParticipantIDs: []string{"p-wifey"}}}
	if !messageMateriallyChanged(withReaction, switchedReactor) {
		t.Fatalf("expected changed reaction participants to be detected as material change")
	}
	rehomedMsg := filledMMS
	rehomedMsg.ConversationID = "c-group-92"
	if !messageMateriallyChanged(filledMMS, rehomedMsg) {
		t.Fatalf("expected conversation_id change (group MMS re-homing) to be detected as material change")
	}
}

func TestGroupMMSRehomingAndSkippingEmptyDownloadingStub(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.Nop())
	defer eng.Close()

	nowMs := protocol.NowMs()
	_ = st.UpsertConversation(protocol.Conversation{ID: "dm-3", Name: "Mike Meyers", LastMessageID: "old-dm", LastMessageTimestamp: nowMs - 60_000, PreviewText: "Earlier DM"})
	_ = st.UpsertConversation(protocol.Conversation{ID: "grp-92", Name: "Meyers Family", IsGroupChat: true, LastMessageTimestamp: nowMs - 30_000})

	// 1. A brand-new empty INCOMING_AUTO_DOWNLOADING MMS stub in dm-3 must NOT be persisted into dm-3
	eng.handleEvent(&libgm.WrappedMessage{
		Message: &gmproto.Message{
			MessageID:      "113016",
			ConversationID: "dm-3",
			Timestamp:      nowMs * 1000,
			MessageStatus:  &gmproto.MessageStatus{Status: gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING},
		},
	})
	if m, _ := st.GetMessage("113016"); m != nil {
		t.Fatalf("expected brand-new empty INCOMING_AUTO_DOWNLOADING stub not to be persisted into dm-3, got %+v", m)
	}

	// 2. If an older stub/message was previously stored under dm-3, a downloaded update for grp-92
	// must move it to grp-92 and emit message_deleted for dm-3
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "113010",
		ConversationID: "dm-3",
		SenderName:     "Mike Meyers",
		Timestamp:      nowMs - 5_000,
		Text:           "",
		Status:         "incoming",
	})
	sub := eng.Subscribe()
	defer eng.Unsubscribe(sub)

	eng.handleEvent(&libgm.WrappedMessage{
		Message: &gmproto.Message{
			MessageID:      "113010",
			ConversationID: "grp-92",
			Timestamp:      nowMs * 1000,
			MessageStatus:  &gmproto.MessageStatus{Status: gmproto.MessageStatusType_INCOMING_COMPLETE},
			MessageInfo: []*gmproto.MessageInfo{{
				Data: &gmproto.MessageInfo_MessageContent{
					MessageContent: &gmproto.MessageContent{Content: "That was my understanding too."},
				},
			}},
		},
	})

	moved, _ := st.GetMessage("113010")
	if moved == nil || moved.ConversationID != "grp-92" || moved.Text != "That was my understanding too." {
		t.Fatalf("expected 113010 re-homed to grp-92, got %+v", moved)
	}
	sawDeletedFromDM := false
	sawMsgInGroup := false
	for len(sub) > 0 {
		ev := <-sub
		if ev.Type == "message_deleted" && ev.ConversationID == "dm-3" && ev.MessageID == "113010" {
			sawDeletedFromDM = true
		}
		if ev.Type == "message" && ev.ConversationID == "grp-92" && ev.Message != nil && ev.Message.ID == "113010" {
			sawMsgInGroup = true
		}
	}
	if !sawDeletedFromDM || !sawMsgInGroup {
		t.Fatalf("expected both message_deleted(dm-3) and message(grp-92) SSE events, got deleted=%v msg=%v", sawDeletedFromDM, sawMsgInGroup)
	}

	if !isTimeoutOrUnresponsiveError(context.DeadlineExceeded) {
		t.Fatalf("expected context.DeadlineExceeded to trigger stale session recovery")
	}
	if !isTimeoutOrUnresponsiveError(libgm.ErrNoServerResponse) || !isTimeoutOrUnresponsiveError(libgm.ErrPhoneNotResponding) {
		t.Fatalf("expected libgm timeout/unresponsive errors to trigger stale session recovery")
	}
	if isTimeoutOrUnresponsiveError(context.Canceled) {
		t.Fatalf("expected context.Canceled not to trigger stale session recovery")
	}
}

func TestHonestConnectionStateTransitions(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// 1. ListenRecovered while StatePhoneOffline must NEVER falsely flip back to StateConnected
	eng.mu.Lock()
	eng.state = protocol.StatePhoneOffline
	eng.statusMessage = "Couldn't connect to your phone"
	eng.mu.Unlock()
	eng.handleEvent(&events.ListenRecovered{})
	if s := eng.Status(); s.State != protocol.StatePhoneOffline || s.Connected {
		t.Fatalf("expected ListenRecovered during StatePhoneOffline to stay offline (Connected=false), got %+v", s)
	}

	// 2. ListenRecovered while StateReconnecting stays StateReconnecting until phone actually answers
	eng.mu.Lock()
	eng.state = protocol.StateReconnecting
	eng.mu.Unlock()
	eng.handleEvent(&events.ListenRecovered{})
	if s := eng.Status(); s.State != protocol.StateReconnecting || s.Connected {
		t.Fatalf("expected ListenRecovered during StateReconnecting to stay reconnecting (Connected=false), got %+v", s)
	}

	// 3. PingFailed from postConnect (ErrorCount==0) transitions honestly to StatePhoneOffline
	eng.handleEvent(&events.PingFailed{Error: errors.New("failed to set active session: timeout"), ErrorCount: 0})
	if s := eng.Status(); s.State != protocol.StatePhoneOffline || s.Connected {
		t.Fatalf("expected PingFailed(ErrorCount=0) -> StatePhoneOffline, got %+v", s)
	}

	// 4. PhoneRespondingAgain promotes StatePhoneOffline -> StateConnected
	eng.handleEvent(&events.PhoneRespondingAgain{})
	if s := eng.Status(); s.State != protocol.StateConnected || !s.Connected {
		t.Fatalf("expected PhoneRespondingAgain -> StateConnected, got %+v", s)
	}

	// 5. PhoneNotResponding drops StateConnected -> StatePhoneOffline and closes readyCh
	eng.mu.Lock()
	eng.readyCh = make(chan struct{})
	readyCh := eng.readyCh
	eng.mu.Unlock()
	eng.handleEvent(&events.PhoneNotResponding{})
	if s := eng.Status(); s.State != protocol.StatePhoneOffline || s.Connected {
		t.Fatalf("expected PhoneNotResponding -> StatePhoneOffline (Connected=false), got %+v", s)
	}
	select {
	case <-readyCh:
	default:
		t.Fatalf("expected PhoneNotResponding to close readyCh so Resume() doesn't stall")
	}

	// 6. Phone-originated Settings payload confirms phone connectivity and promotes back to StateConnected
	eng.handleEvent(&gmproto.Settings{})
	if s := eng.Status(); s.State != protocol.StateConnected || !s.Connected {
		t.Fatalf("expected Settings from phone -> StateConnected, got %+v", s)
	}

	// 7. PingFailed with auth error transitions directly to StateAuthExpired
	eng.handleEvent(&events.PingFailed{Error: events.ErrInvalidCredentials, ErrorCount: 1})
	if s := eng.Status(); s.State != protocol.StateAuthExpired || s.Connected || s.Paired {
		t.Fatalf("expected auth-expired PingFailed -> StateAuthExpired, got %+v", s)
	}

	// 8. Connect watchdog marks stuck StateConnecting sessions honestly as StatePhoneOffline
	fakeClient := libgm.NewClient(libgm.NewAuthData(), nil, zerolog.New(io.Discard), exhttp.ClientSettings{})
	eng.mu.Lock()
	eng.client = fakeClient
	eng.state = protocol.StateConnecting
	eng.sessionGen++
	eng.reconnectGen++
	sGen := eng.sessionGen
	rGen := eng.reconnectGen
	eng.mu.Unlock()
	eng.startConnectWatchdog(fakeClient, sGen, rGen, 25*time.Millisecond)
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		if eng.Status().State == protocol.StatePhoneOffline {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if s := eng.Status(); s.State != protocol.StatePhoneOffline || s.Connected {
		t.Fatalf("expected connect watchdog to mark stuck StateConnecting as StatePhoneOffline, got %+v", s)
	}
}

func TestMarkReadWatermarkSuppressesStaleUnreadEchoes(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	eng.mu.Lock()
	eng.state = protocol.StateConnected
	eng.mu.Unlock()

	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-unread",
		Name:                 "Alex",
		LastMessageID:        "msg-100",
		LastMessageTimestamp: 1700000010000,
		Unread:               true,
		UnreadCount:          1,
	})

	// Mark read (client is nil so it queues pendingMarkRead + records recentMarkRead)
	if err := eng.MarkRead(context.Background(), protocol.MarkReadRequest{
		ConversationID: "conv-unread",
	}); err != nil {
		t.Fatalf("MarkRead: %v", err)
	}
	// Simulate pendingMarkRead having been flushed to phone while Android is still processing async MESSAGE_READ
	eng.mu.Lock()
	delete(eng.pendingMarkRead, "conv-unread")
	eng.mu.Unlock()

	// 1. Stale echo from Android for the SAME message must NOT un-mark it as read
	staleEcho := eng.mergeExistingConversation(protocol.Conversation{
		ID:                   "conv-unread",
		Name:                 "Alex",
		LastMessageID:        "msg-100",
		LastMessageTimestamp: 1700000010000,
		Unread:               true,
		UnreadCount:          1,
	})
	if staleEcho.Unread || staleEcho.UnreadCount != 0 {
		t.Fatalf("expected stale unread echo for same message to stay read, got %+v", staleEcho)
	}

	// 2. A genuinely NEWER message arriving afterwards MUST be allowed to mark unread
	newerMsg := eng.mergeExistingConversation(protocol.Conversation{
		ID:                   "conv-unread",
		Name:                 "Alex",
		LastMessageID:        "msg-101",
		LastMessageTimestamp: 1700000020000,
		Unread:               true,
		UnreadCount:          1,
	})
	if !newerMsg.Unread || newerMsg.UnreadCount != 1 {
		t.Fatalf("expected genuinely newer message to mark conversation unread, got %+v", newerMsg)
	}

	// 3. Marking an uncached thread (empty LastMessageID) read still suppresses stale echoes for its timestamp
	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-uncached",
		Name:                 "Sam",
		LastMessageID:        "",
		LastMessageTimestamp: 1700000030000,
		Unread:               true,
		UnreadCount:          1,
	})
	if err := eng.MarkRead(context.Background(), protocol.MarkReadRequest{ConversationID: "conv-uncached"}); err != nil {
		t.Fatalf("MarkRead uncached: %v", err)
	}
	eng.mu.Lock()
	delete(eng.pendingMarkRead, "conv-uncached")
	eng.mu.Unlock()
	echoUncached := eng.mergeExistingConversation(protocol.Conversation{
		ID:                   "conv-uncached",
		Name:                 "Sam",
		LastMessageID:        "msg-200",
		LastMessageTimestamp: 1700000030000,
		Unread:               true,
		UnreadCount:          1,
	})
	if echoUncached.Unread || echoUncached.UnreadCount != 0 {
		t.Fatalf("expected uncached MarkRead to suppress stale echo at same timestamp, got %+v", echoUncached)
	}

	// 4. Manual mark_unread clears recentMarkRead so the conversation stays unread
	eng.mu.Lock()
	eng.recentMarkRead["conv-unread"] = markReadWatermark{
		messageID: "msg-101",
		timestamp: 1700000020000,
		markedAt:  time.Now(),
	}
	eng.mu.Unlock()
	_ = eng.UpdateConversation(context.Background(), "conv-unread", protocol.UpdateConversationRequest{Action: "mark_unread"})
	eng.mu.RLock()
	_, stillHasWM := eng.recentMarkRead["conv-unread"]
	eng.mu.RUnlock()
	if stillHasWM {
		t.Fatalf("expected manual mark_unread to clear recentMarkRead watermark")
	}
}

func TestConvertVideoInlinePreviewSavesJpegNotMov(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(dir)
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// Minimal valid JPEG header so http.DetectContentType returns image/jpeg
	fakeJPEG := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9}
	raw := &gmproto.Message{
		MessageID:      "msg-vid-1",
		ConversationID: "conv-1",
		Timestamp:      1700000050000000,
		MessageInfo: []*gmproto.MessageInfo{
			{
				Data: &gmproto.MessageInfo_MediaContent{
					MediaContent: &gmproto.MediaContent{
						MediaID:   "remote-video-id/abc",
						MediaName: "IMG_1234.MOV",
						MimeType:  "video/quicktime",
						Size:      40806847,
						MediaData: fakeJPEG,
					},
				},
			},
		},
	}

	converted := eng.convertMessage(raw, nil)
	if len(converted.Attachments) != 1 {
		t.Fatalf("expected 1 attachment, got %d", len(converted.Attachments))
	}
	att := converted.Attachments[0]
	if att.MediaID != "remote-video-id/abc" {
		t.Fatalf("expected remote MediaID preserved, got %q", att.MediaID)
	}
	if att.MimeType != "video/quicktime" {
		t.Fatalf("expected video/quicktime mimeType, got %q", att.MimeType)
	}
	if !strings.HasSuffix(att.LocalPath, ".jpg") {
		t.Fatalf("expected inline JPEG preview saved as .jpg (not .mov), got %q", att.LocalPath)
	}
	if !strings.Contains(filepath.Base(att.LocalPath), "inline_") {
		t.Fatalf("expected inline_ prefix on inline video preview path, got %q", att.LocalPath)
	}

	// Empty GSMA RCS bot metadata stubs must be skipped so they don't render as broken file bubbles
	botMsg := &gmproto.Message{
		MessageID:      "msg-bot-1",
		ConversationID: "conv-1",
		Timestamp:      1700000060000000,
		MessageInfo: []*gmproto.MessageInfo{
			{
				Data: &gmproto.MessageInfo_MediaContent{
					MediaContent: &gmproto.MediaContent{
						MimeType: "application/vnd.gsma.botmessage.v1.0+json",
					},
				},
			},
			{
				Data: &gmproto.MessageInfo_MediaContent{
					MediaContent: &gmproto.MediaContent{
						MimeType: "application/vnd.gsma.botsuggestion.response.v1.0+json",
					},
				},
			},
		},
	}
	convertedBot := eng.convertMessage(botMsg, nil)
	if len(convertedBot.Attachments) != 0 {
		t.Fatalf("expected empty GSMA bot metadata stubs to be skipped, got %+v", convertedBot.Attachments)
	}
}

func TestConvertConversationMarksDuplicateSelfParticipants(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.Nop())
	defer eng.Close()

	rawConv := &gmproto.Conversation{
		ConversationID:    "1749",
		Name:              "Gotham City",
		IsGroupChat:       true,
		DefaultOutgoingID: "2974",
		Participants: []*gmproto.Participant{
			{ID: &gmproto.SmallInfo{ParticipantID: "2974", Number: "+13852337597"}, FullName: "Matt Meyers", IsMe: true},
			{ID: &gmproto.SmallInfo{ParticipantID: "21", Number: "+14253673670"}, FullName: "Sam Staples", ContactID: "2482i62341fba", IsMe: false},
			{ID: &gmproto.SmallInfo{ParticipantID: "277", Number: "+18017072792"}, FullName: "Wifey", ContactID: "2482i6546eaf6", IsMe: false},
			{ID: &gmproto.SmallInfo{ParticipantID: "2971", Number: "+13852337597"}, FullName: "Matt Meyers", ContactID: "profile", IsMe: false},
			{ID: &gmproto.SmallInfo{ParticipantID: "2973"}, FullName: "Matt Meyers", ContactID: "profile", IsMe: false},
		},
	}

	conv := convertConversation(rawConv)
	if len(conv.Participants) != 5 {
		t.Fatalf("expected all 5 raw participants preserved for ID attribution, got %d", len(conv.Participants))
	}

	byID := make(map[string]protocol.Participant, len(conv.Participants))
	for _, p := range conv.Participants {
		byID[p.ID] = p
	}
	if !byID["2974"].IsMe || !byID["2971"].IsMe || !byID["2973"].IsMe {
		t.Fatalf("expected primary and duplicate self-profile participants to have IsMe=true, got 2974=%v 2971=%v 2973=%v",
			byID["2974"].IsMe, byID["2971"].IsMe, byID["2973"].IsMe)
	}
	if byID["21"].IsMe || byID["277"].IsMe {
		t.Fatalf("expected non-self participants to keep IsMe=false, got 21=%v 277=%v", byID["21"].IsMe, byID["277"].IsMe)
	}

	// Historical messages sent with duplicate self participant ID ("2971") must resolve as IsFromMe=true
	rawMsg := &gmproto.Message{
		MessageID:      "m-2971",
		ConversationID: "1749",
		ParticipantID:  "2971",
		Timestamp:      1700000070000000,
	}
	convertedMsg := eng.convertMessage(rawMsg, &conv)
	if !convertedMsg.IsFromMe {
		t.Fatalf("expected message from duplicate self participant 2971 to have IsFromMe=true")
	}
}

func TestSMSFallbackUpdatesConversationPreviewTimestampAndIsRCS(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.Nop())
	defer eng.Close()

	dec5Ms := int64(1796498214070)
	dec22Ms := int64(1798005816533)
	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "470",
		Name:                 "Megan Gardner",
		PreviewText:          "Okay sounds good, just let me know when you want to stop by",
		LastMessageID:        "112859",
		LastMessageTimestamp: dec5Ms,
		IsRCS:                true,
	})

	sub := eng.Subscribe()
	defer eng.Unsubscribe(sub)

	// Incoming/outgoing SMS (Type=1) arrives on a thread previously marked IsRCS=true
	eng.handleEvent(&libgm.WrappedMessage{
		Message: &gmproto.Message{
			MessageID:      "114040",
			ConversationID: "470",
			Timestamp:      dec22Ms * 1000,
			Type:           1, // explicit SMS
			MessageStatus:  &gmproto.MessageStatus{Status: gmproto.MessageStatusType_OUTGOING_COMPLETE},
			MessageInfo: []*gmproto.MessageInfo{{
				Data: &gmproto.MessageInfo_MessageContent{
					MessageContent: &gmproto.MessageContent{Content: "That's perfect, thank you!"},
				},
			}},
		},
	})

	storedMsg, err := st.GetMessage("114040")
	if err != nil || storedMsg == nil {
		t.Fatalf("expected SMS message 114040 stored, err=%v", err)
	}
	if storedMsg.IsRCS {
		t.Fatalf("expected explicit Type=1 SMS message to have IsRCS=false even when prior conv.IsRCS was true")
	}

	storedConv, err := st.GetConversation("470")
	if err != nil || storedConv == nil {
		t.Fatalf("expected conversation 470 stored, err=%v", err)
	}
	if storedConv.LastMessageID != "114040" || storedConv.LastMessageTimestamp != dec22Ms {
		t.Fatalf("expected conversation timestamp/ID updated to SMS 114040 (%d), got id=%q ts=%d",
			dec22Ms, storedConv.LastMessageID, storedConv.LastMessageTimestamp)
	}
	if storedConv.PreviewText != "That's perfect, thank you!" {
		t.Fatalf("expected conversation preview updated to SMS text, got %q", storedConv.PreviewText)
	}
	if storedConv.IsRCS {
		t.Fatalf("expected conversation IsRCS flipped to false after SMS fallback")
	}

	sawConvBroadcast := false
	for len(sub) > 0 {
		ev := <-sub
		if ev.Type == "conversation" && ev.Conversation != nil && ev.Conversation.ID == "470" {
			if ev.Conversation.LastMessageTimestamp == dec22Ms && !ev.Conversation.IsRCS && ev.Conversation.PreviewText == "That's perfect, thank you!" {
				sawConvBroadcast = true
			}
		}
	}
	if !sawConvBroadcast {
		t.Fatalf("expected SSE conversation broadcast with updated SMS preview, timestamp, and IsRCS=false")
	}
}

func TestTypingDataResolvesGroupParticipantAndIgnoresSelf(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()
	eng := New(st, zerolog.Nop())
	defer eng.Close()

	_ = st.UpsertConversation(protocol.Conversation{
		ID:          "1749",
		Name:        "Gotham City",
		IsGroupChat: true,
		IsRCS:       true,
		Participants: []protocol.Participant{
			{ID: "2974", FullName: "Matt Meyers", PhoneNumber: "+13852337597", IsMe: true},
			{ID: "21", FirstName: "Sam", FullName: "Sam Staples", PhoneNumber: "+14253673670", IsMe: false},
			{ID: "277", FirstName: "Wifey", FullName: "Wifey", PhoneNumber: "+18017072792", IsMe: false},
		},
	})

	sub := eng.Subscribe()
	defer eng.Unsubscribe(sub)

	// 1. Group member typing with unformatted number resolves ParticipantID and canonical phone
	eng.handleEvent(&gmproto.TypingData{
		ConversationID: "1749",
		User:           &gmproto.User{Number: "425-367-3670"},
		Type:           gmproto.TypingTypes_STARTED_TYPING,
	})
	select {
	case ev := <-sub:
		if ev.Type != "typing" || ev.Typing == nil {
			t.Fatalf("expected typing event, got %+v", ev)
		}
		if ev.Typing.ParticipantID != "21" || ev.Typing.Participant != "+14253673670" || !ev.Typing.IsTyping {
			t.Fatalf("expected ParticipantID=21, Participant=+14253673670, IsTyping=true, got %+v", ev.Typing)
		}
	default:
		t.Fatalf("expected typing SSE event for group participant")
	}

	// 2. Self-typing echo must be ignored
	eng.handleEvent(&gmproto.TypingData{
		ConversationID: "1749",
		User:           &gmproto.User{Number: "+13852337597"},
		Type:           gmproto.TypingTypes_STARTED_TYPING,
	})
	select {
	case ev := <-sub:
		t.Fatalf("expected self-typing echo to be ignored, got %+v", ev)
	default:
	}
}
