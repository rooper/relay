package gm

import (
	"context"
	"errors"
	"testing"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

func throttleAlert(t gmproto.AlertType) *gmproto.UserAlertEvent {
	return &gmproto.UserAlertEvent{AlertType: t}
}

// Nov 2026: Google never sent PUSH_THROTTLE_ENDED and history stayed paused for a month.
func TestThrottleExpiresWithoutEndAlert(t *testing.T) {
	m, _ := mediaManager(t)
	m.client = m.newClient(nil)
	m.setStatus(func(s *Status) { s.State = "connected" })
	m.handleAlert(throttleAlert(gmproto.AlertType_PUSH_THROTTLE_STARTED))
	if m.historyPauseReason() == "" {
		t.Fatal("throttle ignored")
	}
	m.throttledAt = time.Now().Add(-throttleMax - time.Second)
	if r := m.historyPauseReason(); r != "" {
		t.Fatalf("still paused: %s", r)
	}
}

func TestGapStart(t *testing.T) {
	through := time.UnixMicro(1_000_000_000_000)
	since := through.Add(-syncSlack).UnixMicro()
	late := through.Add(time.Hour).UnixMicro()
	for name, c := range map[string]struct {
		conv, stored, settled int64
		outage                bool
		known                 int64
		missed                bool
	}{
		"up to date":                                   {late, late, 0, false, 0, false},
		"newest message missing":                       {late, 5, 0, false, 5, true},
		"live message hides an older hole":             {late, late, 0, true, since, true},
		"quiet chat after an outage":                   {5, 5, 0, true, 0, false},
		"newest is a reaction the phone never returns": {late, 5, late, true, 0, false},
		"settled chat got a new message":               {late, 5, 7, false, 5, true},
	} {
		known, missed := gapStart(c.conv, c.stored, c.settled, through, c.outage)
		if known != c.known || missed != c.missed {
			t.Errorf("%s: got %d %v", name, known, missed)
		}
	}
}

// Nov 2026: the phone moved IDs to new fields and every row was stored under "".
func TestRowsWithoutIDsAreRefused(t *testing.T) {
	m, st := mediaManager(t)
	ctx := context.Background()
	m.storeConversation(ctx, &gmproto.Conversation{Name: "x"})
	if m.storeMessage(ctx, &gmproto.Message{MessageID: "1"}) {
		t.Fatal("stored a message without a conversation")
	}
	if _, _, err := st.GetConversation(ctx, ""); !errors.Is(err, store.ErrNotFound) {
		t.Fatal("stored a conversation without an ID")
	}
}

func TestSettledChatsSurviveARestart(t *testing.T) {
	m, _ := mediaManager(t)
	ctx := context.Background()
	if got := m.loadSettled(ctx); len(got) != 0 {
		t.Fatalf("fresh store: %v", got)
	}
	if err := m.saveSettled(ctx, map[string]int64{"c1": 7}); err != nil {
		t.Fatal(err)
	}
	if got := m.loadSettled(ctx); got["c1"] != 7 {
		t.Fatalf("got %v", got)
	}
}
