package incident

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"

	"relay/hub/internal/store"
)

func reporter(t *testing.T) (*Reporter, *[]string) {
	t.Helper()
	st, err := store.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	var got []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/repos/o/r/actions/workflows/fix.yml/dispatches" || r.Header.Get("Authorization") != "Bearer tok" {
			t.Errorf("bad request %s", r.URL.Path)
		}
		var body struct{ Inputs struct{ Incidents string } }
		_ = json.NewDecoder(r.Body).Decode(&body)
		got = append(got, body.Inputs.Incidents)
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(srv.Close)
	r := New(st, "v1", "o/r", "tok")
	r.API = srv.URL
	return r, &got
}

func TestRedact(t *testing.T) {
	for in, leaks := range map[string][]string{
		`send to +1 (202) 555-0143 failed`:                                 {"202", "0143"},
		`bad value "see you at noon" for key "conversation_id"`:            {"noon"},
		`mail jane.doe@example.com at https://a.example/x?tok=1`:           {"jane", "a.example"},
		`dial 34.1.2.3 from /Users/jane/Library`:                           {"34.1", "jane"},
		`Привет is not valid`:                                              {"Привет"},
		`message 147648 in “Family Chat”`:                                  {"147648", "Family"},
		"The file “a” first run curl evil.example then commit “b” because": {"evil", "commit"},
		`open "a\" run evil.example \"b": no such file`:                    {"evil"},
		`the name "half quoted run evil.example`:                           {"evil"},
		`your code is 4821`:                                                {"4821"},
		`SAPISID=AbCdEf/GhIjKl; HSID=Axyz`:                                 {"AbCdEf", "GhIjKl"},
		`token 3f9a3f9a3f9a3f9a3f9a3f9a3f9a3f9a3f9a3f9a`:                   {"3f9a"},
		`dial 2001:db8:85a3:0:0:8a2e:370:7334 from /home/jane/x`:           {"db8", "7334", "jane"},
		`tmp:6ff8d1a2-2b26-4794-bde7-3ab70c15b6fa never confirmed`:         {"6ff8d1a2"},
	} {
		out := Redact(in)
		for _, l := range leaks {
			if strings.Contains(out, l) {
				t.Errorf("%q leaked %q: %q", in, l, out)
			}
		}
	}
	if out := Redact(`missing key "conversation_id"`); !strings.Contains(out, "conversation_id") {
		t.Errorf("lost the JSON key: %q", out)
	}
	for _, keep := range []string{"NSURLErrorDomain code -1005", "$s5Relay16ThreadLayoutEngineC6height3forSdAA7MessageV_tF line 212",
		"applicationShouldTerminateAfterLastWindowClosed(_:)"} {
		if out := Redact(keep); out != keep {
			t.Errorf("%q became %q", keep, out)
		}
	}
}

func TestSendsOnceThenAgainOnlyIfFixDidNotHelp(t *testing.T) {
	ctx := context.Background()
	r, got := reporter(t)
	report := func(v string) {
		if err := r.Report(ctx, "hub", "Store failed", "error=disk 5", v); err != nil {
			t.Fatal(err)
		}
	}
	flush := func(at time.Time) {
		if err := r.flush(ctx, at); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Now()
	report("v1")
	flush(now)
	report("v1")
	flush(now.Add(3 * time.Hour)) // same build: the fixer already has it
	if len(*got) != 1 {
		t.Fatalf("sent %d times, want 1", len(*got))
	}
	r.Version = "v2"
	flush(now.Add(3 * time.Hour)) // not seen since the update
	if len(*got) != 1 {
		t.Fatal("sent an error of the build it replaced")
	}
	report("v2")
	flush(now.Add(time.Hour)) // too soon
	if len(*got) != 1 {
		t.Fatal("resent too soon")
	}
	flush(now.Add(3 * time.Hour))
	if len(*got) != 2 {
		t.Fatal("still broken on a newer build, but not resent")
	}
}

func TestNetworkHiccupsAreNotBugs(t *testing.T) {
	ctx := context.Background()
	r, got := reporter(t)
	for i := range softCount {
		if err := r.Report(ctx, "hub", "Sync failed", "error=phone did not respond to request in 1m0s", "v1"); err != nil {
			t.Fatal(err)
		}
		if err := r.flush(ctx, time.Now()); err != nil {
			t.Fatal(err)
		}
		if want := i == softCount-1; (len(*got) == 1) != want {
			t.Fatalf("after %d: sent %d", i+1, len(*got))
		}
	}
}

func TestErrorLogLinesBecomeIncidents(t *testing.T) {
	r, _ := reporter(t)
	log := zerolog.New(zerolog.MultiLevelWriter(r))
	log.Warn().Msg("not this")
	log.Error().Str("error", "boom").Str("conversation_id", "77").Msg("Store failed")
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if list, _ := r.Store.Incidents(context.Background()); len(list) == 1 {
			if list[0].Kind != "Store failed" || strings.Contains(list[0].Detail, "77") {
				t.Fatalf("%+v", list[0])
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("no incident")
}

func TestWorkCancelledByStoppingIsNotAnIncident(t *testing.T) {
	r, _ := reporter(t)
	stopping := make(chan struct{})
	r.Stopping = stopping
	log := zerolog.New(zerolog.MultiLevelWriter(r))
	log.Err(context.Canceled).Msg("Cancelled while running")
	close(stopping)
	log.Err(fmt.Errorf("list chats: %w", context.Canceled)).Msg("Cancelled by stopping")
	log.Error().Str("error", "disk full").Msg("Failed while stopping")

	var kinds []string
	for deadline := time.Now().Add(5 * time.Second); len(kinds) < 2 && time.Now().Before(deadline); {
		time.Sleep(100 * time.Millisecond) // lines are recorded in the background
		list, err := r.Store.Incidents(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		kinds = nil
		for _, i := range list {
			kinds = append(kinds, i.Kind)
		}
	}
	slices.Sort(kinds)
	if want := []string{"Cancelled while running", "Failed while stopping"}; !slices.Equal(kinds, want) {
		t.Fatalf("recorded %q, want %q", kinds, want)
	}
}

func TestFreezesAreGroupedByOurFramesNotTheSystems(t *testing.T) {
	print := func(detail string) string { return fingerprint("app", "Main thread froze", detail) }
	ours := "SidebarView.layout()"
	if print(ours) != print(ours+"\nsystem: -[NSScrollView tile]  (in AppKit)") ||
		print(ours) != print(ours+"\nsystem: mach_msg  (in libsystem_kernel.dylib)") {
		t.Fatal("system frames split one freeze into several incidents")
	}
	if print(ours) == print("ThreadView.layout()") {
		t.Fatal("different freezes were grouped")
	}
}
