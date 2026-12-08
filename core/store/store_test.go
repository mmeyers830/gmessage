package store

import (
	"fmt"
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

func TestPaginationTieBreakAndSafeSearch(t *testing.T) {
	st, err := Open(t.TempDir())
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	defer st.Close()

	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-a",
		Name:                 "Morgan Blake",
		PreviewText:          "100% ready for Matt's dinner",
		LastMessageID:        "m3",
		LastMessageTimestamp: 1700000005000,
		Participants: []protocol.Participant{
			{ID: "p-1", FullName: "Morgan Blake", PhoneNumber: "+18015550101", IsMe: false},
		},
	})

	// Insert three messages with the EXACT same millisecond timestamp
	for _, id := range []string{"m1", "m2", "m3"} {
		_, err := st.UpsertMessage(protocol.Message{
			ID:             id,
			ConversationID: "conv-a",
			SenderName:     "Morgan Blake",
			Timestamp:      1700000005000,
			Text:           "Matt's dinner " + id + " 100% confirmed OR NOT",
			Status:         "incoming",
		})
		if err != nil {
			t.Fatalf("UpsertMessage %s: %v", id, err)
		}
	}

	// Page 1 (limit 2) should return m2, m3; Page 2 with beforeID="m2" must return m1 without dropping same-ms messages
	page1, err := st.ListMessages("conv-a", 2, 0)
	if err != nil || len(page1) != 2 || page1[0].ID != "m2" || page1[1].ID != "m3" {
		t.Fatalf("unexpected page1: %+v err=%v", page1, err)
	}
	page2, err := st.ListMessages("conv-a", 2, page1[0].Timestamp, page1[0].ID)
	if err != nil || len(page2) != 1 || page2[0].ID != "m1" {
		t.Fatalf("expected same-ms tie-break to return m1, got %+v err=%v", page2, err)
	}

	// Search must NOT leak raw participants_json keys like "phoneNumber" or "true"
	if res, err := st.Search("phoneNumber", 20); err != nil || len(res.Conversations) != 0 {
		t.Fatalf("expected 0 conversations matching JSON key 'phoneNumber', got %d err=%v", len(res.Conversations), err)
	}
	// Search must escape SQL LIKE wildcard '%' so "%" only matches literal '%'
	if res, err := st.Search("100%", 20); err != nil || len(res.Conversations) != 1 {
		t.Fatalf("expected literal '100%%' to match conv-a, got %d err=%v", len(res.Conversations), err)
	}
	// Search with apostrophes and FTS5 reserved keywords (OR, NOT) must not error
	if res, err := st.Search("Matt's", 20); err != nil || len(res.Messages) != 3 {
		t.Fatalf("expected apostrophe query to match 3 messages, got %d err=%v", len(res.Messages), err)
	}
	if res, err := st.Search("OR NOT", 20); err != nil || len(res.Messages) == 0 {
		t.Fatalf("expected reserved keyword query 'OR NOT' to succeed, got %d err=%v", len(res.Messages), err)
	}

	// Partial update with empty Text must preserve existing searchable text in messages_fts
	_, err = st.UpsertMessage(protocol.Message{
		ID:             "m1",
		ConversationID: "conv-a",
		Text:           "",
		Status:         "delivered",
	})
	if err != nil {
		t.Fatalf("partial UpsertMessage: %v", err)
	}
	if res, err := st.Search("dinner", 20); err != nil || len(res.Messages) != 3 {
		t.Fatalf("expected FTS5 to preserve m1 text after partial empty-text update, got %d err=%v", len(res.Messages), err)
	}

	// UpdateOutboxAttempt must never resurrect a deleted outbox item
	_ = st.EnqueueOutbox(protocol.OutboxItem{TmpID: "tmp_del", ConversationID: "conv-a", Text: "bye", CreatedAt: 1})
	if !st.HasOutbox("tmp_del") {
		t.Fatalf("expected HasOutbox true before delete")
	}
	_ = st.RemoveOutbox("tmp_del")
	if st.HasOutbox("tmp_del") {
		t.Fatalf("expected HasOutbox false after delete")
	}
	_ = st.UpdateOutboxAttempt("tmp_del", 2, "net err")
	if st.HasOutbox("tmp_del") {
		t.Fatalf("expected UpdateOutboxAttempt not to resurrect deleted outbox item")
	}

	// Regression: Search with more matching conversations than limit must NOT deadlock MaxOpenConns(1)
	for i := 0; i < 5; i++ {
		id := "conv-alex-" + string(rune('a'+i))
		_ = st.UpsertConversation(protocol.Conversation{
			ID:                   id,
			Name:                 "Alex " + string(rune('A'+i)),
			PreviewText:          "Hello Alex",
			LastMessageTimestamp: 1700000010000 + int64(i),
		})
	}
	res, err := st.Search("alex", 2)
	if err != nil {
		t.Fatalf("Search exceeding limit failed: %v", err)
	}
	if len(res.Conversations) != 2 {
		t.Fatalf("expected 2 conversations when capped by limit=2, got %d", len(res.Conversations))
	}

	// Regression: DeleteMessagesNotInWindow must preserve local failed tmp_* messages while pruning deleted server messages
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_failed_1",
		TmpID:          "tmp_failed_1",
		ConversationID: "conv-a",
		IsFromMe:       true,
		Timestamp:      1700000009000,
		Text:           "Retry me",
		Status:         "failed",
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "srv_deleted_1",
		ConversationID: "conv-a",
		Timestamp:      1700000009500,
		Text:           "Deleted on phone",
		Status:         "incoming",
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "srv_newer_live_1",
		ConversationID: "conv-a",
		Timestamp:      1700000010500,
		Text:           "Brand new live arrival",
		Status:         "incoming",
	})
	pruned, err := st.DeleteMessagesNotInWindow("conv-a", 1700000008000, 1700000010000, map[string]bool{})
	if err != nil {
		t.Fatalf("DeleteMessagesNotInWindow: %v", err)
	}
	if len(pruned) != 1 || pruned[0] != "srv_deleted_1" {
		t.Fatalf("expected only srv_deleted_1 pruned, got %+v", pruned)
	}
	if m, _ := st.GetMessage("srv_newer_live_1"); m == nil {
		t.Fatalf("expected newer live message above maxFetchedTS to be preserved")
	}
	if st.IsConversationHistorySynced("conv-a") {
		t.Fatalf("expected IsConversationHistorySynced false before marking")
	}
	_ = st.MarkConversationHistorySynced("conv-a")
	if !st.IsConversationHistorySynced("conv-a") {
		t.Fatalf("expected IsConversationHistorySynced true after marking")
	}
	// DeleteConversation must clear history_synced:<convID> from kv
	_ = st.UpsertConversation(protocol.Conversation{ID: "conv-del-kv", Name: "Temp"})
	_ = st.MarkConversationHistorySynced("conv-del-kv")
	if err := st.DeleteConversation("conv-del-kv"); err != nil {
		t.Fatalf("DeleteConversation: %v", err)
	}
	if st.IsConversationHistorySynced("conv-del-kv") {
		t.Fatalf("expected DeleteConversation to remove history_synced kv flag")
	}
	if m, _ := st.GetMessage("tmp_failed_1"); m == nil {
		t.Fatalf("expected local failed tmp_failed_1 to be preserved across sync pruning")
	}

	// Regression: MarkInterruptedSendingAsFailed converts stale "sending" tmp rows (not in outbox) to "failed"
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_interrupted_1",
		TmpID:          "tmp_interrupted_1",
		ConversationID: "conv-a",
		IsFromMe:       true,
		Timestamp:      1700000011000,
		Text:           "Interrupted send",
		Status:         "sending",
	})
	if err := st.MarkInterruptedSendingAsFailed(); err != nil {
		t.Fatalf("MarkInterruptedSendingAsFailed: %v", err)
	}
	if m, _ := st.GetMessage("tmp_interrupted_1"); m == nil || m.Status != "failed" {
		t.Fatalf("expected interrupted sending tmp row to be marked failed on startup, got %+v", m)
	}

	// Regression: GetConfirmedMessageByTmpID finds server echo, clears outbox, blocks stale tmp re-insert,
	// and MarkStaleSendingInConversationAsFailed respects the in-flight skip set
	_ = st.EnqueueOutbox(protocol.OutboxItem{TmpID: "tmp_echo_1", ConversationID: "conv-a", Text: "Echoed", CreatedAt: 1})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "srv_echo_1",
		TmpID:          "tmp_echo_1",
		ConversationID: "conv-a",
		IsFromMe:       true,
		Timestamp:      1700000012000,
		Text:           "Echoed",
		Status:         "sent",
	})
	if st.HasOutbox("tmp_echo_1") {
		t.Fatalf("expected confirmed echo upsert to delete tmp_echo_1 from outbox")
	}
	if c, err := st.GetConfirmedMessageByTmpID("tmp_echo_1"); err != nil || c == nil || c.ID != "srv_echo_1" {
		t.Fatalf("expected GetConfirmedMessageByTmpID to return srv_echo_1, got %+v err=%v", c, err)
	}
	// Attempting to re-upsert stale optimistic row must be ignored
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_echo_1",
		TmpID:          "tmp_echo_1",
		ConversationID: "conv-a",
		IsFromMe:       true,
		Timestamp:      1700000012000,
		Text:           "Echoed",
		Status:         "queued",
	})
	if m, _ := st.GetMessage("tmp_echo_1"); m != nil {
		t.Fatalf("expected stale tmp_echo_1 not to be re-inserted after confirmation, got %+v", m)
	}

	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_stale_1",
		TmpID:          "tmp_stale_1",
		ConversationID: "conv-a",
		IsFromMe:       true,
		Timestamp:      1700000000000,
		Text:           "Stale sending",
		Status:         "sending",
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_inflight_1",
		TmpID:          "tmp_inflight_1",
		ConversationID: "conv-a",
		IsFromMe:       true,
		Timestamp:      1700000000000,
		Text:           "Uploading video",
		Status:         "sending",
	})
	swept, err := st.MarkStaleSendingInConversationAsFailed("conv-a", 1700000005000, map[string]struct{}{"tmp_inflight_1": {}})
	if err != nil || len(swept) != 1 || swept[0].ID != "tmp_stale_1" || swept[0].Status != "failed" {
		t.Fatalf("expected MarkStaleSendingInConversationAsFailed to mark only tmp_stale_1 failed, got %+v err=%v", swept, err)
	}
	if m, _ := st.GetMessage("tmp_inflight_1"); m == nil || m.Status != "sending" {
		t.Fatalf("expected in-flight tmp_inflight_1 to remain sending, got %+v", m)
	}

	// Regression: an old inbox conversation with a local failed tmp row (bumped timestamp) must survive DeleteInboxConversationsNotInWindow
	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-failed-local",
		Name:                 "Old Thread",
		LastMessageTimestamp: 1700000099000,
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "tmp_failed_conv",
		TmpID:          "tmp_failed_conv",
		ConversationID: "conv-failed-local",
		IsFromMe:       true,
		Timestamp:      1700000099000,
		Text:           "Retry me",
		Status:         "failed",
	})
	_ = st.UpsertConversation(protocol.Conversation{
		ID:                   "conv-prunable",
		Name:                 "Deleted OTP",
		LastMessageTimestamp: 1700000099000,
	})
	prunedConvs, err := st.DeleteInboxConversationsNotInWindow(1700000090000, map[string]bool{})
	if err != nil {
		t.Fatalf("DeleteInboxConversationsNotInWindow: %v", err)
	}
	if c, _ := st.GetConversation("conv-failed-local"); c == nil {
		t.Fatalf("expected conv-failed-local with failed local tmp message to survive pruning, pruned=%v", prunedConvs)
	}
	if m, _ := st.GetMessage("tmp_failed_conv"); m == nil {
		t.Fatalf("expected tmp_failed_conv to survive conversation pruning")
	}
	if c, _ := st.GetConversation("conv-prunable"); c != nil {
		t.Fatalf("expected conv-prunable without local optimistic rows to be pruned")
	}

	// Regression: ListContacts("") must not truncate past 500 contacts alphabetically (e.g., "Wifey")
	bulkContacts := make([]protocol.Contact, 0, 551)
	for i := 0; i < 550; i++ {
		bulkContacts = append(bulkContacts, protocol.Contact{
			ParticipantID: fmt.Sprintf("p-%04d", i),
			Name:          fmt.Sprintf("Aaa Contact %04d", i),
			PhoneNumber:   fmt.Sprintf("+1555000%04d", i),
		})
	}
	bulkContacts = append(bulkContacts, protocol.Contact{
		ParticipantID: "p-wifey",
		Name:          "Wifey",
		PhoneNumber:   "+15559990001",
	})
	if err := st.UpsertContacts(bulkContacts); err != nil {
		t.Fatalf("UpsertContacts: %v", err)
	}
	allContacts, err := st.ListContacts("")
	if err != nil {
		t.Fatalf("ListContacts: %v", err)
	}
	foundWifey := false
	for _, c := range allContacts {
		if c.Name == "Wifey" && c.PhoneNumber == "+15559990001" {
			foundWifey = true
			break
		}
	}
	if !foundWifey {
		t.Fatalf("expected ListContacts(\"\") to include Wifey beyond 500 contacts, got %d contacts", len(allContacts))
	}

	// Regression: ConversationHasSyncGap detects unsynced threads, missing LastMessageID,
	// newer LastMessageTimestamp, and empty auto-downloading MMS placeholders.
	nowMs := protocol.NowMs()
	gapConv := protocol.Conversation{
		ID:                   "conv-gap",
		Name:                 "Family Group",
		LastMessageID:        "m-10",
		LastMessageTimestamp: nowMs,
		PreviewText:          "We could get pizza",
	}
	_ = st.UpsertConversation(gapConv)
	if !st.ConversationHasSyncGap(gapConv) {
		t.Fatalf("expected unsynced conversation to report sync gap")
	}
	_ = st.MarkConversationHistorySynced("conv-gap")
	if !st.ConversationHasSyncGap(gapConv) {
		t.Fatalf("expected synced conversation missing LastMessageID to report sync gap")
	}
	// Empty auto-downloading MMS placeholder with same ID still counts as a gap
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-10",
		ConversationID: "conv-gap",
		IsFromMe:       false,
		Timestamp:      nowMs,
		Text:           "",
		Status:         "incoming",
	})
	if !st.ConversationHasSyncGap(gapConv) {
		t.Fatalf("expected empty incoming MMS placeholder to report sync gap")
	}
	// Once real text lands, gap clears
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-10",
		ConversationID: "conv-gap",
		IsFromMe:       false,
		Timestamp:      nowMs,
		Text:           "We could get pizza",
		Status:         "incoming",
	})
	if st.ConversationHasSyncGap(gapConv) {
		t.Fatalf("expected healthy synced conversation to report no sync gap")
	}
	// If another earlier MMS in the same thread is still an empty recent placeholder, gap is detected
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-9",
		ConversationID: "conv-gap",
		IsFromMe:       false,
		Timestamp:      nowMs - 30_000,
		Text:           "",
		Status:         "incoming",
	})
	if !st.ConversationHasSyncGap(gapConv) {
		t.Fatalf("expected recent empty mid-thread MMS placeholder to report sync gap")
	}
	// Once that mid-thread MMS fills in, gap clears again
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "m-9",
		ConversationID: "conv-gap",
		IsFromMe:       false,
		Timestamp:      nowMs - 30_000,
		Text:           "That was my understanding too.",
		Status:         "incoming",
	})
	if st.ConversationHasSyncGap(gapConv) {
		t.Fatalf("expected gap to clear once mid-thread MMS text arrives")
	}

	// Regression: Android initially files incoming group MMS notifications under the sender's 1:1 DM
	// while auto-downloading, then moves the same message ID into the group thread.
	// UpsertMessage must update conversation_id (and FTS5 conversation_id) on conflict!
	_ = st.UpsertConversation(protocol.Conversation{ID: "dm-mike", Name: "Mike Meyers", LastMessageTimestamp: nowMs})
	_ = st.UpsertConversation(protocol.Conversation{ID: "grp-fam", Name: "Family", IsGroupChat: true, LastMessageTimestamp: nowMs})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "mms-rehome-1",
		ConversationID: "dm-mike",
		SenderName:     "Mike Meyers",
		IsFromMe:       false,
		Timestamp:      nowMs,
		Text:           "",
		Status:         "incoming",
	})
	_, _ = st.UpsertMessage(protocol.Message{
		ID:             "mms-rehome-1",
		ConversationID: "grp-fam",
		SenderName:     "Mike Meyers",
		IsFromMe:       false,
		Timestamp:      nowMs,
		Text:           "Rehomed family dinner plan",
		Status:         "incoming",
	})
	dmMsgs, _ := st.ListMessages("dm-mike", 20, 0)
	if len(dmMsgs) != 0 {
		t.Fatalf("expected re-homed MMS to be removed from dm-mike, still found %d rows", len(dmMsgs))
	}
	grpMsgs, _ := st.ListMessages("grp-fam", 20, 0)
	if len(grpMsgs) != 1 || grpMsgs[0].ID != "mms-rehome-1" || grpMsgs[0].ConversationID != "grp-fam" || grpMsgs[0].Text != "Rehomed family dinner plan" {
		t.Fatalf("expected re-homed MMS in grp-fam with updated conversation_id and text, got %+v", grpMsgs)
	}
	searchRes, _ := st.Search("Rehomed", 10)
	if len(searchRes.Messages) != 1 || searchRes.Messages[0].ConversationID != "grp-fam" {
		t.Fatalf("expected FTS5 search to reflect updated conversation_id grp-fam, got %+v", searchRes.Messages)
	}
}
