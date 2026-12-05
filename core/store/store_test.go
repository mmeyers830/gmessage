package store

import (
	"testing"

	"gmessage-core/protocol"
)

func TestStoreCRUDAndFTS5Search(t *testing.T) {
	dir := t.TempDir()
	st, err := Open(dir)
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	defer st.Close()

	conv := protocol.Conversation{
		ID:                   "conv-1",
		Name:                 "Alex Rivera",
		PreviewText:          "See you at Tahoe!",
		LastMessageID:        "msg-1",
		LastMessageTimestamp: 1700000001000,
		Unread:               true,
		UnreadCount:          1,
		IsRCS:                true,
		Participants: []protocol.Participant{
			{ID: "p-1", FullName: "Alex Rivera", PhoneNumber: "+14155550142"},
		},
	}
	if err := st.UpsertConversation(conv); err != nil {
		t.Fatalf("UpsertConversation: %v", err)
	}

	convs, err := st.ListConversations("inbox", 50)
	if err != nil || len(convs) != 1 {
		t.Fatalf("expected 1 inbox conv, got %d (err=%v)", len(convs), err)
	}
	if unread, _ := st.CountUnread(); unread != 1 {
		t.Fatalf("expected 1 unread, got %d", unread)
	}

	// Upsert optimistic message then replace with server message matching TmpID
	opt := protocol.Message{
		ID: "tmp_123", TmpID: "tmp_123", ConversationID: "conv-1",
		SenderName: "You", IsFromMe: true, Timestamp: 1700000001000,
		Text: "Bringing snowboards to Tahoe", Status: "sending",
	}
	isNew, err := st.UpsertMessage(opt)
	if err != nil || !isNew {
		t.Fatalf("expected new optimistic message, isNew=%v err=%v", isNew, err)
	}

	real := opt
	real.ID = "srv_999"
	real.Status = "delivered"
	if _, err := st.UpsertMessage(real); err != nil {
		t.Fatalf("upsert server message: %v", err)
	}

	msgs, err := st.ListMessages("conv-1", 50, 0)
	if err != nil || len(msgs) != 1 || msgs[0].ID != "srv_999" {
		t.Fatalf("expected optimistic message to be replaced by srv_999, got %+v (err=%v)", msgs, err)
	}

	// FTS5 search
	res, err := st.Search("snowboard", 20)
	if err != nil {
		t.Fatalf("Search failed: %v", err)
	}
	if len(res.Messages) != 1 || res.Messages[0].ID != "srv_999" {
		t.Fatalf("expected FTS5 prefix match for 'snowboard', got %+v", res.Messages)
	}

	// Outbox queue
	if err := st.EnqueueOutbox(protocol.OutboxItem{
		TmpID: "tmp_q1", ConversationID: "conv-1", Text: "Queued msg", CreatedAt: 1700000002000,
	}); err != nil {
		t.Fatalf("EnqueueOutbox: %v", err)
	}
	if n, _ := st.CountOutbox(); n != 1 {
		t.Fatalf("expected 1 outbox item, got %d", n)
	}
	_ = st.RemoveOutbox("tmp_q1")
	if n, _ := st.CountOutbox(); n != 0 {
		t.Fatalf("expected 0 outbox items after remove, got %d", n)
	}
}
