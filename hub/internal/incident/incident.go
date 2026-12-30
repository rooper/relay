// Package incident records what goes wrong on the hub and in the apps, and
// hands new problems to the fixer (.github/workflows/fix.yml).
//
// The fixer runs in a public repo, so every detail is redacted before it's
// stored: no names, numbers, addresses or message text.
package incident

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/rs/zerolog"

	"relay/hub/internal/store"
)

const (
	batchDelay = time.Minute      // let related errors arrive together
	resendGap  = 2 * time.Hour    // time for a fix to ship before "it's back" counts
	maxPerDay  = 5                // fixer runs
	maxDetail  = 6000             // bytes per incident
	softCount  = 25               // times a network hiccup must repeat before it's a bug
	retryGap   = 10 * time.Minute // after GitHub refuses a dispatch
)

// soft matches errors that are normal when the phone or network goes away.
var soft = regexp.MustCompile(`(?i)phone did not respond|deadline exceeded|context canceled|connection reset|timed? ?out|no such host|EOF|not connected|offline|unreachable|HTTP 5\d\d|NSURLErrorDomain|hub connection|could not connect|connection was lost`)

type Reporter struct {
	Store   *store.Store
	Version string // hub build
	Repo    string // owner/name; empty: record only
	Token   string // GitHub token that may start workflows in Repo
	Log     zerolog.Logger
	API     string // tests; default api.github.com
	// Stopping is closed when the hub starts to stop.
	Stopping <-chan struct{}

	kick chan struct{}
}

func New(st *store.Store, version, repo, token string) *Reporter {
	return &Reporter{Store: st, Version: version, Repo: repo, Token: token, API: "https://api.github.com",
		Log: zerolog.Nop(), kick: make(chan struct{}, 1)}
}

// Report records one problem. source is "hub" or "app"; version is the build
// that hit it.
func (r *Reporter) Report(ctx context.Context, source, kind, detail, version string) error {
	kind, detail = clip(Redact(kind), 200), clip(Redact(detail), maxDetail)
	if err := r.Store.RecordIncident(ctx, store.Incident{
		Fingerprint: fingerprint(source, kind, detail), Source: source, Kind: kind, Detail: detail,
		Version: version, LastAt: time.Now().Unix(),
	}); err != nil {
		return err
	}
	select {
	case r.kick <- struct{}{}:
	default:
	}
	return nil
}

// Write receives the hub's own log as JSON lines (a zerolog.LevelWriter):
// every error-level line is an incident, so nothing needs to report twice. The
// exception is work the hub cancelled itself in order to stop.
func (r *Reporter) Write(p []byte) (int, error) { return len(p), nil }

func (r *Reporter) WriteLevel(level zerolog.Level, p []byte) (int, error) {
	if level < zerolog.ErrorLevel || level > zerolog.PanicLevel {
		return len(p), nil
	}
	var line map[string]any
	if err := json.Unmarshal(p, &line); err != nil {
		return len(p), nil
	}
	if e, _ := line["error"].(string); strings.Contains(e, context.Canceled.Error()) {
		select {
		case <-r.Stopping:
			return len(p), nil
		default:
		}
	}
	msg, _ := line["message"].(string)
	detail := ""
	for _, k := range []string{"component", "error", "status"} {
		if v, ok := line[k]; ok {
			detail += fmt.Sprintf("%s=%v\n", k, v)
		}
	}
	go func() { _ = r.Report(context.Background(), "hub", msg, detail, r.Version) }()
	return len(p), nil
}

// due says whether the fixer should see i now: it's new, or it's still
// happening on a build newer than the one it was last sent for.
func due(i store.Incident, now time.Time) bool {
	n := i.Count - i.SentCount
	if n <= 0 || (soft.MatchString(i.Kind+" "+i.Detail) && n < softCount) {
		return false
	}
	if i.SentAt == 0 {
		return true
	}
	// App builds are timestamps, so a Mac that hasn't updated yet doesn't count.
	newer := i.Version != i.SentVersion && (i.Source == "hub" || i.Version > i.SentVersion)
	return newer && now.Unix()-i.SentAt > int64(resendGap.Seconds())
}

// Run sends new incidents to the fixer until ctx ends.
func (r *Reporter) Run(ctx context.Context) {
	if r.Repo == "" || r.Token == "" {
		r.Log.Warn().Msg("No fixer configured (RELAY_FIXER_REPO, RELAY_FIXER_TOKEN): incidents are only recorded")
		return
	}
	for {
		select {
		case <-ctx.Done():
			return
		case <-r.kick:
		case <-time.After(time.Hour):
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(batchDelay):
		}
		if err := r.flush(ctx, time.Now()); err != nil {
			// Warn, not error: an error would itself become an incident.
			r.Log.Warn().Err(err).Msg("Couldn't start the fixer; retrying")
			select {
			case <-ctx.Done():
				return
			case <-time.After(retryGap):
			}
			select {
			case r.kick <- struct{}{}:
			default:
			}
		}
	}
}

func (r *Reporter) flush(ctx context.Context, now time.Time) error {
	all, err := r.Store.Incidents(ctx)
	if err != nil {
		return err
	}
	var batch []store.Incident
	runs := map[int64]bool{}
	size := 0
	for _, i := range all {
		if i.SentAt > now.Add(-24*time.Hour).Unix() {
			runs[i.SentAt] = true
		}
		stale := i.Source == "hub" && i.Version != r.Version      // from a build that's gone; it's recorded again if it recurs
		if !stale && due(i, now) && size+len(i.Detail) < 40_000 { // GitHub takes 64 KB of inputs
			batch = append(batch, i)
			size += len(i.Detail)
		}
	}
	if len(batch) == 0 || len(runs) >= maxPerDay {
		return nil
	}
	if err := r.dispatch(ctx, batch); err != nil {
		return err
	}
	for _, i := range batch {
		if err := r.Store.MarkIncidentSent(ctx, i, now.Unix()); err != nil {
			return err
		}
	}
	r.Log.Info().Int("incidents", len(batch)).Msg("Started the fixer")
	return nil
}

func (r *Reporter) dispatch(ctx context.Context, batch []store.Incident) error {
	list, err := json.MarshalIndent(batch, "", " ")
	if err != nil {
		return err
	}
	body, err := json.Marshal(map[string]any{"ref": "main", "inputs": map[string]string{"incidents": string(list)}})
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		r.API+"/repos/"+r.Repo+"/actions/workflows/fix.yml/dispatches", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+r.Token)
	req.Header.Set("Accept", "application/vnd.github+json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 500))
		return fmt.Errorf("GitHub: HTTP %d: %s", resp.StatusCode, b)
	}
	return nil
}

var redactions = []struct {
	re   *regexp.Regexp
	with string
}{
	{regexp.MustCompile(`\b[0-9a-fA-F]{8}-[0-9a-fA-F-]{20,}\b`), "<id>"},
	{regexp.MustCompile(`[\w.+-]+@[\w-]+\.[\w.-]+`), "<email>"},
	{regexp.MustCompile(`(https?://)[^\s"'<>)]+`), "$1<url>"},
	{regexp.MustCompile(`/(Users|home)/[^/\s]+`), "/$1/<user>"},
	{regexp.MustCompile(`\b\w+=[^\s;,]*[/+=;][^\s,]*`), "<value>"},
	{regexp.MustCompile(`\b[0-9a-fA-F]{24,}\b`), "<hex>"},
	{regexp.MustCompile(`\b[0-9a-fA-F]{0,4}(:[0-9a-fA-F]{0,4}){3,7}\b`), "<ip>"},
	{regexp.MustCompile(`\b\d{1,3}(\.\d{1,3}){3}\b`), "<ip>"},
	{regexp.MustCompile(`\+?\(?\d[\d ().-]{5,}\d`), "<number>"},
	{regexp.MustCompile(`(^|[^-\d])\d{4,}`), "$1<number>"}, // keeps error codes like -1005
	{regexp.MustCompile(`[^\x00-\x7F…’“”—–·]+`), "<text>"},
}

// Quoted text may be a message or a name; a lone identifier (a JSON key) isn't.
var (
	// Curly quotes: first to last on the line, as the quoted text can contain some itself.
	quoted = regexp.MustCompile(`"(\\.|[^"\\\n])*"|“.*”`)
	ident  = regexp.MustCompile(`^"[a-zA-Z]+[_A-Z][A-Za-z_]*"$|^"(id|seq|ts|text|name|status|json|kind)"$`)
)

var long = regexp.MustCompile(`\$?[A-Za-z0-9_-]{40,}`)

var strayQuote = regexp.MustCompile(`[“”„«»].*|"[^"\n]*$`)

// Redact removes anything that could identify people or quote messages.
func Redact(s string) string {
	s = quoted.ReplaceAllStringFunc(s, func(q string) string {
		if ident.MatchString(q) {
			return q
		}
		return "<text>"
	})
	// A quote without a partner: where the quoted text ends is a guess, so the line ends here.
	s = strayQuote.ReplaceAllString(s, "<text>")
	s = long.ReplaceAllStringFunc(s, func(t string) string {
		if strings.HasPrefix(t, "$") || !strings.ContainsAny(t, "0123456789") {
			return t // a mangled symbol, or a long function name
		}
		return "<token>"
	})
	for _, r := range redactions {
		s = r.re.ReplaceAllString(s, r.with)
	}
	return strings.TrimSpace(s)
}

var volatile = regexp.MustCompile(`0x[0-9a-fA-F]+|\d+`)

// fingerprint groups occurrences: the kind and the first lines of the detail,
// without numbers. A freeze's "system: " lines differ between samples of the
// same freeze, so they don't count.
func fingerprint(source, kind, detail string) string {
	lines := slices.DeleteFunc(strings.Split(detail, "\n"), func(l string) bool { return strings.HasPrefix(l, "system: ") })
	if len(lines) > 5 {
		lines = lines[:5]
	}
	key := volatile.ReplaceAllString(source+"|"+kind+"|"+strings.Join(lines, "|"), "#")
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:6])
}

func clip(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return strings.ToValidUTF8(s[:n], "") + "…"
}
