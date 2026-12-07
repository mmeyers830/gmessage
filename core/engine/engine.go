package engine

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	gmutil "go.mau.fi/mautrix-gmessages/pkg/libgm/util"
	"go.mau.fi/util/exhttp"

	"gmessage-core/protocol"
	"gmessage-core/store"
)

type Engine struct {
	store  *store.Store
	logger zerolog.Logger

	mu                 sync.RWMutex
	client             *libgm.Client
	clientCancel       context.CancelFunc
	state              protocol.ConnectionState
	syncing            bool
	phoneBatteryLow    bool
	phoneConnection    string
	rcsEnabled         bool
	statusMessage      string
	lastSyncAt         int64
	simCards           []protocol.SIMInfo
	rawSIMCards        []*gmproto.SIMCard
	fullMediaRequested map[string]struct{}
	activePairing      *protocol.PairingStatus
	pairingCancel      context.CancelFunc
	pairingSession     *libgm.PairingSession
	takeoverCount      int
	lastTakeover       time.Time
	autoReactivate     bool
	reconnectScheduled bool
	paused             bool
	pauseReason        string

	// Event fan-out for SSE subscribers
	subMu       sync.RWMutex
	subscribers map[chan protocol.Event]struct{}

	ctx    context.Context
	cancel context.CancelFunc
}

func New(st *store.Store, logger zerolog.Logger) *Engine {
	ctx, cancel := context.WithCancel(context.Background())
	e := &Engine{
		store:          st,
		logger:         logger,
		state:          protocol.StateUnpaired,
		autoReactivate:     true,
		fullMediaRequested: make(map[string]struct{}),
		subscribers:        make(map[chan protocol.Event]struct{}),
		ctx:            ctx,
		cancel:         cancel,
	}
	go e.outboxWorker()
	go e.periodicSyncWorker()
	return e
}

func (e *Engine) Close() {
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c != nil && c.AuthData != nil && c.IsLoggedIn() {
		_ = e.saveSession(c.AuthData)
	}
	e.cancel()
	e.mu.Lock()
	if e.pairingCancel != nil {
		e.pairingCancel()
	}
	if e.clientCancel != nil {
		e.clientCancel()
	}
	c = e.client
	e.mu.Unlock()
	if c != nil {
		c.Disconnect()
	}
}

func (e *Engine) Context() context.Context {
	return e.ctx
}

// newClientContext creates a long-lived context for libgm's persistent long-poll loop,
// cancelling any previous client's long-poll context cleanly.
func (e *Engine) newClientContextLocked() context.Context {
	if e.clientCancel != nil {
		e.clientCancel()
	}
	cCtx, cCancel := context.WithCancel(e.logger.WithContext(e.ctx))
	e.clientCancel = cCancel
	return cCtx
}

func (e *Engine) Store() *store.Store {
	return e.store
}

func (e *Engine) Subscribe() chan protocol.Event {
	ch := make(chan protocol.Event, 128)
	e.subMu.Lock()
	e.subscribers[ch] = struct{}{}
	e.subMu.Unlock()
	return ch
}

func (e *Engine) Unsubscribe(ch chan protocol.Event) {
	e.subMu.Lock()
	delete(e.subscribers, ch)
	e.subMu.Unlock()
	close(ch)
}

func (e *Engine) broadcast(evt protocol.Event) {
	e.subMu.RLock()
	defer e.subMu.RUnlock()
	for ch := range e.subscribers {
		select {
		case ch <- evt:
		default:
			// Drop oldest event if subscriber is slow so we never block sync
		}
	}
}

func (e *Engine) broadcastStatus() {
	st := e.Status()
	e.broadcast(protocol.Event{
		Type:      "status",
		Timestamp: protocol.NowMs(),
		Status:    &st,
	})
}

func (e *Engine) hasSavedSession() bool {
	if st, err := os.Stat(e.sessionPath()); err == nil && st.Size() > 0 {
		return true
	}
	if st, err := os.Stat(e.sessionPath() + ".bak"); err == nil && st.Size() > 0 {
		return true
	}
	return false
}

func (e *Engine) Status() protocol.StatusResponse {
	e.mu.RLock()
	paired := (e.client != nil && e.client.IsLoggedIn()) || (e.paused && e.hasSavedSession())
	connected := !e.paused && (e.state == protocol.StateConnected || (e.client != nil && e.client.IsConnected()))
	st := protocol.StatusResponse{
		State:           e.state,
		Paired:          paired,
		Connected:       connected,
		Syncing:         e.syncing,
		PhoneBatteryLow: e.phoneBatteryLow,
		PhoneConnection: e.phoneConnection,
		RCSEnabled:      e.rcsEnabled,
		StatusMessage:   e.statusMessage,
		LastSyncAt:      e.lastSyncAt,
		SIMCards:        append([]protocol.SIMInfo(nil), e.simCards...),
	}
	if e.activePairing != nil {
		cp := *e.activePairing
		st.ActivePairing = &cp
	}
	e.mu.RUnlock()

	st.UnreadTotal, _ = e.store.CountUnread()
	st.PendingOutbox, _ = e.store.CountOutbox()
	return st
}

// Session persistence

func (e *Engine) sessionPath() string {
	return filepath.Join(e.store.DataDir(), "session.json")
}

func (e *Engine) saveSession(auth *libgm.AuthData) error {
	if auth == nil {
		return nil
	}
	data, err := json.MarshalIndent(auth, "", "  ")
	if err != nil {
		return err
	}
	// Keep a backup of the previous valid session file before atomic replacement
	if existing, err := os.ReadFile(e.sessionPath()); err == nil && len(existing) > 0 {
		_ = os.WriteFile(e.sessionPath()+".bak", existing, 0o600)
	}
	tmp := e.sessionPath() + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, e.sessionPath())
}

func (e *Engine) loadSession() (*libgm.AuthData, error) {
	data, err := os.ReadFile(e.sessionPath())
	if err != nil {
		if backup, bErr := os.ReadFile(e.sessionPath() + ".bak"); bErr == nil && len(backup) > 0 {
			data = backup
		} else {
			return nil, err
		}
	}
	var auth libgm.AuthData
	if err := json.Unmarshal(data, &auth); err != nil {
		if backup, bErr := os.ReadFile(e.sessionPath() + ".bak"); bErr == nil && len(backup) > 0 {
			if json.Unmarshal(backup, &auth) == nil {
				return &auth, nil
			}
		}
		return nil, err
	}
	return &auth, nil
}

// Start attempts to restore a saved Google Messages session on startup.
func (e *Engine) Start() error {
	auth, err := e.loadSession()
	if err != nil {
		if os.IsNotExist(err) {
			e.setState(protocol.StateUnpaired, "Not paired with Google Messages")
			return nil
		}
		e.logger.Warn().Err(err).Msg("Failed to load saved session")
		e.setState(protocol.StateUnpaired, "Saved session could not be loaded")
		return nil
	}
	return e.connectWithAuth(auth)
}

func (e *Engine) connectWithAuth(auth *libgm.AuthData) error {
	e.mu.Lock()
	e.paused = false
	e.pauseReason = ""
	if e.client != nil {
		e.client.Disconnect()
	}
	clientCtx := e.newClientContextLocked()
	c := libgm.NewClient(auth, nil, e.logger, exhttp.ClientSettings{})
	c.BrowserDetails = defaultBrowserDetails()
	c.SetEventHandler(e.handleEvent)
	e.client = c
	e.state = protocol.StateConnecting
	e.statusMessage = "Connecting to Google Messages…"
	e.mu.Unlock()
	e.broadcastStatus()

	go func() {
		// Refresh cookies/config best-effort without failing connection if temporarily offline
		cfgCtx, cfgCancel := context.WithTimeout(clientCtx, 15*time.Second)
		if err := c.FetchConfig(cfgCtx); err == nil {
			_ = e.saveSession(c.AuthData)
		}
		cfgCancel()

		// IMPORTANT: c.Connect retains the passed context for the lifetime of the long-polling loop.
		// Never pass a short-lived timeout context here!
		if err := c.Connect(clientCtx); err != nil {
			e.mu.RLock()
			isPaused := e.paused
			e.mu.RUnlock()
			if isPaused {
				return
			}
			e.logger.Error().Err(err).Msg("Failed to connect libgm client")
			if errors.Is(err, events.ErrInvalidCredentials) {
				e.setState(protocol.StateAuthExpired, "Google session expired — please sign in again")
				return
			}
			e.setState(protocol.StateReconnecting, "Connection failed, retrying…")
			e.scheduleReconnect(3 * time.Second)
		} else {
			_ = e.saveSession(c.AuthData)
		}
	}()
	return nil
}

func (e *Engine) setState(state protocol.ConnectionState, msg string) {
	e.mu.Lock()
	e.state = state
	e.statusMessage = msg
	e.mu.Unlock()
	e.broadcastStatus()
}

// Pairing Flows

func (e *Engine) StartGaiaPairing(req protocol.GaiaPairRequest) (*protocol.PairingStatus, error) {
	cookies := req.Cookies
	if len(cookies) == 0 && req.RawCookies != "" {
		parsed, err := ParseCookies(req.RawCookies)
		if err != nil {
			return nil, err
		}
		cookies = parsed
	} else if len(cookies) > 0 {
		var err error
		cookies, err = normalizeCookies(cookies)
		if err != nil {
			return nil, err
		}
	} else {
		return nil, errors.New("Google session cookies are required")
	}

	e.CancelPairing()

	e.mu.Lock()
	if e.client != nil {
		e.client.Disconnect()
		e.client = nil
	}
	pairCtx, pairCancel := context.WithTimeout(e.ctx, 3*time.Minute)
	e.pairingCancel = pairCancel
	e.state = protocol.StatePairing
	e.statusMessage = "Starting Google Account pairing…"
	psStatus := &protocol.PairingStatus{
		Mode:      "gaia",
		Stage:     "starting",
		StartedAt: protocol.NowMs(),
	}
	e.activePairing = psStatus
	e.mu.Unlock()
	e.broadcastStatus()

	auth := libgm.NewAuthData()
	auth.SetCookies(cookies)
	bgCtx := e.logger.WithContext(e.ctx)
	logPairCtx := e.logger.WithContext(pairCtx)

	var (
		c     *libgm.Client
		emoji string
		ps    *libgm.PairingSession
		err   error
	)

	// Match mautrix/gmessages login flow: configure BrowserDetails, call FetchConfig first
	// to validate cookies and populate config, then initiate Gaia pairing.
	for attempt := 0; attempt < 2; attempt++ {
		if attempt > 0 {
			auth = libgm.NewAuthData()
			auth.SetCookies(cookies)
		}
		c = libgm.NewClient(auth, nil, e.logger, exhttp.ClientSettings{})
		c.BrowserDetails = defaultBrowserDetails()
		c.GaiaHackyDeviceSwitcher = attempt
		c.SetEventHandler(e.handleEvent)

		if cfgErr := c.FetchConfig(logPairCtx); cfgErr != nil {
			e.logger.Warn().Err(cfgErr).Int("attempt", attempt).Msg("FetchConfig before gaia pairing failed")
		} else {
			e.logger.Info().Str("email", c.Config.GetDeviceInfo().GetEmail()).Msg("FetchConfig succeeded for gaia pairing")
		}

		emoji, ps, err = c.StartGaiaPairing(logPairCtx, bgCtx)
		if err == nil {
			break
		}
		e.logger.Warn().Err(err).Int("attempt", attempt).Msg("StartGaiaPairing attempt failed")
		c.Disconnect()
		if !strings.Contains(err.Error(), "UNKNOWN_DO_NOT_USE") || pairCtx.Err() != nil {
			break
		}
		time.Sleep(1500 * time.Millisecond)
	}

	if err != nil {
		pairCancel()
		friendly := friendlyPairingError(err)
		e.mu.Lock()
		e.activePairing = &protocol.PairingStatus{
			Mode:  "gaia",
			Stage: "failed",
			Error: friendly,
		}
		e.state = protocol.StateUnpaired
		e.statusMessage = friendly
		e.mu.Unlock()
		e.broadcastStatus()
		return nil, errors.New(friendly)
	}

	emojiURL := libgm.GetEmojiSVG(emoji)
	e.mu.Lock()
	e.client = c
	e.pairingSession = ps
	e.activePairing = &protocol.PairingStatus{
		Mode:      "gaia",
		Stage:     "awaiting_emoji",
		Emoji:     emoji,
		EmojiURL:  emojiURL,
		StartedAt: psStatus.StartedAt,
	}
	e.statusMessage = "Tap " + emoji + " in Google Messages on your Android phone"
	cp := *e.activePairing
	e.mu.Unlock()

	e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &cp})
	e.broadcastStatus()

	// Wait for phone emoji confirmation asynchronously
	go func() {
		defer pairCancel()
		_, err := c.FinishGaiaPairing(logPairCtx, ps)
		if err != nil {
			e.logger.Warn().Err(err).Msg("FinishGaiaPairing failed")
			friendly := friendlyPairingError(err)
			e.mu.Lock()
			stage := "failed"
			if errors.Is(err, context.Canceled) {
				stage = "cancelled"
			}
			e.activePairing = &protocol.PairingStatus{
				Mode:  "gaia",
				Stage: stage,
				Error: friendly,
			}
			e.state = protocol.StateUnpaired
			e.statusMessage = friendly
			e.pairingSession = nil
			stCopy := *e.activePairing
			e.mu.Unlock()
			c.Disconnect()
			e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
			e.broadcastStatus()
			return
		}

		// Clear any stale cached data before syncing newly paired account
		_ = e.store.ClearAll()
		if err := e.saveSession(c.AuthData); err != nil {
			e.logger.Error().Err(err).Msg("Failed to persist auth session")
		}

		e.mu.Lock()
		e.pairingSession = nil
		e.activePairing = &protocol.PairingStatus{
			Mode:  "gaia",
			Stage: "paired",
		}
		e.state = protocol.StateConnecting
		e.statusMessage = "Paired! Syncing your messages…"
		clientCtx := e.newClientContextLocked()
		stCopy := *e.activePairing
		e.mu.Unlock()

		e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
		e.broadcastStatus()

		// IMPORTANT: c.Connect uses clientCtx for the entire long-poll lifetime.
		if err := c.Connect(clientCtx); err != nil {
			e.logger.Error().Err(err).Msg("Connect after gaia pairing failed")
			e.setState(protocol.StateReconnecting, "Paired — connecting to phone…")
			e.scheduleReconnect(2 * time.Second)
		} else {
			_ = e.saveSession(c.AuthData)
		}
	}()

	return &cp, nil
}

func (e *Engine) StartQRPairing() (*protocol.PairingStatus, error) {
	e.CancelPairing()

	e.mu.Lock()
	if e.client != nil {
		e.client.Disconnect()
		e.client = nil
	}
	pairCtx, pairCancel := context.WithTimeout(e.ctx, 3*time.Minute)
	e.pairingCancel = pairCancel
	e.state = protocol.StatePairing
	e.statusMessage = "Generating QR code…"
	e.mu.Unlock()

	auth := libgm.NewAuthData()
	c := libgm.NewClient(auth, nil, e.logger, exhttp.ClientSettings{})
	c.SetEventHandler(e.handleEvent)

	qrURL, err := c.StartLogin(pairCtx)
	if err != nil {
		pairCancel()
		c.Disconnect()
		e.setState(protocol.StateUnpaired, "QR pairing unavailable: "+err.Error())
		return nil, fmt.Errorf("QR pairing failed (Google retired QR pairing in many regions — use Google Account sign-in instead): %w", err)
	}

	psStatus := &protocol.PairingStatus{
		Mode:      "qr",
		Stage:     "awaiting_qr",
		QRData:    qrURL,
		StartedAt: protocol.NowMs(),
	}
	e.mu.Lock()
	e.client = c
	e.activePairing = psStatus
	e.statusMessage = "Scan QR code with Google Messages on your Android phone"
	cp := *psStatus
	e.mu.Unlock()

	e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &cp})
	e.broadcastStatus()
	return &cp, nil
}

func (e *Engine) CancelPairing() {
	e.mu.Lock()
	cancel := e.pairingCancel
	e.pairingCancel = nil
	ps := e.pairingSession
	c := e.client
	wasPairing := e.state == protocol.StatePairing
	e.pairingSession = nil
	e.activePairing = nil
	e.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if ps != nil && c != nil {
		go func() {
			ctx, cxl := context.WithTimeout(context.Background(), 5*time.Second)
			defer cxl()
			_ = c.CancelGaiaPairing(ctx, ps)
		}()
	}
	if wasPairing {
		e.setState(protocol.StateUnpaired, "Pairing cancelled")
	}
}

func (e *Engine) Unpair(ctx context.Context) error {
	e.CancelPairing()
	e.mu.Lock()
	c := e.client
	e.client = nil
	e.paused = false
	e.pauseReason = ""
	e.state = protocol.StateUnpaired
	e.statusMessage = "Unpaired"
	e.activePairing = nil
	e.mu.Unlock()

	if c != nil {
		_ = c.Unpair(ctx)
		c.Disconnect()
	}
	_ = os.Remove(e.sessionPath())
	_ = e.store.ClearAll()
	e.broadcastStatus()
	return nil
}

// Reconnect & Active Session

func (e *Engine) Pause(reason string) error {
	e.mu.Lock()
	if e.state == protocol.StateUnpaired || e.state == protocol.StatePairing || e.state == protocol.StateAuthExpired {
		e.mu.Unlock()
		return nil
	}
	c := e.client
	e.paused = true
	e.pauseReason = reason
	if e.clientCancel != nil {
		e.clientCancel()
		e.clientCancel = nil
	}
	e.client = nil
	e.syncing = false
	e.state = protocol.StatePaused
	switch reason {
	case "screen_locked":
		e.statusMessage = "Paused while Mac is locked — phone alerts active"
	case "away":
		e.statusMessage = "Paused while away — phone alerts active"
	case "background":
		e.statusMessage = "Paused in background — phone alerts active"
	default:
		e.statusMessage = "Paused — phone alerts active"
	}
	e.mu.Unlock()

	if c != nil {
		if c.AuthData != nil && c.IsLoggedIn() {
			_ = e.saveSession(c.AuthData)
		}
		c.Disconnect()
	}
	e.broadcastStatus()
	return nil
}

func (e *Engine) Resume(ctx context.Context) error {
	e.mu.Lock()
	wasPaused := e.paused
	hasClient := e.client != nil
	e.paused = false
	e.pauseReason = ""
	e.mu.Unlock()

	if !wasPaused && hasClient {
		return nil
	}
	return e.Start()
}

func (e *Engine) Reconnect(ctx context.Context) error {
	e.mu.Lock()
	e.paused = false
	e.pauseReason = ""
	c := e.client
	if c == nil {
		e.mu.Unlock()
		return e.Start()
	}
	clientCtx := e.newClientContextLocked()
	e.mu.Unlock()

	e.setState(protocol.StateReconnecting, "Reconnecting to phone…")
	// IMPORTANT: c.Reconnect retains the passed context for the long-poll loop.
	if err := c.Reconnect(clientCtx); err != nil {
		e.logger.Warn().Err(err).Msg("Reconnect failed")
		e.scheduleReconnect(3 * time.Second)
		return err
	}
	setActiveCtx, cancel := context.WithTimeout(e.ctx, 15*time.Second)
	defer cancel()
	if err := c.SetActiveSession(setActiveCtx); err != nil {
		e.logger.Debug().Err(err).Msg("SetActiveSession after reconnect")
	}
	e.setState(protocol.StateConnected, "Connected")
	go e.FullSync(e.ctx)
	return nil
}

func (e *Engine) TakeOverSession(ctx context.Context) error {
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return errors.New("not connected")
	}
	e.mu.Lock()
	e.takeoverCount = 0
	e.mu.Unlock()
	if err := c.SetActiveSession(ctx); err != nil {
		return err
	}
	e.setState(protocol.StateConnected, "Connected")
	go e.FullSync(e.ctx)
	return nil
}

func (e *Engine) scheduleReconnect(delay time.Duration) {
	e.mu.Lock()
	if e.reconnectScheduled {
		e.mu.Unlock()
		return
	}
	e.reconnectScheduled = true
	e.mu.Unlock()

	go func() {
		defer func() {
			e.mu.Lock()
			e.reconnectScheduled = false
			e.mu.Unlock()
		}()

		backoff := delay
		for attempt := 0; attempt < 12; attempt++ {
			select {
			case <-e.ctx.Done():
				return
			case <-time.After(backoff):
			}

			e.mu.Lock()
			c := e.client
			st := e.state
			if e.paused || c == nil || st == protocol.StateConnected || st == protocol.StateUnpaired || st == protocol.StateAuthExpired {
				e.mu.Unlock()
				return
			}
			clientCtx := e.newClientContextLocked()
			e.mu.Unlock()

			err := c.Reconnect(clientCtx)
			if err == nil {
				e.setState(protocol.StateConnected, "Reconnected")
				go e.FullSync(e.ctx)
				return
			}
			e.logger.Warn().Err(err).Int("attempt", attempt+1).Msg("Reconnect attempt failed")
			backoff = min(backoff*2, 45*time.Second)
		}
	}()
}

// libgm Event Dispatch

func (e *Engine) handleEvent(rawEvt any) {
	e.mu.RLock()
	isPaused := e.paused
	e.mu.RUnlock()
	if isPaused {
		return
	}
	switch evt := rawEvt.(type) {
	case *events.PairSuccessful:
		e.logger.Info().Str("phone_id", evt.PhoneID).Msg("QR pairing succeeded")
		_ = e.store.ClearAll()
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c != nil {
			_ = e.saveSession(c.AuthData)
		}
		e.mu.Lock()
		e.activePairing = &protocol.PairingStatus{Mode: "qr", Stage: "paired"}
		stCopy := *e.activePairing
		e.mu.Unlock()
		e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
		e.broadcastStatus()

	case *events.QR:
		e.mu.Lock()
		e.activePairing = &protocol.PairingStatus{Mode: "qr", Stage: "awaiting_qr", QRData: evt.URL, StartedAt: protocol.NowMs()}
		cp := *e.activePairing
		e.mu.Unlock()
		e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &cp})

	case *events.ClientReady:
		e.logger.Info().Int("initial_convs", len(evt.Conversations)).Msg("libgm ClientReady")
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c != nil {
			_ = e.saveSession(c.AuthData)
		}
		e.mu.Lock()
		e.state = protocol.StateConnected
		e.statusMessage = "Connected & synced"
		e.activePairing = nil
		e.takeoverCount = 0
		e.mu.Unlock()

		for _, rawConv := range evt.Conversations {
			conv := e.mergeExistingConversation(convertConversation(rawConv))
			_ = e.store.UpsertConversation(conv)
		}
		e.broadcastStatus()
		go e.FullSync(e.ctx)
		go e.flushOutbox()

	case *events.AuthTokenRefreshed:
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c != nil {
			_ = e.saveSession(c.AuthData)
		}

	case *events.GaiaLoggedOut:
		e.setState(protocol.StateAuthExpired, "Signed out from Google Messages — please re-pair")

	case *events.ListenFatalError:
		e.logger.Error().Err(evt.Error).Msg("ListenFatalError")
		if errors.Is(evt.Error, events.ErrInvalidCredentials) {
			e.setState(protocol.StateAuthExpired, "Google session expired — please sign in again")
		} else {
			e.setState(protocol.StateReconnecting, "Connection interrupted — reconnecting…")
			e.scheduleReconnect(3 * time.Second)
		}

	case *events.ListenTemporaryError:
		e.setState(protocol.StateReconnecting, "Temporary connection issue — reconnecting…")

	case *events.ListenRecovered:
		e.setState(protocol.StateConnected, "Connected")
		go e.FullSync(e.ctx)
		go e.flushOutbox()

	case *events.PhoneNotResponding:
		e.setState(protocol.StatePhoneOffline, "Waiting for Android phone…")

	case *events.PhoneRespondingAgain:
		e.setState(protocol.StateConnected, "Phone back online")
		go e.FullSync(e.ctx)
		go e.flushOutbox()

	case *events.BrowserActive:
		e.handleBrowserTakeover()

	case *gmproto.UserAlertEvent:
		e.handleUserAlert(evt)

	case *gmproto.Settings:
		e.handleSettings(evt)

	case *gmproto.Conversation:
		if evt.GetStatus() == gmproto.ConversationStatus_DELETED {
			convID := evt.GetConversationID()
			if convID != "" {
				_ = e.store.DeleteConversation(convID)
				e.broadcast(protocol.Event{
					Type:           "conversation_deleted",
					Timestamp:      protocol.NowMs(),
					ConversationID: convID,
				})
				e.broadcastStatus()
			}
			return
		}
		conv := e.mergeExistingConversation(convertConversation(evt))
		_ = e.store.UpsertConversation(conv)
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: conv.ID,
			Conversation:   &conv,
		})
		e.broadcastStatus()

	case *libgm.WrappedMessage:
		if evt.Message == nil {
			return
		}
		rawStatus := evt.Message.GetMessageStatus().GetStatus()
		if isDeletedMessageStatus(rawStatus) {
			msgID := evt.Message.GetMessageID()
			convID := evt.Message.GetConversationID()
			if msgID != "" {
				_ = e.store.DeleteMessage(msgID)
				e.broadcast(protocol.Event{
					Type:           "message_deleted",
					Timestamp:      protocol.NowMs(),
					ConversationID: convID,
					MessageID:      msgID,
				})
				if convID != "" {
					e.refreshConversationPreviewAfterDelete(convID, msgID)
				}
			}
			return
		}
		conv, _ := e.store.GetConversation(evt.Message.GetConversationID())
		msg := e.convertMessage(evt.Message, conv)
		isNew, err := e.store.UpsertMessage(msg)
		if err != nil {
			e.logger.Warn().Err(err).Msg("Failed to upsert incoming message")
			return
		}
		// Keep conversation preview & timestamp up-to-date immediately
		if conv != nil && !msg.IsSystem && msg.Timestamp >= conv.LastMessageTimestamp {
			conv.LastMessageID = msg.ID
			conv.LastMessageTimestamp = msg.Timestamp
			if preview := formatMessagePreview(msg); preview != "" {
				conv.PreviewText = preview
			}
			if isNew && !msg.IsFromMe && !evt.IsOld {
				conv.Unread = true
				conv.UnreadCount++
			}
			_ = e.store.UpsertConversation(*conv)
			e.broadcast(protocol.Event{
				Type:           "conversation",
				Timestamp:      protocol.NowMs(),
				ConversationID: conv.ID,
				Conversation:   conv,
			})
		}

		// Only trigger desktop notification for genuinely new, non-old, incoming messages from the last 5 minutes
		isRecent := time.Since(time.UnixMilli(msg.Timestamp)) < 5*time.Minute
		notify := isNew && !evt.IsOld && !msg.IsFromMe && !msg.IsSystem && isRecent

		e.broadcast(protocol.Event{
			Type:           "message",
			Timestamp:      protocol.NowMs(),
			ConversationID: msg.ConversationID,
			Message:        &msg,
			IsNewIncoming:  notify,
		})
		if notify {
			e.broadcastStatus()
		}

	case *gmproto.TypingData:
		if evt == nil {
			return
		}
		convID := evt.GetConversationID()
		if convID == "" {
			convID = evt.GetSomeKindOfGroupID().GetConversationID()
		}
		senderNum := evt.GetUser().GetNumber()
		e.broadcast(protocol.Event{
			Type:           "typing",
			Timestamp:      protocol.NowMs(),
			ConversationID: convID,
			Typing: &protocol.TypingEventPayload{
				ConversationID: convID,
				Participant:    senderNum,
				IsTyping:       evt.GetType() == gmproto.TypingTypes_STARTED_TYPING,
			},
		})
	}
}

func (e *Engine) handleBrowserTakeover() {
	e.mu.Lock()
	now := time.Now()
	if now.Sub(e.lastTakeover) < 60*time.Second {
		e.takeoverCount++
	} else {
		e.takeoverCount = 1
	}
	e.lastTakeover = now
	count := e.takeoverCount
	auto := e.autoReactivate
	e.state = protocol.StateBrowserTakeover
	e.statusMessage = "Google Messages opened in another browser — click Use Here to resume"
	e.mu.Unlock()
	e.broadcastStatus()

	// Smart backoff: only auto-reactivate if another browser isn't actively fighting us
	if auto && count <= 2 {
		go func() {
			time.Sleep(time.Duration(count*2) * time.Second)
			ctx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
			defer cancel()
			_ = e.TakeOverSession(ctx)
		}()
	}
}

func (e *Engine) handleUserAlert(evt *gmproto.UserAlertEvent) {
	e.mu.Lock()
	switch evt.GetAlertType() {
	case gmproto.AlertType_MOBILE_BATTERY_LOW:
		e.phoneBatteryLow = true
	case gmproto.AlertType_MOBILE_BATTERY_RESTORED:
		e.phoneBatteryLow = false
	case gmproto.AlertType_MOBILE_WIFI_CONNECTION:
		e.phoneConnection = "wifi"
	case gmproto.AlertType_MOBILE_DATA_CONNECTION:
		e.phoneConnection = "mobile"
	case gmproto.AlertType_RCS_CONNECTION:
		e.rcsEnabled = true
	case gmproto.AlertType_BROWSER_INACTIVE,
		gmproto.AlertType_BROWSER_INACTIVE_FROM_TIMEOUT,
		gmproto.AlertType_BROWSER_INACTIVE_FROM_INACTIVITY:
		e.mu.Unlock()
		e.handleBrowserTakeover()
		return
	case gmproto.AlertType_BROWSER_ACTIVE:
		e.state = protocol.StateConnected
		e.statusMessage = "Connected"
	case gmproto.AlertType_MOBILE_DATABASE_SYNC_STARTED,
		gmproto.AlertType_MOBILE_DATABASE_SYNCING:
		e.syncing = true
	case gmproto.AlertType_MOBILE_DATABASE_SYNC_COMPLETE:
		e.syncing = false
		e.lastSyncAt = protocol.NowMs()
	}
	e.mu.Unlock()
	e.broadcastStatus()
}

func (e *Engine) handleSettings(s *gmproto.Settings) {
	if s == nil {
		return
	}
	var sims []protocol.SIMInfo
	rcs := false
	for _, sc := range s.GetSIMCards() {
		info := protocol.SIMInfo{
			Number:      sc.GetSIMData().GetSIMPayload().GetSIMNumber(),
			Carrier:     sc.GetSIMData().GetCarrierName(),
			PhoneNumber: sc.GetSIMData().GetFormattedPhoneNumber(),
			RCSEnabled:  sc.GetRCSChats() != nil,
		}
		if info.RCSEnabled {
			rcs = true
		}
		sims = append(sims, info)
	}
	e.mu.Lock()
	e.simCards = sims
	e.rawSIMCards = append([]*gmproto.SIMCard(nil), s.GetSIMCards()...)
	if rcs {
		e.rcsEnabled = true
	}
	e.mu.Unlock()
	e.broadcastStatus()
}

func (e *Engine) resolveSIMPayload(conv *protocol.Conversation, requestedSIM int32) *gmproto.SIMPayload {
	e.mu.RLock()
	rawSims := e.rawSIMCards
	e.mu.RUnlock()

	if len(rawSims) > 0 {
		// 1. Match by requested SIM number if provided
		if requestedSIM > 0 {
			for _, sc := range rawSims {
				if p := sc.GetSIMData().GetSIMPayload(); p != nil && p.GetSIMNumber() == requestedSIM {
					return p
				}
			}
		}
		// 2. Match by conversation's DefaultOutgoingID (same logic as mautrix GetSIM)
		if conv != nil && conv.DefaultOutgoingID != "" {
			for _, sc := range rawSims {
				if sc.GetSIMParticipant().GetID() == conv.DefaultOutgoingID {
					if p := sc.GetSIMData().GetSIMPayload(); p != nil {
						return p
					}
				}
			}
		}
		// 3. Fallback to first SIM card reported by phone
		if p := rawSims[0].GetSIMData().GetSIMPayload(); p != nil {
			return p
		}
	}

	simNum := requestedSIM
	if simNum == 0 && conv != nil && conv.SIMNumber > 0 {
		simNum = conv.SIMNumber
	}
	if simNum == 0 {
		simNum = 1
	}
	return &gmproto.SIMPayload{Two: 2, SIMNumber: simNum}
}

// Syncing

func (e *Engine) FullSync(ctx context.Context) error {
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil
	}

	e.mu.Lock()
	if e.syncing {
		e.mu.Unlock()
		return nil
	}
	e.syncing = true
	e.mu.Unlock()
	e.broadcastStatus()
	defer func() {
		e.mu.Lock()
		e.syncing = false
		e.lastSyncAt = protocol.NowMs()
		e.mu.Unlock()
		e.broadcastStatus()
		e.broadcast(protocol.Event{Type: "sync_complete", Timestamp: protocol.NowMs()})
	}()

	// 1. Sync Inbox conversations
	inboxResp, err := c.ListConversations(ctx, &gmproto.ListConversationsRequest{
		Count:  75,
		Folder: gmproto.ListConversationsRequest_INBOX,
	})
	if err != nil {
		e.logger.Warn().Err(err).Msg("Failed to list inbox conversations")
		return err
	}
	var topConvIDs []string
	seenConvIDs := make(map[string]bool)
	var minInboxTS int64
	for _, rc := range inboxResp.GetConversations() {
		if rc.GetStatus() == gmproto.ConversationStatus_DELETED {
			if id := rc.GetConversationID(); id != "" {
				_ = e.store.DeleteConversation(id)
				e.broadcast(protocol.Event{Type: "conversation_deleted", Timestamp: protocol.NowMs(), ConversationID: id})
			}
			continue
		}
		conv := e.mergeExistingConversation(convertConversation(rc))
		_ = e.store.UpsertConversation(conv)
		seenConvIDs[conv.ID] = true
		topConvIDs = append(topConvIDs, conv.ID)
		if conv.LastMessageTimestamp > 0 && (minInboxTS == 0 || conv.LastMessageTimestamp < minInboxTS) {
			minInboxTS = conv.LastMessageTimestamp
		}
	}

	// 2. Sync Archived conversations
	if archResp, err := c.ListConversations(ctx, &gmproto.ListConversationsRequest{
		Count:  40,
		Folder: gmproto.ListConversationsRequest_ARCHIVE,
	}); err == nil {
		for _, rc := range archResp.GetConversations() {
			if rc.GetStatus() == gmproto.ConversationStatus_DELETED {
				if id := rc.GetConversationID(); id != "" {
					_ = e.store.DeleteConversation(id)
					e.broadcast(protocol.Event{Type: "conversation_deleted", Timestamp: protocol.NowMs(), ConversationID: id})
				}
				continue
			}
			conv := convertConversation(rc)
			conv.IsArchived = true
			conv = e.mergeExistingConversation(conv)
			_ = e.store.UpsertConversation(conv)
			seenConvIDs[conv.ID] = true
		}
	}

	// Prune local inbox threads within the synced window that Android deleted (e.g. auto-deleted OTPs)
	if minInboxTS > 0 && len(topConvIDs) > 0 {
		if pruned, err := e.store.DeleteInboxConversationsNotInWindow(minInboxTS, seenConvIDs); err == nil {
			for _, id := range pruned {
				e.broadcast(protocol.Event{
					Type:           "conversation_deleted",
					Timestamp:      protocol.NowMs(),
					ConversationID: id,
				})
			}
		}
	}

	// Clean up any previously misclassified MESSAGE_DELETED OTP rows stored as system messages
	e.cleanupMisclassifiedDeletedOTPs()

	// 3. Sync Google Contacts for fast autocomplete
	go e.syncContacts(ctx)

	// 4. Backfill recent messages for the top 20 inbox conversations so FTS5 search & thread switching are instant
	limit := min(len(topConvIDs), 20)
	for i := 0; i < limit; i++ {
		if ctx.Err() != nil {
			break
		}
		_, _ = e.FetchMessagesFromPhone(ctx, topConvIDs[i], 35)
	}

	return nil
}

func (e *Engine) syncContacts(ctx context.Context) {
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return
	}
	var all []protocol.Contact
	pageToken := ""
	for page := 0; page < 10; page++ {
		resp, err := c.ListContacts(ctx, pageToken)
		if err != nil {
			break
		}
		for _, gc := range resp.GetContacts() {
			num := gc.GetNumber().GetNumber()
			fmtNum := gc.GetNumber().GetFormattedNumber()
			if fmtNum == "" {
				fmtNum = num
			}
			all = append(all, protocol.Contact{
				ParticipantID:   gc.GetParticipantID(),
				ContactID:       gc.GetContactID(),
				Name:            gc.GetName(),
				PhoneNumber:     num,
				FormattedNumber: fmtNum,
				AvatarHexColor:  gc.GetAvatarHexColor(),
			})
		}
		if resp.GetNextPageToken() == "" {
			break
		}
		pageToken = resp.GetNextPageToken()
	}
	if len(all) > 0 {
		_ = e.store.UpsertContacts(all)
	}
}

func (e *Engine) FetchMessagesFromPhone(ctx context.Context, convID string, count int64) ([]protocol.Message, error) {
	return e.FetchMessagesPageFromPhone(ctx, convID, count, "", 0)
}

func (e *Engine) FetchMessagesPageFromPhone(ctx context.Context, convID string, count int64, beforeID string, beforeTS int64) ([]protocol.Message, error) {
	if count <= 0 {
		count = 50
	}
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return e.store.ListMessages(convID, int(count), beforeTS)
	}

	var cursor *gmproto.Cursor
	if beforeID != "" && beforeTS > 0 {
		cursor = &gmproto.Cursor{
			LastItemID:        beforeID,
			LastItemTimestamp: beforeTS,
		}
	}

	resp, err := c.FetchMessages(ctx, convID, count, cursor)
	if err != nil {
		return e.store.ListMessages(convID, int(count), beforeTS)
	}
	conv, _ := e.store.GetConversation(convID)
	// Insert oldest-first so quoted replies can resolve earlier parent messages in the same batch
	rawMsgs := resp.GetMessages()
	fetchedIDs := make(map[string]bool, len(rawMsgs))
	var minFetchedTS int64
	for i := len(rawMsgs) - 1; i >= 0; i-- {
		rm := rawMsgs[i]
		if isDeletedMessageStatus(rm.GetMessageStatus().GetStatus()) {
			if id := rm.GetMessageID(); id != "" {
				_ = e.store.DeleteMessage(id)
				e.broadcast(protocol.Event{Type: "message_deleted", Timestamp: protocol.NowMs(), ConversationID: convID, MessageID: id})
			}
			continue
		}
		msg := e.convertMessage(rm, conv)
		_, _ = e.store.UpsertMessage(msg)
		fetchedIDs[msg.ID] = true
		if msg.Timestamp > 0 && (minFetchedTS == 0 || msg.Timestamp < minFetchedTS) {
			minFetchedTS = msg.Timestamp
		}
	}
	// When fetching the latest page, prune cached messages in the fetched window that Android deleted
	if beforeID == "" && beforeTS == 0 && minFetchedTS > 0 {
		if pruned, err := e.store.DeleteMessagesNotInWindow(convID, minFetchedTS, fetchedIDs); err == nil {
			for _, id := range pruned {
				e.broadcast(protocol.Event{Type: "message_deleted", Timestamp: protocol.NowMs(), ConversationID: convID, MessageID: id})
			}
		}
	}
	return e.store.ListMessages(convID, int(count), beforeTS)
}

func (e *Engine) periodicSyncWorker() {
	syncTicker := time.NewTicker(4 * time.Minute)
	cookieTicker := time.NewTicker(4 * time.Hour)
	defer syncTicker.Stop()
	defer cookieTicker.Stop()
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-syncTicker.C:
			e.mu.RLock()
			connected := e.state == protocol.StateConnected && e.client != nil
			e.mu.RUnlock()
			if connected {
				ctx, cancel := context.WithTimeout(e.ctx, 30*time.Second)
				_ = e.FullSync(ctx)
				cancel()
			}
		case <-cookieTicker.C:
			// Periodically hit FetchConfig so Google rotates & refreshes session cookies on disk,
			// keeping the Gaia login alive long-term without re-signing in.
			e.mu.RLock()
			c := e.client
			e.mu.RUnlock()
			if c != nil && c.IsLoggedIn() {
				ctx, cancel := context.WithTimeout(e.ctx, 20*time.Second)
				if err := c.FetchConfig(ctx); err == nil {
					_ = e.saveSession(c.AuthData)
				}
				cancel()
			}
		}
	}
}

// Messaging Actions

func (e *Engine) SendMessage(ctx context.Context, req protocol.SendMessageRequest) (*protocol.Message, error) {
	if req.ConversationID == "" {
		return nil, errors.New("conversationId is required")
	}
	if strings.TrimSpace(req.Text) == "" {
		return nil, errors.New("text is required")
	}
	tmpID := req.TmpID
	if tmpID == "" {
		tmpID = gmutil.GenerateTmpID()
	}

	conv, _ := e.store.GetConversation(req.ConversationID)
	now := protocol.NowMs()

	var replyInfo *protocol.ReplyInfo
	if req.ReplyToID != "" {
		if orig, _ := e.store.GetMessage(req.ReplyToID); orig != nil {
			replyInfo = &protocol.ReplyInfo{
				MessageID: orig.ID,
				Sender:    orig.SenderName,
				Preview:   orig.Text,
			}
		}
	}

	optimistic := protocol.Message{
		ID:             tmpID,
		TmpID:          tmpID,
		ConversationID: req.ConversationID,
		SenderName:     "You",
		IsFromMe:       true,
		Timestamp:      now,
		Text:           req.Text,
		Status:         "sending",
		IsRCS:          conv != nil && conv.IsRCS,
		ReplyTo:        replyInfo,
	}
	_, _ = e.store.UpsertMessage(optimistic)
	_ = e.store.SetDraft(req.ConversationID, "")

	if conv != nil {
		conv.PreviewText = "You: " + req.Text
		conv.LastMessageID = tmpID
		conv.LastMessageTimestamp = now
		conv.Unread = false
		conv.UnreadCount = 0
		conv.Draft = ""
		_ = e.store.UpsertConversation(*conv)
		e.broadcast(protocol.Event{Type: "conversation", Timestamp: now, ConversationID: conv.ID, Conversation: conv})
	}
	e.broadcast(protocol.Event{Type: "message", Timestamp: now, ConversationID: req.ConversationID, Message: &optimistic})

	sendResp, err := e.sendLiveText(ctx, req, tmpID, conv)
	if err != nil {
		// Network/transport failure: queue in persistent outbox for automatic retry when phone reconnects
		optimistic.Status = "queued"
		optimistic.StatusText = "Queued — will send when phone reconnects"
		_, _ = e.store.UpsertMessage(optimistic)
		_ = e.store.EnqueueOutbox(protocol.OutboxItem{
			TmpID:          tmpID,
			ConversationID: req.ConversationID,
			Text:           req.Text,
			ReplyToID:      req.ReplyToID,
			SIMNumber:      req.SIMNumber,
			Attempts:       1,
			CreatedAt:      now,
			LastError:      err.Error(),
		})
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: req.ConversationID, Message: &optimistic})
		e.broadcastStatus()
		return &optimistic, nil
	}

	if failReason := e.checkSendResponse(sendResp); failReason != "" {
		optimistic.Status = "failed"
		optimistic.StatusText = failReason
		_, _ = e.store.UpsertMessage(optimistic)
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: req.ConversationID, Message: &optimistic})
		return &optimistic, nil
	}

	// Keep status as "sending" until the phone's real remote echo confirms sent/delivered/read/failed!
	e.schedulePendingReconcile(req.ConversationID, tmpID)
	return &optimistic, nil
}

func (e *Engine) sendLiveText(ctx context.Context, req protocol.SendMessageRequest, tmpID string, conv *protocol.Conversation) (*gmproto.SendMessageResponse, error) {
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil, errors.New("not connected to Google Messages")
	}

	myPartID := resolveOutgoingParticipantID(conv)

	payload := &gmproto.SendMessageRequest{
		ConversationID: req.ConversationID,
		TmpID:          tmpID,
		ForceRCS:       req.ForceRCS || (conv != nil && conv.IsRCS),
		SIMPayload:     e.resolveSIMPayload(conv, req.SIMNumber),
		MessagePayload: &gmproto.MessagePayload{
			TmpID:          tmpID,
			TmpID2:         tmpID,
			ConversationID: req.ConversationID,
			ParticipantID:  myPartID,
			MessagePayloadContent: &gmproto.MessagePayloadContent{
				MessageContent: &gmproto.MessageContent{
					Content: req.Text,
				},
			},
			MessageInfo: []*gmproto.MessageInfo{{
				Data: &gmproto.MessageInfo_MessageContent{
					MessageContent: &gmproto.MessageContent{
						Content: req.Text,
					},
				},
			}},
		},
	}
	if req.ReplyToID != "" {
		payload.Reply = &gmproto.ReplyPayload{MessageID: req.ReplyToID}
	}

	return c.SendMessage(ctx, payload)
}

func (e *Engine) SendMedia(ctx context.Context, convID, caption, replyToID, fileName, mimeType string, data []byte) (*protocol.Message, error) {
	if convID == "" || len(data) == 0 {
		return nil, errors.New("conversationId and media data are required")
	}
	if mimeType == "" {
		mimeType = http.DetectContentType(data)
	}
	if fileName == "" {
		exts, _ := mime.ExtensionsByType(mimeType)
		ext := ".bin"
		if len(exts) > 0 {
			ext = exts[0]
		}
		fileName = "attachment" + ext
	}

	tmpID := gmutil.GenerateTmpID()
	mediaID := "local_" + uuid.NewString()
	localPath := filepath.Join(e.store.MediaDir(), mediaID+"_"+filepath.Base(fileName))
	if err := os.WriteFile(localPath, data, 0o600); err != nil {
		return nil, err
	}

	conv, _ := e.store.GetConversation(convID)
	now := protocol.NowMs()
	att := protocol.MediaAttachment{
		MediaID:   mediaID,
		FileName:  fileName,
		MimeType:  mimeType,
		Size:      int64(len(data)),
		LocalPath: localPath,
	}
	msg := protocol.Message{
		ID:             tmpID,
		TmpID:          tmpID,
		ConversationID: convID,
		SenderName:     "You",
		IsFromMe:       true,
		Timestamp:      now,
		Text:           caption,
		Status:         "sending",
		IsRCS:          conv != nil && conv.IsRCS,
		Attachments:    []protocol.MediaAttachment{att},
	}
	_, _ = e.store.UpsertMessage(msg)
	e.broadcast(protocol.Event{Type: "message", Timestamp: now, ConversationID: convID, Message: &msg})
	if conv != nil {
		conv.LastMessageID = tmpID
		conv.LastMessageTimestamp = now
		conv.PreviewText = formatMessagePreview(msg)
		_ = e.store.UpsertConversation(*conv)
		e.broadcast(protocol.Event{Type: "conversation", Timestamp: now, ConversationID: convID, Conversation: conv})
	}

	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil, errors.New("not connected to Google Messages")
	}

	mediaContent, err := c.UploadMedia(ctx, data, fileName, mimeType)
	if err != nil {
		msg.Status = "failed"
		msg.StatusText = err.Error()
		_, _ = e.store.UpsertMessage(msg)
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &msg})
		return nil, fmt.Errorf("upload media: %w", err)
	}

	infos := []*gmproto.MessageInfo{{
		Data: &gmproto.MessageInfo_MediaContent{MediaContent: mediaContent},
	}}
	if strings.TrimSpace(caption) != "" {
		infos = append(infos, &gmproto.MessageInfo{
			Data: &gmproto.MessageInfo_MessageContent{
				MessageContent: &gmproto.MessageContent{Content: caption},
			},
		})
	}

	myPartID := resolveOutgoingParticipantID(conv)
	payload := &gmproto.SendMessageRequest{
		ConversationID: convID,
		TmpID:          tmpID,
		ForceRCS:       conv != nil && conv.IsRCS,
		SIMPayload:     e.resolveSIMPayload(conv, 0),
		MessagePayload: &gmproto.MessagePayload{
			TmpID:          tmpID,
			TmpID2:         tmpID,
			ConversationID: convID,
			ParticipantID:  myPartID,
			MessageInfo:    infos,
		},
	}
	if replyToID != "" {
		payload.Reply = &gmproto.ReplyPayload{MessageID: replyToID}
	}
	sendResp, err := c.SendMessage(ctx, payload)
	if err != nil {
		msg.Status = "failed"
		msg.StatusText = err.Error()
		_, _ = e.store.UpsertMessage(msg)
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &msg})
		return nil, err
	}

	if failReason := e.checkSendResponse(sendResp); failReason != "" {
		msg.Status = "failed"
		msg.StatusText = failReason
		_, _ = e.store.UpsertMessage(msg)
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &msg})
		return &msg, nil
	}

	// Stay in "sending" until the phone's real remote echo confirms sent/delivered/read/failed
	e.schedulePendingReconcile(convID, tmpID)
	return &msg, nil
}

func resolveOutgoingParticipantID(conv *protocol.Conversation) string {
	if conv == nil {
		return ""
	}
	if conv.DefaultOutgoingID != "" {
		return conv.DefaultOutgoingID
	}
	for _, p := range conv.Participants {
		if p.IsMe {
			return p.ID
		}
	}
	return ""
}

func (e *Engine) checkSendResponse(resp *gmproto.SendMessageResponse) string {
	if resp == nil {
		return "No response from phone"
	}
	st := resp.GetStatus()
	if st == gmproto.SendMessageResponse_SUCCESS {
		return ""
	}
	e.mu.RLock()
	noSim := len(e.simCards) == 0
	e.mu.RUnlock()
	e.logger.Warn().Str("send_status", st.String()).Bool("no_sim", noSim).Msg("Phone rejected SendMessage")
	switch st {
	case gmproto.SendMessageResponse_FAILURE_2:
		if noSim {
			return "Not Delivered — no active SIM card on phone"
		}
		return "Not Delivered — phone rejected send (check SIM / signal)"
	case gmproto.SendMessageResponse_FAILURE_3:
		return "Not Delivered — phone failed to send"
	case gmproto.SendMessageResponse_FAILURE_4:
		return "Not Delivered — Google Messages is not the default SMS app"
	default:
		return fmt.Sprintf("Not Delivered (%s)", st.String())
	}
}

// schedulePendingReconcile checks after 18s if an optimistic "sending" message was never echoed
// back by the phone, fetching the latest thread messages from the phone and marking it failed if still unconfirmed.
func (e *Engine) schedulePendingReconcile(convID, tmpID string) {
	go func() {
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(18 * time.Second):
		}
		cur, err := e.store.GetMessage(tmpID)
		if err != nil || cur == nil || cur.Status != "sending" {
			return
		}
		ctx, cancel := context.WithTimeout(e.ctx, 15*time.Second)
		_, _ = e.FetchMessagesFromPhone(ctx, convID, 15)
		cancel()
		// Re-check: if FetchMessagesFromPhone replaced tmpID with the real server message, GetMessage(tmpID) is nil.
		stillTmp, err := e.store.GetMessage(tmpID)
		if err == nil && stillTmp != nil && stillTmp.Status == "sending" {
			stillTmp.Status = "failed"
			stillTmp.StatusText = "Not Delivered — phone did not confirm send"
			_, _ = e.store.UpsertMessage(*stillTmp)
			e.broadcast(protocol.Event{
				Type:           "message",
				Timestamp:      protocol.NowMs(),
				ConversationID: convID,
				Message:        stillTmp,
			})
		}
	}()
}

func (e *Engine) SendReaction(ctx context.Context, req protocol.ReactionRequest) error {
	if req.MessageID == "" || req.Emoji == "" {
		return errors.New("messageId and emoji are required")
	}

	conv, _ := e.store.GetConversation(req.ConversationID)
	myID := resolveOutgoingParticipantID(conv)
	if myID == "" {
		myID = "me"
	}

	// Update local store optimistically using the real self participant ID
	if msg, _ := e.store.GetMessage(req.MessageID); msg != nil {
		msg.Reactions = applyLocalReaction(msg.Reactions, myID, req.Emoji, req.Action)
		_, _ = e.store.UpsertMessage(*msg)
		e.broadcast(protocol.Event{
			Type:           "message",
			Timestamp:      protocol.NowMs(),
			ConversationID: msg.ConversationID,
			Message:        msg,
		})
	}

	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return errors.New("not connected")
	}

	action := gmproto.SendReactionRequest_ADD
	switch req.Action {
	case "remove":
		action = gmproto.SendReactionRequest_REMOVE
	case "switch":
		action = gmproto.SendReactionRequest_SWITCH
	}

	resp, err := c.SendReaction(ctx, &gmproto.SendReactionRequest{
		MessageID:    req.MessageID,
		Action:       action,
		ReactionData: gmproto.MakeReactionData(req.Emoji),
		SIMPayload:   e.resolveSIMPayload(conv, 0),
	})
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("phone rejected reaction")
	}
	return nil
}

func (e *Engine) DeleteMessage(ctx context.Context, convID, messageID string) error {
	_ = e.store.DeleteMessage(messageID)
	e.broadcast(protocol.Event{
		Type:           "message_deleted",
		Timestamp:      protocol.NowMs(),
		ConversationID: convID,
		MessageID:      messageID,
	})
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil || strings.HasPrefix(messageID, "tmp_") {
		return nil
	}
	resp, err := c.DeleteMessage(ctx, messageID)
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("phone rejected message delete")
	}
	return nil
}

func (e *Engine) MarkRead(ctx context.Context, req protocol.MarkReadRequest) error {
	if req.ConversationID == "" {
		return errors.New("conversationId is required")
	}
	f := false
	_ = e.store.SetConversationFlags(req.ConversationID, nil, nil, nil, &f, nil)
	if conv, _ := e.store.GetConversation(req.ConversationID); conv != nil {
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: conv.ID,
			Conversation:   conv,
		})
		if req.MessageID == "" {
			req.MessageID = conv.LastMessageID
		}
	}
	e.broadcastStatus()

	if req.MessageID == "" {
		return nil
	}
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil
	}
	return c.MarkRead(ctx, req.ConversationID, req.MessageID)
}

func (e *Engine) SetTyping(ctx context.Context, req protocol.TypingRequest) error {
	if req.ConversationID == "" {
		return nil
	}
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil
	}
	conv, _ := e.store.GetConversation(req.ConversationID)
	if conv != nil && !conv.IsRCS {
		return nil
	}
	return c.SetTyping(ctx, req.ConversationID, req.Typing, e.resolveSIMPayload(conv, 0))
}

func (e *Engine) UpdateConversation(ctx context.Context, convID string, req protocol.UpdateConversationRequest) error {
	t, f := true, false
	var protoReq *gmproto.UpdateConversationRequest

	switch req.Action {
	case "archive":
		_ = e.store.SetConversationFlags(convID, &t, nil, nil, nil, nil)
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Data: &gmproto.UpdateConversationRequest_UpdateData{
				UpdateData: &gmproto.UpdateConversationData{
					ConversationID: convID,
					Data:           &gmproto.UpdateConversationData_Status{Status: gmproto.ConversationStatus_ARCHIVED},
				},
			},
		}
	case "unarchive":
		_ = e.store.SetConversationFlags(convID, &f, nil, nil, nil, nil)
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Data: &gmproto.UpdateConversationRequest_UpdateData{
				UpdateData: &gmproto.UpdateConversationData{
					ConversationID: convID,
					Data:           &gmproto.UpdateConversationData_Status{Status: gmproto.ConversationStatus_ACTIVE},
				},
			},
		}
	case "mute":
		_ = e.store.SetConversationFlags(convID, nil, &t, nil, nil, nil)
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_MUTE_CONVERSATION,
			Data: &gmproto.UpdateConversationRequest_DeleteData{
				DeleteData: &gmproto.DeleteConversationData{ConversationID: convID},
			},
		}
	case "unmute":
		_ = e.store.SetConversationFlags(convID, nil, &f, nil, nil, nil)
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_UNMUTE_CONVERSATION,
			Data: &gmproto.UpdateConversationRequest_DeleteData{
				DeleteData: &gmproto.DeleteConversationData{ConversationID: convID},
			},
		}
	case "pin":
		_ = e.store.SetConversationFlags(convID, nil, nil, &t, nil, nil)
	case "unpin":
		_ = e.store.SetConversationFlags(convID, nil, nil, &f, nil, nil)
	case "mark_unread":
		_ = e.store.SetConversationFlags(convID, nil, nil, nil, &t, nil)
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_MARK_UNREAD,
			Data: &gmproto.UpdateConversationRequest_DeleteData{
				DeleteData: &gmproto.DeleteConversationData{ConversationID: convID},
			},
		}
	case "rename":
		_ = e.store.SetConversationFlags(convID, nil, nil, nil, nil, &req.Name)
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_RENAME_GROUP,
			Data: &gmproto.UpdateConversationRequest_RenameData{
				RenameData: &gmproto.RenameGroupData{Name: req.Name},
			},
		}
	case "delete":
		conv, _ := e.store.GetConversation(convID)
		_ = e.store.DeleteConversation(convID)
		e.broadcast(protocol.Event{
			Type:           "conversation_deleted",
			Timestamp:      protocol.NowMs(),
			ConversationID: convID,
		})
		e.broadcastStatus()
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c != nil {
			phone := ""
			if conv != nil {
				for _, p := range conv.Participants {
					if !p.IsMe && p.PhoneNumber != "" {
						phone = p.PhoneNumber
						break
					}
				}
			}
			return c.DeleteConversation(ctx, convID, phone)
		}
		return nil
	default:
		return fmt.Errorf("unknown action: %s", req.Action)
	}

	if conv, _ := e.store.GetConversation(convID); conv != nil {
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: conv.ID,
			Conversation:   conv,
		})
	}
	e.broadcastStatus()

	if protoReq == nil {
		return nil
	}
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil
	}
	resp, err := c.UpdateConversation(ctx, protoReq)
	if err != nil {
		return err
	}
	if resp != nil && !resp.GetSuccess() {
		e.logger.Warn().Str("conversation_id", convID).Str("action", req.Action).Msg("Phone reported UpdateConversation success=false")
	}
	return nil
}

func (e *Engine) CreateConversation(ctx context.Context, req protocol.CreateConversationRequest) (*protocol.Conversation, error) {
	if len(req.Numbers) == 0 {
		return nil, errors.New("at least one phone number is required")
	}

	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil, errors.New("not connected")
	}

	nums := make([]*gmproto.ContactNumber, 0, len(req.Numbers))
	for _, n := range req.Numbers {
		trimmed := strings.TrimSpace(n)
		if trimmed == "" {
			continue
		}
		nums = append(nums, &gmproto.ContactNumber{
			MysteriousInt: 7,
			Number:        trimmed,
			Number2:       trimmed,
		})
	}
	protoReq := &gmproto.GetOrCreateConversationRequest{
		Numbers: nums,
	}
	if req.GroupName != "" {
		protoReq.RCSGroupName = &req.GroupName
	}
	if req.CreateRCSGroup || len(nums) > 1 {
		b := true
		protoReq.CreateRCSGroup = &b
	}
	resp, err := c.GetOrCreateConversation(ctx, protoReq)
	if err != nil {
		return nil, err
	}
	conv := e.mergeExistingConversation(convertConversation(resp.GetConversation()))
	_ = e.store.UpsertConversation(conv)
	e.broadcast(protocol.Event{Type: "conversation", Timestamp: protocol.NowMs(), ConversationID: conv.ID, Conversation: &conv})
	return &conv, nil
}

func (e *Engine) LeaveRCSGroup(ctx context.Context, convID string) error {
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return errors.New("not connected")
	}
	conv, _ := e.store.GetConversation(convID)
	_, err := c.LeaveRCSGroup(ctx, &gmproto.LeaveRCSGroupRequest{
		ConversationID: convID,
		SIMPayload:     e.resolveSIMPayload(conv, 0),
	})
	return err
}

func (e *Engine) RequestFullSizeImage(ctx context.Context, messageID, actionMessageID string) error {
	if messageID == "" || actionMessageID == "" {
		return errors.New("messageId and actionMessageId are required")
	}
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return errors.New("not connected")
	}
	_, err := c.GetFullSizeImage(ctx, messageID, actionMessageID)
	return err
}

func (e *Engine) requestFullSizeImageOnce(messageID, actionMessageID string) {
	if messageID == "" || actionMessageID == "" {
		return
	}
	key := messageID + ":" + actionMessageID
	e.mu.Lock()
	if _, seen := e.fullMediaRequested[key]; seen {
		e.mu.Unlock()
		return
	}
	e.fullMediaRequested[key] = struct{}{}
	c := e.client
	e.mu.Unlock()
	if c == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(e.ctx, 20*time.Second)
		defer cancel()
		if _, err := c.GetFullSizeImage(ctx, messageID, actionMessageID); err != nil {
			e.logger.Debug().Err(err).Str("message_id", messageID).Msg("GetFullSizeImage failed")
		}
	}()
}

// Media & Avatars

func decodeMediaKey(keyB64 string) ([]byte, error) {
	// Go's r.URL.Query().Get decodes unescaped '+' as space per x-www-form-urlencoded.
	normalized := strings.ReplaceAll(strings.Trim(keyB64, "\r\n\t"), " ", "+")
	var lastErr error
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		key, err := enc.DecodeString(normalized)
		if err == nil {
			return key, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = errors.New("empty key")
	}
	return nil, lastErr
}

func safeMediaCacheKey(mediaID string) string {
	if !strings.ContainsAny(mediaID, `/\:*?"<>|`) && (strings.HasPrefix(mediaID, "inline_") || strings.HasPrefix(mediaID, "local_")) {
		return mediaID
	}
	sum := sha256.Sum256([]byte(mediaID))
	return "m_" + hex.EncodeToString(sum[:])
}

func extForMimeType(mimeType string) string {
	switch strings.ToLower(strings.Split(mimeType, ";")[0]) {
	case "image/heic":
		return ".heic"
	case "image/heif":
		return ".heif"
	case "image/jpeg", "image/jpg":
		return ".jpg"
	case "image/png":
		return ".png"
	case "image/gif":
		return ".gif"
	case "image/webp":
		return ".webp"
	case "video/mp4":
		return ".mp4"
	case "video/quicktime":
		return ".mov"
	case "audio/mp4":
		return ".m4a"
	case "audio/mpeg":
		return ".mp3"
	case "application/pdf":
		return ".pdf"
	}
	if exts, _ := mime.ExtensionsByType(mimeType); len(exts) > 0 {
		return exts[0]
	}
	return ".bin"
}

func (e *Engine) GetMediaFile(ctx context.Context, mediaID, keyB64, mimeType string) (string, string, error) {
	cacheKey := safeMediaCacheKey(mediaID)
	// 1. Check disk cache first
	matches, _ := filepath.Glob(filepath.Join(e.store.MediaDir(), cacheKey+"*"))
	for _, path := range matches {
		if st, err := os.Stat(path); err == nil && st.Size() > 0 {
			if mimeType == "" {
				mimeType = mime.TypeByExtension(filepath.Ext(path))
			}
			return path, mimeType, nil
		}
	}

	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return "", "", errors.New("not connected")
	}

	key, err := decodeMediaKey(keyB64)
	if err != nil {
		return "", "", fmt.Errorf("invalid decryption key: %w", err)
	}

	reader, err := c.DownloadMedia(ctx, mediaID, key)
	if err != nil {
		return "", "", err
	}
	defer reader.Close()
	data, err := io.ReadAll(reader)
	if err != nil {
		return "", "", err
	}
	if mimeType == "" || mimeType == "application/octet-stream" {
		detected := http.DetectContentType(data)
		if len(data) >= 12 && string(data[4:8]) == "ftyp" {
			brand := string(data[8:12])
			if brand == "heic" || brand == "heix" || brand == "hevc" || brand == "mif1" {
				detected = "image/heic"
			}
		}
		mimeType = detected
	}
	ext := extForMimeType(mimeType)
	outPath := filepath.Join(e.store.MediaDir(), cacheKey+ext)
	if err := os.WriteFile(outPath, data, 0o600); err != nil {
		return "", "", err
	}
	return outPath, mimeType, nil
}

func (e *Engine) GetParticipantAvatar(ctx context.Context, participantID string) ([]byte, error) {
	if participantID == "" {
		return nil, errors.New("participantId required")
	}
	cachePath := filepath.Join(e.store.AvatarsDir(), participantID+".jpg")
	if b, err := os.ReadFile(cachePath); err == nil && len(b) > 0 {
		return b, nil
	}
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c == nil {
		return nil, errors.New("not connected")
	}
	resp, err := c.GetParticipantThumbnail(ctx, participantID)
	if err != nil || len(resp.GetThumbnail()) == 0 {
		return nil, errors.New("avatar not available")
	}
	data := resp.GetThumbnail()[0].GetData().GetImageBuffer()
	if len(data) == 0 {
		return nil, errors.New("empty avatar")
	}
	_ = os.WriteFile(cachePath, data, 0o600)
	return data, nil
}

// Outbox retry worker

func (e *Engine) outboxWorker() {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-ticker.C:
			e.flushOutbox()
		}
	}
}

func (e *Engine) flushOutbox() {
	e.mu.RLock()
	ready := e.state == protocol.StateConnected && e.client != nil
	e.mu.RUnlock()
	if !ready {
		return
	}
	items, err := e.store.ListOutbox()
	if err != nil || len(items) == 0 {
		return
	}
	for _, item := range items {
		conv, _ := e.store.GetConversation(item.ConversationID)
		ctx, cancel := context.WithTimeout(e.ctx, 15*time.Second)
		sendResp, err := e.sendLiveText(ctx, protocol.SendMessageRequest{
			ConversationID: item.ConversationID,
			Text:           item.Text,
			TmpID:          item.TmpID,
			ReplyToID:      item.ReplyToID,
			SIMNumber:      item.SIMNumber,
		}, item.TmpID, conv)
		cancel()

		if err == nil {
			_ = e.store.RemoveOutbox(item.TmpID)
			if failReason := e.checkSendResponse(sendResp); failReason != "" {
				if msg, _ := e.store.GetMessage(item.TmpID); msg != nil {
					msg.Status = "failed"
					msg.StatusText = failReason
					_, _ = e.store.UpsertMessage(*msg)
					e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: msg.ConversationID, Message: msg})
				}
			} else {
				if msg, _ := e.store.GetMessage(item.TmpID); msg != nil {
					msg.Status = "sending"
					msg.StatusText = ""
					_, _ = e.store.UpsertMessage(*msg)
					e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: msg.ConversationID, Message: msg})
				}
				e.schedulePendingReconcile(item.ConversationID, item.TmpID)
			}
			e.broadcastStatus()
		} else {
			item.Attempts++
			item.LastError = err.Error()
			if item.Attempts >= 10 {
				_ = e.store.RemoveOutbox(item.TmpID)
				if msg, _ := e.store.GetMessage(item.TmpID); msg != nil {
					msg.Status = "failed"
					msg.StatusText = err.Error()
					_, _ = e.store.UpsertMessage(*msg)
					e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: msg.ConversationID, Message: msg})
				}
			} else {
				_ = e.store.EnqueueOutbox(item)
			}
		}
	}
}

// Protobuf -> Protocol Conversion

func (e *Engine) mergeExistingConversation(conv protocol.Conversation) protocol.Conversation {
	if conv.ID == "" {
		return conv
	}
	existing, err := e.store.GetConversation(conv.ID)
	if err != nil || existing == nil {
		return conv
	}
	conv.Draft = existing.Draft
	if !conv.IsMuted && existing.IsMuted {
		// gmproto.Conversation does not carry mute state; preserve user's mute flag across syncs
		conv.IsMuted = true
	}
	if !conv.IsPinned && existing.IsPinned {
		// Preserve local pin state when server proto does not report pinned
		conv.IsPinned = true
	}
	if conv.Unread && existing.Unread && existing.UnreadCount > conv.UnreadCount {
		conv.UnreadCount = existing.UnreadCount
	}
	// Refine generic attachment preview (e.g. "You: Picture") using the exact cached latest message if available
	if (conv.PreviewText == "" || conv.PreviewText == "Picture" || conv.PreviewText == "You: Picture") && conv.LastMessageID != "" {
		if latest, _ := e.store.GetMessage(conv.LastMessageID); latest != nil {
			if better := formatMessagePreview(*latest); better != "" {
				conv.PreviewText = better
			}
		}
	}
	return conv
}

func (e *Engine) refreshConversationPreviewAfterDelete(convID, deletedMsgID string) {
	conv, _ := e.store.GetConversation(convID)
	if conv == nil {
		return
	}
	if conv.LastMessageID != deletedMsgID && conv.LastMessageID != "" {
		return
	}
	if latest, _ := e.store.LatestNonSystemMessage(convID); latest != nil {
		conv.LastMessageID = latest.ID
		conv.LastMessageTimestamp = latest.Timestamp
		conv.PreviewText = formatMessagePreview(*latest)
		_ = e.store.UpsertConversation(*conv)
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: conv.ID,
			Conversation:   conv,
		})
	}
}

func (e *Engine) cleanupMisclassifiedDeletedOTPs() {
	sysMsgs, err := e.store.ListSystemMessages()
	if err != nil {
		return
	}
	for _, m := range sysMsgs {
		if ExtractOTPCode(m.Text) != "" {
			_ = e.store.DeleteMessage(m.ID)
			e.broadcast(protocol.Event{
				Type:           "message_deleted",
				Timestamp:      protocol.NowMs(),
				ConversationID: m.ConversationID,
				MessageID:      m.ID,
			})
		}
	}
}

// GoogleCookies returns general .google.com session cookies (excluding messages-specific OSID)
// for authenticating embedded Google Photos picker requests on localhost.
func (e *Engine) GoogleCookies() map[string]string {
	var src map[string]string
	e.mu.RLock()
	c := e.client
	e.mu.RUnlock()
	if c != nil && c.AuthData != nil {
		c.AuthData.CookiesLock.RLock()
		if len(c.AuthData.Cookies) > 0 {
			src = make(map[string]string, len(c.AuthData.Cookies))
			for k, v := range c.AuthData.Cookies {
				src[k] = v
			}
		}
		c.AuthData.CookiesLock.RUnlock()
	}
	if len(src) == 0 {
		if auth, err := e.loadSession(); err == nil && auth != nil {
			src = auth.Cookies
		}
	}
	out := make(map[string]string)
	for k, v := range src {
		if v == "" || k == "OSID" || k == "__Secure-OSID" {
			continue
		}
		out[k] = v
	}
	return out
}

func convertConversation(rc *gmproto.Conversation) protocol.Conversation {
	if rc == nil {
		return protocol.Conversation{}
	}
	ts := normalizeTimestampMs(rc.GetLastMessageTimestamp())
	parts := make([]protocol.Participant, 0, len(rc.GetParticipants()))
	for _, p := range rc.GetParticipants() {
		parts = append(parts, protocol.Participant{
			ID:              p.GetID().GetParticipantID(),
			FirstName:       p.GetFirstName(),
			FullName:        p.GetFullName(),
			PhoneNumber:     p.GetID().GetNumber(),
			FormattedNumber: p.GetFormattedNumber(),
			AvatarHexColor:  p.GetAvatarHexColor(),
			ContactID:       p.GetContactID(),
			IsMe:            p.GetIsMe(),
		})
	}

	preview := formatLatestMessagePreview(rc.GetLatestMessage(), rc.GetLatestMessageID() != "")

	status := rc.GetStatus()
	isArchived := status == gmproto.ConversationStatus_ARCHIVED || status == gmproto.ConversationStatus_KEEP_ARCHIVED
	isSpam := status == gmproto.ConversationStatus_SPAM_FOLDER || status == gmproto.ConversationStatus_BLOCKED_FOLDER

	unreadCount := 0
	if rc.GetUnread() {
		unreadCount = 1
	}

	name := rc.GetName()
	if name == "" {
		for _, p := range parts {
			if !p.IsMe {
				if p.FullName != "" {
					name = p.FullName
				} else if p.FormattedNumber != "" {
					name = p.FormattedNumber
				} else if p.PhoneNumber != "" {
					name = p.PhoneNumber
				}
				break
			}
		}
	}

	return protocol.Conversation{
		ID:                   rc.GetConversationID(),
		Name:                 name,
		PreviewText:          preview,
		LastMessageID:        rc.GetLatestMessageID(),
		LastMessageTimestamp: ts,
		Unread:               rc.GetUnread(),
		UnreadCount:          unreadCount,
		IsGroupChat:          rc.GetIsGroupChat() || len(rc.GetOtherParticipants()) > 1,
		IsRCS:                rc.GetType() == gmproto.ConversationType_RCS,
		IsArchived:           isArchived,
		IsSpam:               isSpam,
		IsPinned:             rc.GetPinned(),
		ReadOnly:             rc.GetReadOnly(),
		AvatarHexColor:       rc.GetAvatarHexColor(),
		GroupAvatarURL:       rc.GetGroupAvatarURL(),
		DefaultOutgoingID:    rc.GetDefaultOutgoingID(),
		SIMNumber:            rc.GetSimCard().GetSIMData().GetSIMPayload().GetSIMNumber(),
		Participants:         parts,
	}
}

func (e *Engine) convertMessage(rm *gmproto.Message, conv *protocol.Conversation) protocol.Message {
	ts := normalizeTimestampMs(rm.GetTimestamp())
	var textParts []string
	var attachments []protocol.MediaAttachment

	for idx, info := range rm.GetMessageInfo() {
		switch d := info.GetData().(type) {
		case *gmproto.MessageInfo_MessageContent:
			if c := d.MessageContent.GetContent(); c != "" {
				textParts = append(textParts, c)
			}
		case *gmproto.MessageInfo_LocationContent:
			if c := d.LocationContent.GetMessageContent().GetContent(); c != "" {
				textParts = append(textParts, c)
			}
		case *gmproto.MessageInfo_MediaContent:
			mc := d.MediaContent
			if mc != nil {
				resolvedMime := mc.GetMimeType()
				if resolvedMime == "" {
					if mapped, ok := libgm.FormatToMediaType[mc.GetFormat()]; ok && mapped.Format != "" {
						resolvedMime = mapped.Format
					} else {
						resolvedMime = mediaFormatToMime(mc.GetFormat())
					}
				}
				// Skip empty Apple iMessage plugin metadata stubs (e.g. URLBalloonProvider) that carry no actual media
				if strings.HasPrefix(strings.ToLower(resolvedMime), "apple/plugin:") &&
					mc.GetMediaID() == "" &&
					mc.GetThumbnailMediaID() == "" &&
					len(mc.GetMediaData()) == 0 {
					continue
				}

				att := protocol.MediaAttachment{
					MediaID:          mc.GetMediaID(),
					ThumbnailMediaID: mc.GetThumbnailMediaID(),
					FileName:         mc.GetMediaName(),
					MimeType:         resolvedMime,
					Size:             mc.GetSize(),
					Width:            mc.GetDimensions().GetWidth(),
					Height:           mc.GetDimensions().GetHeight(),
					DecryptionKeyB64: base64.StdEncoding.EncodeToString(mc.GetDecryptionKey()),
					ThumbKeyB64:      base64.StdEncoding.EncodeToString(mc.GetThumbnailDecryptionKey()),
					ActionMessageID:  info.GetActionMessageID(),
				}

				// Persist inline protobuf thumbnail/media bytes directly to local cache when no remote MediaID exists
				if att.MediaID == "" && len(mc.GetMediaData()) > 0 {
					inlineBytes := mc.GetMediaData()
					if att.MimeType == "" || att.MimeType == "application/octet-stream" {
						att.MimeType = http.DetectContentType(inlineBytes)
					}
					ext := ".jpg"
					if exts, _ := mime.ExtensionsByType(att.MimeType); len(exts) > 0 {
						ext = exts[0]
					}
					inlineID := fmt.Sprintf("inline_%s_%d", rm.GetMessageID(), idx)
					localPath := filepath.Join(e.store.MediaDir(), inlineID+ext)
					if _, err := os.Stat(localPath); os.IsNotExist(err) {
						_ = os.WriteFile(localPath, inlineBytes, 0o600)
					}
					att.LocalPath = localPath
					if att.ThumbnailMediaID == "" {
						att.MediaID = inlineID
					}
				}

				// If we only have a thumbnail or inline preview for an image/video, ask the phone in the background for full-size media
				lowerMime := strings.ToLower(att.MimeType)
				isVisualMedia := strings.HasPrefix(lowerMime, "image/") || strings.HasPrefix(lowerMime, "video/") || lowerMime == ""
				if mc.GetMediaID() == "" && info.GetActionMessageID() != "" && isVisualMedia {
					e.requestFullSizeImageOnce(rm.GetMessageID(), info.GetActionMessageID())
				}

				attachments = append(attachments, att)
			}
		}
	}

	status, isFromMe, isSystem := mapMessageStatus(rm.GetMessageStatus().GetStatus())

	senderID := rm.GetParticipantID()
	senderName := ""
	senderNumber := ""
	if sp := rm.GetSenderParticipant(); sp != nil {
		if sp.GetIsMe() {
			isFromMe = true
		}
		senderName = sp.GetFullName()
		if senderName == "" {
			senderName = sp.GetFirstName()
		}
		senderNumber = sp.GetID().GetNumber()
		if senderNumber == "" {
			senderNumber = sp.GetFormattedNumber()
		}
	}
	if conv != nil {
		for _, p := range conv.Participants {
			if p.ID != "" && p.ID == senderID {
				if p.IsMe {
					isFromMe = true
				}
				if senderName == "" {
					senderName = p.FullName
					if senderName == "" {
						senderName = p.FirstName
					}
				}
				if senderNumber == "" {
					senderNumber = p.PhoneNumber
				}
				break
			}
		}
	}
	if isFromMe && senderName == "" {
		senderName = "You"
	}

	var reactions []protocol.Reaction
	for _, r := range rm.GetReactions() {
		emoji := r.GetData().GetUnicode()
		if emoji == "" {
			emoji = protoEmojiTypeToString(r.GetData().GetType())
		}
		if emoji != "" && len(r.GetParticipantIDs()) > 0 {
			reactions = append(reactions, protocol.Reaction{
				Emoji:          emoji,
				ParticipantIDs: append([]string(nil), r.GetParticipantIDs()...),
			})
		}
	}

	var linkPreview *protocol.LinkPreview
	if lp := rm.GetLinkPreview(); lp != nil && lp.GetURL() != "" {
		linkPreview = &protocol.LinkPreview{
			URL:         lp.GetURL(),
			Title:       lp.GetTitle(),
			Description: lp.GetDescription(),
			ImageURL:    lp.GetImageURL(),
			Domain:      lp.GetDomain(),
		}
	}

	var replyTo *protocol.ReplyInfo
	if rp := rm.GetReplyMessage(); rp != nil && rp.GetMessageID() != "" {
		replyTo = &protocol.ReplyInfo{
			MessageID: rp.GetMessageID(),
		}
		if orig, _ := e.store.GetMessage(rp.GetMessageID()); orig != nil {
			replyTo.Sender = orig.SenderName
			if orig.Text != "" {
				replyTo.Preview = orig.Text
			} else if len(orig.Attachments) > 0 {
				replyTo.Preview = attachmentPreviewLabel(orig.Attachments[0])
			}
		}
	}

	text := strings.Join(textParts, "\n")
	otpCode := ""
	if !isFromMe && !isSystem {
		otpCode = ExtractOTPCode(text)
	}

	return protocol.Message{
		ID:             rm.GetMessageID(),
		TmpID:          rm.GetTmpID(),
		ConversationID: rm.GetConversationID(),
		SenderID:       senderID,
		SenderName:     senderName,
		SenderNumber:   senderNumber,
		IsFromMe:       isFromMe,
		Timestamp:      ts,
		Text:           text,
		Subject:        rm.GetSubject(),
		Status:         status,
		StatusText:     rm.GetMessageStatus().GetStatusText(),
		IsRCS:          rm.GetType() == 3 || rm.GetType() == 4 || status == "read" || (conv != nil && conv.IsRCS),
		IsSystem:       isSystem,
		Attachments:    attachments,
		Reactions:      reactions,
		ReplyTo:        replyTo,
		LinkPreview:    linkPreview,
		OTPCode:        otpCode,
	}
}

func normalizeTimestampMs(raw int64) int64 {
	if raw <= 0 {
		return protocol.NowMs()
	}
	// Google Messages timestamps are in microseconds (> 1e14)
	if raw > 1_000_000_000_000_00 {
		return raw / 1000
	}
	// Seconds (< 1e11)
	if raw < 100_000_000_000 {
		return raw * 1000
	}
	return raw
}

func isDeletedMessageStatus(st gmproto.MessageStatusType) bool {
	return st == gmproto.MessageStatusType_MESSAGE_DELETED ||
		st == gmproto.MessageStatusType_INCOMING_DELETED ||
		st == gmproto.MessageStatusType_OUTGOING_DELETED
}

func mapMessageStatus(st gmproto.MessageStatusType) (status string, isFromMe bool, isSystem bool) {
	switch {
	case isDeletedMessageStatus(st):
		return "deleted", false, false
	case st >= 200 && st < 300:
		return "system", false, true
	case st == gmproto.MessageStatusType_OUTGOING_DISPLAYED:
		return "read", true, false
	case st == gmproto.MessageStatusType_OUTGOING_DELIVERED:
		return "delivered", true, false
	case st == gmproto.MessageStatusType_OUTGOING_COMPLETE:
		return "sent", true, false
	case st == gmproto.MessageStatusType_OUTGOING_SENDING,
		st == gmproto.MessageStatusType_OUTGOING_RESENDING,
		st == gmproto.MessageStatusType_OUTGOING_YET_TO_SEND,
		st == gmproto.MessageStatusType_OUTGOING_SEND_AFTER_PROCESSING,
		st == gmproto.MessageStatusType_OUTGOING_VALIDATING,
		st == gmproto.MessageStatusType_OUTGOING_AWAITING_RETRY:
		return "sending", true, false
	case st >= 1 && st <= 26:
		return "failed", true, false
	default:
		return "incoming", false, false
	}
}

func protoEmojiTypeToString(t gmproto.EmojiType) string {
	switch t {
	case gmproto.EmojiType_LIKE:
		return "👍"
	case gmproto.EmojiType_LOVE, gmproto.EmojiType_RED_HEART:
		return "❤️"
	case gmproto.EmojiType_LAUGH:
		return "😂"
	case gmproto.EmojiType_SURPRISED:
		return "😮"
	case gmproto.EmojiType_SAD, gmproto.EmojiType_CRYING_FACE:
		return "😢"
	case gmproto.EmojiType_ANGRY, gmproto.EmojiType_POUTING_FACE:
		return "😠"
	case gmproto.EmojiType_DISLIKE:
		return "👎"
	case gmproto.EmojiType_QUESTIONING:
		return "❓"
	default:
		return ""
	}
}

func mediaFormatToMime(f gmproto.MediaFormats) string {
	name := f.String()
	switch {
	case strings.Contains(name, "JPEG"):
		return "image/jpeg"
	case strings.Contains(name, "PNG"):
		return "image/png"
	case strings.Contains(name, "GIF"):
		return "image/gif"
	case strings.Contains(name, "WEBP"):
		return "image/webp"
	case strings.Contains(name, "HEIF"), strings.Contains(name, "HEIC"):
		return "image/heic"
	case strings.Contains(name, "MP4"):
		return "video/mp4"
	case strings.Contains(name, "AUDIO"), strings.Contains(name, "AAC"), strings.Contains(name, "OGG"), strings.Contains(name, "AMR"):
		return "audio/mp4"
	case strings.Contains(name, "PDF"):
		return "application/pdf"
	default:
		return "application/octet-stream"
	}
}

func formatLatestMessagePreview(latest *gmproto.LatestMessage, hasLatestID bool) string {
	if latest == nil {
		return ""
	}
	content := strings.TrimSpace(latest.GetDisplayContent())
	fromMe := latest.GetFromMe() != 0
	if content != "" {
		if fromMe && !strings.HasPrefix(content, "You:") {
			return content
		}
		return content
	}
	// Never fall back to latest.GetDisplayName() — that holds the sender's phone number/name!
	if hasLatestID || fromMe || latest.GetLatestMessageStatus() != nil {
		if fromMe {
			return "You: Picture"
		}
		return "Picture"
	}
	return ""
}

func formatMessagePreview(msg protocol.Message) string {
	text := strings.TrimSpace(msg.Text)
	if text != "" {
		return text
	}
	if len(msg.Attachments) > 0 {
		label := attachmentPreviewLabel(msg.Attachments[0])
		if msg.IsFromMe {
			return "You: " + label
		}
		return label
	}
	return ""
}

func attachmentPreviewLabel(att protocol.MediaAttachment) string {
	switch {
	case strings.HasPrefix(att.MimeType, "image/gif"):
		return "GIF"
	case strings.HasPrefix(att.MimeType, "image/"):
		return "Picture"
	case strings.HasPrefix(att.MimeType, "video/"):
		return "Video"
	case strings.HasPrefix(att.MimeType, "audio/"):
		return "Voice message"
	default:
		if att.FileName != "" {
			return att.FileName
		}
		return "Attachment"
	}
}

func applyLocalReaction(existing []protocol.Reaction, myID, emoji, action string) []protocol.Reaction {
	out := make([]protocol.Reaction, 0, len(existing)+1)
	added := false
	for _, r := range existing {
		// Remove myID if removing or switching
		if action == "remove" && r.Emoji == emoji {
			filtered := removeString(r.ParticipantIDs, myID)
			if len(filtered) > 0 {
				r.ParticipantIDs = filtered
				out = append(out, r)
			}
			continue
		}
		if action == "switch" {
			filtered := removeString(r.ParticipantIDs, myID)
			if r.Emoji == emoji {
				filtered = append(filtered, myID)
				added = true
			}
			if len(filtered) > 0 {
				r.ParticipantIDs = filtered
				out = append(out, r)
			}
			continue
		}
		if r.Emoji == emoji {
			if !containsString(r.ParticipantIDs, myID) {
				r.ParticipantIDs = append(r.ParticipantIDs, myID)
			}
			added = true
		}
		out = append(out, r)
	}
	if (action == "add" || action == "switch" || action == "") && !added {
		out = append(out, protocol.Reaction{Emoji: emoji, ParticipantIDs: []string{myID}})
	}
	return out
}

func removeString(slice []string, target string) []string {
	out := make([]string, 0, len(slice))
	for _, s := range slice {
		if s != target {
			out = append(out, s)
		}
	}
	return out
}

func containsString(slice []string, target string) bool {
	for _, s := range slice {
		if s == target {
			return true
		}
	}
	return false
}
