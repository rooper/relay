// Package store is the hub's SQLite database: the master copy of every
// conversation and message, plus the Google Messages session.
//
// Every row carries a seq. Any write gives the row the next global seq, so a
// client that remembers the highest seq it has applied can ask for everything
// newer and never miss a change.
package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"

	_ "modernc.org/sqlite"
)

type Store struct {
	db *sql.DB
	// One writer at a time: seq assignment and the row write must be atomic.
	mu sync.Mutex
	// Called (outside the lock) after every write with the new seq.
	OnChange func(seq int64)
}

const schema = `
CREATE TABLE IF NOT EXISTS kv (
	key   TEXT PRIMARY KEY,
	value BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS conversations (
	id      TEXT PRIMARY KEY,
	seq     INTEGER NOT NULL,
	last_ts INTEGER NOT NULL DEFAULT 0,
	json    TEXT NOT NULL,
	raw     BLOB,
	backfill_cursor TEXT NOT NULL DEFAULT '',
	backfill_done   INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS conversations_seq ON conversations(seq);
CREATE TABLE IF NOT EXISTS messages (
	id              TEXT PRIMARY KEY,
	seq             INTEGER NOT NULL,
	conversation_id TEXT NOT NULL,
	ts              INTEGER NOT NULL,
	tmp_id          TEXT NOT NULL DEFAULT '',
	json            TEXT NOT NULL,
	raw             BLOB
);
CREATE INDEX IF NOT EXISTS messages_seq ON messages(seq);
CREATE INDEX IF NOT EXISTS messages_conv_ts ON messages(conversation_id, ts);
CREATE INDEX IF NOT EXISTS messages_tmp ON messages(tmp_id) WHERE tmp_id != '';
CREATE TABLE IF NOT EXISTS conv_local (
	id            TEXT PRIMARY KEY,
	marked_unread INTEGER NOT NULL DEFAULT 0,
	pinned        INTEGER,            -- NULL: follow the phone
	muted         INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS incidents (
	fingerprint   TEXT PRIMARY KEY,
	source        TEXT NOT NULL,               -- hub or app
	kind          TEXT NOT NULL,
	detail        TEXT NOT NULL,               -- redacted
	version       TEXT NOT NULL,               -- build that last hit it
	count         INTEGER NOT NULL DEFAULT 0,
	first_at      INTEGER NOT NULL,            -- unix s
	last_at       INTEGER NOT NULL,
	sent_at       INTEGER NOT NULL DEFAULT 0,  -- handed to the fixer
	sent_version  TEXT NOT NULL DEFAULT '',
	sent_count    INTEGER NOT NULL DEFAULT 0
);
`

func Open(dataDir string) (*Store, error) {
	path := filepath.Join(dataDir, "hub.db")
	db, err := sql.Open("sqlite", "file:"+path+"?_pragma=journal_mode(WAL)&_pragma=busy_timeout(10000)&_pragma=synchronous(NORMAL)&_pragma=foreign_keys(ON)&_txlock=immediate")
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}
	db.SetMaxOpenConns(4)
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, fmt.Errorf("create schema: %w", err)
	}
	s := &Store{db: db}
	if err := s.dropEmptyIDs(context.Background()); err != nil {
		db.Close()
		return nil, fmt.Errorf("clean up rows without an ID: %w", err)
	}
	return s, nil
}

// ErrNoID rejects rows without an ID: they'd all overwrite each other.
var ErrNoID = errors.New("row has no ID")

// dropEmptyIDs tombstones the "" rows stored while Google's new message
// format wasn't understood (Nov 2026), so clients drop them too.
func (s *Store) dropEmptyIDs(ctx context.Context) error {
	if err := s.write(ctx, func(tx *sql.Tx, next func() (int64, error)) error {
		err := rewriteConversation(ctx, tx, next, "", func(c *Conversation) error {
			c.Deleted, c.Status = true, "deleted"
			return nil
		})
		if errors.Is(err, ErrNotFound) {
			return nil
		}
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `UPDATE conversations SET backfill_done = 1 WHERE id = ''`)
		return err
	}); err != nil {
		return err
	}
	if err := s.TombstoneMessage(ctx, ""); err != nil && !errors.Is(err, ErrNotFound) {
		return err
	}
	return nil
}

func (s *Store) Close() error { return s.db.Close() }

// ---- key/value -------------------------------------------------------------

var ErrNotFound = errors.New("not found")

func (s *Store) GetKV(ctx context.Context, key string) ([]byte, error) {
	var v []byte
	err := s.db.QueryRowContext(ctx, `SELECT value FROM kv WHERE key = ?`, key).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	return v, err
}

func (s *Store) SetKV(ctx context.Context, key string, value []byte) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO kv (key, value) VALUES (?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value`, key, value)
	return err
}

func (s *Store) DeleteKV(ctx context.Context, key string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM kv WHERE key = ?`, key)
	return err
}

// ---- seq ------------------------------------------------------------------

func (s *Store) CurrentSeq(ctx context.Context) (int64, error) {
	var seq sql.NullInt64
	err := s.db.QueryRowContext(ctx, `SELECT MAX(m) FROM (
		SELECT MAX(seq) AS m FROM conversations UNION ALL SELECT MAX(seq) FROM messages)`).Scan(&seq)
	return seq.Int64, err
}

// nextSeq must be called with s.mu held, inside tx.
func nextSeq(ctx context.Context, tx *sql.Tx) (int64, error) {
	var seq sql.NullInt64
	err := tx.QueryRowContext(ctx, `SELECT MAX(m) FROM (
		SELECT MAX(seq) AS m FROM conversations UNION ALL SELECT MAX(seq) FROM messages)`).Scan(&seq)
	if err != nil {
		return 0, err
	}
	return seq.Int64 + 1, nil
}

// write runs fn in a transaction under the writer lock and fires OnChange
// with the highest seq fn assigned (if any).
func (s *Store) write(ctx context.Context, fn func(tx *sql.Tx, next func() (int64, error)) error) error {
	s.mu.Lock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		s.mu.Unlock()
		return err
	}
	var last int64
	next := func() (int64, error) {
		if last == 0 {
			seq, err := nextSeq(ctx, tx)
			if err != nil {
				return 0, err
			}
			last = seq
			return seq, nil
		}
		last++
		return last, nil
	}
	if err := fn(tx, next); err != nil {
		tx.Rollback()
		s.mu.Unlock()
		return err
	}
	if err := tx.Commit(); err != nil {
		s.mu.Unlock()
		return err
	}
	s.mu.Unlock()
	if last > 0 && s.OnChange != nil {
		s.OnChange(last)
	}
	return nil
}

// ---- conversations --------------------------------------------------------

// UpsertConversation stores c. If the stored JSON is identical, nothing is
// written and no seq is consumed, so repeated syncs don't churn clients.
// ConvLocal is per-conversation state that only Relay knows about.
type ConvLocal struct {
	MarkedUnread bool
	Pinned       *bool // nil: follow the phone
	Muted        bool
}

func loadLocal(ctx context.Context, tx *sql.Tx, id string) (ConvLocal, error) {
	var l ConvLocal
	var pinned sql.NullBool
	err := tx.QueryRowContext(ctx, `SELECT marked_unread, pinned, muted FROM conv_local WHERE id = ?`, id).
		Scan(&l.MarkedUnread, &pinned, &l.Muted)
	if errors.Is(err, sql.ErrNoRows) {
		return l, nil
	}
	if pinned.Valid {
		l.Pinned = &pinned.Bool
	}
	return l, err
}

// applyLocal derives the effective fields from the phone's values and Relay's.
func applyLocal(c *Conversation, l ConvLocal) {
	c.MarkedUnread = l.MarkedUnread
	c.Unread = c.PhoneUnread || l.MarkedUnread
	c.Pinned = c.PhonePinned
	if l.Pinned != nil {
		c.Pinned = *l.Pinned
	}
	c.Muted = l.Muted
}

// UpsertConversation stores c as reported by the phone (c.Unread and
// c.Pinned are the phone's values) merged with Relay's own state.
func (s *Store) UpsertConversation(ctx context.Context, c *Conversation, raw []byte) error {
	if c.ID == "" {
		return ErrNoID
	}
	return s.write(ctx, func(tx *sql.Tx, next func() (int64, error)) error {
		c.PhoneUnread, c.PhonePinned = c.Unread, c.Pinned
		local, err := loadLocal(ctx, tx, c.ID)
		if err != nil {
			return err
		}
		applyLocal(c, local)
		var oldJSON string
		err = tx.QueryRowContext(ctx, `SELECT json FROM conversations WHERE id = ?`, c.ID).Scan(&oldJSON)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		c.Seq = 0
		probe, err := json.Marshal(c)
		if err != nil {
			return err
		}
		if oldJSON != "" {
			var old Conversation
			if json.Unmarshal([]byte(oldJSON), &old) == nil {
				old.Seq = 0
				oldProbe, _ := json.Marshal(&old)
				if string(oldProbe) == string(probe) {
					_, err := tx.ExecContext(ctx, `UPDATE conversations SET raw = ? WHERE id = ?`, raw, c.ID)
					return err
				}
			}
		}
		seq, err := next()
		if err != nil {
			return err
		}
		c.Seq = seq
		data, err := json.Marshal(c)
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `INSERT INTO conversations (id, seq, last_ts, json, raw) VALUES (?, ?, ?, ?, ?)
			ON CONFLICT(id) DO UPDATE SET seq = excluded.seq, last_ts = excluded.last_ts, json = excluded.json, raw = excluded.raw`,
			c.ID, seq, c.LastTS, string(data), raw)
		return err
	})
}

// decodeConversation parses stored JSON. Rows stored before Relay kept its
// own state lack phone_unread/phone_pinned; their effective values are still
// exactly what the phone said.
func decodeConversation(data string) (Conversation, error) {
	var c Conversation
	if err := json.Unmarshal([]byte(data), &c); err != nil {
		return c, err
	}
	if !strings.Contains(data, `"phone_unread"`) {
		c.PhoneUnread, c.PhonePinned = c.Unread, c.Pinned
	}
	return c, nil
}

// rewriteConversation loads a stored conversation, lets fn change it, and
// writes it with a new seq if anything changed. ErrNotFound if it doesn't exist.
func rewriteConversation(ctx context.Context, tx *sql.Tx, next func() (int64, error), id string, fn func(*Conversation) error) error {
	var data string
	err := tx.QueryRowContext(ctx, `SELECT json FROM conversations WHERE id = ?`, id).Scan(&data)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	} else if err != nil {
		return err
	}
	c, err := decodeConversation(data)
	if err != nil {
		return err
	}
	before := c
	before.Participants = nil
	if err := fn(&c); err != nil {
		return err
	}
	after := c
	after.Participants = nil
	b1, _ := json.Marshal(before)
	b2, _ := json.Marshal(after)
	if string(b1) == string(b2) {
		return nil
	}
	seq, err := next()
	if err != nil {
		return err
	}
	c.Seq = seq
	out, err := json.Marshal(&c)
	if err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `UPDATE conversations SET seq = ?, json = ? WHERE id = ?`, seq, string(out), id)
	return err
}

// UpdateLocal changes Relay-only state for a conversation and republishes it.
func (s *Store) UpdateLocal(ctx context.Context, id string, fn func(*ConvLocal)) error {
	return s.write(ctx, func(tx *sql.Tx, next func() (int64, error)) error {
		l, err := loadLocal(ctx, tx, id)
		if err != nil {
			return err
		}
		fn(&l)
		var pinned any
		if l.Pinned != nil {
			pinned = *l.Pinned
		}
		if _, err := tx.ExecContext(ctx, `INSERT INTO conv_local (id, marked_unread, pinned, muted) VALUES (?, ?, ?, ?)
			ON CONFLICT(id) DO UPDATE SET marked_unread = excluded.marked_unread, pinned = excluded.pinned, muted = excluded.muted`,
			id, l.MarkedUnread, pinned, l.Muted); err != nil {
			return err
		}
		return rewriteConversation(ctx, tx, next, id, func(c *Conversation) error {
			applyLocal(c, l)
			return nil
		})
	})
}

// SetConversationStatus records a status change Relay asked the phone for
// (archive, delete, ...) right away; the phone's own update follows.
func (s *Store) SetConversationStatus(ctx context.Context, id, status string) error {
	return s.write(ctx, func(tx *sql.Tx, next func() (int64, error)) error {
		return rewriteConversation(ctx, tx, next, id, func(c *Conversation) error {
			c.Status = status
			c.Deleted = status == "deleted"
			return nil
		})
	})
}

// TombstoneMessage marks a message deleted (it stays as a tombstone so
// clients drop it on their next sync).
func (s *Store) TombstoneMessage(ctx context.Context, id string) error {
	return s.write(ctx, func(tx *sql.Tx, next func() (int64, error)) error {
		var data string
		err := tx.QueryRowContext(ctx, `SELECT json FROM messages WHERE id = ?`, id).Scan(&data)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrNotFound
		} else if err != nil {
			return err
		}
		var m Message
		if err := json.Unmarshal([]byte(data), &m); err != nil {
			return err
		}
		if m.Deleted {
			return nil
		}
		m.Deleted = true
		seq, err := next()
		if err != nil {
			return err
		}
		m.Seq = seq
		out, err := json.Marshal(&m)
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `UPDATE messages SET seq = ?, json = ? WHERE id = ?`, seq, string(out), id)
		return err
	})
}

func (s *Store) GetConversation(ctx context.Context, id string) (*Conversation, []byte, error) {
	var data string
	var raw []byte
	err := s.db.QueryRowContext(ctx, `SELECT json, raw FROM conversations WHERE id = ?`, id).Scan(&data, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil, ErrNotFound
	} else if err != nil {
		return nil, nil, err
	}
	c, err := decodeConversation(data)
	if err != nil {
		return nil, nil, err
	}
	return &c, raw, nil
}

type BackfillState struct {
	ID     string
	LastTS int64
	Cursor string
	Done   bool
}

// BackfillQueue returns conversations whose history isn't fully loaded,
// most recent first.
func (s *Store) BackfillQueue(ctx context.Context) ([]BackfillState, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT id, last_ts, backfill_cursor, backfill_done FROM conversations
		WHERE backfill_done = 0 ORDER BY last_ts DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []BackfillState
	for rows.Next() {
		var b BackfillState
		if err := rows.Scan(&b.ID, &b.LastTS, &b.Cursor, &b.Done); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

func (s *Store) BackfillCounts(ctx context.Context) (total, done int, messages int, err error) {
	err = s.db.QueryRowContext(ctx, `SELECT COUNT(*), COALESCE(SUM(backfill_done), 0) FROM conversations`).Scan(&total, &done)
	if err != nil {
		return
	}
	err = s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM messages WHERE id NOT LIKE 'tmp:%'`).Scan(&messages)
	return
}

// SetBackfill records the paging cursor (not a client-visible change: no seq).
func (s *Store) SetBackfill(ctx context.Context, id, cursor string, done bool) error {
	_, err := s.db.ExecContext(ctx, `UPDATE conversations SET backfill_cursor = ?, backfill_done = ? WHERE id = ?`,
		cursor, done, id)
	return err
}

// ---- messages --------------------------------------------------------------

// UpsertMessage stores m. Identical rewrites consume no seq. If m.TmpID
// matches a pending "tmp:" row, that row is marked deleted in the same
// transaction so clients swap the placeholder for the real message at once.
func (s *Store) UpsertMessage(ctx context.Context, m *Message, raw []byte) (inserted bool, err error) {
	if m.ID == "" || m.ConversationID == "" {
		return false, ErrNoID
	}
	err = s.write(ctx, func(tx *sql.Tx, next func() (int64, error)) error {
		var ins bool
		ins, err := upsertMessageTx(ctx, tx, next, m, raw)
		inserted = ins
		if err != nil {
			return err
		}
		if m.TmpID != "" && m.ID != PendingID(m.TmpID) {
			return tombstonePendingTx(ctx, tx, next, PendingID(m.TmpID))
		}
		return nil
	})
	return
}

func upsertMessageTx(ctx context.Context, tx *sql.Tx, next func() (int64, error), m *Message, raw []byte) (bool, error) {
	var oldJSON string
	err := tx.QueryRowContext(ctx, `SELECT json FROM messages WHERE id = ?`, m.ID).Scan(&oldJSON)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	m.Seq = 0
	if oldJSON != "" {
		var old Message
		if json.Unmarshal([]byte(oldJSON), &old) == nil {
			old.Seq = 0
			a, _ := json.Marshal(&old)
			b, _ := json.Marshal(m)
			if string(a) == string(b) {
				// Nothing clients see changed, so no new seq. Google's message
				// can still differ: a file's download id and key are only there.
				if raw == nil {
					return false, nil
				}
				_, err := tx.ExecContext(ctx, `UPDATE messages SET raw = ? WHERE id = ? AND raw IS NOT ?`, raw, m.ID, raw)
				return false, err
			}
		}
	}
	seq, err := next()
	if err != nil {
		return false, err
	}
	m.Seq = seq
	data, err := json.Marshal(m)
	if err != nil {
		return false, err
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO messages (id, seq, conversation_id, ts, tmp_id, json, raw) VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET seq = excluded.seq, conversation_id = excluded.conversation_id, ts = excluded.ts,
		tmp_id = excluded.tmp_id, json = excluded.json, raw = COALESCE(excluded.raw, messages.raw)`,
		m.ID, seq, m.ConversationID, m.TS, m.TmpID, string(data), raw)
	return oldJSON == "", err
}

func tombstonePendingTx(ctx context.Context, tx *sql.Tx, next func() (int64, error), id string) error {
	var data string
	err := tx.QueryRowContext(ctx, `SELECT json FROM messages WHERE id = ?`, id).Scan(&data)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	} else if err != nil {
		return err
	}
	var m Message
	if err := json.Unmarshal([]byte(data), &m); err != nil {
		return err
	}
	if m.Deleted {
		return nil
	}
	m.Deleted = true
	_, err = upsertMessageTx(ctx, tx, next, &m, nil)
	return err
}

func (s *Store) GetMessage(ctx context.Context, id string) (*Message, []byte, error) {
	var data string
	var raw []byte
	err := s.db.QueryRowContext(ctx, `SELECT json, raw FROM messages WHERE id = ?`, id).Scan(&data, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil, ErrNotFound
	} else if err != nil {
		return nil, nil, err
	}
	var m Message
	if err := json.Unmarshal([]byte(data), &m); err != nil {
		return nil, nil, err
	}
	return &m, raw, nil
}

// HasMessage reports whether a (non-pending) message id is stored.
func (s *Store) HasMessage(ctx context.Context, id string) (bool, error) {
	var n int
	err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM messages WHERE id = ?`, id).Scan(&n)
	return n > 0, err
}

// LatestMessageTS is the newest stored message time in a conversation (0 if none).
func (s *Store) LatestMessageTS(ctx context.Context, convID string) (int64, error) {
	var ts sql.NullInt64
	err := s.db.QueryRowContext(ctx, `SELECT MAX(ts) FROM messages WHERE conversation_id = ? AND id NOT LIKE 'tmp:%'`, convID).Scan(&ts)
	return ts.Int64, err
}

// PendingDownloadConversations lists conversations with messages newer than
// since (unix µs) that the phone hadn't finished downloading when stored.
func (s *Store) PendingDownloadConversations(ctx context.Context, since int64) ([]string, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT DISTINCT conversation_id FROM messages
		WHERE ts > ? AND json LIKE '%"status":"pending_download"%' ORDER BY ts DESC`, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// PendingMessages returns tmp: rows that are not yet resolved.
func (s *Store) PendingMessages(ctx context.Context) ([]*Message, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT json FROM messages WHERE id LIKE 'tmp:%'`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*Message
	for rows.Next() {
		var data string
		if err := rows.Scan(&data); err != nil {
			return nil, err
		}
		var m Message
		if err := json.Unmarshal([]byte(data), &m); err != nil {
			return nil, err
		}
		if !m.Deleted {
			out = append(out, &m)
		}
	}
	return out, rows.Err()
}

// ---- sync -----------------------------------------------------------------

type SyncPage struct {
	Conversations []json.RawMessage `json:"conversations"`
	Messages      []json.RawMessage `json:"messages"`
	Next          int64             `json:"next"`
	More          bool              `json:"more"`
}

// Sync returns up to limit rows (conversations and messages combined) with
// seq > since, in seq order.
func (s *Store) Sync(ctx context.Context, since int64, limit int) (*SyncPage, error) {
	type row struct {
		seq  int64
		conv bool
		data string
	}
	fetch := func(table string, conv bool) ([]row, error) {
		rows, err := s.db.QueryContext(ctx, `SELECT seq, json FROM `+table+` WHERE seq > ? ORDER BY seq LIMIT ?`, since, limit+1)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		var out []row
		for rows.Next() {
			var r row
			r.conv = conv
			if err := rows.Scan(&r.seq, &r.data); err != nil {
				return nil, err
			}
			out = append(out, r)
		}
		return out, rows.Err()
	}
	convs, err := fetch("conversations", true)
	if err != nil {
		return nil, err
	}
	msgs, err := fetch("messages", false)
	if err != nil {
		return nil, err
	}
	page := &SyncPage{Conversations: []json.RawMessage{}, Messages: []json.RawMessage{}, Next: since}
	i, j, taken := 0, 0, 0
	for taken < limit && (i < len(convs) || j < len(msgs)) {
		var r row
		if j >= len(msgs) || (i < len(convs) && convs[i].seq < msgs[j].seq) {
			r = convs[i]
			i++
		} else {
			r = msgs[j]
			j++
		}
		if r.conv {
			page.Conversations = append(page.Conversations, json.RawMessage(r.data))
		} else {
			page.Messages = append(page.Messages, json.RawMessage(r.data))
		}
		page.Next = r.seq
		taken++
	}
	page.More = i < len(convs) || j < len(msgs)
	return page, nil
}
