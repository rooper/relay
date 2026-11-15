package api

import (
	"net"
	"sync"
	"time"
)

// authThrottle blocks an IP for a while after repeated bad tokens. The token
// is 256 bits so guessing is hopeless anyway; this mostly keeps scanners from
// filling the logs.
type authThrottle struct {
	mu      sync.Mutex
	entries map[string]*throttleEntry
	now     func() time.Time
}

type throttleEntry struct {
	failures     int
	windowStart  time.Time
	blockedUntil time.Time
}

const (
	throttleWindow   = 10 * time.Minute
	throttleMaxFails = 20
	throttleBlockFor = 15 * time.Minute
)

func newAuthThrottle() *authThrottle {
	return &authThrottle{entries: map[string]*throttleEntry{}, now: time.Now}
}

func ipOf(remoteAddr string) string {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		return remoteAddr
	}
	return host
}

func (t *authThrottle) blocked(ip string) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	e := t.entries[ip]
	return e != nil && t.now().Before(e.blockedUntil)
}

// fail records a bad attempt and reports whether this one started a block.
func (t *authThrottle) fail(ip string) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	now := t.now()
	if len(t.entries) > 10000 {
		for k, e := range t.entries {
			if now.Sub(e.windowStart) > throttleWindow && now.After(e.blockedUntil) {
				delete(t.entries, k)
			}
		}
	}
	e := t.entries[ip]
	if e == nil || now.Sub(e.windowStart) > throttleWindow {
		e = &throttleEntry{windowStart: now}
		t.entries[ip] = e
	}
	e.failures++
	if e.failures >= throttleMaxFails && now.After(e.blockedUntil) {
		e.blockedUntil = now.Add(throttleBlockFor)
		return true
	}
	return false
}
