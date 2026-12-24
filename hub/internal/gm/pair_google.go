package gm

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"go.mau.fi/util/exhttp"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
)

// Cookies Google-account pairing can't work without (same set the bridge
// requires). OSID is for messages.google.com, the rest for .google.com.
var RequiredGoogleCookies = []string{"SID", "HSID", "OSID", "SSID", "APISID", "SAPISID"}

// ErrBadCookies means the sign-in cookies are incomplete; the client should
// sign in again rather than retry.
type ErrBadCookies struct{ Missing string }

func (e ErrBadCookies) Error() string {
	return fmt.Sprintf("the Google sign-in is missing the %s cookie; sign in again", e.Missing)
}

// StartGooglePairing pairs using a Google account session: the hub asks the
// phone to confirm, and the phone shows a choice of emoji. The one to tap is
// published as status.pair_emoji. Returns that emoji.
func (m *Manager) StartGooglePairing(ctx context.Context, cookies map[string]string) (string, error) {
	for _, name := range RequiredGoogleCookies {
		if cookies[name] == "" {
			return "", ErrBadCookies{Missing: name}
		}
	}
	m.mu.Lock()
	if m.disabled {
		m.mu.Unlock()
		return "", ErrDisabled
	}
	if m.client != nil {
		m.mu.Unlock()
		return "", ErrAlreadyPaired
	}
	if old := m.pairing; old != nil {
		// A new sign-in replaces any pairing attempt still running.
		old.cancel()
		m.pairing = nil
	}
	bgCtx, cancel := context.WithCancel(m.ctx)
	ad := libgm.NewAuthData()
	ad.Cookies = make(map[string]string, len(cookies))
	for k, v := range cookies {
		ad.Cookies[k] = v
	}
	c := libgm.NewClient(ad, nil, m.log.With().Str("component", "libgm-gaia").Logger(), exhttp.SensibleClientSettings)
	c.SetEventHandler(func(evt any) {
		m.log.Debug().Type("event_type", evt).Msg("Pre-pairing event")
	})
	p := &pairing{client: c, cancel: cancel}
	m.pairing = p
	m.mu.Unlock()

	fail := func(err error) (string, error) {
		cancel()
		c.Disconnect()
		m.mu.Lock()
		if m.pairing == p {
			m.pairing = nil
		}
		m.mu.Unlock()
		m.setStatus(func(s *Status) { s.State = "unpaired"; s.QRURL = ""; s.PairEmoji = ""; s.Error = err.Error() })
		return "", err
	}

	rctx, rcancel := context.WithTimeout(m.ctx, 90*time.Second)
	defer rcancel()
	if err := c.FetchConfig(rctx); err != nil {
		return fail(fmt.Errorf("couldn't reach Google Messages: %w", err))
	}
	if c.Config.GetDeviceInfo().GetEmail() == "" {
		return fail(errors.New("Google didn't accept this sign-in (no account came back). Sign in with Google again"))
	}
	m.log.Info().Msg("Google sign-in accepted, asking the phone to confirm")
	emoji, sess, err := c.StartGaiaPairing(rctx, untilDisconnect(bgCtx), nil)
	if err != nil {
		var reqErr events.RequestError
		switch {
		case errors.Is(err, libgm.ErrNoDevicesFound):
			return fail(errors.New("no phone with Google Messages was found on this Google account. Turn on Device pairing with your Google account in Google Messages on your phone"))
		case errors.Is(err, libgm.ErrPairingInitTimeout):
			return fail(errors.New("your phone didn't respond. Make sure it's online and Google Messages can run in the background, then try again"))
		case errors.Is(err, events.ErrCallerNoPermission):
			return fail(errors.New("Google refused the pairing request for this account"))
		case errors.As(err, &reqErr) && reqErr.Data != nil:
			return fail(fmt.Errorf("Google rejected the pairing request (%w)", err))
		default:
			return fail(fmt.Errorf("couldn't start pairing: %w", err))
		}
	}
	m.setStatus(func(s *Status) { s.State = "pairing"; s.QRURL = ""; s.PairEmoji = emoji; s.Error = "" })
	go m.finishGooglePairing(bgCtx, p, sess)
	return emoji, nil
}

func (m *Manager) finishGooglePairing(ctx context.Context, p *pairing, sess *libgm.PairingSession) {
	c := p.client
	end := func(errText string) {
		p.cancel()
		m.mu.Lock()
		mine := m.pairing == p
		if mine {
			m.pairing = nil
		}
		m.mu.Unlock()
		if mine {
			m.setStatus(func(s *Status) { s.State = "unpaired"; s.PairEmoji = ""; s.Error = errText })
		}
	}
	_, err := c.FinishGaiaPairing(ctx, sess)
	if err != nil {
		c.Disconnect()
		switch {
		case errors.Is(err, context.Canceled):
			end("") // cancelled from Relay
		case errors.Is(err, libgm.ErrIncorrectEmoji):
			end("The wrong emoji was tapped on your phone. Try again.")
		case errors.Is(err, libgm.ErrPairingCancelled):
			end("Pairing was cancelled on your phone.")
		case errors.Is(err, libgm.ErrPairingTimeout):
			end("Pairing timed out before the emoji was tapped. Try again.")
		default:
			end("Pairing failed: " + err.Error())
		}
		return
	}
	m.log.Info().Str("phone", c.AuthData.Mobile.GetSourceID()).Msg("Paired with Google account")
	auth := c.AuthData
	c.Disconnect()
	c.SetEventHandler(nil)
	raw, err := json.Marshal(auth)
	if err == nil {
		err = m.store.SetKV(m.ctx, kvSession, raw)
	}
	m.mu.Lock()
	if m.pairing == p {
		m.pairing = nil
	}
	m.mu.Unlock()
	if err != nil {
		m.setStatus(func(s *Status) {
			s.State = "error"
			s.PairEmoji = ""
			s.Error = "Paired, but couldn't save the pairing: " + err.Error()
		})
		return
	}
	m.setStatus(func(s *Status) { s.State = "connecting"; s.PairEmoji = ""; s.Error = "" })
	m.connect(m.ctx, auth)
}
