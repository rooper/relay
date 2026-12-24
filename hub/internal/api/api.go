// Package api is the hub's HTTP interface for the Mac apps (docs/API.md).
package api

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog"

	"relay/hub/internal/gm"
	"relay/hub/internal/incident"
	"relay/hub/internal/store"
)

type Server struct {
	Store     *store.Store
	GM        *gm.Manager
	Token     string
	Log       zerolog.Logger
	Version   string
	Incidents *incident.Reporter
	mu        sync.Mutex
	subs      map[chan sseEvent]struct{}
	throttle  *authThrottle
}

type sseEvent struct {
	name string
	data []byte
}

// allowedSource reports whether a plain-HTTP request may proceed: loopback
// only. Remote clients use the HTTPS listener.
func allowedSource(remoteAddr string) bool {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = remoteAddr
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// Handler serves the API. public=false (plain HTTP) accepts only loopback
// sources; public=true (the HTTPS listener) accepts any source and throttles
// repeated bad tokens. Both always require the token.
func (s *Server) Handler(public bool) http.Handler {
	s.mu.Lock()
	if s.throttle == nil {
		s.throttle = newAuthThrottle()
	}
	s.mu.Unlock()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/status", s.handleStatus)
	mux.HandleFunc("GET /v1/sync", s.handleSync)
	mux.HandleFunc("GET /v1/events", s.handleEvents)
	mux.HandleFunc("GET /v1/media/{id}/{index}", s.handleMedia)
	mux.HandleFunc("GET /v1/avatar/{id}", s.handleAvatar)
	mux.HandleFunc("POST /v1/send", s.handleSend)
	mux.HandleFunc("POST /v1/send-media", s.handleSendMedia)
	mux.HandleFunc("POST /v1/read", s.handleRead)
	mux.HandleFunc("POST /v1/react", s.handleReact)
	mux.HandleFunc("POST /v1/typing", s.handleTyping)
	mux.HandleFunc("POST /v1/conversations", s.handleConversations)
	mux.HandleFunc("GET /v1/contacts", s.handleContacts)
	mux.HandleFunc("POST /v1/conversations/{id}/action", s.handleConversationAction)
	mux.HandleFunc("POST /v1/messages/{id}/delete", s.handleDeleteMessage)
	mux.HandleFunc("POST /v1/messages/{id}/retry", s.handleRetryMessage)
	mux.HandleFunc("POST /v1/pair/start", s.handlePairStart)
	mux.HandleFunc("POST /v1/pair/google", s.handlePairGoogle)
	mux.HandleFunc("POST /v1/pair/cancel", s.handlePairCancel)
	mux.HandleFunc("POST /v1/unpair", s.handleUnpair)
	mux.HandleFunc("POST /v1/reclaim", s.handleReclaim)
	mux.HandleFunc("POST /v1/resync", s.handleResync)
	mux.HandleFunc("GET /v1/incidents", s.handleIncidents)
	mux.HandleFunc("POST /v1/incidents", s.handleReport)
	return s.guard(mux, public)
}

func (s *Server) guard(next http.Handler, public bool) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !public && !allowedSource(r.RemoteAddr) {
			s.Log.Warn().Str("remote", r.RemoteAddr).Str("path", r.URL.Path).Msg("Rejected non-loopback plain-HTTP request")
			writeErr(w, http.StatusForbidden, errors.New("plain HTTP accepts loopback only; use the hub's HTTPS address"))
			return
		}
		ip := ipOf(r.RemoteAddr)
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if s.Token == "" || subtle.ConstantTimeCompare([]byte(got), []byte(s.Token)) != 1 {
			// The right token always works: others may share its address (VPN, NAT).
			if public && s.throttle.blocked(ip) {
				writeErr(w, http.StatusTooManyRequests, errors.New("too many bad tokens from this address; try again later"))
				return
			}
			if public && s.throttle.fail(ip) {
				s.Log.Info().Str("ip", ip).Msg("Blocking address after repeated bad tokens")
			}
			writeErr(w, http.StatusUnauthorized, errors.New("missing or wrong token"))
			return
		}
		next.ServeHTTP(w, r)
	})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, err error) {
	writeJSON(w, code, map[string]string{"error": err.Error()})
}

func ok(w http.ResponseWriter) { writeJSON(w, http.StatusOK, map[string]bool{"ok": true}) }

// actionErr maps manager errors to HTTP codes.
func actionErr(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, gm.ErrNotConnected), errors.Is(err, gm.ErrAlreadyPaired), errors.Is(err, gm.ErrNotPairing), errors.Is(err, gm.ErrDisabled), errors.Is(err, gm.ErrNotRetryable):
		writeErr(w, http.StatusConflict, err)
	case errors.Is(err, gm.ErrNoConversation), errors.Is(err, store.ErrNotFound), errors.Is(err, gm.ErrNoMedia):
		writeErr(w, http.StatusNotFound, err)
	case errors.Is(err, gm.ErrPhoneRejected):
		writeErr(w, http.StatusBadGateway, err)
	default:
		writeErr(w, http.StatusBadGateway, err)
	}
}

func decode(r *http.Request, v any) error {
	dec := json.NewDecoder(io.LimitReader(r.Body, 1<<20))
	if err := dec.Decode(v); err != nil {
		return fmt.Errorf("bad JSON body: %w", err)
	}
	return nil
}

// ---- status / sync / events ----------------------------------------------

func (s *Server) currentStatus(ctx context.Context) gm.Status {
	st := s.GM.Status()
	st.Version = s.Version
	seq, err := s.Store.CurrentSeq(ctx)
	if err == nil {
		st.Seq = seq
	}
	return st
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.currentStatus(r.Context()))
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request) {
	since, _ := strconv.ParseInt(r.URL.Query().Get("since"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 {
		limit = 500
	}
	if limit > 2000 {
		limit = 2000
	}
	page, err := s.Store.Sync(r.Context(), since, limit)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}
	writeJSON(w, http.StatusOK, page)
}

// Publish sends an event to every connected client.
func (s *Server) Publish(name string, v any) {
	data, err := json.Marshal(v)
	if err != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for ch := range s.subs {
		select {
		case ch <- sseEvent{name, data}:
		default:
			// Slow client: drop this event. A dropped seq event is caught up by
			// the next one or by the client's reconnect sync.
		}
	}
}

func (s *Server) subscribe() chan sseEvent {
	ch := make(chan sseEvent, 256)
	s.mu.Lock()
	if s.subs == nil {
		s.subs = map[chan sseEvent]struct{}{}
	}
	s.subs[ch] = struct{}{}
	s.mu.Unlock()
	return ch
}

func (s *Server) unsubscribe(ch chan sseEvent) {
	s.mu.Lock()
	delete(s.subs, ch)
	s.mu.Unlock()
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	flusher, okf := w.(http.Flusher)
	if !okf {
		writeErr(w, http.StatusInternalServerError, errors.New("streaming unsupported"))
		return
	}
	ch := s.subscribe()
	defer s.unsubscribe(ch)
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	st := s.currentStatus(r.Context())
	sent := st.Seq // highest seq this client has been told about
	hello, _ := json.Marshal(map[string]any{"seq": st.Seq, "status": st})
	fmt.Fprintf(w, "event: hello\ndata: %s\n\n", hello)
	flusher.Flush()

	ping := time.NewTicker(20 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-ping.C:
			// A seq event can be dropped (slow client): repeat it until it's current.
			beat := ": ping\n\n"
			if seq, err := s.Store.CurrentSeq(r.Context()); err == nil && seq > sent {
				beat = fmt.Sprintf("event: seq\ndata: {\"seq\":%d}\n\n", seq)
				sent = seq
			}
			if _, err := io.WriteString(w, beat); err != nil {
				return
			}
			flusher.Flush()
		case ev := <-ch:
			if ev.name == "seq" {
				var v struct{ Seq int64 }
				if json.Unmarshal(ev.data, &v) == nil && v.Seq > sent {
					sent = v.Seq
				}
			}
			if _, err := fmt.Fprintf(w, "event: %s\ndata: %s\n\n", ev.name, ev.data); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

// ---- incidents -------------------------------------------------------------

func (s *Server) handleIncidents(w http.ResponseWriter, r *http.Request) {
	list, err := s.Store.Incidents(r.Context())
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"incidents": list})
}

var buildID = regexp.MustCompile(`^[0-9a-z]{1,20}$`)

func (s *Server) handleReport(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Kind    string `json:"kind"`
		Detail  string `json:"detail"`
		Version string `json:"version"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	if body.Kind == "" {
		writeErr(w, http.StatusBadRequest, errors.New("kind is required"))
		return
	}
	if !buildID.MatchString(body.Version) {
		writeErr(w, http.StatusBadRequest, errors.New("version isn't a build number"))
		return
	}
	if err := s.Incidents.Report(r.Context(), "app", body.Kind, body.Detail, body.Version); err != nil {
		writeErr(w, http.StatusInternalServerError, err)
		return
	}
	ok(w)
}

// ---- media ----------------------------------------------------------------

func (s *Server) handleMedia(w http.ResponseWriter, r *http.Request) {
	index, err := strconv.Atoi(r.PathValue("index"))
	if err != nil {
		writeErr(w, http.StatusBadRequest, errors.New("bad index"))
		return
	}
	thumb := r.URL.Query().Get("thumb") == "1"
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Minute)
	defer cancel()
	data, mime, err := s.GM.Media(ctx, r.PathValue("id"), index, thumb)
	if err != nil {
		actionErr(w, err)
		return
	}
	if mime == "" {
		mime = http.DetectContentType(data)
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=31536000, immutable")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	_, _ = w.Write(data)
}

func (s *Server) handleAvatar(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), time.Minute)
	defer cancel()
	data, err := s.GM.Avatar(ctx, r.PathValue("id"))
	if err != nil {
		actionErr(w, err)
		return
	}
	w.Header().Set("Content-Type", http.DetectContentType(data))
	w.Header().Set("Cache-Control", "private, max-age=86400")
	_, _ = w.Write(data)
}

// ---- actions --------------------------------------------------------------

func (s *Server) handleSend(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ConversationID string `json:"conversation_id"`
		Text           string `json:"text"`
		ReplyToID      string `json:"reply_to_id"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	res, err := s.GM.Send(r.Context(), body.ConversationID, body.Text, body.ReplyToID, nil)
	if err != nil {
		actionErr(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleSendMedia(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 100<<20)
	if err := r.ParseMultipartForm(32 << 20); err != nil {
		writeErr(w, http.StatusBadRequest, fmt.Errorf("bad upload: %w", err))
		return
	}
	file, hdr, err := r.FormFile("file")
	if err != nil {
		writeErr(w, http.StatusBadRequest, fmt.Errorf("missing file: %w", err))
		return
	}
	defer file.Close()
	data, err := io.ReadAll(file)
	if err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	mime := hdr.Header.Get("Content-Type")
	if mime == "" || mime == "application/octet-stream" {
		mime = http.DetectContentType(data)
	}
	res, err := s.GM.Send(r.Context(), r.FormValue("conversation_id"), r.FormValue("text"), "",
		&gm.OutgoingMedia{Data: data, Name: hdr.Filename, Mime: mime})
	if err != nil {
		actionErr(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleRead(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ConversationID string `json:"conversation_id"`
		MessageID      string `json:"message_id"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	if err := s.GM.MarkRead(r.Context(), body.ConversationID, body.MessageID); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleReact(w http.ResponseWriter, r *http.Request) {
	var body struct {
		MessageID string `json:"message_id"`
		Emoji     string `json:"emoji"`
		Action    string `json:"action"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	if err := s.GM.React(r.Context(), body.MessageID, body.Emoji, body.Action); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleTyping(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ConversationID string `json:"conversation_id"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	if err := s.GM.Typing(r.Context(), body.ConversationID); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleConversations(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Numbers []string `json:"numbers"`
		Name    string   `json:"name"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	id, err := s.GM.StartConversation(r.Context(), body.Numbers, strings.TrimSpace(body.Name))
	if err != nil {
		actionErr(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"conversation_id": id})
}

func (s *Server) handleConversationAction(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Action string `json:"action"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Minute)
	defer cancel()
	if err := s.GM.ConversationAction(ctx, r.PathValue("id"), body.Action); err != nil {
		if strings.HasPrefix(err.Error(), "unknown conversation action") {
			writeErr(w, http.StatusBadRequest, err)
			return
		}
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleRetryMessage(w http.ResponseWriter, r *http.Request) {
	if err := s.GM.RetrySend(r.Context(), r.PathValue("id")); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleDeleteMessage(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), time.Minute)
	defer cancel()
	if err := s.GM.DeleteMessage(ctx, r.PathValue("id")); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleContacts(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 90*time.Second)
	defer cancel()
	cl, err := s.GM.Contacts(ctx)
	if err != nil {
		actionErr(w, err)
		return
	}
	writeJSON(w, http.StatusOK, cl)
}

func (s *Server) handlePairStart(w http.ResponseWriter, r *http.Request) {
	if err := s.GM.StartPairing(r.Context()); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handlePairGoogle(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Cookies map[string]string `json:"cookies"`
	}
	if err := decode(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err)
		return
	}
	emoji, err := s.GM.StartGooglePairing(r.Context(), body.Cookies)
	if err != nil {
		var bad gm.ErrBadCookies
		if errors.As(err, &bad) {
			writeErr(w, http.StatusBadRequest, err)
			return
		}
		actionErr(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"emoji": emoji})
}

func (s *Server) handlePairCancel(w http.ResponseWriter, r *http.Request) {
	if err := s.GM.CancelPairing(); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleUnpair(w http.ResponseWriter, r *http.Request) {
	if err := s.GM.Unpair(r.Context()); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleReclaim(w http.ResponseWriter, r *http.Request) {
	if err := s.GM.Reclaim(r.Context()); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}

func (s *Server) handleResync(w http.ResponseWriter, r *http.Request) {
	if err := s.GM.Resync(); err != nil {
		actionErr(w, err)
		return
	}
	ok(w)
}
