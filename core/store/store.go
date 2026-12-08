package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"unicode"

	_ "modernc.org/sqlite"

	"gmessage-core/protocol"
)

type Store struct {
	db      *sql.DB
	dataDir string

	// epochMu + epoch fence all account-scoped writes (DB + media/avatar files) against ClearAll():
	// writers take epochMu.RLock via RunIfEpoch; ClearAll takes epochMu.Lock, bumps epoch, and wipes
	// SQLite + media/avatar directories atomically so no stale goroutine can resurrect old rows or files.
	epochMu sync.RWMutex
	epoch   atomic.Uint64
}

func Open(dataDir string) (*Store, error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("create data dir: %w", err)
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "media"), 0o700); err != nil {
		return nil, fmt.Errorf("create media dir: %w", err)
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "avatars"), 0o700); err != nil {
		return nil, fmt.Errorf("create avatars dir: %w", err)
	}

	dbPath := filepath.Join(dataDir, "gmessage.db")
	db, err := sql.Open("sqlite", dbPath+"?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)")
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)

	s := &Store{db: db, dataDir: dataDir}
	if err := s.migrate(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) DataDir() string {
	return s.dataDir
}

func (s *Store) MediaDir() string {
	return filepath.Join(s.dataDir, "media")
}

func (s *Store) AvatarsDir() string {
	return filepath.Join(s.dataDir, "avatars")
}

func (s *Store) migrate() error {
	schema := `
	CREATE TABLE IF NOT EXISTS conversations (
		id TEXT PRIMARY KEY,
		name TEXT NOT NULL DEFAULT '',
		preview_text TEXT NOT NULL DEFAULT '',
		last_message_id TEXT NOT NULL DEFAULT '',
		last_message_timestamp INTEGER NOT NULL DEFAULT 0,
		unread INTEGER NOT NULL DEFAULT 0,
		unread_count INTEGER NOT NULL DEFAULT 0,
		is_group_chat INTEGER NOT NULL DEFAULT 0,
		is_rcs INTEGER NOT NULL DEFAULT 0,
		is_archived INTEGER NOT NULL DEFAULT 0,
		is_spam INTEGER NOT NULL DEFAULT 0,
		is_pinned INTEGER NOT NULL DEFAULT 0,
		is_muted INTEGER NOT NULL DEFAULT 0,
		read_only INTEGER NOT NULL DEFAULT 0,
		avatar_hex_color TEXT NOT NULL DEFAULT '',
		group_avatar_url TEXT NOT NULL DEFAULT '',
		default_outgoing_id TEXT NOT NULL DEFAULT '',
		sim_number INTEGER NOT NULL DEFAULT 0,
		participants_json TEXT NOT NULL DEFAULT '[]',
		draft TEXT NOT NULL DEFAULT ''
	);

	CREATE INDEX IF NOT EXISTS idx_conversations_ts ON conversations(is_pinned DESC, last_message_timestamp DESC);

	CREATE TABLE IF NOT EXISTS messages (
		id TEXT PRIMARY KEY,
		tmp_id TEXT NOT NULL DEFAULT '',
		conversation_id TEXT NOT NULL,
		sender_id TEXT NOT NULL DEFAULT '',
		sender_name TEXT NOT NULL DEFAULT '',
		sender_number TEXT NOT NULL DEFAULT '',
		is_from_me INTEGER NOT NULL DEFAULT 0,
		timestamp INTEGER NOT NULL DEFAULT 0,
		text TEXT NOT NULL DEFAULT '',
		subject TEXT NOT NULL DEFAULT '',
		status TEXT NOT NULL DEFAULT 'incoming',
		status_text TEXT NOT NULL DEFAULT '',
		is_rcs INTEGER NOT NULL DEFAULT 0,
		is_system INTEGER NOT NULL DEFAULT 0,
		attachments_json TEXT NOT NULL DEFAULT '[]',
		reactions_json TEXT NOT NULL DEFAULT '[]',
		reply_json TEXT NOT NULL DEFAULT '',
		link_preview_json TEXT NOT NULL DEFAULT '',
		otp_code TEXT NOT NULL DEFAULT ''
	);

	CREATE INDEX IF NOT EXISTS idx_messages_conv_ts ON messages(conversation_id, timestamp DESC);
	CREATE INDEX IF NOT EXISTS idx_messages_tmp_id ON messages(tmp_id);

	CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
		message_id UNINDEXED,
		conversation_id UNINDEXED,
		sender_name,
		text
	);

	CREATE TABLE IF NOT EXISTS contacts (
		key TEXT PRIMARY KEY,
		participant_id TEXT NOT NULL DEFAULT '',
		contact_id TEXT NOT NULL DEFAULT '',
		name TEXT NOT NULL DEFAULT '',
		phone_number TEXT NOT NULL DEFAULT '',
		formatted_number TEXT NOT NULL DEFAULT '',
		avatar_hex_color TEXT NOT NULL DEFAULT ''
	);

	CREATE TABLE IF NOT EXISTS outbox (
		tmp_id TEXT PRIMARY KEY,
		conversation_id TEXT NOT NULL,
		text TEXT NOT NULL DEFAULT '',
		reply_to_id TEXT NOT NULL DEFAULT '',
		sim_number INTEGER NOT NULL DEFAULT 0,
		media_path TEXT NOT NULL DEFAULT '',
		media_mime TEXT NOT NULL DEFAULT '',
		media_name TEXT NOT NULL DEFAULT '',
		attempts INTEGER NOT NULL DEFAULT 0,
		created_at INTEGER NOT NULL DEFAULT 0,
		last_error TEXT NOT NULL DEFAULT ''
	);

	CREATE TABLE IF NOT EXISTS kv (
		key TEXT PRIMARY KEY,
		value TEXT NOT NULL DEFAULT ''
	);
	`
	_, err := s.db.Exec(schema)
	return err
}

func (s *Store) Epoch() uint64 {
	return s.epoch.Load()
}

// RunIfEpoch executes fn under a shared epoch read lock if the store's current epoch still matches expected.
// It returns false without invoking fn if ClearAll() has bumped the epoch since expected was captured.
// Callers must never call ClearAll or RunIfEpoch recursively inside fn.
func (s *Store) RunIfEpoch(expected uint64, fn func()) bool {
	s.epochMu.RLock()
	defer s.epochMu.RUnlock()
	if s.epoch.Load() != expected {
		return false
	}
	fn()
	return true
}

func (s *Store) ClearAll() error {
	s.epochMu.Lock()
	defer s.epochMu.Unlock()
	s.epoch.Add(1)

	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	for _, stmt := range []string{
		`DELETE FROM conversations`,
		`DELETE FROM messages`,
		`DELETE FROM messages_fts`,
		`DELETE FROM contacts`,
		`DELETE FROM outbox`,
		`DELETE FROM kv`,
	} {
		if _, err := tx.Exec(stmt); err != nil {
			_ = tx.Rollback()
			return err
		}
	}
	err = tx.Commit()
	clearDirectoryContents(s.MediaDir())
	clearDirectoryContents(s.AvatarsDir())
	return err
}

func clearDirectoryContents(dir string) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		_ = os.RemoveAll(filepath.Join(dir, entry.Name()))
	}
}

func (s *Store) UpsertConversation(c protocol.Conversation) error {
	partBytes, _ := json.Marshal(c.Participants)
	_, err := s.db.Exec(`
		INSERT INTO conversations (
			id, name, preview_text, last_message_id, last_message_timestamp,
			unread, unread_count, is_group_chat, is_rcs, is_archived, is_spam,
			is_pinned, is_muted, read_only, avatar_hex_color, group_avatar_url,
			default_outgoing_id, sim_number, participants_json, draft
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			name = CASE WHEN excluded.name != '' THEN excluded.name ELSE conversations.name END,
			preview_text = CASE WHEN excluded.preview_text != '' THEN excluded.preview_text ELSE conversations.preview_text END,
			last_message_id = CASE WHEN excluded.last_message_id != '' THEN excluded.last_message_id ELSE conversations.last_message_id END,
			last_message_timestamp = CASE WHEN excluded.last_message_timestamp > 0 THEN excluded.last_message_timestamp ELSE conversations.last_message_timestamp END,
			unread = excluded.unread,
			unread_count = excluded.unread_count,
			is_group_chat = excluded.is_group_chat,
			is_rcs = excluded.is_rcs,
			is_archived = excluded.is_archived,
			is_spam = excluded.is_spam,
			is_pinned = excluded.is_pinned,
			is_muted = excluded.is_muted,
			read_only = excluded.read_only,
			avatar_hex_color = CASE WHEN excluded.avatar_hex_color != '' THEN excluded.avatar_hex_color ELSE conversations.avatar_hex_color END,
			group_avatar_url = CASE WHEN excluded.group_avatar_url != '' THEN excluded.group_avatar_url ELSE conversations.group_avatar_url END,
			default_outgoing_id = CASE WHEN excluded.default_outgoing_id != '' THEN excluded.default_outgoing_id ELSE conversations.default_outgoing_id END,
			sim_number = CASE WHEN excluded.sim_number != 0 THEN excluded.sim_number ELSE conversations.sim_number END,
			participants_json = CASE WHEN excluded.participants_json != '[]' AND excluded.participants_json != 'null' THEN excluded.participants_json ELSE conversations.participants_json END
	`,
		c.ID, c.Name, c.PreviewText, c.LastMessageID, c.LastMessageTimestamp,
		boolToInt(c.Unread), c.UnreadCount, boolToInt(c.IsGroupChat), boolToInt(c.IsRCS),
		boolToInt(c.IsArchived), boolToInt(c.IsSpam), boolToInt(c.IsPinned), boolToInt(c.IsMuted),
		boolToInt(c.ReadOnly), c.AvatarHexColor, c.GroupAvatarURL, c.DefaultOutgoingID,
		c.SIMNumber, string(partBytes), c.Draft,
	)
	return err
}

func (s *Store) SetDraft(conversationID, draft string) error {
	_, err := s.db.Exec(`UPDATE conversations SET draft = ? WHERE id = ?`, draft, conversationID)
	return err
}

func (s *Store) SetConversationPreview(conversationID, lastMessageID, previewText string, lastMessageTimestamp int64) error {
	_, err := s.db.Exec(
		`UPDATE conversations SET last_message_id = ?, preview_text = ?, last_message_timestamp = ? WHERE id = ?`,
		lastMessageID, previewText, lastMessageTimestamp, conversationID,
	)
	return err
}

func (s *Store) SetConversationFlags(conversationID string, archived, muted, pinned, unread *bool, name *string) error {
	sets := []string{}
	args := []any{}
	if archived != nil {
		sets = append(sets, "is_archived = ?")
		args = append(args, boolToInt(*archived))
	}
	if muted != nil {
		sets = append(sets, "is_muted = ?")
		args = append(args, boolToInt(*muted))
	}
	if pinned != nil {
		sets = append(sets, "is_pinned = ?")
		args = append(args, boolToInt(*pinned))
	}
	if unread != nil {
		sets = append(sets, "unread = ?")
		args = append(args, boolToInt(*unread))
		if !*unread {
			sets = append(sets, "unread_count = 0")
		} else {
			sets = append(sets, "unread_count = CASE WHEN unread_count = 0 THEN 1 ELSE unread_count END")
		}
	}
	if name != nil {
		sets = append(sets, "name = ?")
		args = append(args, *name)
	}
	if len(sets) == 0 {
		return nil
	}
	args = append(args, conversationID)
	_, err := s.db.Exec("UPDATE conversations SET "+strings.Join(sets, ", ")+" WHERE id = ?", args...)
	return err
}

func (s *Store) DeleteConversation(conversationID string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(`DELETE FROM messages_fts WHERE conversation_id = ?`, conversationID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM messages WHERE conversation_id = ?`, conversationID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM outbox WHERE conversation_id = ?`, conversationID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM conversations WHERE id = ?`, conversationID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM kv WHERE key = ?`, "history_synced:"+conversationID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) GetConversation(id string) (*protocol.Conversation, error) {
	row := s.db.QueryRow(`
		SELECT id, name, preview_text, last_message_id, last_message_timestamp,
			unread, unread_count, is_group_chat, is_rcs, is_archived, is_spam,
			is_pinned, is_muted, read_only, avatar_hex_color, group_avatar_url,
			default_outgoing_id, sim_number, participants_json, draft
		FROM conversations WHERE id = ?
	`, id)
	c, err := scanConversation(row)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &c, nil
}

func (s *Store) ListConversations(folder string, limit int) ([]protocol.Conversation, error) {
	if limit <= 0 {
		limit = 200
	}
	var where string
	switch folder {
	case "archived":
		where = "WHERE is_archived = 1 AND is_spam = 0"
	case "spam":
		where = "WHERE is_spam = 1"
	case "unread":
		where = "WHERE unread = 1 AND is_archived = 0 AND is_spam = 0"
	case "all":
		where = "WHERE is_spam = 0"
	default: // "inbox"
		where = "WHERE is_archived = 0 AND is_spam = 0"
	}
	rows, err := s.db.Query(`
		SELECT id, name, preview_text, last_message_id, last_message_timestamp,
			unread, unread_count, is_group_chat, is_rcs, is_archived, is_spam,
			is_pinned, is_muted, read_only, avatar_hex_color, group_avatar_url,
			default_outgoing_id, sim_number, participants_json, draft
		FROM conversations ` + where + `
		ORDER BY is_pinned DESC, last_message_timestamp DESC
		LIMIT ?
	`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var result []protocol.Conversation
	for rows.Next() {
		c, err := scanConversation(rows)
		if err != nil {
			return nil, err
		}
		result = append(result, c)
	}
	if result == nil {
		result = []protocol.Conversation{}
	}
	return result, rows.Err()
}

func (s *Store) CountUnread() (int, error) {
	var total int
	err := s.db.QueryRow(`SELECT COALESCE(SUM(CASE WHEN unread_count > 0 THEN unread_count ELSE 1 END), 0) FROM conversations WHERE unread = 1 AND is_archived = 0 AND is_spam = 0 AND is_muted = 0`).Scan(&total)
	return total, err
}

// UpsertMessage inserts or updates a message atomically and returns true if this is a brand-new message ID.
func (s *Store) UpsertMessage(m protocol.Message) (bool, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback() }()

	// If a real server message matches a previous optimistic message's tmpID, replace the optimistic row and clear outbox.
	if m.TmpID != "" && m.ID != m.TmpID {
		_, _ = tx.Exec(`DELETE FROM messages WHERE id = ?`, m.TmpID)
		_, _ = tx.Exec(`DELETE FROM messages_fts WHERE message_id = ?`, m.TmpID)
		_, _ = tx.Exec(`DELETE FROM outbox WHERE tmp_id = ?`, m.TmpID)
	} else if m.TmpID != "" && m.ID == m.TmpID {
		// Never re-insert a stale optimistic/tmp row if a confirmed server row with the same tmpID already exists.
		var confirmed int
		_ = tx.QueryRow(`SELECT COUNT(*) FROM messages WHERE tmp_id = ? AND id != ?`, m.TmpID, m.TmpID).Scan(&confirmed)
		if confirmed > 0 {
			return false, nil
		}
	}

	var existing int
	_ = tx.QueryRow(`SELECT COUNT(*) FROM messages WHERE id = ?`, m.ID).Scan(&existing)
	isNew := existing == 0

	attBytes, _ := json.Marshal(m.Attachments)
	reactBytes, _ := json.Marshal(m.Reactions)
	var replyStr, linkStr string
	if m.ReplyTo != nil {
		b, _ := json.Marshal(m.ReplyTo)
		replyStr = string(b)
	}
	if m.LinkPreview != nil {
		b, _ := json.Marshal(m.LinkPreview)
		linkStr = string(b)
	}

	_, err = tx.Exec(`
		INSERT INTO messages (
			id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
			is_from_me, timestamp, text, subject, status, status_text,
			is_rcs, is_system, attachments_json, reactions_json, reply_json,
			link_preview_json, otp_code
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			tmp_id = CASE WHEN excluded.tmp_id != '' THEN excluded.tmp_id ELSE messages.tmp_id END,
			conversation_id = CASE WHEN excluded.conversation_id != '' THEN excluded.conversation_id ELSE messages.conversation_id END,
			sender_id = CASE WHEN excluded.sender_id != '' THEN excluded.sender_id ELSE messages.sender_id END,
			sender_name = CASE WHEN excluded.sender_name != '' THEN excluded.sender_name ELSE messages.sender_name END,
			sender_number = CASE WHEN excluded.sender_number != '' THEN excluded.sender_number ELSE messages.sender_number END,
			is_from_me = excluded.is_from_me,
			timestamp = CASE WHEN excluded.timestamp > 0 THEN excluded.timestamp ELSE messages.timestamp END,
			text = CASE WHEN excluded.text != '' THEN excluded.text ELSE messages.text END,
			subject = CASE WHEN excluded.subject != '' THEN excluded.subject ELSE messages.subject END,
			status = excluded.status,
			status_text = excluded.status_text,
			is_rcs = excluded.is_rcs,
			is_system = excluded.is_system,
			attachments_json = CASE WHEN excluded.attachments_json != '[]' AND excluded.attachments_json != 'null' THEN excluded.attachments_json ELSE messages.attachments_json END,
			reactions_json = excluded.reactions_json,
			reply_json = CASE WHEN excluded.reply_json != '' THEN excluded.reply_json ELSE messages.reply_json END,
			link_preview_json = CASE WHEN excluded.link_preview_json != '' THEN excluded.link_preview_json ELSE messages.link_preview_json END,
			otp_code = CASE WHEN excluded.otp_code != '' THEN excluded.otp_code ELSE messages.otp_code END
	`,
		m.ID, m.TmpID, m.ConversationID, m.SenderID, m.SenderName, m.SenderNumber,
		boolToInt(m.IsFromMe), m.Timestamp, m.Text, m.Subject, m.Status, m.StatusText,
		boolToInt(m.IsRCS), boolToInt(m.IsSystem), string(attBytes), string(reactBytes),
		replyStr, linkStr, m.OTPCode,
	)
	if err != nil {
		return false, err
	}

	// Update FTS index atomically from the committed messages row so partial updates with empty m.Text preserve searchable text
	_, _ = tx.Exec(`DELETE FROM messages_fts WHERE message_id = ?`, m.ID)
	_, _ = tx.Exec(`
		INSERT INTO messages_fts (message_id, conversation_id, sender_name, text)
		SELECT id, conversation_id, sender_name, text FROM messages WHERE id = ? AND trim(text) != ''
	`, m.ID)

	if err := tx.Commit(); err != nil {
		return false, err
	}
	return isNew, nil
}

func (s *Store) GetMessage(id string) (*protocol.Message, error) {
	row := s.db.QueryRow(`
		SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
			is_from_me, timestamp, text, subject, status, status_text,
			is_rcs, is_system, attachments_json, reactions_json, reply_json,
			link_preview_json, otp_code
		FROM messages WHERE id = ?
	`, id)
	m, err := scanMessage(row)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &m, nil
}

// GetConfirmedMessageByTmpID returns the server-confirmed message that replaced tmpID, if already echoed.
func (s *Store) GetConfirmedMessageByTmpID(tmpID string) (*protocol.Message, error) {
	if tmpID == "" {
		return nil, nil
	}
	row := s.db.QueryRow(`
		SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
			is_from_me, timestamp, text, subject, status, status_text,
			is_rcs, is_system, attachments_json, reactions_json, reply_json,
			link_preview_json, otp_code
		FROM messages WHERE tmp_id = ? AND id != ? LIMIT 1
	`, tmpID, tmpID)
	m, err := scanMessage(row)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &m, nil
}

func (s *Store) DeleteMessage(id string) error {
	_, _ = s.db.Exec(`DELETE FROM messages_fts WHERE message_id = ?`, id)
	_, err := s.db.Exec(`DELETE FROM messages WHERE id = ?`, id)
	return err
}

// MarkInterruptedSendingAsFailed sweeps any optimistic local "sending" rows left behind
// by a previous crash/quit/relaunch (that are not in the outbox) so users can Retry or Delete them.
func (s *Store) MarkInterruptedSendingAsFailed() error {
	_, err := s.db.Exec(`
		UPDATE messages
		SET status = 'failed', status_text = 'Not Delivered — interrupted'
		WHERE status = 'sending'
		  AND (id LIKE 'tmp_%' OR (tmp_id != '' AND id = tmp_id))
		  AND id NOT IN (SELECT tmp_id FROM outbox)
	`)
	return err
}

// MarkStaleSendingInConversationAsFailed marks local "sending" tmp rows in convID older than cutoffMs
// (not in outbox and not in skip) as "failed" and returns the updated messages so the caller can broadcast them.
func (s *Store) MarkStaleSendingInConversationAsFailed(convID string, cutoffMs int64, skip map[string]struct{}) ([]protocol.Message, error) {
	rows, err := s.db.Query(`
		SELECT id FROM messages
		WHERE conversation_id = ?
		  AND status = 'sending'
		  AND timestamp < ?
		  AND (id LIKE 'tmp_%' OR (tmp_id != '' AND id = tmp_id))
		  AND id NOT IN (SELECT tmp_id FROM outbox)
	`, convID, cutoffMs)
	if err != nil {
		return nil, err
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err == nil {
			if _, protected := skip[id]; !protected {
				ids = append(ids, id)
			}
		}
	}
	_ = rows.Close()
	if len(ids) == 0 {
		return nil, nil
	}
	var updated []protocol.Message
	for _, id := range ids {
		_, _ = s.db.Exec(`UPDATE messages SET status = 'failed', status_text = 'Not Delivered — phone did not confirm send' WHERE id = ? AND status = 'sending'`, id)
		if m, err := s.GetMessage(id); err == nil && m != nil {
			updated = append(updated, *m)
		}
	}
	return updated, nil
}

// localOptimisticMessageClause matches local unsent/failed optimistic rows that must survive sync pruning
// (both at the message level and at the owning conversation level).
const localOptimisticMessageClause = `status IN ('queued', 'sending', 'failed') AND (id LIKE 'tmp_%' OR (tmp_id != '' AND id = tmp_id))`

// DeleteMessagesNotInWindow deletes cached messages in a conversation in [minTimestamp, maxTimestamp]
// that are no longer present in keepIDs (skipping local optimistic queued/sending/failed rows only;
// server-ID rows such as scheduled/revocation-pending/sending messages prune normally if deleted on phone).
func (s *Store) DeleteMessagesNotInWindow(conversationID string, minTimestamp, maxTimestamp int64, keepIDs map[string]bool) ([]string, error) {
	var (
		rows *sql.Rows
		err  error
	)
	if maxTimestamp > 0 {
		rows, err = s.db.Query(`
			SELECT id FROM messages
			WHERE conversation_id = ? AND timestamp >= ? AND timestamp <= ?
			  AND NOT (`+localOptimisticMessageClause+`)
		`, conversationID, minTimestamp, maxTimestamp)
	} else {
		rows, err = s.db.Query(`
			SELECT id FROM messages
			WHERE conversation_id = ? AND timestamp >= ?
			  AND NOT (`+localOptimisticMessageClause+`)
		`, conversationID, minTimestamp)
	}
	if err != nil {
		return nil, err
	}
	var toDelete []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err == nil && !keepIDs[id] {
			toDelete = append(toDelete, id)
		}
	}
	rows.Close()

	for _, id := range toDelete {
		_ = s.DeleteMessage(id)
	}
	return toDelete, nil
}

// DeleteInboxConversationsNotInWindow removes local non-archived, non-spam conversations
// at or after minTimestamp that disappeared from the phone's inbox/archive lists,
// while protecting any conversation holding an outbox item or local optimistic queued/sending/failed message.
func (s *Store) DeleteInboxConversationsNotInWindow(minTimestamp int64, keepIDs map[string]bool) ([]string, error) {
	rows, err := s.db.Query(`
		SELECT id FROM conversations
		WHERE is_archived = 0 AND is_spam = 0 AND last_message_timestamp >= ?
		  AND id NOT IN (SELECT DISTINCT conversation_id FROM outbox)
		  AND id NOT IN (SELECT DISTINCT conversation_id FROM messages WHERE `+localOptimisticMessageClause+`)
	`, minTimestamp)
	if err != nil {
		return nil, err
	}
	var toDelete []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err == nil && !keepIDs[id] {
			toDelete = append(toDelete, id)
		}
	}
	rows.Close()

	for _, id := range toDelete {
		_ = s.DeleteConversation(id)
	}
	return toDelete, nil
}

func (s *Store) LatestNonSystemMessage(conversationID string) (*protocol.Message, error) {
	row := s.db.QueryRow(`
		SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
			is_from_me, timestamp, text, subject, status, status_text,
			is_rcs, is_system, attachments_json, reactions_json, reply_json,
			link_preview_json, otp_code
		FROM messages
		WHERE conversation_id = ? AND is_system = 0
		ORDER BY timestamp DESC
		LIMIT 1
	`, conversationID)
	m, err := scanMessage(row)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &m, nil
}

// HasRecentEmptyIncomingPlaceholder returns true if the conversation has any recent incoming
// non-system message row with no visible content (e.g. an MMS received while still auto-downloading).
func (s *Store) HasRecentEmptyIncomingPlaceholder(conversationID string, sinceMs int64) bool {
	if conversationID == "" {
		return false
	}
	var count int
	err := s.db.QueryRow(`
		SELECT COUNT(*)
		FROM messages
		WHERE conversation_id = ?
		  AND is_from_me = 0
		  AND is_system = 0
		  AND timestamp >= ?
		  AND trim(text) = ''
		  AND trim(subject) = ''
		  AND (attachments_json = '' OR attachments_json = '[]' OR attachments_json = 'null')
		  AND (link_preview_json = '' OR link_preview_json = 'null')
	`, conversationID, sinceMs).Scan(&count)
	return err == nil && count > 0
}

// ConversationHasSyncGap reports whether local SQLite appears to be missing the conversation's
// latest message or holds an empty downloading MMS placeholder that needs phone reconciliation.
func (s *Store) ConversationHasSyncGap(conv protocol.Conversation) bool {
	if conv.ID == "" {
		return false
	}
	if !s.IsConversationHistorySynced(conv.ID) {
		return true
	}
	if conv.LastMessageID != "" {
		m, err := s.GetMessage(conv.LastMessageID)
		if err != nil || m == nil {
			return true
		}
		if !m.IsSystem &&
			strings.TrimSpace(m.Text) == "" &&
			strings.TrimSpace(m.Subject) == "" &&
			len(m.Attachments) == 0 &&
			m.LinkPreview == nil &&
			strings.TrimSpace(conv.PreviewText) != "" {
			return true
		}
	}
	if conv.LastMessageTimestamp > 0 {
		latest, err := s.LatestNonSystemMessage(conv.ID)
		if err == nil && (latest == nil || conv.LastMessageTimestamp > latest.Timestamp+1000) {
			return true
		}
	}
	return s.HasRecentEmptyIncomingPlaceholder(conv.ID, protocol.NowMs()-15*60*1000)
}

func (s *Store) ListSystemMessages() ([]protocol.Message, error) {
	rows, err := s.db.Query(`
		SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
			is_from_me, timestamp, text, subject, status, status_text,
			is_rcs, is_system, attachments_json, reactions_json, reply_json,
			link_preview_json, otp_code
		FROM messages
		WHERE is_system = 1
	`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []protocol.Message
	for rows.Next() {
		if m, err := scanMessage(rows); err == nil {
			out = append(out, m)
		}
	}
	return out, rows.Err()
}

func (s *Store) ListMessages(conversationID string, limit int, beforeTimestamp int64, beforeID ...string) ([]protocol.Message, error) {
	if limit <= 0 {
		limit = 100
	}
	bID := ""
	if len(beforeID) > 0 {
		bID = beforeID[0]
	}
	var rows *sql.Rows
	var err error
	if beforeTimestamp > 0 && bID != "" {
		rows, err = s.db.Query(`
			SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
				is_from_me, timestamp, text, subject, status, status_text,
				is_rcs, is_system, attachments_json, reactions_json, reply_json,
				link_preview_json, otp_code
			FROM messages
			WHERE conversation_id = ? AND (timestamp < ? OR (timestamp = ? AND id < ?))
			ORDER BY timestamp DESC, id DESC
			LIMIT ?
		`, conversationID, beforeTimestamp, beforeTimestamp, bID, limit)
	} else if beforeTimestamp > 0 {
		rows, err = s.db.Query(`
			SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
				is_from_me, timestamp, text, subject, status, status_text,
				is_rcs, is_system, attachments_json, reactions_json, reply_json,
				link_preview_json, otp_code
			FROM messages
			WHERE conversation_id = ? AND timestamp < ?
			ORDER BY timestamp DESC, id DESC
			LIMIT ?
		`, conversationID, beforeTimestamp, limit)
	} else {
		rows, err = s.db.Query(`
			SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
				is_from_me, timestamp, text, subject, status, status_text,
				is_rcs, is_system, attachments_json, reactions_json, reply_json,
				link_preview_json, otp_code
			FROM messages
			WHERE conversation_id = ?
			ORDER BY timestamp DESC, id DESC
			LIMIT ?
		`, conversationID, limit)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var desc []protocol.Message
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return nil, err
		}
		desc = append(desc, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	// Reverse to chronological ascending order for UI
	for i, j := 0, len(desc)-1; i < j; i, j = i+1, j-1 {
		desc[i], desc[j] = desc[j], desc[i]
	}
	if desc == nil {
		desc = []protocol.Message{}
	}
	return desc, nil
}

func (s *Store) Search(query string, limit int) (protocol.SearchResult, error) {
	if limit <= 0 {
		limit = 50
	}
	q := strings.TrimSpace(query)
	if q == "" {
		return protocol.SearchResult{
			Conversations: []protocol.Conversation{},
			Messages:      []protocol.Message{},
		}, nil
	}

	like := "%" + escapeLike(q) + "%"
	qLower := strings.ToLower(q)
	// Match conversations safely in Go against name, preview, and actual participant values
	// (never against raw participants_json keys like "phoneNumber" or "true"!)
	cRows, err := s.db.Query(`
		SELECT id, name, preview_text, last_message_id, last_message_timestamp,
			unread, unread_count, is_group_chat, is_rcs, is_archived, is_spam,
			is_pinned, is_muted, read_only, avatar_hex_color, group_avatar_url,
			default_outgoing_id, sim_number, participants_json, draft
		FROM conversations
		WHERE is_spam = 0
		ORDER BY last_message_timestamp DESC
	`)
	if err != nil {
		return protocol.SearchResult{}, err
	}

	var convs []protocol.Conversation
	for cRows.Next() {
		c, err := scanConversation(cRows)
		if err != nil {
			continue
		}
		if conversationMatchesQuery(c, qLower) {
			convs = append(convs, c)
			if len(convs) >= limit {
				break
			}
		}
	}
	// Close cRows BEFORE issuing the next query — MaxOpenConns(1) will deadlock if an unclosed row holds the sole connection!
	_ = cRows.Close()

	// Build FTS5 prefix query safely
	ftsTerms := sanitizeFTSQuery(q)
	var msgs []protocol.Message
	if ftsTerms != "" {
		mRows, err := s.db.Query(`
			SELECT DISTINCT m.id, m.tmp_id, m.conversation_id, m.sender_id, m.sender_name, m.sender_number,
				m.is_from_me, m.timestamp, m.text, m.subject, m.status, m.status_text,
				m.is_rcs, m.is_system, m.attachments_json, m.reactions_json, m.reply_json,
				m.link_preview_json, m.otp_code
			FROM messages_fts f
			JOIN messages m ON m.id = f.message_id
			WHERE messages_fts MATCH ?
			ORDER BY m.timestamp DESC
			LIMIT ?
		`, ftsTerms, limit)
		if err == nil {
			for mRows.Next() {
				m, err := scanMessage(mRows)
				if err == nil {
					msgs = append(msgs, m)
				}
			}
			_ = mRows.Close()
		}
	}

	// Fallback LIKE search if FTS returned nothing (e.g. punctuation/numbers)
	if len(msgs) == 0 {
		mRows, err := s.db.Query(`
			SELECT id, tmp_id, conversation_id, sender_id, sender_name, sender_number,
				is_from_me, timestamp, text, subject, status, status_text,
				is_rcs, is_system, attachments_json, reactions_json, reply_json,
				link_preview_json, otp_code
			FROM messages
			WHERE text LIKE ? ESCAPE '\' OR sender_name LIKE ? ESCAPE '\'
			ORDER BY timestamp DESC
			LIMIT ?
		`, like, like, limit)
		if err == nil {
			for mRows.Next() {
				m, err := scanMessage(mRows)
				if err == nil {
					msgs = append(msgs, m)
				}
			}
			_ = mRows.Close()
		}
	}

	if convs == nil {
		convs = []protocol.Conversation{}
	}
	if msgs == nil {
		msgs = []protocol.Message{}
	}
	return protocol.SearchResult{
		Conversations: convs,
		Messages:      msgs,
	}, nil
}

func (s *Store) UpsertContacts(contacts []protocol.Contact) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	stmt, err := tx.Prepare(`
		INSERT INTO contacts (key, participant_id, contact_id, name, phone_number, formatted_number, avatar_hex_color)
		VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(key) DO UPDATE SET
			participant_id = excluded.participant_id,
			contact_id = excluded.contact_id,
			name = excluded.name,
			phone_number = excluded.phone_number,
			formatted_number = excluded.formatted_number,
			avatar_hex_color = excluded.avatar_hex_color
	`)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, c := range contacts {
		key := c.PhoneNumber
		if key == "" {
			key = c.ParticipantID
		}
		if key == "" {
			continue
		}
		if _, err := stmt.Exec(key, c.ParticipantID, c.ContactID, c.Name, c.PhoneNumber, c.FormattedNumber, c.AvatarHexColor); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) ListContacts(query string) ([]protocol.Contact, error) {
	var rows *sql.Rows
	var err error
	if strings.TrimSpace(query) == "" {
		rows, err = s.db.Query(`SELECT participant_id, contact_id, name, phone_number, formatted_number, avatar_hex_color FROM contacts ORDER BY name COLLATE NOCASE ASC LIMIT 10000`)
	} else {
		like := "%" + strings.TrimSpace(query) + "%"
		rows, err = s.db.Query(`SELECT participant_id, contact_id, name, phone_number, formatted_number, avatar_hex_color FROM contacts WHERE name LIKE ? OR phone_number LIKE ? OR formatted_number LIKE ? ORDER BY name COLLATE NOCASE ASC LIMIT 200`, like, like, like)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []protocol.Contact
	for rows.Next() {
		var c protocol.Contact
		if err := rows.Scan(&c.ParticipantID, &c.ContactID, &c.Name, &c.PhoneNumber, &c.FormattedNumber, &c.AvatarHexColor); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	if out == nil {
		out = []protocol.Contact{}
	}
	return out, rows.Err()
}

func (s *Store) MarkConversationHistorySynced(conversationID string) error {
	if conversationID == "" {
		return nil
	}
	_, err := s.db.Exec(`INSERT INTO kv (key, value) VALUES (?, '1') ON CONFLICT(key) DO UPDATE SET value = '1'`, "history_synced:"+conversationID)
	return err
}

func (s *Store) IsConversationHistorySynced(conversationID string) bool {
	if conversationID == "" {
		return false
	}
	var val string
	err := s.db.QueryRow(`SELECT value FROM kv WHERE key = ?`, "history_synced:"+conversationID).Scan(&val)
	return err == nil && val == "1"
}

// Outbox Queue

func (s *Store) EnqueueOutbox(item protocol.OutboxItem) error {
	_, err := s.db.Exec(`
		INSERT INTO outbox (tmp_id, conversation_id, text, reply_to_id, sim_number, media_path, media_mime, media_name, attempts, created_at, last_error)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(tmp_id) DO UPDATE SET
			attempts = excluded.attempts,
			last_error = excluded.last_error
	`, item.TmpID, item.ConversationID, item.Text, item.ReplyToID, item.SIMNumber, item.MediaPath, item.MediaMime, item.MediaName, item.Attempts, item.CreatedAt, item.LastError)
	return err
}

func (s *Store) ListOutbox() ([]protocol.OutboxItem, error) {
	rows, err := s.db.Query(`SELECT tmp_id, conversation_id, text, reply_to_id, sim_number, media_path, media_mime, media_name, attempts, created_at, last_error FROM outbox ORDER BY created_at ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []protocol.OutboxItem
	for rows.Next() {
		var item protocol.OutboxItem
		if err := rows.Scan(&item.TmpID, &item.ConversationID, &item.Text, &item.ReplyToID, &item.SIMNumber, &item.MediaPath, &item.MediaMime, &item.MediaName, &item.Attempts, &item.CreatedAt, &item.LastError); err != nil {
			return nil, err
		}
		out = append(out, item)
	}
	if out == nil {
		out = []protocol.OutboxItem{}
	}
	return out, rows.Err()
}

func (s *Store) RemoveOutbox(tmpID string) error {
	_, err := s.db.Exec(`DELETE FROM outbox WHERE tmp_id = ?`, tmpID)
	return err
}

func (s *Store) HasOutbox(tmpID string) bool {
	var exists int
	err := s.db.QueryRow(`SELECT 1 FROM outbox WHERE tmp_id = ? LIMIT 1`, tmpID).Scan(&exists)
	return err == nil && exists == 1
}

func (s *Store) UpdateOutboxAttempt(tmpID string, attempts int, lastError string) error {
	_, err := s.db.Exec(`UPDATE outbox SET attempts = ?, last_error = ? WHERE tmp_id = ?`, attempts, lastError, tmpID)
	return err
}

func (s *Store) CountOutbox() (int, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM outbox`).Scan(&n)
	return n, err
}

// Helpers

type rowScanner interface {
	Scan(dest ...any) error
}

func scanConversation(r rowScanner) (protocol.Conversation, error) {
	var c protocol.Conversation
	var unread, isGroup, isRCS, isArchived, isSpam, isPinned, isMuted, readOnly int
	var partJSON string
	err := r.Scan(
		&c.ID, &c.Name, &c.PreviewText, &c.LastMessageID, &c.LastMessageTimestamp,
		&unread, &c.UnreadCount, &isGroup, &isRCS, &isArchived, &isSpam,
		&isPinned, &isMuted, &readOnly, &c.AvatarHexColor, &c.GroupAvatarURL,
		&c.DefaultOutgoingID, &c.SIMNumber, &partJSON, &c.Draft,
	)
	if err != nil {
		return c, err
	}
	c.Unread = unread != 0
	c.IsGroupChat = isGroup != 0
	c.IsRCS = isRCS != 0
	c.IsArchived = isArchived != 0
	c.IsSpam = isSpam != 0
	c.IsPinned = isPinned != 0
	c.IsMuted = isMuted != 0
	c.ReadOnly = readOnly != 0
	if partJSON != "" && partJSON != "null" {
		_ = json.Unmarshal([]byte(partJSON), &c.Participants)
	}
	if c.Participants == nil {
		c.Participants = []protocol.Participant{}
	}
	return c, nil
}

func scanMessage(r rowScanner) (protocol.Message, error) {
	var m protocol.Message
	var isFromMe, isRCS, isSystem int
	var attJSON, reactJSON, replyJSON, linkJSON string
	err := r.Scan(
		&m.ID, &m.TmpID, &m.ConversationID, &m.SenderID, &m.SenderName, &m.SenderNumber,
		&isFromMe, &m.Timestamp, &m.Text, &m.Subject, &m.Status, &m.StatusText,
		&isRCS, &isSystem, &attJSON, &reactJSON, &replyJSON, &linkJSON, &m.OTPCode,
	)
	if err != nil {
		return m, err
	}
	m.IsFromMe = isFromMe != 0
	m.IsRCS = isRCS != 0
	m.IsSystem = isSystem != 0
	if attJSON != "" && attJSON != "null" && attJSON != "[]" {
		_ = json.Unmarshal([]byte(attJSON), &m.Attachments)
	}
	if reactJSON != "" && reactJSON != "null" && reactJSON != "[]" {
		_ = json.Unmarshal([]byte(reactJSON), &m.Reactions)
	}
	if replyJSON != "" {
		var rp protocol.ReplyInfo
		if json.Unmarshal([]byte(replyJSON), &rp) == nil {
			m.ReplyTo = &rp
		}
	}
	if linkJSON != "" {
		var lp protocol.LinkPreview
		if json.Unmarshal([]byte(linkJSON), &lp) == nil {
			m.LinkPreview = &lp
		}
	}
	return m, nil
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func escapeLike(q string) string {
	r := strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`)
	return r.Replace(q)
}

func conversationMatchesQuery(c protocol.Conversation, qLower string) bool {
	if strings.Contains(strings.ToLower(c.Name), qLower) ||
		strings.Contains(strings.ToLower(c.PreviewText), qLower) {
		return true
	}
	for _, p := range c.Participants {
		if strings.Contains(strings.ToLower(p.FullName), qLower) ||
			strings.Contains(strings.ToLower(p.FirstName), qLower) ||
			strings.Contains(strings.ToLower(p.PhoneNumber), qLower) ||
			strings.Contains(strings.ToLower(p.FormattedNumber), qLower) {
			return true
		}
	}
	return false
}

func sanitizeFTSQuery(q string) string {
	// Split on any non-letter/non-digit rune (so apostrophes like "test's" split into "test" + "s",
	// and Unicode letters like "café" are preserved), and quote each token so FTS5 keywords
	// (AND, OR, NOT, NEAR) never cause syntax errors.
	var tokens []string
	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			tokens = append(tokens, `"`+cur.String()+`"*`)
			cur.Reset()
		}
	}
	for _, r := range q {
		if unicode.IsLetter(r) || unicode.IsNumber(r) {
			cur.WriteRune(r)
		} else {
			flush()
		}
	}
	flush()
	return strings.Join(tokens, " ")
}
