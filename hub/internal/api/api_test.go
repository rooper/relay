package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"

	"relay/hub/internal/gm"
	"relay/hub/internal/store"
)

func TestAllowedSource(t *testing.T) {
	cases := map[string]bool{
		"127.0.0.1:5000":           true,
		"127.0.0.2:5000":           true,
		"[::1]:5000":               true,
		"100.101.102.103:5000":     false, // CGNAT/overlay ranges get no plain HTTP
		"[fd7a:115c:a1e0::5]:5000": false,
		"34.1.2.3:5000":            false,
		"192.168.1.10:5000":        false,
		"garbage":                  false,
	}
	for addr, want := range cases {
		if got := allowedSource(addr); got != want {
			t.Errorf("%s: got %v want %v", addr, got, want)
		}
	}
}

func TestGuard(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	srv := &Server{Store: st, GM: gm.New(context.Background(), st, t.TempDir(), zerolog.Nop()), Token: "secret", Log: zerolog.Nop()}
	h := srv.Handler(false)

	do := func(remote, auth string) int {
		r := httptest.NewRequest("GET", "/v1/status", nil)
		r.RemoteAddr = remote
		if auth != "" {
			r.Header.Set("Authorization", auth)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Code
	}
	if c := do("127.0.0.1:1", "Bearer secret"); c != http.StatusOK {
		t.Errorf("loopback + token: %d", c)
	}
	if c := do("127.0.0.1:1", "Bearer nope"); c != http.StatusUnauthorized {
		t.Errorf("wrong token: %d", c)
	}
	if c := do("127.0.0.1:1", ""); c != http.StatusUnauthorized {
		t.Errorf("no token: %d", c)
	}
	if c := do("100.100.1.1:1", "Bearer secret"); c != http.StatusForbidden {
		t.Errorf("non-loopback plain HTTP with token: %d", c)
	}
	if c := do("8.8.8.8:1", "Bearer secret"); c != http.StatusForbidden {
		t.Errorf("public IP with token: %d", c)
	}
	empty := &Server{Store: st, GM: srv.GM, Token: "", Log: zerolog.Nop()}
	r := httptest.NewRequest("GET", "/v1/status", nil)
	r.RemoteAddr = "127.0.0.1:1"
	w := httptest.NewRecorder()
	empty.Handler(false).ServeHTTP(w, r)
	if w.Code != http.StatusUnauthorized {
		t.Errorf("empty server token must reject everything: %d", w.Code)
	}
}

func TestPublicHandlerAndThrottle(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	srv := &Server{Store: st, GM: gm.New(context.Background(), st, t.TempDir(), zerolog.Nop()), Token: "secret", Log: zerolog.Nop()}
	h := srv.Handler(true)
	do := func(remote, auth string) int {
		r := httptest.NewRequest("GET", "/v1/status", nil)
		r.RemoteAddr = remote
		if auth != "" {
			r.Header.Set("Authorization", auth)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Code
	}
	if c := do("8.8.8.8:1", "Bearer secret"); c != http.StatusOK {
		t.Fatalf("public listener with token should allow any IP: %d", c)
	}
	for i := 0; i < throttleMaxFails; i++ {
		if c := do("9.9.9.9:1", "Bearer wrong"); c != http.StatusUnauthorized {
			t.Fatalf("attempt %d: %d", i, c)
		}
	}
	if c := do("9.9.9.9:1", "Bearer wrong"); c != http.StatusTooManyRequests {
		t.Fatalf("blocked IP should get 429: %d", c)
	}
	if c := do("9.9.9.9:1", "Bearer secret"); c != http.StatusOK {
		t.Fatalf("the right token must work from a blocked IP (shared VPN address): %d", c)
	}
	if c := do("8.8.8.8:2", "Bearer secret"); c != http.StatusOK {
		t.Fatalf("other IPs unaffected: %d", c)
	}
}

// Contacts are served from the hub's cache; with no cache and no Google
// connection the request fails visibly instead of returning an empty list.
func TestContacts(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	mgr := gm.New(context.Background(), st, t.TempDir(), zerolog.Nop())
	srv := &Server{Store: st, GM: mgr, Token: "secret", Log: zerolog.Nop()}
	h := srv.Handler(false)
	get := func() *httptest.ResponseRecorder {
		r := httptest.NewRequest("GET", "/v1/contacts", nil)
		r.RemoteAddr = "127.0.0.1:1"
		r.Header.Set("Authorization", "Bearer secret")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	if w := get(); w.Code != http.StatusConflict {
		t.Fatalf("no cache, not connected: got %d %s", w.Code, w.Body.String())
	}
	if err := mgr.SaveContacts(context.Background(), []gm.Contact{{ID: "5", Name: "Avery", Number: "+15550100001"}}, time.Now()); err != nil {
		t.Fatal(err)
	}
	w := get()
	if w.Code != http.StatusOK {
		t.Fatalf("cached: got %d %s", w.Code, w.Body.String())
	}
	var cl gm.ContactList
	if err := json.Unmarshal(w.Body.Bytes(), &cl); err != nil {
		t.Fatal(err)
	}
	if len(cl.Contacts) != 1 || cl.Contacts[0].Name != "Avery" || cl.Error != "" {
		t.Fatalf("unexpected contacts: %+v", cl)
	}
}

// Relay-only actions work without Google; phone actions need the connection;
// unknown actions are rejected.
func TestConversationActions(t *testing.T) {
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	if err := st.UpsertConversation(ctx, &store.Conversation{ID: "c1", Participants: []store.Participant{}}, nil); err != nil {
		t.Fatal(err)
	}
	srv := &Server{Store: st, GM: gm.New(ctx, st, t.TempDir(), zerolog.Nop()), Token: "secret", Log: zerolog.Nop()}
	h := srv.Handler(false)
	post := func(path, body string) int {
		r := httptest.NewRequest("POST", path, strings.NewReader(body))
		r.RemoteAddr = "127.0.0.1:1"
		r.Header.Set("Authorization", "Bearer secret")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Code
	}
	for _, a := range []string{"mark_unread", "pin", "mute"} {
		if c := post("/v1/conversations/c1/action", `{"action":"`+a+`"}`); c != http.StatusOK {
			t.Fatalf("%s: %d", a, c)
		}
	}
	c, _, _ := st.GetConversation(ctx, "c1")
	if !c.Unread || !c.MarkedUnread || !c.Pinned || !c.Muted {
		t.Fatalf("local actions not applied: %+v", c)
	}
	if code := post("/v1/conversations/c1/action", `{"action":"archive"}`); code != http.StatusConflict {
		t.Fatalf("archive without Google: %d", code)
	}
	if code := post("/v1/conversations/c1/action", `{"action":"explode"}`); code != http.StatusBadRequest {
		t.Fatalf("unknown action: %d", code)
	}
	if code := post("/v1/conversations/nope/action", `{"action":"pin"}`); code != http.StatusNotFound {
		t.Fatalf("unknown conversation: %d", code)
	}
	// Marking read clears Relay's mark without needing Google when the phone has it read.
	if code := post("/v1/read", `{"conversation_id":"c1","message_id":"m1"}`); code != http.StatusOK {
		t.Fatalf("read: %d", code)
	}
	if c, _, _ = st.GetConversation(ctx, "c1"); c.Unread || c.MarkedUnread {
		t.Fatalf("read should clear the mark: %+v", c)
	}
}
