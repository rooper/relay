package gm

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

// Pacing. Everything here goes through Google's relay to the phone, so the
// hub stays at or below what mautrix-gmessages does by default: history is 100 messages per request, one request every
// 20 s (the bridge's backfill queue batch_size/batch_delay), the phone is
// pinged every 20 min (bridge ping_interval), and after the one-time full
// conversation listing, resyncs only look at the newest page.
const (
	listPageSize       = 75
	listMaxPages       = 40
	listPageDelay      = 3 * time.Second
	historyPageSize    = 100
	backfillDelay      = 20 * time.Second
	gapFillDelay       = 3 * time.Second
	gapFillMaxPages    = 5
	minSyncSpacing     = 2 * time.Minute
	throttleCooldown   = 15 * time.Minute
	googlePingInterval = 20 * time.Minute
	typingGap          = 5 * time.Second
)

// Re-checking messages the phone was still downloading (see downloadLoop).
const (
	downloadWindow     = 3 * 24 * time.Hour
	downloadRecheck    = 15 * time.Minute // first re-check; doubles each time
	downloadRecheckMax = 12 * time.Hour
	downloadMax        = 5 // conversations per round
	downloadPage       = 25
)

// Set once a full conversation listing has finished.
const kvConvListDone = "conv_list_done"

// pacer spaces out history requests from every caller.
type pacer struct {
	mu   sync.Mutex
	last time.Time
}

func (p *pacer) wait(ctx context.Context, gap time.Duration) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if d := gap - time.Since(p.last); d > 0 {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(d):
		}
	}
	p.last = time.Now()
	return nil
}

// syncLoop re-lists conversations and fills gaps when kicked (connect,
// recovery, phone back, stall), never more often than minSyncSpacing.
func (m *Manager) syncLoop(ctx context.Context) {
	var last time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-m.syncKick:
		}
		if !m.connected() {
			continue
		}
		wait := 2 * time.Second // let a burst of kicks collapse into one run
		if d := minSyncSpacing - time.Since(last); d > wait {
			wait = d
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		select {
		case <-m.syncKick:
		default:
		}
		if !m.connected() {
			continue
		}
		last = time.Now()
		if err := m.syncConversations(ctx); err != nil {
			m.log.Err(err).Msg("Conversation sync failed")
			m.setStatus(func(s *Status) { s.Error = "Couldn't sync conversations: " + err.Error() })
		}
	}
}

func (m *Manager) Resync() error {
	if !m.connected() {
		return ErrNotConnected
	}
	m.kickSync()
	return nil
}

func (m *Manager) syncConversations(ctx context.Context) error {
	c := m.cli()
	if c == nil {
		return ErrNotConnected
	}
	// Full listing until one has completed; afterwards the newest page is
	// enough (everything else arrives as live events).
	full := false
	if _, err := m.store.GetKV(ctx, kvConvListDone); errors.Is(err, store.ErrNotFound) {
		full = true
	} else if err != nil {
		return err
	}
	pages := 1
	if full {
		pages = listMaxPages
	}
	var all []*gmproto.Conversation
	for _, folder := range []gmproto.ListConversationsRequest_Folder{
		gmproto.ListConversationsRequest_INBOX,
		gmproto.ListConversationsRequest_ARCHIVE,
	} {
		seen := map[string]bool{}
		var cursor *gmproto.Cursor
		for page := 0; page < pages; page++ {
			if page > 0 {
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(listPageDelay):
				}
			}
			rctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
			resp, err := c.ListConversations(rctx, &gmproto.ListConversationsRequest{
				Count:  listPageSize,
				Folder: folder,
				Cursor: cursor,
			})
			cancel()
			if err != nil {
				return err
			}
			newOnes := 0
			for _, conv := range resp.GetConversations() {
				if seen[conv.GetConversationID()] {
					continue
				}
				seen[conv.GetConversationID()] = true
				newOnes++
				m.storeConversation(ctx, conv)
				all = append(all, conv)
			}
			if len(resp.GetConversations()) < listPageSize || resp.GetCursor() == nil || newOnes == 0 {
				break
			}
			cursor = resp.GetCursor()
		}
	}
	if full {
		if err := m.store.SetKV(ctx, kvConvListDone, []byte(time.Now().UTC().Format(time.RFC3339))); err != nil {
			return err
		}
	}
	m.log.Info().Int("count", len(all)).Bool("full", full).Msg("Synced conversation list")
	m.refreshBackfillCounts(ctx, true)

	// Fill gaps in chats we already have messages for. Chats with nothing
	// stored yet are left to the paced history loader (newest first).
	if reason := m.historyPauseReason(); reason != "" {
		m.log.Info().Str("reason", reason).Msg("Skipping gap fill")
	} else {
		for _, conv := range all {
			latest, err := m.store.LatestMessageTS(ctx, conv.GetConversationID())
			if err != nil {
				return err
			}
			if latest > 0 && conv.GetLastMessageTimestamp() > latest {
				if err := m.fetchRecent(ctx, conv.GetConversationID(), latest); err != nil {
					m.log.Err(err).Str("conversation_id", conv.GetConversationID()).Msg("Gap fill failed")
				}
			}
		}
	}
	m.expireStalePending(ctx)
	return nil
}

// fetchRecent pages backwards from the newest message until it reaches
// messages at or before knownTS.
func (m *Manager) fetchRecent(ctx context.Context, convID string, knownTS int64) error {
	var cursor *gmproto.Cursor
	for page := 0; page < gapFillMaxPages; page++ {
		c := m.cli()
		if c == nil {
			return ErrNotConnected
		}
		if err := m.history.wait(ctx, gapFillDelay); err != nil {
			return err
		}
		rctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
		resp, err := c.FetchMessages(rctx, convID, historyPageSize, cursor)
		cancel()
		if err != nil {
			return err
		}
		oldest := int64(-1)
		for _, msg := range resp.GetMessages() {
			m.storeMessage(ctx, msg)
			if oldest == -1 || msg.GetTimestamp() < oldest {
				oldest = msg.GetTimestamp()
			}
		}
		if len(resp.GetMessages()) < historyPageSize || resp.GetCursor() == nil || oldest <= knownTS {
			return nil
		}
		cursor = resp.GetCursor()
	}
	return nil
}

// ---- history backfill -----------------------------------------------------

type cursorJSON struct {
	ID string `json:"id"`
	TS int64  `json:"ts"`
}

// historyPauseReason says why history loading should wait right now, or "".
func (m *Manager) historyPauseReason() string {
	st := m.Status()
	m.mu.Lock()
	throttled := m.throttled || time.Now().Before(m.throttleResumeAt)
	m.mu.Unlock()
	switch {
	case !m.connected():
		return "not connected to Google"
	case throttled:
		return "Google asked Relay to slow down; resuming later"
	case !st.PhoneResponding:
		return "your phone isn't responding"
	case !st.BrowserActive:
		return "Google Messages is open in another browser"
	case st.PhoneBatteryLow:
		return "your phone's battery is low"
	}
	return ""
}

func (m *Manager) backfillLoop(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(10 * time.Second):
		}
		if reason := m.historyPauseReason(); reason != "" {
			if m.connected() {
				m.setBackfillState(true, reason, "")
			}
			continue
		}
		queue, err := m.store.BackfillQueue(ctx)
		if err != nil {
			m.log.Err(err).Msg("Backfill queue failed")
			continue
		}
		if len(queue) == 0 {
			m.setBackfillState(false, "", "")
			continue
		}
		m.setBackfillState(true, "", "")
		for _, item := range queue {
			if ctx.Err() != nil || m.historyPauseReason() != "" {
				break
			}
			if err := m.backfillConversation(ctx, item.ID, item.Cursor); err != nil {
				m.log.Err(err).Str("conversation_id", item.ID).Msg("Backfill failed")
				m.setBackfillState(true, "", "Loading history failed (retrying in 5 min): "+err.Error())
				// Back off for a while; progress is saved.
				select {
				case <-ctx.Done():
				case <-time.After(5 * time.Minute):
				}
				break
			}
			m.refreshBackfillCounts(ctx, false)
		}
	}
}

func (m *Manager) backfillConversation(ctx context.Context, convID, cursorStr string) error {
	var cursor *gmproto.Cursor
	if cursorStr != "" {
		var cj cursorJSON
		if err := json.Unmarshal([]byte(cursorStr), &cj); err == nil {
			cursor = &gmproto.Cursor{LastItemID: cj.ID, LastItemTimestamp: cj.TS}
		}
	}
	for {
		if reason := m.historyPauseReason(); reason != "" {
			return nil // resume from the saved cursor later
		}
		// One history request every backfillDelay, across all chats.
		if err := m.history.wait(ctx, backfillDelay); err != nil {
			return err
		}
		c := m.cli()
		if c == nil || !m.connected() {
			return ErrNotConnected
		}
		rctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
		resp, err := c.FetchMessages(rctx, convID, historyPageSize, cursor)
		cancel()
		if err != nil {
			return err
		}
		for _, msg := range resp.GetMessages() {
			m.storeMessage(ctx, msg)
		}
		next := resp.GetCursor()
		done := len(resp.GetMessages()) < historyPageSize || next == nil ||
			(cursor != nil && next.GetLastItemID() == cursor.GetLastItemID() && next.GetLastItemTimestamp() == cursor.GetLastItemTimestamp())
		var nextStr string
		if next != nil {
			b, _ := json.Marshal(cursorJSON{ID: next.GetLastItemID(), TS: next.GetLastItemTimestamp()})
			nextStr = string(b)
		}
		if err := m.store.SetBackfill(ctx, convID, nextStr, done); err != nil {
			return err
		}
		m.refreshBackfillCounts(ctx, false)
		if done {
			return nil
		}
		cursor = next
	}
}

func (m *Manager) setBackfillState(running bool, paused, errText string) {
	st := m.Status()
	if st.Backfill.Running == running && st.Backfill.Paused == paused && st.Backfill.Error == errText {
		return
	}
	m.setStatus(func(s *Status) { s.Backfill.Running = running; s.Backfill.Paused = paused; s.Backfill.Error = errText })
}

// refreshBackfillCounts updates progress numbers, emitting at most every 2 s
// unless force is set.
func (m *Manager) refreshBackfillCounts(ctx context.Context, force bool) {
	m.mu.Lock()
	if !force && time.Since(m.lastBFEmit) < 2*time.Second {
		m.mu.Unlock()
		return
	}
	m.lastBFEmit = time.Now()
	m.mu.Unlock()
	total, done, msgs, err := m.store.BackfillCounts(ctx)
	if err != nil {
		m.log.Err(err).Msg("Backfill counts failed")
		return
	}
	m.setStatus(func(s *Status) {
		s.Backfill.ConversationsTotal = total
		s.Backfill.ConversationsDone = done
		s.Backfill.Messages = msgs
	})
}

// downloadLoop re-checks recent messages the phone was still downloading
// (MMS placeholders). The phone's "downloaded" update replaces the message
// under the same id, but it's easily missed (it tends to coincide with the
// phone dropping off), and nothing else would fetch that message again. One
// small newest-page request per conversation, at most every downloadRecheck,
// through the shared history pacer, only while something is pending. A
// message the phone never downloads is re-checked with backoff (15 min,
// 30 min, 1 h … 12 h): about a dozen requests over downloadWindow.
func (m *Manager) downloadLoop(ctx context.Context) {
	type recheck struct {
		next time.Time
		gap  time.Duration
	}
	checked := map[string]recheck{}
	t := time.NewTicker(5 * time.Minute)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		if m.historyPauseReason() != "" {
			continue
		}
		convs, err := m.store.PendingDownloadConversations(ctx, time.Now().Add(-downloadWindow).UnixMicro())
		if err != nil {
			m.log.Err(err).Msg("Failed to list pending downloads")
			continue
		}
		n := 0
		for _, id := range convs {
			if n >= downloadMax {
				break
			}
			r := checked[id]
			if time.Now().Before(r.next) {
				continue
			}
			if r.gap == 0 {
				r.gap = downloadRecheck
			} else if r.gap *= 2; r.gap > downloadRecheckMax {
				r.gap = downloadRecheckMax
			}
			checked[id] = recheck{next: time.Now().Add(r.gap), gap: r.gap}
			n++
			if err := m.refreshNewest(ctx, id); err != nil {
				m.log.Err(err).Str("conversation_id", id).Msg("Re-checking pending download failed")
				break
			}
		}
		if n > 0 {
			m.log.Info().Int("conversations", n).Msg("Re-checked messages the phone was downloading")
		}
	}
}

// refreshNewest re-fetches a conversation's newest messages.
func (m *Manager) refreshNewest(ctx context.Context, convID string) error {
	if err := m.history.wait(ctx, gapFillDelay); err != nil {
		return err
	}
	c := m.cli()
	if c == nil || !m.connected() {
		return ErrNotConnected
	}
	rctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	resp, err := c.FetchMessages(rctx, convID, downloadPage, nil)
	cancel()
	if err != nil {
		return err
	}
	for _, msg := range resp.GetMessages() {
		m.storeMessage(ctx, msg)
	}
	return nil
}
