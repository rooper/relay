// Package gm owns the single Google Messages session: pairing, staying
// connected, writing every conversation/message into the store, history
// backfill, and outgoing actions.
package gm

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/exhttp"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"relay/hub/internal/store"
)

const kvSession = "gm_session"

var (
	ErrNotConnected   = errors.New("not connected to Google Messages")
	ErrAlreadyPaired  = errors.New("a phone is already paired; unpair it first")
	ErrNotPairing     = errors.New("pairing is not in progress")
	ErrNoConversation = errors.New("conversation not found")
)

type BackfillStatus struct {
	Running            bool `json:"running"`
	ConversationsTotal int  `json:"conversations_total"`
	ConversationsDone  int  `json:"conversations_done"`
	Messages           int  `json:"messages"`
	// Paused says why loading is waiting (phone offline, battery low, ...);
	// Error is a real failure.
	Paused string `json:"paused"`
	Error  string `json:"error"`
}

type Status struct {
	State                 string         `json:"state"`
	Error                 string         `json:"error"`
	QRURL                 string         `json:"qr_url"`
	PairEmoji             string         `json:"pair_emoji"`
	PhoneResponding       bool           `json:"phone_responding"`
	BrowserActive         bool           `json:"browser_active"`
	BrowserInactiveReason string         `json:"browser_inactive_reason"`
	PhoneBatteryLow       bool           `json:"phone_battery_low"`
	Backfill              BackfillStatus `json:"backfill"`
	Seq                   int64          `json:"seq"`
	Version               string         `json:"version"` // hub build
}

type TypingEvent struct {
	ConversationID string `json:"conversation_id"`
	ParticipantID  string `json:"participant_id"`
	Typing         bool   `json:"typing"`
}

type Manager struct {
	store   *store.Store
	log     zerolog.Logger
	dataDir string

	OnStatus func(Status)
	OnTyping func(TypingEvent)

	mu      sync.Mutex
	ctx     context.Context
	client  *libgm.Client
	status  Status
	sims    map[string]*gmproto.SIMCard // by SIM participant id
	selfIDs map[string]bool
	pairing *pairing

	disabled   bool     // --no-google: never contact Google
	convCtx    sync.Map // conversation id -> ConvContext
	evQueue    chan any
	syncKick   chan struct{}
	retryWait  time.Duration
	lastBFEmit time.Time

	history          pacer // spaces out every history request to Google
	throttled        bool  // Google sent PUSH_THROTTLE_STARTED and no END yet
	throttledAt      time.Time
	outage           bool      // events may have been missed since the last complete sync
	throttleResumeAt time.Time // after PUSH_THROTTLE_ENDED, wait until this
	avatarQ          chan avatarReq
	lastTyping       map[string]time.Time
	contactsMu       sync.Mutex
	sendStarted      map[string]time.Time // pending id -> last (re)send start
}

type pairing struct {
	client  *libgm.Client
	cancel  context.CancelFunc
	success chan *gmproto.PairedData
}

func New(ctx context.Context, st *store.Store, dataDir string, log zerolog.Logger) *Manager {
	return &Manager{
		ctx:         ctx,
		store:       st,
		log:         log,
		dataDir:     dataDir,
		sims:        map[string]*gmproto.SIMCard{},
		selfIDs:     map[string]bool{},
		evQueue:     make(chan any, 20000),
		syncKick:    make(chan struct{}, 1),
		avatarQ:     make(chan avatarReq, 256),
		lastTyping:  map[string]time.Time{},
		sendStarted: map[string]time.Time{},
		outage:      true, // whatever arrived while the hub was down
		status:      Status{State: "connecting", PhoneResponding: true, BrowserActive: true},
	}
}

// ---- status ---------------------------------------------------------------

func (m *Manager) Status() Status {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

func (m *Manager) setStatus(fn func(s *Status)) {
	m.mu.Lock()
	fn(&m.status)
	s := m.status
	m.mu.Unlock()
	if m.OnStatus != nil {
		m.OnStatus(s)
	}
}

func (m *Manager) cli() *libgm.Client {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.client
}

func (m *Manager) connected() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.client != nil && m.status.State == "connected"
}

// ---- lifecycle ------------------------------------------------------------

// Run starts the manager and blocks until ctx is cancelled.
func (m *Manager) Run(ctx context.Context) {
	go m.eventWorker(ctx)
	go m.syncLoop(ctx)
	go m.backfillLoop(ctx)
	go m.avatarLoop(ctx)
	go m.pendingLoop(ctx)
	go m.downloadLoop(ctx)
	m.refreshBackfillCounts(ctx, true)

	auth, err := m.loadSession(ctx)
	if err != nil {
		m.setStatus(func(s *Status) { s.State = "error"; s.Error = "Couldn't read saved pairing: " + err.Error() })
	} else if auth == nil {
		m.setStatus(func(s *Status) { s.State = "unpaired"; s.Error = "" })
	} else {
		m.connect(ctx, auth)
	}
	save := time.NewTicker(10 * time.Minute)
	defer save.Stop()
	for {
		select {
		case <-ctx.Done():
			m.saveSession(context.Background())
			if c := m.cli(); c != nil {
				c.Disconnect()
			}
			return
		case <-save.C:
			// Google rotates cookies on responses; keep the stored copy fresh.
			m.saveSession(ctx)
		}
	}
}

// RunDisabled serves stored data without connecting to Google (development).
func (m *Manager) RunDisabled(ctx context.Context) {
	m.mu.Lock()
	m.disabled = true
	m.mu.Unlock()
	m.setStatus(func(s *Status) {
		s.State = "error"
		s.Error = "Google connection disabled (hub started with --no-google)"
	})
	m.refreshBackfillCounts(ctx, true)
	<-ctx.Done()
}

func (m *Manager) loadSession(ctx context.Context) (*libgm.AuthData, error) {
	data, err := m.store.GetKV(ctx, kvSession)
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	var auth libgm.AuthData
	if err := json.Unmarshal(data, &auth); err != nil {
		return nil, err
	}
	return &auth, nil
}

func (m *Manager) saveSession(ctx context.Context) {
	c := m.cli()
	if c == nil || c.AuthData == nil {
		return
	}
	data, err := json.Marshal(c.AuthData)
	if err != nil {
		m.log.Err(err).Msg("Failed to marshal session")
		return
	}
	if err := m.store.SetKV(ctx, kvSession, data); err != nil {
		m.log.Err(err).Msg("Failed to save session")
	}
}

func (m *Manager) newClient(auth *libgm.AuthData) *libgm.Client {
	c := libgm.NewClient(auth, nil, m.log.With().Str("component", "libgm").Logger(), exhttp.SensibleClientSettings)
	c.SetEventHandler(m.handleEvent)
	c.SetPingInterval(googlePingInterval) // bridge default; libgm's own default is every minute
	return c
}

func (m *Manager) connect(ctx context.Context, auth *libgm.AuthData) {
	c := m.newClient(auth)
	m.mu.Lock()
	m.client = c
	m.mu.Unlock()
	m.setStatus(func(s *Status) {
		s.State = "connecting"
		s.Error = ""
		s.QRURL = ""
		s.PhoneResponding = true
		s.BrowserActive = true
		s.BrowserInactiveReason = ""
	})
	go func() {
		if err := c.FetchConfig(ctx); err != nil {
			m.log.Warn().Err(err).Msg("Failed to fetch config (continuing)")
		} else if auth.IsGoogleAccount() && c.Config.GetDeviceInfo().GetEmail() == "" {
			m.dropSession(ctx, "Google signed Relay out (its sign-in expired or was revoked). Sign in with Google again.")
			return
		}
		if ctx.Err() != nil {
			return // the hub is stopping
		}
		err := c.Connect(untilDisconnect(ctx))
		if err == nil {
			m.mu.Lock()
			m.retryWait = 0
			m.mu.Unlock()
			m.watchConfirm(ctx, c)
			return
		}
		m.log.Err(err).Msg("Connect failed")
		if isCredentialError(err) {
			m.dropSession(ctx, "Google rejected the saved pairing ("+err.Error()+"). Pair your phone again.")
			return
		}
		m.setStatus(func(s *Status) { s.State = "error"; s.Error = "Couldn't connect to Google Messages: " + err.Error() })
		m.scheduleReconnect(ctx, c)
	}()
}

// untilDisconnect is the context for libgm's long polls. libgm can't tell a
// cancelled request from a failed one, and logs an error. So a long poll isn't
// cancelled along with the hub or a pairing attempt: Disconnect ends it.
func untilDisconnect(ctx context.Context) context.Context {
	return context.WithoutCancel(ctx)
}

// watchConfirm surfaces a clear error if Google never confirms the session
// (no BROWSER_ACTIVE) within a minute of connecting.
func (m *Manager) watchConfirm(ctx context.Context, c *libgm.Client) {
	go func() {
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Minute):
		}
		if m.cli() != c {
			return
		}
		if st := m.Status(); st.State == "connecting" && st.Error == "" {
			m.setStatus(func(s *Status) {
				s.Error = "Connected to Google, but your phone hasn't confirmed the session yet. Check that the phone is online and Google Messages isn't restricted by battery saving."
			})
		}
	}()
}

func (m *Manager) scheduleReconnect(ctx context.Context, c *libgm.Client) {
	m.mu.Lock()
	if m.retryWait == 0 {
		m.retryWait = 5 * time.Second
	} else if m.retryWait < 5*time.Minute {
		m.retryWait *= 2
	}
	wait := m.retryWait
	m.mu.Unlock()
	go func() {
		select {
		case <-ctx.Done():
		case <-time.After(wait):
			if m.cli() != c {
				return
			}
			auth, err := m.loadSession(ctx)
			if err != nil || auth == nil {
				return
			}
			c.SetEventHandler(nil)
			c.Disconnect()
			m.connect(ctx, auth)
		}
	}()
}

func isCredentialError(err error) bool {
	return errors.Is(err, events.ErrInvalidCredentials) ||
		errors.Is(err, events.ErrRequestedEntityNotFound) ||
		errors.Is(err, events.ErrCallerNoPermission)
}

// dropSession forgets the pairing (history stays) and reports why.
func (m *Manager) dropSession(ctx context.Context, why string) {
	m.mu.Lock()
	c := m.client
	m.client = nil
	m.mu.Unlock()
	if c != nil {
		c.SetEventHandler(nil)
		c.Disconnect()
	}
	if err := m.store.DeleteKV(ctx, kvSession); err != nil {
		m.log.Err(err).Msg("Failed to delete session")
	}
	m.setStatus(func(s *Status) {
		s.State = "unpaired"
		s.Error = why
		s.QRURL = ""
		s.PairEmoji = ""
		s.BrowserActive = true
		s.BrowserInactiveReason = ""
		s.PhoneResponding = true
	})
}

// ---- pairing --------------------------------------------------------------

const qrRefreshEvery = 30 * time.Second
const qrMaxRefreshes = 6

var ErrDisabled = errors.New("Google connection disabled (hub started with --no-google)")

func (m *Manager) StartPairing(ctx context.Context) error {
	m.mu.Lock()
	if m.disabled {
		m.mu.Unlock()
		return ErrDisabled
	}
	if m.client != nil {
		m.mu.Unlock()
		return ErrAlreadyPaired
	}
	if m.pairing != nil {
		m.mu.Unlock()
		return nil
	}
	pctx, cancel := context.WithCancel(m.ctx)
	p := &pairing{cancel: cancel, success: make(chan *gmproto.PairedData, 1)}
	p.client = libgm.NewClient(libgm.NewAuthData(), nil, m.log.With().Str("component", "libgm-pair").Logger(), exhttp.SensibleClientSettings)
	p.client.SetEventHandler(func(evt any) {
		m.log.Debug().Type("event_type", evt).Msg("Pre-pairing event")
	})
	cb := func(data *gmproto.PairedData) { p.success <- data }
	p.client.PairCallback.Store(&cb)
	m.pairing = p
	m.mu.Unlock()

	fail := func(err error) error {
		cancel()
		m.mu.Lock()
		m.pairing = nil
		m.mu.Unlock()
		m.setStatus(func(s *Status) { s.State = "unpaired"; s.QRURL = ""; s.Error = "Pairing failed: " + err.Error() })
		return err
	}
	if err := p.client.FetchConfig(ctx); err != nil {
		return fail(fmt.Errorf("fetch config: %w", err))
	}
	qr, err := p.client.StartLogin(untilDisconnect(pctx))
	if err != nil {
		p.client.Disconnect() // the long poll may already be running
		return fail(fmt.Errorf("start login: %w", err))
	}
	m.setStatus(func(s *Status) { s.State = "pairing"; s.QRURL = qr; s.Error = "" })
	go m.pairingLoop(pctx, p)
	return nil
}

func (m *Manager) pairingLoop(ctx context.Context, p *pairing) {
	end := func(state, errText string) {
		p.cancel()
		m.mu.Lock()
		if m.pairing == p {
			m.pairing = nil
		}
		m.mu.Unlock()
		if state != "" {
			m.setStatus(func(s *Status) { s.State = state; s.QRURL = ""; s.Error = errText })
		}
	}
	refreshes := 0
	timer := time.NewTimer(qrRefreshEvery)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			p.client.Disconnect()
			end("", "")
			return
		case data := <-p.success:
			m.log.Info().Str("phone_id", data.GetMobile().GetSourceID()).Msg("Paired")
			auth := p.client.AuthData
			p.client.Disconnect()
			p.client.SetEventHandler(nil)
			raw, err := json.Marshal(auth)
			if err == nil {
				err = m.store.SetKV(m.ctx, kvSession, raw)
			}
			if err != nil {
				end("error", "Paired, but couldn't save the pairing: "+err.Error())
				return
			}
			end("", "")
			m.setStatus(func(s *Status) { s.State = "connecting"; s.QRURL = ""; s.Error = "" })
			// Let the phone save the pairing before reconnecting, or it unpairs us.
			time.Sleep(2 * time.Second)
			m.connect(m.ctx, auth)
			return
		case <-timer.C:
			refreshes++
			if refreshes > qrMaxRefreshes {
				p.client.Disconnect()
				end("unpaired", "The QR code expired before it was scanned. Try again.")
				return
			}
			qr, err := p.client.RefreshPhoneRelay()
			if err != nil {
				p.client.Disconnect()
				end("unpaired", "Couldn't refresh the QR code: "+err.Error())
				return
			}
			m.setStatus(func(s *Status) { s.QRURL = qr })
			timer.Reset(qrRefreshEvery)
		}
	}
}

func (m *Manager) CancelPairing() error {
	m.mu.Lock()
	p := m.pairing
	m.mu.Unlock()
	if p == nil {
		return ErrNotPairing
	}
	p.cancel()
	m.setStatus(func(s *Status) { s.State = "unpaired"; s.QRURL = ""; s.PairEmoji = ""; s.Error = "" })
	return nil
}

func (m *Manager) Unpair(ctx context.Context) error {
	c := m.cli()
	if c == nil {
		return ErrNotConnected
	}
	if err := c.Unpair(ctx); err != nil {
		m.log.Err(err).Msg("Unpair request failed")
		m.dropSession(ctx, "Unpaired here, but telling Google failed ("+err.Error()+"). Remove Relay under Device pairing on your phone.")
		return nil
	}
	m.dropSession(ctx, "")
	return nil
}

func (m *Manager) Reclaim(ctx context.Context) error {
	c := m.cli()
	if c == nil {
		return ErrNotConnected
	}
	if err := c.SetActiveSession(ctx); err != nil {
		return err
	}
	return nil
}

// ---- events ---------------------------------------------------------------

// handleEvent is called synchronously by libgm and must not block.
func (m *Manager) handleEvent(evt any) {
	select {
	case m.evQueue <- evt:
	default:
		m.log.Warn().Msg("Event queue full, events may be processed out of order")
		go func() { m.evQueue <- evt }()
	}
}

func (m *Manager) kickSync() {
	select {
	case m.syncKick <- struct{}{}:
	default:
	}
}

func (m *Manager) eventWorker(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case evt := <-m.evQueue:
			m.processEvent(ctx, evt)
		}
	}
}

func (m *Manager) processEvent(ctx context.Context, rawEvt any) {
	switch evt := rawEvt.(type) {
	case *gmproto.Conversation:
		m.storeConversation(ctx, evt)
	case *libgm.WrappedMessage:
		m.storeMessage(ctx, evt.Message)
	case *gmproto.TypingData:
		m.handleTyping(ctx, evt)
	case *gmproto.UserAlertEvent:
		m.handleAlert(evt)
	case *gmproto.Settings:
		m.handleSettings(evt)
	case *events.ListenFatalError:
		m.log.Err(evt.Error).Msg("Listen fatal error")
		if isCredentialError(evt.Error) {
			go m.dropSession(ctx, "Google Messages ended the pairing ("+evt.Error.Error()+"). Pair your phone again.")
		} else {
			m.setStatus(func(s *Status) { s.State = "error"; s.Error = "Lost the connection to Google: " + evt.Error.Error() })
			if c := m.cli(); c != nil {
				m.scheduleReconnect(ctx, c)
			}
		}
	case *events.ListenTemporaryError:
		m.setStatus(func(s *Status) {
			s.State = "connecting"
			s.Error = "Connection to Google interrupted, retrying: " + evt.Error.Error()
		})
	case *events.ListenRecovered:
		m.markOutage()
		m.setStatus(func(s *Status) { s.State = "connected"; s.Error = "" })
		m.kickSync()
	case *events.PhoneNotResponding:
		m.setStatus(func(s *Status) { s.PhoneResponding = false })
	case *events.PhoneRespondingAgain:
		m.markOutage()
		m.setStatus(func(s *Status) { s.PhoneResponding = true })
		m.kickSync()
	case *events.PingFailed:
		if errors.Is(evt.Error, events.ErrRequestedEntityNotFound) {
			go m.dropSession(ctx, "Your phone unpaired Relay. Pair it again.")
		} else if evt.ErrorCount > 1 {
			m.setStatus(func(s *Status) { s.Error = "Can't reach your phone: " + evt.Error.Error() })
		}
	case *events.HackySetActiveMayFail:
		go func() {
			time.Sleep(7 * time.Second)
			if c := m.cli(); c != nil {
				if err := c.SetActiveSession(ctx); err != nil {
					m.log.Err(err).Msg("Hacky set active failed")
				}
			}
		}()
	case *gmproto.RevokePairData:
		go m.dropSession(ctx, "Relay was unpaired from your phone. Pair it again.")
	case *events.GaiaLoggedOut:
		go m.dropSession(ctx, "Google Messages logged Relay out. Pair your phone again.")
	case *events.AuthTokenRefreshed:
		m.saveSession(ctx)
	case *events.AccountChange:
		if evt.GetEnabled() && !evt.IsFake {
			m.setStatus(func(s *Status) {
				s.State = "error"
				s.Error = "Google Messages on your phone switched to Google-account pairing, which ends QR pairing. Unpair and pair Relay again."
			})
		}
	case *events.NoDataReceived:
		m.log.Info().Msg("No data received recently, resyncing")
		m.kickSync()
	case *events.PairSuccessful:
		m.log.Warn().Msg("Unexpected pair successful event")
	default:
		m.log.Trace().Type("type", evt).Msg("Unhandled event")
	}
}

func (m *Manager) handleAlert(evt *gmproto.UserAlertEvent) {
	switch evt.GetAlertType() {
	case gmproto.AlertType_BROWSER_ACTIVE:
		m.setStatus(func(s *Status) {
			s.State = "connected"
			s.Error = ""
			s.BrowserActive = true
			s.BrowserInactiveReason = ""
		})
		m.saveSession(m.ctx)
		m.kickSync()
	case gmproto.AlertType_BROWSER_INACTIVE:
		m.setStatus(func(s *Status) {
			s.BrowserActive = false
			s.BrowserInactiveReason = "Google Messages was opened in another browser, which took over the session."
		})
	case gmproto.AlertType_BROWSER_INACTIVE_FROM_TIMEOUT:
		m.setStatus(func(s *Status) {
			s.BrowserActive = false
			s.BrowserInactiveReason = "Google Messages disconnected Relay after a timeout."
		})
	case gmproto.AlertType_BROWSER_INACTIVE_FROM_INACTIVITY:
		m.setStatus(func(s *Status) {
			s.BrowserActive = false
			s.BrowserInactiveReason = "Google Messages disconnected Relay for inactivity."
		})
	case gmproto.AlertType_MOBILE_BATTERY_LOW:
		m.setStatus(func(s *Status) { s.PhoneBatteryLow = true })
	case gmproto.AlertType_MOBILE_BATTERY_RESTORED:
		m.setStatus(func(s *Status) { s.PhoneBatteryLow = false })
	case gmproto.AlertType_PUSH_THROTTLING, gmproto.AlertType_PUSH_THROTTLE_STARTED,
		gmproto.AlertType_PUSH_THROTTLING_IN_DARK_LAUNCH, gmproto.AlertType_PUSH_THROTTLE_STARTED_IN_DARK_LAUNCH:
		m.log.Warn().Str("alert", evt.GetAlertType().String()).Msg("Google is throttling; pausing history loading")
		m.mu.Lock()
		if !m.throttled {
			m.throttledAt = time.Now()
		}
		m.throttled = true
		m.outage = true
		m.mu.Unlock()
	case gmproto.AlertType_PUSH_THROTTLE_ENDED, gmproto.AlertType_PUSH_THROTTLE_ENDED_IN_DARK_LAUNCH:
		m.log.Info().Str("alert", evt.GetAlertType().String()).Dur("cooldown", throttleCooldown).Msg("Google throttling ended")
		m.mu.Lock()
		m.throttled = false
		m.throttleResumeAt = time.Now().Add(throttleCooldown)
		m.mu.Unlock()
		// Fetch what the throttle held back once the cooldown is over.
		time.AfterFunc(throttleCooldown+time.Second, m.kickSync)
	}
}

func (m *Manager) handleSettings(evt *gmproto.Settings) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if evt.GetSIMCards() == nil {
		return
	}
	m.sims = map[string]*gmproto.SIMCard{}
	for _, sim := range evt.GetSIMCards() {
		id := sim.GetSIMParticipant().GetID()
		m.sims[id] = sim
		m.selfIDs[id] = true
	}
	m.convCtx.Clear()
}

func (m *Manager) selfIDSet() map[string]bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[string]bool, len(m.selfIDs))
	for k := range m.selfIDs {
		out[k] = true
	}
	return out
}

func (m *Manager) storeConversation(ctx context.Context, c *gmproto.Conversation) {
	if c.GetConversationID() == "" {
		m.log.Error().Msg("Google sent a conversation without an ID; libgm probably needs an update")
		return
	}
	conv := ConvertConversation(c)
	raw, err := proto.Marshal(c)
	if err != nil {
		m.log.Err(err).Msg("Failed to marshal conversation")
	}
	if err := m.store.UpsertConversation(ctx, conv, raw); err != nil {
		m.log.Err(err).Str("conversation_id", conv.ID).Msg("Failed to store conversation")
		return
	}
	m.convCtx.Store(conv.ID, NewConvContext(conv, m.selfIDSet()))
}

func (m *Manager) contextFor(ctx context.Context, convID string) (ConvContext, bool) {
	if v, ok := m.convCtx.Load(convID); ok {
		return v.(ConvContext), true
	}
	conv, _, err := m.store.GetConversation(ctx, convID)
	if err != nil {
		return NewConvContext(nil, m.selfIDSet()), false
	}
	cc := NewConvContext(conv, m.selfIDSet())
	m.convCtx.Store(convID, cc)
	return cc, true
}

// storeMessage converts and stores one message. Returns false if it was
// skipped (noise) or failed.
func (m *Manager) storeMessage(ctx context.Context, msg *gmproto.Message) bool {
	if msg.GetMessageID() == "" || msg.GetConversationID() == "" {
		m.log.Error().Msg("Google sent a message without an ID; libgm probably needs an update")
		return false
	}
	cc, known := m.contextFor(ctx, msg.GetConversationID())
	if !known {
		go m.fetchConversation(msg.GetConversationID())
	}
	out := ConvertMessage(msg, cc)
	if out == nil {
		return false
	}
	raw, err := proto.Marshal(msg)
	if err != nil {
		m.log.Err(err).Msg("Failed to marshal message")
		raw = nil
	}
	if _, err := m.store.UpsertMessage(ctx, out, raw); err != nil {
		m.log.Err(err).Str("message_id", out.ID).Msg("Failed to store message")
		return false
	}
	if len(out.Attachments) > 0 {
		m.adoptSentMedia(out.TmpID, out.ID)
	}
	return true
}

func (m *Manager) fetchConversation(convID string) {
	c := m.cli()
	if c == nil {
		return
	}
	ctx, cancel := context.WithTimeout(m.ctx, time.Minute)
	defer cancel()
	conv, err := c.GetConversation(ctx, convID)
	if err != nil {
		m.log.Err(err).Str("conversation_id", convID).Msg("Failed to fetch conversation")
		return
	}
	m.storeConversation(ctx, conv)
}

func (m *Manager) handleTyping(ctx context.Context, evt *gmproto.TypingData) {
	if m.OnTyping == nil {
		return
	}
	cc, _ := m.contextFor(ctx, evt.GetConversationID())
	number := evt.GetUser().GetNumber()
	pid := ""
	for id, p := range cc.Participants {
		if p.Number == number && !p.IsMe {
			pid = id
		}
	}
	m.OnTyping(TypingEvent{
		ConversationID: evt.GetConversationID(),
		ParticipantID:  pid,
		Typing:         evt.GetType() == gmproto.TypingTypes_STARTED_TYPING,
	})
}
