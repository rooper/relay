// relay-hub holds the single Google Messages session and serves it to the
// Relay Mac apps.
//
//	relay-hub serve --data /var/lib/relay-hub --tls-listen 0.0.0.0:443
//	relay-hub fingerprint --data /var/lib/relay-hub   (certificate SHA-256 for the app)
//	relay-hub seed  --data ./devdata                  (fake data for app development)
package main

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"relay/hub/internal/api"
	"relay/hub/internal/gm"
	"relay/hub/internal/incident"
	"relay/hub/internal/store"
)

// version is the hub's source revision, set by scripts/release.sh.
var version = "dev"

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "serve":
		serve(os.Args[2:])
	case "seed":
		seed(os.Args[2:])
	case "fingerprint":
		fingerprint(os.Args[2:])
	case "version":
		fmt.Println(version)
	case "inspect":
		inspect(os.Args[2:])
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: relay-hub serve|fingerprint|seed|inspect [flags]")
	os.Exit(2)
}

func newLogger(debug bool, also ...io.Writer) zerolog.Logger {
	level := zerolog.InfoLevel
	if debug {
		level = zerolog.DebugLevel
	}
	out := append([]io.Writer{zerolog.ConsoleWriter{Out: os.Stdout, TimeFormat: time.DateTime, NoColor: true}}, also...)
	return zerolog.New(zerolog.MultiLevelWriter(out...)).
		Level(level).With().Timestamp().Logger()
}

// loadToken returns the API token and where it came from (never the value).
func loadToken(flagToken, dataDir string) (tok, source string, err error) {
	if flagToken != "" {
		return flagToken, "--token", nil
	}
	if t := strings.TrimSpace(os.Getenv("RELAY_TOKEN")); t != "" {
		return t, "$RELAY_TOKEN", nil
	}
	p := filepath.Join(dataDir, "token")
	if b, err := os.ReadFile(p); err == nil {
		t := strings.TrimSpace(string(b))
		if t == "" {
			return "", "", fmt.Errorf("%s is empty", p)
		}
		return t, p, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", "", err
	}
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", "", err
	}
	tok = hex.EncodeToString(buf)
	if err := os.WriteFile(p, []byte(tok+"\n"), 0o600); err != nil {
		return "", "", err
	}
	return tok, "generated " + p, nil
}

func serve(args []string) {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	dataDir := fs.String("data", "./data", "data directory (database, media cache, token)")
	listen := fs.String("listen", "", "plain HTTP listen address, loopback clients only, e.g. 127.0.0.1:8787 (default off)")
	tlsListen := fs.String("tls-listen", "", "HTTPS listen address open to any source, e.g. 0.0.0.0:443 (token still required)")
	token := fs.String("token", "", "API token (default: $RELAY_TOKEN, else <data>/token, generated if missing)")
	noGoogle := fs.Bool("no-google", false, "serve stored data only, never connect to Google (development)")
	debug := fs.Bool("debug", false, "debug logging")
	fs.Parse(args)

	log := newLogger(*debug)
	if *listen == "" && *tlsListen == "" {
		log.Fatal().Msg("Nothing to serve: set --tls-listen (e.g. 0.0.0.0:443) and/or --listen (e.g. 127.0.0.1:8787)")
	}
	if err := os.MkdirAll(*dataDir, 0o700); err != nil {
		log.Fatal().Err(err).Msg("Can't create data dir")
	}
	tok, tokSource, err := loadToken(*token, *dataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("Can't load token")
	}
	log.Info().Str("source", tokSource).Msg("API token loaded")
	st, err := store.Open(*dataDir)
	if err != nil {
		log.Fatal().Err(err).Msg("Can't open database")
	}
	defer st.Close()
	plain := log // for the reporter itself: its lines never become incidents
	reporter := incident.New(st, version, os.Getenv("RELAY_FIXER_REPO"), os.Getenv("RELAY_FIXER_TOKEN"))
	reporter.Log = plain
	log = newLogger(*debug, reporter)

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	reporter.Stopping = ctx.Done()
	mgr := gm.New(ctx, st, *dataDir, log)
	srv := &api.Server{Store: st, GM: mgr, Token: tok, Log: log, Version: version, Incidents: reporter}
	mgr.OnStatus = func(s gm.Status) {
		s.Version = version
		if seq, err := st.CurrentSeq(context.Background()); err == nil {
			s.Seq = seq
		}
		srv.Publish("status", s)
	}
	mgr.OnTyping = func(t gm.TypingEvent) { srv.Publish("typing", t) }
	st.OnChange = func(seq int64) { srv.Publish("seq", map[string]int64{"seq": seq}) }

	if *noGoogle {
		go mgr.RunDisabled(ctx)
	} else {
		go mgr.Run(ctx)
		go reporter.Run(ctx)
	}

	newServer := func(h http.Handler) *http.Server {
		hs := &http.Server{
			Handler:           h,
			ReadHeaderTimeout: 10 * time.Second,
			IdleTimeout:       time.Minute,
			BaseContext:       func(net.Listener) context.Context { return ctx },
			ErrorLog:          stdlog.New(io.Discard, "", 0), // TLS handshake noise from scanners
		}
		go func() {
			<-ctx.Done()
			sctx, scancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer scancel()
			_ = hs.Shutdown(sctx)
		}()
		return hs
	}
	errc := make(chan error, 2)

	log.Info().Bool("no_google", *noGoogle).Str("version", version).Msg("Relay hub starting")
	if *listen != "" {
		ln, err := net.Listen("tcp", *listen)
		if err != nil {
			log.Fatal().Err(err).Msg("Can't listen")
		}
		go func() { errc <- newServer(srv.Handler(false)).Serve(ln) }()
		log.Info().Str("listen", ln.Addr().String()).Msg("Relay hub HTTP running (loopback clients only)")
	}

	if *tlsListen != "" {
		cert, fp, err := api.EnsureCert(*dataDir)
		if err != nil {
			log.Fatal().Err(err).Msg("Can't set up TLS")
		}
		tln, err := net.Listen("tcp", *tlsListen)
		if err != nil {
			log.Fatal().Err(err).Msg("Can't listen for HTTPS")
		}
		tlsLn := tls.NewListener(api.LimitListener(tln), &tls.Config{
			Certificates: []tls.Certificate{cert},
			MinVersion:   tls.VersionTLS12,
			NextProtos:   []string{"h2", "http/1.1"},
		})
		go func() { errc <- newServer(srv.Handler(true)).Serve(tlsLn) }()
		log.Info().Str("listen", tln.Addr().String()).Str("cert_sha256", fp).Msg("Relay hub HTTPS running")
	}

	select {
	case <-ctx.Done():
	case err := <-errc:
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatal().Err(err).Msg("Server failed")
		}
	}
	time.Sleep(200 * time.Millisecond)
	log.Info().Msg("Stopped")
}

// fingerprint prints the SHA-256 of the hub's TLS certificate (creating the
// certificate if it doesn't exist yet). The Mac app pins this value.
func fingerprint(args []string) {
	fs := flag.NewFlagSet("fingerprint", flag.ExitOnError)
	dataDir := fs.String("data", "./data", "data directory")
	fs.Parse(args)
	if err := os.MkdirAll(*dataDir, 0o700); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	_, fp, err := api.EnsureCert(*dataDir)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println(fp)
}
