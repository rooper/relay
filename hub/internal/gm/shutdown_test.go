package gm

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/util/exhttp"
	"google.golang.org/protobuf/proto"

	"relay/hub/internal/store"
)

// fakeGoogle stands in for libgm's HTTP transport. A long poll opens and stays
// silent until it's closed or cancelled; anything else gets an empty reply,
// except the config, which libgm can't do without.
type fakeGoogle struct{ opened, closed chan struct{} }

func (f fakeGoogle) RoundTrip(req *http.Request) (*http.Response, error) {
	if err := req.Context().Err(); err != nil {
		return nil, err
	}
	resp := &http.Response{StatusCode: 200, Request: req, Body: http.NoBody,
		Header: http.Header{"Content-Type": {"application/x-protobuf"}}}
	if strings.HasSuffix(req.URL.Path, "/web/config") {
		b, err := proto.Marshal(&gmproto.Config{ClientVersion: "20260101"})
		if err != nil {
			return nil, err
		}
		resp.Body = io.NopCloser(bytes.NewReader(b))
	}
	if strings.HasSuffix(req.URL.Path, "/ReceiveMessages") {
		r, w := io.Pipe()
		context.AfterFunc(req.Context(), func() { w.CloseWithError(req.Context().Err()) })
		go func() {
			if _, err := w.Write([]byte("[[")); err == nil {
				f.opened <- struct{}{}
			}
		}()
		resp.Body = pollBody{r, f.closed}
	}
	return resp, nil
}

type pollBody struct {
	*io.PipeReader
	closed chan struct{}
}

func (b pollBody) Close() error {
	select {
	case b.closed <- struct{}{}:
	default:
	}
	return b.PipeReader.Close()
}

type logLines struct {
	mu sync.Mutex
	s  string
}

func (l *logLines) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.s += string(p)
	return len(p), nil
}

func (l *logLines) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.s
}

func wait(t *testing.T, what string, c <-chan struct{}) {
	t.Helper()
	select {
	case <-c:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for " + what)
	}
}

// Ending a connection on purpose isn't an error: every hub update used to record one.
func TestStoppingLogsNoErrors(t *testing.T) {
	saved := exhttp.SensibleClientSettings
	t.Cleanup(func() { exhttp.SensibleClientSettings = saved })

	for name, run := range map[string]func(t *testing.T, m *Manager, f fakeGoogle, stop context.CancelFunc){
		"hub stops while paired": func(t *testing.T, m *Manager, f fakeGoogle, stop context.CancelFunc) {
			auth := libgm.NewAuthData()
			auth.TachyonAuthToken, auth.TachyonExpiry = []byte("test"), time.Now().Add(24*time.Hour)
			auth.Browser = &gmproto.Device{}
			raw, err := json.Marshal(auth)
			if err != nil {
				t.Fatal(err)
			}
			if err := m.store.SetKV(context.Background(), kvSession, raw); err != nil {
				t.Fatal(err)
			}
			done := make(chan struct{})
			go func() { m.Run(m.ctx); close(done) }()
			wait(t, "the long poll", f.opened)
			stop()
			wait(t, "Run to return", done)
		},
		"pairing cancelled": func(t *testing.T, m *Manager, f fakeGoogle, _ context.CancelFunc) {
			if err := m.StartPairing(context.Background()); err != nil {
				t.Fatal(err)
			}
			wait(t, "the long poll", f.opened)
			if err := m.CancelPairing(); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			f := fakeGoogle{opened: make(chan struct{}, 10), closed: make(chan struct{}, 1)}
			exhttp.SensibleClientSettings.TransportOverride = func(exhttp.ClientSettings) http.RoundTripper { return f }
			st, err := store.Open(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { st.Close() })
			ctx, stop := context.WithCancel(context.Background())
			defer stop()
			errs := &logLines{}
			run(t, New(ctx, st, t.TempDir(), zerolog.New(errs).Level(zerolog.ErrorLevel)), f, stop)
			wait(t, "the long poll to close", f.closed)
			time.Sleep(100 * time.Millisecond) // for libgm to react
			if got := errs.String(); got != "" {
				t.Errorf("logged errors:\n%s", got)
			}
		})
	}
}
