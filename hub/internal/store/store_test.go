package store

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"testing"
)

func open(t *testing.T) *Store {
	t.Helper()
	s, err := Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

func msg(id, conv string, ts int64, text string) *Message {
	return &Message{ID: id, ConversationID: conv, TS: ts, Text: text, Status: "received",
		Attachments: []Attachment{}, Reactions: []Reaction{}}
}

func TestSeqAdvancesOnlyOnChange(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	var fired []int64
	s.OnChange = func(seq int64) { fired = append(fired, seq) }

	if _, err := s.UpsertMessage(ctx, msg("a", "c", 1, "hi"), nil); err != nil {
		t.Fatal(err)
	}
	if _, err := s.UpsertMessage(ctx, msg("a", "c", 1, "hi"), nil); err != nil {
		t.Fatal(err)
	}
	if len(fired) != 1 || fired[0] != 1 {
		t.Fatalf("identical rewrite should not bump seq, fired=%v", fired)
	}
	m := msg("a", "c", 1, "hi")
	m.Reactions = []Reaction{{Emoji: "❤️", ParticipantIDs: []string{"5"}}}
	if _, err := s.UpsertMessage(ctx, m, nil); err != nil {
		t.Fatal(err)
	}
	if len(fired) != 2 || fired[1] != 2 {
		t.Fatalf("change should bump seq to 2, fired=%v", fired)
	}
	conv := &Conversation{ID: "c", Name: "x", Participants: []Participant{}}
	if err := s.UpsertConversation(ctx, conv, nil); err != nil {
		t.Fatal(err)
	}
	if err := s.UpsertConversation(ctx, &Conversation{ID: "c", Name: "x", Participants: []Participant{}}, []byte("raw2")); err != nil {
		t.Fatal(err)
	}
	if len(fired) != 3 {
		t.Fatalf("conversation rewrite with same JSON should not bump, fired=%v", fired)
	}
	if _, raw, _ := s.GetConversation(ctx, "c"); string(raw) != "raw2" {
		t.Fatalf("raw should still be updated, got %q", raw)
	}
}

func TestSyncPagingInterleavesTables(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	for i := 0; i < 5; i++ {
		s.UpsertMessage(ctx, msg(string(rune('a'+i)), "c", int64(i), "m"), nil)
		s.UpsertConversation(ctx, &Conversation{ID: string(rune('A' + i)), Participants: []Participant{}}, nil)
	}
	// 10 rows, seq 1..10 alternating message/conversation.
	var since int64
	var gotC, gotM int
	pages := 0
	for {
		p, err := s.Sync(ctx, since, 3)
		if err != nil {
			t.Fatal(err)
		}
		pages++
		if len(p.Conversations)+len(p.Messages) > 3 {
			t.Fatalf("page too big")
		}
		gotC += len(p.Conversations)
		gotM += len(p.Messages)
		if p.Next <= since && p.More {
			t.Fatalf("next did not advance")
		}
		since = p.Next
		if !p.More {
			break
		}
	}
	if gotC != 5 || gotM != 5 || since != 10 || pages != 4 {
		t.Fatalf("got conv=%d msg=%d next=%d pages=%d", gotC, gotM, since, pages)
	}
	p, _ := s.Sync(ctx, 10, 3)
	if len(p.Messages) != 0 || p.More || p.Next != 10 {
		t.Fatalf("empty tail wrong: %+v", p)
	}
}

func TestEchoTombstonesPending(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	pend := msg(PendingID("u1"), "c", 5, "hello")
	pend.FromMe, pend.Status, pend.TmpID = true, "sending", "u1"
	s.UpsertMessage(ctx, pend, nil)

	real := msg("real1", "c", 6, "hello")
	real.FromMe, real.Status, real.TmpID = true, "sent", "u1"
	if _, err := s.UpsertMessage(ctx, real, []byte("proto")); err != nil {
		t.Fatal(err)
	}
	got, _, err := s.GetMessage(ctx, PendingID("u1"))
	if err != nil {
		t.Fatal(err)
	}
	if !got.Deleted {
		t.Fatal("pending row should be marked deleted after echo")
	}
	p, _ := s.Sync(ctx, 1, 100)
	if len(p.Messages) != 2 {
		t.Fatalf("expected real + tombstone in sync, got %d", len(p.Messages))
	}
	var first Message
	json.Unmarshal(p.Messages[0], &first)
	if first.ID != "real1" {
		t.Fatalf("real message should come first, got %s", first.ID)
	}
	pending, _ := s.PendingMessages(ctx)
	if len(pending) != 0 {
		t.Fatalf("no unresolved pending expected, got %d", len(pending))
	}
	// raw survives a later update without raw
	real.Status = "delivered"
	s.UpsertMessage(ctx, real, nil)
	if _, raw, _ := s.GetMessage(ctx, "real1"); string(raw) != "proto" {
		t.Fatalf("raw lost on update: %q", raw)
	}
}

func TestBackfillQueue(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	s.UpsertConversation(ctx, &Conversation{ID: "old", LastTS: 1, Participants: []Participant{}}, nil)
	s.UpsertConversation(ctx, &Conversation{ID: "new", LastTS: 9, Participants: []Participant{}}, nil)
	q, _ := s.BackfillQueue(ctx)
	if len(q) != 2 || q[0].ID != "new" {
		t.Fatalf("queue should be newest first: %+v", q)
	}
	seqBefore, _ := s.CurrentSeq(ctx)
	s.SetBackfill(ctx, "new", `{"id":"x","ts":3}`, true)
	seqAfter, _ := s.CurrentSeq(ctx)
	if seqBefore != seqAfter {
		t.Fatal("backfill bookkeeping must not bump seq")
	}
	q, _ = s.BackfillQueue(ctx)
	if len(q) != 1 || q[0].ID != "old" {
		t.Fatalf("done conversation should leave the queue: %+v", q)
	}
	total, done, _, _ := s.BackfillCounts(ctx)
	if total != 2 || done != 1 {
		t.Fatalf("counts %d/%d", done, total)
	}
}

// Writes that don't go through write() (SetBackfill, SetKV) must not make a
// concurrent write() transaction fail with SQLITE_BUSY / BUSY_SNAPSHOT; that
// lost real messages during the first post-pairing sync.
func TestConcurrentWritersDontLoseData(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	if err := s.UpsertConversation(ctx, &Conversation{ID: "c", Participants: []Participant{}}, nil); err != nil {
		t.Fatal(err)
	}
	const n = 400
	errs := make(chan error, 3*n)
	done := make(chan struct{})
	for w := 0; w < 3; w++ {
		go func(w int) {
			for i := 0; i < n; i++ {
				var err error
				switch w {
				case 0:
					_, err = s.UpsertMessage(ctx, msg(fmt.Sprintf("m%d", i), "c", int64(i), "x"), nil)
				case 1:
					err = s.SetBackfill(ctx, "c", fmt.Sprintf(`{"id":"%d"}`, i), false)
				case 2:
					err = s.SetKV(ctx, "k", []byte(fmt.Sprint(i)))
				}
				if err != nil {
					errs <- err
				}
			}
			done <- struct{}{}
		}(w)
	}
	for w := 0; w < 3; w++ {
		<-done
	}
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent write failed: %v", err)
	}
	_, _, msgs, err := s.BackfillCounts(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if msgs != n {
		t.Fatalf("stored %d messages, want %d", msgs, n)
	}
}

// Relay-only state (marked unread, pin, mute) survives updates from the
// phone, and the phone's own unread/pinned values still come through.
func TestLocalStateMergesWithPhone(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	get := func() *Conversation {
		c, _, err := s.GetConversation(ctx, "c")
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	if err := s.UpsertConversation(ctx, &Conversation{ID: "c", Participants: []Participant{}}, nil); err != nil {
		t.Fatal(err)
	}
	before := get().Seq
	yes := true
	if err := s.UpdateLocal(ctx, "c", func(l *ConvLocal) { l.MarkedUnread = true; l.Pinned = &yes; l.Muted = true }); err != nil {
		t.Fatal(err)
	}
	c := get()
	if !c.Unread || !c.MarkedUnread || !c.Pinned || !c.Muted || c.PhoneUnread || c.PhonePinned || c.Seq <= before {
		t.Fatalf("after local update: %+v", c)
	}
	// The phone reports the conversation again (read, not pinned): local state stays.
	if err := s.UpsertConversation(ctx, &Conversation{ID: "c", Name: "renamed", Participants: []Participant{}}, nil); err != nil {
		t.Fatal(err)
	}
	c = get()
	if !c.Unread || !c.Pinned || !c.Muted || c.Name != "renamed" {
		t.Fatalf("phone update dropped local state: %+v", c)
	}
	// Clearing the mark and the pin override falls back to the phone's values.
	if err := s.UpdateLocal(ctx, "c", func(l *ConvLocal) { l.MarkedUnread = false; l.Pinned = nil }); err != nil {
		t.Fatal(err)
	}
	if err := s.UpsertConversation(ctx, &Conversation{ID: "c", Name: "renamed", Unread: true, Pinned: true, Participants: []Participant{}}, nil); err != nil {
		t.Fatal(err)
	}
	c = get()
	if !c.Unread || c.MarkedUnread || !c.Pinned || !c.PhoneUnread || !c.PhonePinned {
		t.Fatalf("phone values should show through: %+v", c)
	}
	// Status changes and message tombstones republish with a new seq.
	seq := c.Seq
	if err := s.SetConversationStatus(ctx, "c", "archived"); err != nil {
		t.Fatal(err)
	}
	if c = get(); c.Status != "archived" || c.Seq <= seq {
		t.Fatalf("status: %+v", c)
	}
	if _, err := s.UpsertMessage(ctx, msg("m1", "c", 1, "hi"), nil); err != nil {
		t.Fatal(err)
	}
	if err := s.TombstoneMessage(ctx, "m1"); err != nil {
		t.Fatal(err)
	}
	if m, _, _ := s.GetMessage(ctx, "m1"); m == nil || !m.Deleted {
		t.Fatalf("message not tombstoned: %+v", m)
	}
	if err := s.UpdateLocal(ctx, "missing", func(l *ConvLocal) {}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("unknown conversation: %v", err)
	}
}

// Conversations stored before phone_unread/phone_pinned existed must keep
// their unread and pinned state when Relay first changes something.
func TestLocalUpdateOnLegacyConversation(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	legacy := `{"id":"old","seq":1,"name":"x","unread":true,"pinned":true,"participants":[],"deleted":false}`
	if _, err := s.db.ExecContext(ctx, `INSERT INTO conversations (id, seq, json) VALUES ('old', 1, ?)`, legacy); err != nil {
		t.Fatal(err)
	}
	if err := s.UpdateLocal(ctx, "old", func(l *ConvLocal) { l.Muted = true }); err != nil {
		t.Fatal(err)
	}
	c, _, err := s.GetConversation(ctx, "old")
	if err != nil {
		t.Fatal(err)
	}
	if !c.Unread || !c.Pinned || !c.PhoneUnread || !c.PhonePinned || !c.Muted {
		t.Fatalf("legacy state lost: %+v", c)
	}
}

func TestGetLegacyConversationReportsPhoneState(t *testing.T) {
	ctx := context.Background()
	s := open(t)
	legacy := `{"id":"old","seq":1,"unread":true,"pinned":false,"participants":[],"deleted":false}`
	if _, err := s.db.ExecContext(ctx, `INSERT INTO conversations (id, seq, json) VALUES ('old', 1, ?)`, legacy); err != nil {
		t.Fatal(err)
	}
	c, _, err := s.GetConversation(ctx, "old")
	if err != nil || !c.PhoneUnread {
		t.Fatalf("legacy unread conversation must count as unread on the phone: %+v %v", c, err)
	}
}

func TestPendingDownloadConversations(t *testing.T) {
	s, err := Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	ctx := context.Background()
	put := func(id, conv, status string, ts int64) {
		if _, err := s.UpsertMessage(ctx, &Message{ID: id, ConversationID: conv, TS: ts, Status: status, Reactions: []Reaction{}}, nil); err != nil {
			t.Fatal(err)
		}
	}
	put("m1", "recent", "pending_download", 2000)
	put("m2", "recent", "received", 2100)
	put("m3", "old", "pending_download", 500)
	put("m4", "done", "received", 3000)
	got, err := s.PendingDownloadConversations(ctx, 1000)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0] != "recent" {
		t.Fatalf("got %v, want [recent]", got)
	}
	// Once the phone's update arrives, it's no longer pending.
	put("m1", "recent", "received", 2000)
	if got, _ := s.PendingDownloadConversations(ctx, 1000); len(got) != 0 {
		t.Fatalf("got %v after download, want none", got)
	}
}

func TestEmptyIDRowsAreTombstonedOnOpen(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	s, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.Exec(`INSERT INTO conversations (id, seq, json) VALUES ('', 1, '{"id":"","seq":1,"name":"x"}');
		INSERT INTO messages (id, seq, conversation_id, ts, json) VALUES ('', 2, '', 1, '{"id":"","seq":2}')`); err != nil {
		t.Fatal(err)
	}
	s.Close()
	for range 2 { // the second open must not write again
		if s, err = Open(dir); err != nil {
			t.Fatal(err)
		}
		c, _, err := s.GetConversation(ctx, "")
		if err != nil || !c.Deleted {
			t.Fatalf("conversation: %+v %v", c, err)
		}
		m, _, err := s.GetMessage(ctx, "")
		if err != nil || !m.Deleted {
			t.Fatalf("message: %+v %v", m, err)
		}
		if seq, _ := s.CurrentSeq(ctx); seq != 4 {
			t.Fatalf("seq %d, want 4", seq)
		}
		s.Close()
	}
	s, _ = Open(dir)
	defer s.Close()
	if _, err := s.UpsertMessage(ctx, msg("", "c", 1, "x"), nil); !errors.Is(err, ErrNoID) {
		t.Fatalf("stored a message without an ID: %v", err)
	}
}
