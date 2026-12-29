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
	"sort"
	"strings"
	"sync"
	"sync/atomic"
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

type markReadWatermark struct {
	messageID string
	timestamp int64
	markedAt  time.Time
}

type mediaFetchCall struct {
	done chan struct{}
	path string
	mime string
	err  error
}

type Engine struct {
	store  *store.Store
	logger zerolog.Logger

	mu                 sync.RWMutex
	client             *libgm.Client
	clientConnectMu    *sync.Mutex
	clientCtx          context.Context
	clientCancel       context.CancelFunc
	state              protocol.ConnectionState
	fullSyncRunning    bool
	fullSyncClient     *libgm.Client
	fullSyncSessionCtx context.Context
	phoneSyncing       bool
	phoneBatteryLow    bool
	phoneConnection    string
	rcsEnabled         bool
	statusMessage      string
	lastSyncAt         int64
	simCards           []protocol.SIMInfo
	rawSIMCards        []*gmproto.SIMCard
	fullMediaRequested map[string]struct{}
	inFlightSends      map[string]string
	liveRecentMsgs     map[string]time.Time
	liveRecentConvs    map[string]time.Time
	reconcilePending   map[string]time.Time
	pendingMarkRead    map[string]string            // convID -> messageID to mark read on next connected sync ("" = resolve latest)
	recentMarkRead     map[string]markReadWatermark // convID -> recently marked-read watermark to suppress stale unread echoes
	activePairing      *protocol.PairingStatus
	pairingCancel      context.CancelFunc
	pairingSession     *libgm.PairingSession
	pairingGen         uint64
	sessionGen         uint64
	accountGen         uint64
	reconnectGen       uint64
	prePairingState    protocol.ConnectionState
	takeoverCount      int
	lastTakeover       time.Time
	lastStaleReconnect time.Time
	autoReactivate     bool
	reconnectScheduled bool
	reconnectAttempts  int
	paused             bool
	pauseReason        string
	readyCh            chan struct{}

	outboxMu      sync.Mutex
	outboxClaimMu sync.Mutex
	draftSeq      map[string]uint64 // guarded by outboxClaimMu
	sessionSaveMu sync.Mutex
	mediaFetchMu  sync.Mutex
	mediaInFlight map[string]*mediaFetchCall // guarded by mediaFetchMu

	// Event fan-out for SSE subscribers
	subMu       sync.RWMutex
	subscribers map[chan protocol.Event]struct{}

	ctx    context.Context
	cancel context.CancelFunc
}

func New(st *store.Store, logger zerolog.Logger) *Engine {
	ctx, cancel := context.WithCancel(context.Background())
	e := &Engine{
		store:              st,
		logger:             logger,
		state:              protocol.StateUnpaired,
		autoReactivate:     true,
		fullMediaRequested: make(map[string]struct{}),
		inFlightSends:      make(map[string]string),
		liveRecentMsgs:     make(map[string]time.Time),
		liveRecentConvs:    make(map[string]time.Time),
		reconcilePending:   make(map[string]time.Time),
		pendingMarkRead:    make(map[string]string),
		recentMarkRead:     make(map[string]markReadWatermark),
		draftSeq:           make(map[string]uint64),
		mediaInFlight:      make(map[string]*mediaFetchCall),
		subscribers:        make(map[chan protocol.Event]struct{}),
		ctx:                ctx,
		cancel:             cancel,
	}
	_ = st.MarkInterruptedSendingAsFailed()
	go e.outboxWorker()
	go e.periodicSyncWorker()
	return e
}

func (e *Engine) Close() {
	e.mu.RLock()
	c := e.client
	canSave := c != nil && c.AuthData != nil && c.IsLoggedIn() &&
		e.state != protocol.StateUnpaired && e.state != protocol.StatePairing &&
		e.state != protocol.StateAuthExpired && e.state != protocol.StatePaused
	e.mu.RUnlock()
	if canSave {
		_ = e.saveSessionForClient(c)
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
	e.clientCtx = cCtx
	e.clientCancel = cCancel
	return cCtx
}

func (e *Engine) isClientActive(c *libgm.Client, ctx context.Context) bool {
	if c == nil || ctx.Err() != nil {
		return false
	}
	e.mu.RLock()
	active := e.client == c && !e.paused
	e.mu.RUnlock()
	return active
}

// isClientRetired reports whether c is no longer the active client (replaced, unpaired, or paused).
// Unlike isClientActive, this stays false when c is still active and only an older clientCtx was superseded.
func (e *Engine) isClientRetired(c *libgm.Client) bool {
	if c == nil {
		return true
	}
	e.mu.RLock()
	retired := e.client != c || e.paused
	e.mu.RUnlock()
	return retired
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
	if e.state == protocol.StateAuthExpired || e.state == protocol.StateUnpaired || e.state == protocol.StatePairing {
		paired = false
	}
	connected := !e.paused && e.state == protocol.StateConnected
	st := protocol.StatusResponse{
		State:           e.state,
		Paired:          paired,
		Connected:       connected,
		Syncing:         e.fullSyncRunning || e.phoneSyncing,
		PhoneBatteryLow: e.phoneBatteryLow,
		PhoneConnection: e.phoneConnection,
		RCSEnabled:      e.rcsEnabled,
		StatusMessage:   e.statusMessage,
		LastSyncAt:      e.lastSyncAt,
		AccountGen:      e.accountGen,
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
	// AuthData.MarshalJSON acquires auth.CookiesLock.RLock() internally; do NOT take it here (recursive RLock deadlocks in Go).
	data, err := json.MarshalIndent(auth, "", "  ")
	if err != nil {
		return err
	}
	e.sessionSaveMu.Lock()
	defer e.sessionSaveMu.Unlock()
	// Keep an atomic backup of the previous valid session file before atomic replacement
	if existing, err := os.ReadFile(e.sessionPath()); err == nil && len(existing) > 0 {
		_ = atomicWriteFile(e.sessionPath()+".bak", existing, 0o600)
	}
	return atomicWriteFile(e.sessionPath(), data, 0o600)
}

// saveSessionForClient serializes session persistence against Unpair/CancelPairing file deletion
// and refuses to write if c is no longer the active client (preventing session resurrection).
func (e *Engine) saveSessionForClient(c *libgm.Client) error {
	if c == nil || c.AuthData == nil {
		return nil
	}
	data, err := json.MarshalIndent(c.AuthData, "", "  ")
	if err != nil {
		return err
	}
	e.sessionSaveMu.Lock()
	defer e.sessionSaveMu.Unlock()
	e.mu.RLock()
	active := e.client == c && e.state != protocol.StateUnpaired && e.state != protocol.StatePairing && e.state != protocol.StateAuthExpired
	e.mu.RUnlock()
	if !active {
		return nil
	}
	if existing, err := os.ReadFile(e.sessionPath()); err == nil && len(existing) > 0 {
		_ = atomicWriteFile(e.sessionPath()+".bak", existing, 0o600)
	}
	return atomicWriteFile(e.sessionPath(), data, 0o600)
}

// replaceSessionBytesLocked writes a newly paired account's session while the caller holds e.sessionSaveMu,
// removing any stale backup file from a previous account without copying it into session.json.bak.
func (e *Engine) replaceSessionBytesLocked(data []byte) error {
	if len(data) == 0 {
		return nil
	}
	_ = os.Remove(e.sessionPath() + ".bak")
	_ = os.Remove(e.sessionPath() + ".tmp")
	return atomicWriteFile(e.sessionPath(), data, 0o600)
}

func (e *Engine) saveSessionIfGen(auth *libgm.AuthData, gen uint64, expectedState protocol.ConnectionState) error {
	if auth == nil {
		return nil
	}
	data, err := json.MarshalIndent(auth, "", "  ")
	if err != nil {
		return err
	}
	e.sessionSaveMu.Lock()
	defer e.sessionSaveMu.Unlock()
	e.mu.RLock()
	ok := e.sessionGen == gen && e.state == expectedState
	e.mu.RUnlock()
	if !ok {
		return nil
	}
	if existing, err := os.ReadFile(e.sessionPath()); err == nil && len(existing) > 0 {
		_ = atomicWriteFile(e.sessionPath()+".bak", existing, 0o600)
	}
	return atomicWriteFile(e.sessionPath(), data, 0o600)
}

func (e *Engine) resetAccountStateLocked() {
	e.accountGen++
	e.phoneSyncing = false
	e.fullSyncRunning = false
	e.fullSyncClient = nil
	e.fullSyncSessionCtx = nil
	e.phoneBatteryLow = false
	e.phoneConnection = ""
	e.rcsEnabled = false
	e.lastSyncAt = 0
	e.simCards = nil
	e.rawSIMCards = nil
	e.takeoverCount = 0
	e.lastStaleReconnect = time.Time{}
	e.reconnectGen++
	e.reconnectScheduled = false
	e.reconnectAttempts = 0
	e.prePairingState = ""
	e.fullMediaRequested = make(map[string]struct{})
	e.inFlightSends = make(map[string]string)
	e.liveRecentMsgs = make(map[string]time.Time)
	e.liveRecentConvs = make(map[string]time.Time)
	e.reconcilePending = make(map[string]time.Time)
	e.pendingMarkRead = make(map[string]string)
	e.recentMarkRead = make(map[string]markReadWatermark)
	e.draftSeq = make(map[string]uint64)
}

// restoreOrFailPairingLocked transitions out of StatePairing after a failed, timed-out, or cancelled
// pairing attempt without bouncing StateAuthExpired or desyncing from a valid saved session on disk.
func (e *Engine) restoreOrFailPairingLocked(fallbackMsg string) (uint64, bool) {
	prev := e.prePairingState
	e.prePairingState = ""
	if prev == protocol.StateAuthExpired {
		e.state = protocol.StateAuthExpired
		e.statusMessage = fallbackMsg
		return 0, false
	}
	if prev != "" && prev != protocol.StateUnpaired && e.hasSavedSession() {
		e.sessionGen++
		e.state = protocol.StateConnecting
		e.statusMessage = "Restoring previous session…"
		return e.sessionGen, true
	}
	e.state = protocol.StateUnpaired
	e.statusMessage = fallbackMsg
	return 0, false
}

func (e *Engine) closeReadyChLocked() {
	if e.readyCh != nil {
		select {
		case <-e.readyCh:
		default:
			close(e.readyCh)
		}
	}
}

func (e *Engine) connectMutexForClient(c *libgm.Client) *sync.Mutex {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.client != c || e.paused {
		return nil
	}
	if e.clientConnectMu == nil {
		e.clientConnectMu = &sync.Mutex{}
	}
	return e.clientConnectMu
}

// connectClient and reconnectClient serialize libgm's Connect/Reconnect calls per client so a
// superseded caller never overwrites a newer attempt's long-poll on the same client, a stalled old
// client never blocks a new client, and c.Disconnect() only runs when c was retired (not superseded ctx).
func (e *Engine) connectClient(c *libgm.Client, clientCtx context.Context) error {
	mu := e.connectMutexForClient(c)
	if mu == nil {
		if e.isClientRetired(c) {
			c.Disconnect()
		}
		return context.Canceled
	}
	mu.Lock()
	defer mu.Unlock()
	if !e.isClientActive(c, clientCtx) {
		if e.isClientRetired(c) {
			c.Disconnect()
		}
		return context.Canceled
	}
	err := c.Connect(clientCtx)
	if !e.isClientActive(c, clientCtx) {
		if e.isClientRetired(c) {
			c.Disconnect()
		}
		return context.Canceled
	}
	return err
}

func (e *Engine) reconnectClient(c *libgm.Client, clientCtx context.Context) error {
	mu := e.connectMutexForClient(c)
	if mu == nil {
		if e.isClientRetired(c) {
			c.Disconnect()
		}
		return context.Canceled
	}
	mu.Lock()
	defer mu.Unlock()
	if !e.isClientActive(c, clientCtx) {
		if e.isClientRetired(c) {
			c.Disconnect()
		}
		return context.Canceled
	}
	err := c.Reconnect(clientCtx)
	if !e.isClientActive(c, clientCtx) {
		if e.isClientRetired(c) {
			c.Disconnect()
		}
		return context.Canceled
	}
	return err
}

func (e *Engine) markSendInFlight(tmpID, convID string) {
	if tmpID == "" {
		return
	}
	e.mu.Lock()
	e.inFlightSends[tmpID] = convID
	e.mu.Unlock()
}

func (e *Engine) clearSendInFlight(tmpID string) {
	if tmpID == "" {
		return
	}
	e.mu.Lock()
	delete(e.inFlightSends, tmpID)
	e.mu.Unlock()
}

func (e *Engine) isSendInFlight(tmpID string) bool {
	if tmpID == "" {
		return false
	}
	e.mu.RLock()
	_, ok := e.inFlightSends[tmpID]
	e.mu.RUnlock()
	return ok
}

func (e *Engine) currentAccountGen() uint64 {
	e.mu.RLock()
	g := e.accountGen
	e.mu.RUnlock()
	return g
}

func (e *Engine) recordLiveMessage(id string) {
	if id == "" {
		return
	}
	now := time.Now()
	e.mu.Lock()
	e.liveRecentMsgs[id] = now
	if len(e.liveRecentMsgs) > 512 {
		cutoff := now.Add(-5 * time.Minute)
		for k, ts := range e.liveRecentMsgs {
			if ts.Before(cutoff) {
				delete(e.liveRecentMsgs, k)
			}
		}
	}
	e.mu.Unlock()
}

func (e *Engine) liveMessagesSince(since time.Time) []string {
	e.mu.RLock()
	var ids []string
	for k, ts := range e.liveRecentMsgs {
		if !ts.Before(since) {
			ids = append(ids, k)
		}
	}
	e.mu.RUnlock()
	return ids
}

func (e *Engine) recordLiveConversation(id string) {
	if id == "" {
		return
	}
	now := time.Now()
	e.mu.Lock()
	e.liveRecentConvs[id] = now
	if len(e.liveRecentConvs) > 256 {
		cutoff := now.Add(-5 * time.Minute)
		for k, ts := range e.liveRecentConvs {
			if ts.Before(cutoff) {
				delete(e.liveRecentConvs, k)
			}
		}
	}
	e.mu.Unlock()
}

func (e *Engine) liveConversationsSince(since time.Time) []string {
	e.mu.RLock()
	var ids []string
	for k, ts := range e.liveRecentConvs {
		if !ts.Before(since) {
			ids = append(ids, k)
		}
	}
	e.mu.RUnlock()
	return ids
}

func (e *Engine) snapshotInFlightSends() map[string]struct{} {
	e.mu.RLock()
	cp := make(map[string]struct{}, len(e.inFlightSends))
	for k := range e.inFlightSends {
		cp[k] = struct{}{}
	}
	e.mu.RUnlock()
	return cp
}

func (e *Engine) snapshotInFlightConversations() []string {
	e.mu.RLock()
	var convs []string
	for _, convID := range e.inFlightSends {
		if convID != "" {
			convs = append(convs, convID)
		}
	}
	e.mu.RUnlock()
	return convs
}

func (e *Engine) removeSessionFiles() {
	e.sessionSaveMu.Lock()
	defer e.sessionSaveMu.Unlock()
	_ = os.Remove(e.sessionPath())
	_ = os.Remove(e.sessionPath() + ".bak")
	_ = os.Remove(e.sessionPath() + ".tmp")
}

func (e *Engine) loadSession() (*libgm.AuthData, error) {
	e.sessionSaveMu.Lock()
	defer e.sessionSaveMu.Unlock()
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
	return e.startGuarded(false, 0)
}

func (e *Engine) startIfSessionGen(expectedGen uint64) error {
	return e.startGuarded(true, expectedGen)
}

func (e *Engine) startGuarded(checkGen bool, expectedGen uint64) error {
	auth, err := e.loadSession()
	if err != nil {
		e.mu.Lock()
		if checkGen && e.sessionGen != expectedGen {
			e.mu.Unlock()
			return nil
		}
		if os.IsNotExist(err) {
			e.state = protocol.StateUnpaired
			e.statusMessage = "Not paired with Google Messages"
		} else {
			e.logger.Warn().Err(err).Msg("Failed to load saved session")
			e.state = protocol.StateUnpaired
			e.statusMessage = "Saved session could not be loaded"
		}
		e.closeReadyChLocked()
		e.mu.Unlock()
		e.broadcastStatus()
		return nil
	}
	return e.connectWithAuthGuarded(auth, checkGen, expectedGen)
}

func (e *Engine) connectWithAuth(auth *libgm.AuthData) error {
	return e.connectWithAuthGuarded(auth, false, 0)
}

func (e *Engine) connectWithAuthGuarded(auth *libgm.AuthData, checkGen bool, expectedGen uint64) error {
	e.mu.Lock()
	if checkGen && (e.sessionGen != expectedGen || e.paused || e.state == protocol.StateUnpaired || e.state == protocol.StatePairing || e.state == protocol.StateAuthExpired) {
		e.mu.Unlock()
		return nil
	}
	e.sessionGen++
	e.reconnectGen++
	e.reconnectScheduled = false
	e.paused = false
	e.pauseReason = ""
	if e.client != nil {
		e.client.Disconnect()
	}
	clientCtx := e.newClientContextLocked()
	c := libgm.NewClient(auth, nil, e.logger, exhttp.SensibleClientSettings)
	configureClient(c)
	var retiredDisconnectOnce sync.Once
	c.SetEventHandler(func(rawEvt any) {
		if e.isClientRetired(c) {
			// Self-healing teardown if c.Disconnect() raced ahead of libgm's go c.doLongPoll() listenID++
			retiredDisconnectOnce.Do(func() { go c.Disconnect() })
			return
		}
		e.handleClientEvent(c, rawEvt)
	})
	e.client = c
	e.clientConnectMu = &sync.Mutex{}
	e.closeReadyChLocked()
	e.readyCh = make(chan struct{})
	e.state = protocol.StateConnecting
	e.statusMessage = "Connecting to Google Messages…"
	mySessionGen := e.sessionGen
	myReconnectGen := e.reconnectGen
	e.mu.Unlock()
	e.broadcastStatus()
	e.startConnectWatchdog(c, mySessionGen, myReconnectGen, 20*time.Second)

	go func() {
		// Refresh cookies/config best-effort without failing connection if temporarily offline
		cfgCtx, cfgCancel := context.WithTimeout(clientCtx, 15*time.Second)
		if err := c.FetchConfig(cfgCtx); err == nil && e.isClientActive(c, clientCtx) {
			_ = e.saveSessionForClient(c)
		}
		cfgCancel()

		if !e.isClientActive(c, clientCtx) {
			if e.isClientRetired(c) {
				c.Disconnect()
			}
			return
		}

		// IMPORTANT: c.Connect retains the passed context for the lifetime of the long-polling loop.
		// Never pass a short-lived timeout context here!
		if err := e.connectClient(c, clientCtx); err != nil {
			if !e.isClientActive(c, clientCtx) {
				return
			}
			e.logger.Error().Err(err).Msg("Failed to connect libgm client")
			if isAuthExpiredError(err) {
				e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
				return
			}
			if e.setStateIfActiveClient(c, protocol.StateReconnecting, "Connection failed, retrying…") {
				e.scheduleReconnect(3 * time.Second)
			}
		} else if e.isClientActive(c, clientCtx) {
			_ = e.saveSessionForClient(c)
		}
	}()
	return nil
}

func isAuthExpiredError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, events.ErrInvalidCredentials) || errors.Is(err, events.ErrRequestedEntityNotFound) {
		return true
	}
	var httpErr events.HTTPError
	if errors.As(err, &httpErr) && httpErr.Resp != nil {
		code := httpErr.Resp.StatusCode
		if code == http.StatusUnauthorized || code == http.StatusForbidden || code == http.StatusNotFound {
			return true
		}
	}
	return false
}

func (e *Engine) setState(state protocol.ConnectionState, msg string) {
	e.mu.Lock()
	e.state = state
	e.statusMessage = msg
	if state == protocol.StateConnected || isInactiveStateLocked(state) {
		e.closeReadyChLocked()
	}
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

	e.mu.Lock()
	if e.state != protocol.StatePairing {
		e.prePairingState = e.state
	}
	prevPairing := e.detachPairingLocked()
	prevClient := e.client
	e.client = nil
	e.clientConnectMu = nil
	prevClientCancel := e.clientCancel
	e.clientCancel = nil
	e.clientCtx = nil
	e.sessionGen++
	e.reconnectGen++
	e.reconnectScheduled = false
	e.paused = false
	e.pauseReason = ""
	e.closeReadyChLocked()
	e.pairingGen++
	myGen := e.pairingGen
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
	cleanupDetachedPairing(prevPairing)
	if prevClientCancel != nil {
		prevClientCancel()
	}
	if prevClient != nil && prevClient != prevPairing.client {
		prevClient.Disconnect()
	}
	e.broadcastStatus()

	auth := libgm.NewAuthData()
	auth.SetCookies(cookies)
	// Pass engine-lifetime bgCtx to libgm's StartGaiaPairing so cancelling pairCtx never causes libgm's
	// doLongPoll retry loop to deadlock longPollConnectWait.Wait(); c.Disconnect() / c.Reconnect() close it cleanly.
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
		attemptClient := libgm.NewClient(auth, nil, e.logger, exhttp.SensibleClientSettings)
		configureClient(attemptClient)
		attemptClient.GaiaHackyDeviceSwitcher = attempt
		var retiredDisconnectOnce sync.Once
		var abandoned atomic.Bool
		attemptClient.SetEventHandler(func(rawEvt any) {
			e.mu.RLock()
			retired := abandoned.Load() || e.paused || (e.client != attemptClient && (e.state != protocol.StatePairing || e.pairingGen != myGen))
			e.mu.RUnlock()
			if retired {
				retiredDisconnectOnce.Do(func() { go attemptClient.Disconnect() })
				return
			}
			e.handleClientEvent(attemptClient, rawEvt)
		})
		c = attemptClient

		if cfgErr := attemptClient.FetchConfig(logPairCtx); cfgErr != nil {
			e.logger.Warn().Err(cfgErr).Int("attempt", attempt).Msg("FetchConfig before gaia pairing failed")
		} else {
			e.logger.Info().Str("email", attemptClient.Config.GetDeviceInfo().GetEmail()).Msg("FetchConfig succeeded for gaia pairing")
		}

		emoji, ps, err = attemptClient.StartGaiaPairing(logPairCtx, bgCtx)
		if err == nil {
			break
		}
		e.logger.Warn().Err(err).Int("attempt", attempt).Msg("StartGaiaPairing attempt failed")
		abandoned.Store(true)
		attemptClient.Disconnect()
		if !strings.Contains(err.Error(), "UNKNOWN_DO_NOT_USE") || pairCtx.Err() != nil {
			break
		}
		time.Sleep(1500 * time.Millisecond)
	}

	if err != nil {
		pairCancel()
		friendly := friendlyPairingError(err)
		var restoreGen uint64
		shouldRestore := false
		e.mu.Lock()
		isCurrent := e.pairingGen == myGen
		if isCurrent {
			e.pairingCancel = nil
			e.activePairing = &protocol.PairingStatus{
				Mode:  "gaia",
				Stage: "failed",
				Error: friendly,
			}
			restoreGen, shouldRestore = e.restoreOrFailPairingLocked(friendly)
		}
		e.mu.Unlock()
		if isCurrent {
			e.broadcastStatus()
			if shouldRestore {
				go func() { _ = e.startIfSessionGen(restoreGen) }()
			}
		}
		return nil, errors.New(friendly)
	}

	emojiURL := libgm.GetEmojiSVG(emoji)
	e.mu.Lock()
	if e.pairingGen != myGen {
		e.mu.Unlock()
		pairCancel()
		go func() {
			ctx, cxl := context.WithTimeout(context.Background(), 5*time.Second)
			defer cxl()
			_ = c.CancelGaiaPairing(ctx, ps)
			c.Disconnect()
		}()
		return nil, context.Canceled
	}
	e.client = c
	e.clientConnectMu = &sync.Mutex{}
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
			var restoreGen uint64
			shouldRestore := false
			e.mu.Lock()
			isCurrent := e.pairingGen == myGen && e.client == c
			var stCopy protocol.PairingStatus
			if isCurrent {
				stage := "failed"
				if errors.Is(err, context.Canceled) {
					stage = "cancelled"
				}
				e.activePairing = &protocol.PairingStatus{
					Mode:  "gaia",
					Stage: stage,
					Error: friendly,
				}
				e.pairingSession = nil
				e.client = nil
				e.clientConnectMu = nil
				restoreGen, shouldRestore = e.restoreOrFailPairingLocked(friendly)
				stCopy = *e.activePairing
			}
			e.mu.Unlock()
			c.Disconnect()
			if isCurrent {
				e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
				e.broadcastStatus()
				if shouldRestore {
					go func() { _ = e.startIfSessionGen(restoreGen) }()
				}
			}
			return
		}

		// Marshal the new account's AuthData outside engine locks, then atomically transition state,
		// replace session.json (deleting any previous account's .bak), and wipe the store under
		// outboxClaimMu -> sessionSaveMu -> e.mu so neither Pause()/Resume() nor CancelPairing() can race.
		var sessionData []byte
		var marshalErr error
		if c.AuthData != nil {
			sessionData, marshalErr = json.MarshalIndent(c.AuthData, "", "  ")
		}
		e.outboxClaimMu.Lock()
		e.sessionSaveMu.Lock()
		e.mu.Lock()
		if e.pairingGen != myGen || e.client != c {
			e.mu.Unlock()
			e.sessionSaveMu.Unlock()
			e.outboxClaimMu.Unlock()
			c.Disconnect()
			return
		}
		e.pairingSession = nil
		e.pairingCancel = nil
		e.resetAccountStateLocked()
		e.activePairing = &protocol.PairingStatus{
			Mode:  "gaia",
			Stage: "paired",
		}
		e.state = protocol.StateConnecting
		e.statusMessage = "Paired! Syncing your messages…"
		e.readyCh = make(chan struct{})
		clientCtx := e.newClientContextLocked()
		stCopy := *e.activePairing
		mySessionGen := e.sessionGen
		myReconnectGen := e.reconnectGen
		e.mu.Unlock()

		if marshalErr != nil {
			e.logger.Error().Err(marshalErr).Msg("Failed to marshal auth session")
		} else if err := e.replaceSessionBytesLocked(sessionData); err != nil {
			e.logger.Error().Err(err).Msg("Failed to persist auth session")
		}
		e.sessionSaveMu.Unlock()

		// Clear any stale cached data before syncing newly paired account
		_ = e.store.ClearAll()
		e.outboxClaimMu.Unlock()

		// Start authenticated long-poll via reconnectClient (which closes the pairing stream and
		// disconnects c ONLY if Pause()/Unpair()/re-pair retired c) BEFORE broadcasting "paired".
		if e.isClientRetired(c) {
			c.Disconnect()
			return
		}
		var reconnectErr error
		if e.isClientActive(c, clientCtx) {
			reconnectErr = e.reconnectClient(c, clientCtx)
			if e.isClientRetired(c) {
				return
			}
		}

		e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
		e.broadcastStatus()

		if reconnectErr != nil && !errors.Is(reconnectErr, context.Canceled) {
			e.logger.Error().Err(reconnectErr).Msg("Reconnect after gaia pairing failed")
			if isAuthExpiredError(reconnectErr) {
				e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
				return
			}
			if e.setStateIfActiveClient(c, protocol.StateReconnecting, "Paired — connecting to phone…") {
				e.scheduleReconnect(2 * time.Second)
			}
		} else if e.isClientActive(c, clientCtx) {
			_ = e.saveSessionForClient(c)
			e.startConnectWatchdog(c, mySessionGen, myReconnectGen, 20*time.Second)
		}
	}()

	return &cp, nil
}

func (e *Engine) StartQRPairing() (*protocol.PairingStatus, error) {
	e.mu.Lock()
	if e.state != protocol.StatePairing {
		e.prePairingState = e.state
	}
	prevPairing := e.detachPairingLocked()
	prevClient := e.client
	e.client = nil
	e.clientConnectMu = nil
	e.sessionGen++
	e.reconnectGen++
	e.reconnectScheduled = false
	e.paused = false
	e.pauseReason = ""
	e.closeReadyChLocked()
	e.pairingGen++
	myGen := e.pairingGen
	clientCtx := e.newClientContextLocked()
	pairCtx, pairCancel := context.WithTimeout(e.ctx, 3*time.Minute)
	e.pairingCancel = pairCancel
	e.state = protocol.StatePairing
	e.statusMessage = "Generating QR code…"
	e.activePairing = &protocol.PairingStatus{
		Mode:      "qr",
		Stage:     "starting",
		StartedAt: protocol.NowMs(),
	}
	e.mu.Unlock()
	cleanupDetachedPairing(prevPairing)
	if prevClient != nil && prevClient != prevPairing.client {
		prevClient.Disconnect()
	}
	e.broadcastStatus()

	auth := libgm.NewAuthData()
	c := libgm.NewClient(auth, nil, e.logger, exhttp.SensibleClientSettings)
	configureClient(c)
	var retiredDisconnectOnce sync.Once
	var abandoned atomic.Bool
	c.SetEventHandler(func(rawEvt any) {
		e.mu.RLock()
		retired := abandoned.Load() || e.paused || (e.client != c && (e.state != protocol.StatePairing || e.pairingGen != myGen))
		e.mu.RUnlock()
		if retired {
			retiredDisconnectOnce.Do(func() { go c.Disconnect() })
			return
		}
		e.handleClientEvent(c, rawEvt)
	})
	// Install PairCallback so libgm does NOT spawn its own un-cancellable 2s Reconnect(context.TODO()) goroutine;
	// we handle session persistence and context-bound reconnect cleanly in handleQRPairComplete.
	pairCB := func(data *gmproto.PairedData) {
		e.handleQRPairComplete(c, clientCtx, data)
	}
	c.PairCallback.Store(&pairCB)

	// Pass the long-lived clientCtx to StartLogin (which retains it for the long-poll loop),
	// and expire pairing after 3 minutes only if still in StatePairing.
	qrURL, err := c.StartLogin(clientCtx)
	if err != nil {
		abandoned.Store(true)
		pairCancel()
		c.Disconnect()
		friendly := fmt.Sprintf("QR pairing failed (Google retired QR pairing in many regions — use Google Account sign-in instead): %v", err)
		var restoreGen uint64
		var staleClientCancel context.CancelFunc
		shouldRestore := false
		e.mu.Lock()
		isCurrent := e.pairingGen == myGen
		if isCurrent {
			e.pairingCancel = nil
			staleClientCancel = e.clientCancel
			e.clientCancel = nil
			e.clientCtx = nil
			e.activePairing = &protocol.PairingStatus{
				Mode:  "qr",
				Stage: "failed",
				Error: friendly,
			}
			restoreGen, shouldRestore = e.restoreOrFailPairingLocked("QR pairing unavailable: " + err.Error())
		}
		e.mu.Unlock()
		if staleClientCancel != nil {
			staleClientCancel()
		}
		if isCurrent {
			e.broadcastStatus()
			if shouldRestore {
				go func() { _ = e.startIfSessionGen(restoreGen) }()
			}
		}
		return nil, errors.New(friendly)
	}

	psStatus := &protocol.PairingStatus{
		Mode:      "qr",
		Stage:     "awaiting_qr",
		QRData:    qrURL,
		StartedAt: protocol.NowMs(),
	}
	e.mu.Lock()
	if e.pairingGen != myGen {
		e.mu.Unlock()
		pairCancel()
		c.Disconnect()
		return nil, context.Canceled
	}
	e.client = c
	e.clientConnectMu = &sync.Mutex{}
	e.activePairing = psStatus
	e.statusMessage = "Scan QR code with Google Messages on your Android phone"
	cp := *psStatus
	e.mu.Unlock()

	go func() {
		<-pairCtx.Done()
		// Only report timeout when the 3-minute deadline actually expired (not on user CancelPairing)
		if !errors.Is(pairCtx.Err(), context.DeadlineExceeded) {
			return
		}
		var restoreGen uint64
		shouldRestore := false
		e.mu.Lock()
		stillWaiting := e.pairingGen == myGen && e.client == c && e.state == protocol.StatePairing
		if stillWaiting {
			e.client = nil
			e.clientConnectMu = nil
			e.pairingCancel = nil
			e.activePairing = &protocol.PairingStatus{
				Mode:  "qr",
				Stage: "failed",
				Error: "QR pairing timed out — please try again",
			}
			if e.clientCancel != nil {
				e.clientCancel()
				e.clientCancel = nil
				e.clientCtx = nil
			}
			restoreGen, shouldRestore = e.restoreOrFailPairingLocked("QR pairing timed out")
		}
		e.mu.Unlock()
		if stillWaiting {
			c.Disconnect()
			e.broadcastStatus()
			if shouldRestore {
				go func() { _ = e.startIfSessionGen(restoreGen) }()
			}
		}
	}()

	e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &cp})
	e.broadcastStatus()
	return &cp, nil
}

func (e *Engine) handleQRPairComplete(c *libgm.Client, clientCtx context.Context, data *gmproto.PairedData) {
	e.logger.Info().Str("phone_id", data.GetMobile().GetSourceID()).Msg("QR pairing succeeded")
	var sessionData []byte
	if c != nil && c.AuthData != nil {
		sessionData, _ = json.MarshalIndent(c.AuthData, "", "  ")
	}
	e.outboxClaimMu.Lock()
	e.sessionSaveMu.Lock()
	e.mu.Lock()
	if e.client != c || e.paused || e.state != protocol.StatePairing {
		e.mu.Unlock()
		e.sessionSaveMu.Unlock()
		e.outboxClaimMu.Unlock()
		return
	}
	pairCancel := e.pairingCancel
	e.pairingCancel = nil
	e.resetAccountStateLocked()
	e.state = protocol.StateConnecting
	e.statusMessage = "Paired! Syncing your messages…"
	e.readyCh = make(chan struct{})
	e.activePairing = &protocol.PairingStatus{Mode: "qr", Stage: "paired"}
	stCopy := *e.activePairing
	mySessionGen := e.sessionGen
	myReconnectGen := e.reconnectGen
	e.mu.Unlock()

	_ = e.replaceSessionBytesLocked(sessionData)
	e.sessionSaveMu.Unlock()

	_ = e.store.ClearAll()
	e.outboxClaimMu.Unlock()

	if pairCancel != nil {
		pairCancel()
	}
	e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
	e.broadcastStatus()

	// Wait 2s for the phone to save pair data (respecting Pause/Unpair/Cancel via clientCtx), then reconnect cleanly.
	go func() {
		select {
		case <-clientCtx.Done():
			return
		case <-time.After(2 * time.Second):
		}
		if !e.isClientActive(c, clientCtx) {
			return
		}
		if err := e.reconnectClient(c, clientCtx); err != nil {
			if !e.isClientActive(c, clientCtx) {
				return
			}
			e.logger.Warn().Err(err).Msg("Post-QR reconnect failed")
			if isAuthExpiredError(err) {
				e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
				return
			}
			if e.setStateIfActiveClient(c, protocol.StateReconnecting, "Paired — connecting to phone…") {
				e.scheduleReconnect(2 * time.Second)
			}
		} else if e.isClientActive(c, clientCtx) {
			e.startConnectWatchdog(c, mySessionGen, myReconnectGen, 20*time.Second)
		}
	}()
}

type detachedPairing struct {
	cancel       context.CancelFunc
	clientCancel context.CancelFunc
	ps           *libgm.PairingSession
	client       *libgm.Client
	wasPairing   bool
}

// detachPairingLocked atomically detaches any in-progress pairing attempt without modifying e.state
// or e.prePairingState so callers (StartGaiaPairing, StartQRPairing, Unpair, CancelPairing) can
// transition directly to their target state with zero transient StateUnpaired window.
func (e *Engine) detachPairingLocked() detachedPairing {
	e.pairingGen++
	d := detachedPairing{
		cancel:     e.pairingCancel,
		ps:         e.pairingSession,
		wasPairing: e.state == protocol.StatePairing,
	}
	e.pairingCancel = nil
	e.pairingSession = nil
	e.activePairing = nil
	if d.wasPairing {
		d.client = e.client
		e.client = nil
		e.clientConnectMu = nil
		d.clientCancel = e.clientCancel
		e.clientCancel = nil
		e.clientCtx = nil
		e.closeReadyChLocked()
	}
	return d
}

func cleanupDetachedPairing(d detachedPairing) {
	if d.cancel != nil {
		d.cancel()
	}
	if d.clientCancel != nil {
		d.clientCancel()
	}
	if d.ps != nil && d.client != nil {
		go func() {
			ctx, cxl := context.WithTimeout(context.Background(), 5*time.Second)
			defer cxl()
			_ = d.client.CancelGaiaPairing(ctx, d.ps)
			if d.wasPairing {
				d.client.Disconnect()
			}
		}()
	} else if d.wasPairing && d.client != nil {
		d.client.Disconnect()
	}
}

func (e *Engine) CancelPairing() {
	var restoreGen uint64
	shouldRestore := false
	e.mu.Lock()
	hadActivePairing := e.activePairing != nil
	d := e.detachPairingLocked()
	if d.wasPairing {
		e.sessionGen++
		restoreGen, shouldRestore = e.restoreOrFailPairingLocked("Pairing cancelled")
	}
	e.mu.Unlock()

	cleanupDetachedPairing(d)
	if d.wasPairing || hadActivePairing {
		e.broadcastStatus()
		if shouldRestore {
			go func() { _ = e.startIfSessionGen(restoreGen) }()
		}
	}
}

func (e *Engine) Unpair(ctx context.Context) error {
	// Hold outboxClaimMu -> sessionSaveMu -> e.mu across detaching any pairing attempt, sessionGen++/accountGen++,
	// session file deletion, and store.ClearAll() (releasing e.mu before disk/DB I/O and releasing all locks
	// before network RPCs) so no concurrent Resume/Reconnect/send/outbox worker can read or write old account state.
	e.outboxClaimMu.Lock()
	e.sessionSaveMu.Lock()
	e.mu.Lock()
	d := e.detachPairingLocked()
	e.sessionGen++
	if e.clientCancel != nil {
		e.clientCancel()
		e.clientCancel = nil
		e.clientCtx = nil
	}
	c := e.client
	e.client = nil
	e.clientConnectMu = nil
	e.paused = false
	e.pauseReason = ""
	e.resetAccountStateLocked()
	e.state = protocol.StateUnpaired
	e.statusMessage = "Unpaired"
	e.activePairing = nil
	e.closeReadyChLocked()
	e.mu.Unlock()
	_ = os.Remove(e.sessionPath())
	_ = os.Remove(e.sessionPath() + ".bak")
	_ = os.Remove(e.sessionPath() + ".tmp")
	e.sessionSaveMu.Unlock()
	_ = e.store.ClearAll()
	e.outboxClaimMu.Unlock()

	cleanupDetachedPairing(d)
	if c != nil && c != d.client {
		_ = c.Unpair(ctx)
		c.Disconnect()
	}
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
	e.sessionGen++
	e.reconnectGen++
	e.reconnectScheduled = false
	pauseGen := e.sessionGen
	e.paused = true
	e.pauseReason = reason
	if e.clientCancel != nil {
		e.clientCancel()
		e.clientCancel = nil
		e.clientCtx = nil
	}
	e.client = nil
	e.clientConnectMu = nil
	e.fullSyncRunning = false
	e.fullSyncClient = nil
	e.fullSyncSessionCtx = nil
	e.phoneSyncing = false
	e.state = protocol.StatePaused
	e.closeReadyChLocked()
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
			_ = e.saveSessionIfGen(c.AuthData, pauseGen, protocol.StatePaused)
		}
		c.Disconnect()
	}
	e.broadcastStatus()
	return nil
}

func (e *Engine) Resume(ctx context.Context) error {
	e.mu.Lock()
	if e.state == protocol.StateUnpaired || e.state == protocol.StatePairing || e.state == protocol.StateAuthExpired {
		e.mu.Unlock()
		return nil
	}
	wasPaused := e.paused
	hasClient := e.client != nil
	alreadyConnected := !wasPaused && hasClient && e.state == protocol.StateConnected
	e.paused = false
	e.pauseReason = ""
	expectedGen := e.sessionGen
	e.mu.Unlock()

	if alreadyConnected {
		return nil
	}
	if !hasClient {
		if err := e.startIfSessionGen(expectedGen); err != nil {
			return err
		}
	}

	// Wait briefly (up to 6s) for phone confirmation (or failure) so immediate follow-up actions succeed
	e.mu.RLock()
	ch := e.readyCh
	done := e.state == protocol.StateConnected || e.state == protocol.StatePhoneOffline || e.state == protocol.StateBrowserTakeover || isInactiveStateLocked(e.state)
	e.mu.RUnlock()
	if done || ch == nil {
		return nil
	}
	waitCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	select {
	case <-ch:
	case <-waitCtx.Done():
	case <-e.ctx.Done():
	}
	return nil
}

func (e *Engine) Reconnect(ctx context.Context) error {
	e.mu.Lock()
	if e.state == protocol.StateUnpaired || e.state == protocol.StatePairing || e.state == protocol.StateAuthExpired {
		e.mu.Unlock()
		return nil
	}
	e.paused = false
	e.pauseReason = ""
	c := e.client
	if c == nil {
		expectedGen := e.sessionGen
		e.mu.Unlock()
		return e.startIfSessionGen(expectedGen)
	}
	e.reconnectGen++
	e.reconnectScheduled = false
	clientCtx := e.newClientContextLocked()
	e.state = protocol.StateReconnecting
	e.statusMessage = "Reconnecting to phone…"
	mySessionGen := e.sessionGen
	myReconnectGen := e.reconnectGen
	e.mu.Unlock()
	e.broadcastStatus()
	e.startConnectWatchdog(c, mySessionGen, myReconnectGen, 20*time.Second)

	// IMPORTANT: c.Reconnect retains the passed context for the long-poll loop and does not verify phone reachability;
	// keep StateReconnecting until the phone actually responds (FullSync/BROWSER_ACTIVE/PhoneRespondingAgain).
	if err := e.reconnectClient(c, clientCtx); err != nil {
		if !e.isClientActive(c, clientCtx) {
			return nil
		}
		e.logger.Warn().Err(err).Msg("Reconnect failed")
		if isAuthExpiredError(err) {
			e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
			return err
		}
		e.scheduleReconnect(3 * time.Second)
		return err
	}
	setActiveCtx, cancel := context.WithTimeout(clientCtx, 15*time.Second)
	defer cancel()
	if err := c.SetActiveSession(setActiveCtx); err != nil {
		if !e.isClientActive(c, clientCtx) {
			return nil
		}
		if isAuthExpiredError(err) {
			e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
			return err
		}
		e.logger.Debug().Err(err).Msg("SetActiveSession after reconnect")
	}
	return nil
}

func (e *Engine) TakeOverSession(ctx context.Context) error {
	return e.takeOverSession(ctx, nil, true)
}

func (e *Engine) takeOverSession(ctx context.Context, expectedClient *libgm.Client, resetCount bool) error {
	e.mu.Lock()
	if e.paused || e.state == protocol.StateUnpaired || e.state == protocol.StatePairing || e.state == protocol.StateAuthExpired {
		e.mu.Unlock()
		return errors.New("cannot take over session in current state")
	}
	c := e.client
	if c == nil || (expectedClient != nil && c != expectedClient) {
		e.mu.Unlock()
		return errors.New("not connected")
	}
	if expectedClient != nil && e.state != protocol.StateBrowserTakeover {
		e.mu.Unlock()
		return nil
	}
	if resetCount {
		e.takeoverCount = 0
	}
	e.mu.Unlock()

	if err := c.SetActiveSession(ctx); err != nil {
		if isAuthExpiredError(err) {
			e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
		}
		return err
	}

	e.mu.Lock()
	stillActive := e.client == c && !e.paused && e.state != protocol.StateUnpaired && e.state != protocol.StatePairing && e.state != protocol.StateAuthExpired
	var mySessionGen, myReconnectGen uint64
	if stillActive {
		// SetActiveSession is a one-way HTTP POST to Google and does not confirm the phone answered;
		// wait for BROWSER_ACTIVE or FullSync to confirm the phone is actually connected.
		e.state = protocol.StateConnecting
		e.statusMessage = "Connecting to phone…"
		mySessionGen = e.sessionGen
		myReconnectGen = e.reconnectGen
	}
	e.mu.Unlock()
	if stillActive {
		e.broadcastStatus()
		e.startConnectWatchdog(c, mySessionGen, myReconnectGen, 20*time.Second)
		go e.FullSync(e.ctx)
	}
	return nil
}

func (e *Engine) scheduleReconnect(delay time.Duration) {
	e.mu.Lock()
	if e.reconnectScheduled || e.client == nil || e.paused || isInactiveStateLocked(e.state) {
		e.mu.Unlock()
		return
	}
	e.reconnectScheduled = true
	myReconnectGen := e.reconnectGen
	expectedClient := e.client
	shift := min(e.reconnectAttempts, 4)
	e.reconnectAttempts++
	e.mu.Unlock()

	backoff := min(delay<<shift, 45*time.Second)
	go func() {
		defer func() {
			e.mu.Lock()
			if e.reconnectGen == myReconnectGen {
				e.reconnectScheduled = false
			}
			e.mu.Unlock()
		}()

		for attempt := 0; ; attempt++ {
			select {
			case <-e.ctx.Done():
				return
			case <-time.After(backoff):
			}

			e.mu.Lock()
			c := e.client
			st := e.state
			if e.reconnectGen != myReconnectGen || c != expectedClient || e.paused || c == nil ||
				st == protocol.StateConnected || st == protocol.StateConnecting || isInactiveStateLocked(st) {
				e.mu.Unlock()
				return
			}
			clientCtx := e.newClientContextLocked()
			mySessionGen := e.sessionGen
			e.mu.Unlock()

			// Do NOT eagerly set StateConnected on nil error: libgm.Reconnect starts doLongPoll asynchronously,
			// and only an actual phone response confirms StateConnected.
			err := e.reconnectClient(c, clientCtx)
			if err == nil {
				e.startConnectWatchdog(c, mySessionGen, myReconnectGen, 20*time.Second)
				return
			}
			if !e.isClientActive(c, clientCtx) {
				return
			}
			if isAuthExpiredError(err) {
				e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
				return
			}
			e.logger.Warn().Err(err).Int("attempt", attempt+1).Msg("Reconnect attempt failed")
			if attempt >= 1 {
				e.markPhoneUnreachable(c, "Couldn't connect to Google Messages — retrying…")
			}
			backoff = min(backoff*2, 45*time.Second)
		}
	}()
}

// libgm Event Dispatch

func (e *Engine) handleClientEvent(src *libgm.Client, rawEvt any) {
	e.handleEventWithClient(src, rawEvt)
}

func (e *Engine) handleEvent(rawEvt any) {
	e.handleEventWithClient(nil, rawEvt)
}

func isInactiveStateLocked(st protocol.ConnectionState) bool {
	return st == protocol.StatePairing || st == protocol.StateUnpaired || st == protocol.StateAuthExpired || st == protocol.StatePaused
}

func configureClient(c *libgm.Client) {
	if c == nil {
		return
	}
	c.BrowserDetails = defaultBrowserDetails()
	// Alert after 2 missed ditto pings (~2 min) instead of libgm's default 4 (~8 min).
	// Initial connect already alerts on the very first missed ping (!firstPingDone).
	c.SetAlertTimeoutCount(2)
}

func (e *Engine) startConnectWatchdog(c *libgm.Client, expectedSessionGen, expectedReconnectGen uint64, timeout time.Duration) {
	if c == nil || timeout <= 0 {
		return
	}
	go func() {
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(timeout):
		}
		e.mu.RLock()
		stuck := e.client == c &&
			!e.paused &&
			e.sessionGen == expectedSessionGen &&
			e.reconnectGen == expectedReconnectGen &&
			(e.state == protocol.StateConnecting || e.state == protocol.StateReconnecting)
		e.mu.RUnlock()
		if stuck {
			e.logger.Warn().Dur("timeout", timeout).Msg("Phone did not respond during connect — marking phone offline")
			e.markPhoneUnreachable(c, "Couldn't connect to your phone — open Google Messages on Android")
		}
	}()
}

// confirmPhoneConnected transitions an active session into StateConnected ONLY when
// genuine data or a response arrives from the paired Android phone.
// Returns true only when this call caused a transition into StateConnected.
func (e *Engine) confirmPhoneConnected(src *libgm.Client, msg string, allowFromTakeover bool) bool {
	e.mu.Lock()
	if e.paused || (src != nil && e.client != src) || isInactiveStateLocked(e.state) {
		e.mu.Unlock()
		return false
	}
	if e.state == protocol.StateConnected {
		e.mu.Unlock()
		return false
	}
	if e.state == protocol.StateBrowserTakeover && !allowFromTakeover {
		e.mu.Unlock()
		return false
	}
	if msg == "" {
		msg = "Connected"
	}
	e.state = protocol.StateConnected
	e.statusMessage = msg
	if e.activePairing != nil && e.activePairing.Stage != "failed" && e.activePairing.Stage != "cancelled" {
		e.activePairing = nil
	}
	if allowFromTakeover {
		e.takeoverCount = 0
	}
	e.reconnectAttempts = 0
	e.closeReadyChLocked()
	e.mu.Unlock()
	e.broadcastStatus()
	return true
}

// markPhoneUnreachable transitions an active session to StatePhoneOffline with a clear message
// without overriding inactive states or StateBrowserTakeover.
func (e *Engine) markPhoneUnreachable(src *libgm.Client, msg string) bool {
	e.mu.Lock()
	if e.paused || (src != nil && e.client != src) || isInactiveStateLocked(e.state) || e.state == protocol.StateBrowserTakeover {
		e.mu.Unlock()
		return false
	}
	if msg == "" {
		msg = "Couldn't connect to your phone — open Google Messages on Android"
	}
	changed := e.state != protocol.StatePhoneOffline || e.statusMessage != msg
	e.state = protocol.StatePhoneOffline
	e.statusMessage = msg
	e.closeReadyChLocked()
	e.mu.Unlock()
	if changed {
		e.broadcastStatus()
	}
	return true
}

func (e *Engine) setStateIfActiveClient(src *libgm.Client, state protocol.ConnectionState, msg string) bool {
	e.mu.Lock()
	if e.paused || (src != nil && e.client != src) || isInactiveStateLocked(e.state) {
		e.mu.Unlock()
		return false
	}
	e.state = state
	e.statusMessage = msg
	if state == protocol.StateConnected {
		if e.activePairing != nil && e.activePairing.Stage != "failed" && e.activePairing.Stage != "cancelled" {
			e.activePairing = nil
		}
		e.reconnectAttempts = 0
		e.closeReadyChLocked()
	} else if isInactiveStateLocked(state) {
		e.closeReadyChLocked()
	}
	e.mu.Unlock()
	e.broadcastStatus()
	return true
}

func (e *Engine) isEventSourceActive(src *libgm.Client) bool {
	e.mu.RLock()
	ok := !e.paused && (src == nil || e.client == src)
	e.mu.RUnlock()
	return ok
}

func (e *Engine) handleEventWithClient(src *libgm.Client, rawEvt any) {
	if !e.isEventSourceActive(src) {
		return
	}
	switch evt := rawEvt.(type) {
	case *events.PairSuccessful:
		e.logger.Info().Str("phone_id", evt.PhoneID).Msg("QR pairing succeeded")
		c := src
		if c == nil {
			e.mu.RLock()
			c = e.client
			e.mu.RUnlock()
		}
		var sessionData []byte
		if c != nil && c.AuthData != nil {
			sessionData, _ = json.MarshalIndent(c.AuthData, "", "  ")
		}
		e.outboxClaimMu.Lock()
		e.sessionSaveMu.Lock()
		e.mu.Lock()
		if e.client == nil || (c != nil && e.client != c) || e.paused || e.state != protocol.StatePairing {
			e.mu.Unlock()
			e.sessionSaveMu.Unlock()
			e.outboxClaimMu.Unlock()
			return
		}
		c = e.client
		// Transition out of StatePairing immediately & cancel the 3-minute pairing timeout
		// so CancelPairing or timeout expiry cannot tear down the freshly paired session during libgm's 2s reconnect.
		pairCancel := e.pairingCancel
		e.pairingCancel = nil
		e.resetAccountStateLocked()
		e.state = protocol.StateConnecting
		e.statusMessage = "Paired! Syncing your messages…"
		e.readyCh = make(chan struct{})
		e.activePairing = &protocol.PairingStatus{Mode: "qr", Stage: "paired"}
		stCopy := *e.activePairing
		e.mu.Unlock()
		_ = e.replaceSessionBytesLocked(sessionData)
		e.sessionSaveMu.Unlock()
		_ = e.store.ClearAll()
		e.outboxClaimMu.Unlock()
		if pairCancel != nil {
			pairCancel()
		}
		e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &stCopy})
		e.broadcastStatus()

		// Watchdog: if libgm's internal 2s post-QR reconnect fails silently, scheduleReconnect recovers
		go func(pairedClient *libgm.Client) {
			select {
			case <-e.ctx.Done():
				return
			case <-time.After(20 * time.Second):
			}
			e.mu.RLock()
			stuck := e.client == pairedClient && e.state == protocol.StateConnecting && !e.paused
			e.mu.RUnlock()
			if stuck {
				e.scheduleReconnect(2 * time.Second)
			}
		}(c)

	case *events.QR:
		e.mu.Lock()
		if (src != nil && e.client != src) || e.paused || e.state != protocol.StatePairing {
			e.mu.Unlock()
			return
		}
		e.activePairing = &protocol.PairingStatus{Mode: "qr", Stage: "awaiting_qr", QRData: evt.URL, StartedAt: protocol.NowMs()}
		cp := *e.activePairing
		e.mu.Unlock()
		e.broadcast(protocol.Event{Type: "pairing", Timestamp: protocol.NowMs(), Pairing: &cp})

	case *events.ClientReady:
		e.logger.Info().Int("initial_convs", len(evt.Conversations)).Msg("libgm ClientReady")
		e.mu.Lock()
		c := e.client
		if e.paused || (src != nil && c != src) || e.state == protocol.StateUnpaired || e.state == protocol.StateAuthExpired || e.state == protocol.StatePaused {
			e.mu.Unlock()
			return
		}
		hasPhoneData := len(evt.Conversations) > 0
		if hasPhoneData {
			e.state = protocol.StateConnected
			e.statusMessage = "Connected & synced"
			if e.activePairing != nil && e.activePairing.Stage != "failed" && e.activePairing.Stage != "cancelled" {
				e.activePairing = nil
			}
			e.takeoverCount = 0
			e.reconnectAttempts = 0
			e.closeReadyChLocked()
		}
		e.mu.Unlock()

		if c != nil && e.isEventSourceActive(src) {
			_ = e.saveSessionForClient(c)
		}
		readyEpoch := e.store.Epoch()
		for _, rawConv := range evt.Conversations {
			if !e.isEventSourceActive(src) {
				return
			}
			conv := e.mergeExistingConversation(convertConversation(rawConv))
			if !e.store.RunIfEpoch(readyEpoch, func() {
				_ = e.store.UpsertConversation(conv)
			}) {
				return
			}
		}
		if !e.isEventSourceActive(src) {
			return
		}
		e.broadcastStatus()
		go e.FullSync(e.ctx)
		if hasPhoneData {
			go e.flushOutbox()
		}

	case *events.AuthTokenRefreshed:
		e.mu.RLock()
		c := e.client
		active := !e.paused && c != nil && (src == nil || c == src)
		e.mu.RUnlock()
		if active {
			_ = e.saveSessionForClient(c)
		}

	case *events.GaiaLoggedOut:
		e.setStateIfActiveClient(src, protocol.StateAuthExpired, "Signed out from Google Messages — please re-pair")

	case *events.ListenFatalError:
		e.logger.Error().Err(evt.Error).Msg("ListenFatalError")
		if isAuthExpiredError(evt.Error) {
			e.setStateIfActiveClient(src, protocol.StateAuthExpired, "Google session expired — please sign in again")
		} else if e.setStateIfActiveClient(src, protocol.StateReconnecting, "Connection interrupted — reconnecting…") {
			e.scheduleReconnect(3 * time.Second)
		}

	case *events.ListenTemporaryError:
		if e.setStateIfActiveClient(src, protocol.StateReconnecting, "Temporary connection issue — reconnecting…") {
			// Self-heal if an older cancelled-context doLongPoll ever won libgm's internal listenID++ race
			if errors.Is(evt.Error, context.Canceled) {
				e.mu.RLock()
				stillActive := !e.paused && e.client != nil && (src == nil || e.client == src) && e.clientCtx != nil && e.clientCtx.Err() == nil
				e.mu.RUnlock()
				if stillActive {
					e.scheduleReconnect(1 * time.Second)
				}
			}
		}

	case *events.ListenRecovered:
		// ListenRecovered ONLY confirms the HTTP long-poll stream to Google's Tachyon server opened —
		// it does NOT prove the paired Android phone is reachable. Never mark StateConnected here!
		// Instead, keep the current state (or update status message while connecting/reconnecting)
		// and probe the phone via FullSync, which promotes to StateConnected only if the phone responds.
		e.mu.Lock()
		if e.paused || (src != nil && e.client != src) || isInactiveStateLocked(e.state) {
			e.mu.Unlock()
			return
		}
		st := e.state
		shouldBroadcast := false
		shouldProbe := false
		switch st {
		case protocol.StateConnected:
			shouldProbe = true
		case protocol.StateConnecting, protocol.StateReconnecting:
			e.statusMessage = "Waiting for phone to respond…"
			shouldBroadcast = true
			shouldProbe = true
		case protocol.StatePhoneOffline:
			// Stay honestly in StatePhoneOffline while probing whether the phone came back online.
			shouldProbe = true
		case protocol.StateBrowserTakeover:
			// Stay in StateBrowserTakeover until user takes over or phone sends BROWSER_ACTIVE.
		}
		e.mu.Unlock()
		if shouldBroadcast {
			e.broadcastStatus()
		}
		if shouldProbe {
			go e.FullSync(e.ctx)
			if st == protocol.StateConnected {
				go e.flushOutbox()
			}
		}

	case *events.PingFailed:
		e.logger.Warn().Err(evt.Error).Int("error_count", evt.ErrorCount).Msg("libgm PingFailed")
		if isAuthExpiredError(evt.Error) {
			e.setStateIfActiveClient(src, protocol.StateAuthExpired, "Google session expired — please sign in again")
		} else if evt.ErrorCount == 0 || evt.ErrorCount >= 2 {
			e.markPhoneUnreachable(src, "Couldn't connect to your phone — check internet and Google Messages on Android")
		}

	case *events.PhoneNotResponding:
		e.markPhoneUnreachable(src, "Couldn't connect to your phone — open Google Messages on Android")

	case *events.PhoneRespondingAgain:
		if e.confirmPhoneConnected(src, "Phone back online", false) {
			go e.FullSync(e.ctx)
			go e.flushOutbox()
		}

	case *events.BrowserActive:
		e.handleBrowserTakeover(src)

	case *gmproto.UserAlertEvent:
		e.handleUserAlert(src, evt)

	case *gmproto.Settings:
		if !e.isEventSourceActive(src) {
			return
		}
		e.handleSettings(evt)
		if e.confirmPhoneConnected(src, "Connected", false) {
			go e.FullSync(e.ctx)
			go e.flushOutbox()
		}

	case *gmproto.Conversation:
		convEpoch := e.store.Epoch()
		if !e.isEventSourceActive(src) {
			return
		}
		if e.confirmPhoneConnected(src, "Connected", false) {
			go e.flushOutbox()
		}
		if evt.GetStatus() == gmproto.ConversationStatus_DELETED {
			convID := evt.GetConversationID()
			if convID != "" {
				if e.store.RunIfEpoch(convEpoch, func() {
					_ = e.store.DeleteConversation(convID)
				}) {
					e.broadcast(protocol.Event{
						Type:           "conversation_deleted",
						Timestamp:      protocol.NowMs(),
						ConversationID: convID,
					})
					e.broadcastStatus()
				}
			}
			return
		}
		conv := e.mergeExistingConversation(convertConversation(evt))
		if !e.isEventSourceActive(src) {
			return
		}
		e.recordLiveConversation(conv.ID)
		var hasGap bool
		if !e.store.RunIfEpoch(convEpoch, func() {
			_ = e.store.UpsertConversation(conv)
			hasGap = e.store.ConversationHasSyncGap(conv)
		}) {
			return
		}
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: conv.ID,
			Conversation:   &conv,
		})
		e.broadcastStatus()
		if hasGap {
			e.scheduleConversationReconcile(src, conv.ID, 600*time.Millisecond, true)
		}

	case *libgm.WrappedMessage:
		msgEpoch := e.store.Epoch()
		if evt.Message == nil || !e.isEventSourceActive(src) {
			return
		}
		if e.confirmPhoneConnected(src, "Connected", false) {
			go e.flushOutbox()
		}
		rawStatus := evt.Message.GetMessageStatus().GetStatus()
		if isDeletedMessageStatus(rawStatus) {
			msgID := evt.Message.GetMessageID()
			convID := evt.Message.GetConversationID()
			if msgID != "" {
				if e.store.RunIfEpoch(msgEpoch, func() {
					_ = e.store.DeleteMessage(msgID)
				}) {
					e.broadcast(protocol.Event{
						Type:           "message_deleted",
						Timestamp:      protocol.NowMs(),
						ConversationID: convID,
						MessageID:      msgID,
					})
					if convID != "" {
						e.refreshConversationPreviewAfterDelete(convID, msgID, msgEpoch)
					}
				}
			}
			return
		}
		isDownloading := isIncomingDownloadingStatus(rawStatus)
		var (
			conv                *protocol.Conversation
			msg                 protocol.Message
			isNew               bool
			becameVisible       bool
			rehomed             bool
			movedFromConvID     string
			nowEmptyPlaceholder bool
			skippedStub         bool
			upsertErr           error
			updatedConv         *protocol.Conversation
		)
		if !e.store.RunIfEpoch(msgEpoch, func() {
			conv, _ = e.store.GetConversation(evt.Message.GetConversationID())
			msg = e.convertMessage(evt.Message, conv)
			nowEmptyPlaceholder = isEmptyIncomingMessage(msg)
			prevMsg, _ := e.store.GetMessage(msg.ID)
			// Android initially files incoming group MMS notifications under the sender's 1:1 DM
			// while INCOMING_AUTO_DOWNLOADING before moving them to the group thread after download.
			// Skip persisting brand-new empty downloading stubs so they never pollute the wrong DM.
			if isDownloading && nowEmptyPlaceholder && prevMsg == nil {
				skippedStub = true
				return
			}
			wasEmptyPlaceholder := prevMsg != nil && isEmptyIncomingMessage(*prevMsg)
			if prevMsg != nil && prevMsg.ConversationID != "" && msg.ConversationID != "" && prevMsg.ConversationID != msg.ConversationID {
				movedFromConvID = prevMsg.ConversationID
				rehomed = true
			}
			e.recordLiveMessage(msg.ID)
			if msg.ConversationID != "" {
				e.recordLiveConversation(msg.ConversationID)
			}
			isNew, upsertErr = e.store.UpsertMessage(msg)
			if upsertErr != nil {
				return
			}
			becameVisible = wasEmptyPlaceholder && !nowEmptyPlaceholder
			// Keep conversation preview, timestamp, and RCS/SMS state up-to-date immediately (skip empty downloading MMS stubs)
			if conv != nil && !msg.IsSystem && !nowEmptyPlaceholder && !isDownloading && msg.Timestamp >= conv.LastMessageTimestamp {
				alreadyCounted := conv.LastMessageID == msg.ID
				conv.LastMessageID = msg.ID
				conv.LastMessageTimestamp = msg.Timestamp
				conv.IsRCS = msg.IsRCS
				if preview := formatMessagePreview(msg); preview != "" {
					conv.PreviewText = preview
				}
				if (isNew || becameVisible || rehomed) && !alreadyCounted && !msg.IsFromMe && !evt.IsOld {
					conv.Unread = true
					conv.UnreadCount++
				}
				e.applyRecentMarkReadGuard(conv)
				_ = e.store.UpsertConversation(*conv)
				cp := *conv
				updatedConv = &cp
			}
		}) {
			return
		}
		if skippedStub {
			if msg.ConversationID != "" {
				e.scheduleConversationReconcile(src, msg.ConversationID, 3*time.Second, true)
			}
			return
		}
		if upsertErr != nil {
			e.logger.Warn().Err(upsertErr).Msg("Failed to upsert incoming message")
			return
		}
		if movedFromConvID != "" {
			e.broadcast(protocol.Event{
				Type:           "message_deleted",
				Timestamp:      protocol.NowMs(),
				ConversationID: movedFromConvID,
				MessageID:      msg.ID,
			})
			e.refreshConversationPreviewAfterDelete(movedFromConvID, msg.ID, msgEpoch)
		}
		if updatedConv != nil {
			e.broadcast(protocol.Event{
				Type:           "conversation",
				Timestamp:      protocol.NowMs(),
				ConversationID: updatedConv.ID,
				Conversation:   updatedConv,
			})
		} else if conv == nil && !msg.IsSystem && !nowEmptyPlaceholder && !isDownloading && msg.ConversationID != "" {
			// A live message arrived for a conversation not yet cached locally; refresh conversation list
			go e.FullSync(e.ctx)
		}

		if (isDownloading || nowEmptyPlaceholder) && msg.ConversationID != "" {
			// MMS messages in group chats often arrive first as empty INCOMING_AUTO_DOWNLOADING stubs;
			// reconcile from the phone shortly afterward in case Android omits the post-download push.
			e.scheduleConversationReconcile(src, msg.ConversationID, 3*time.Second, true)
		}

		// Only trigger desktop notification for genuinely new, visible, non-old, incoming messages from the last 5 minutes
		isRecent := time.Since(time.UnixMilli(msg.Timestamp)) < 5*time.Minute
		notify := (isNew || becameVisible || rehomed) && !nowEmptyPlaceholder && !isDownloading && !evt.IsOld && !msg.IsFromMe && !msg.IsSystem && isRecent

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
		senderNum := strings.TrimSpace(evt.GetUser().GetNumber())
		participantID := ""
		if convID != "" && senderNum != "" {
			if conv, err := e.store.GetConversation(convID); err == nil && conv != nil {
				senderDigits := normalizePhoneDigits(senderNum)
				for _, p := range conv.Participants {
					matched := (p.ID != "" && p.ID == senderNum)
					if !matched && senderDigits != "" {
						pPhone := p.PhoneNumber
						if pPhone == "" {
							pPhone = p.FormattedNumber
						}
						matched = normalizePhoneDigits(pPhone) == senderDigits
					}
					if matched {
						if p.IsMe {
							// Ignore self-typing echoes
							return
						}
						participantID = p.ID
						if p.PhoneNumber != "" {
							senderNum = p.PhoneNumber
						} else if p.FormattedNumber != "" {
							senderNum = p.FormattedNumber
						}
						break
					}
				}
			}
		}
		e.broadcast(protocol.Event{
			Type:           "typing",
			Timestamp:      protocol.NowMs(),
			ConversationID: convID,
			Typing: &protocol.TypingEventPayload{
				ConversationID: convID,
				ParticipantID:  participantID,
				Participant:    senderNum,
				IsTyping:       evt.GetType() == gmproto.TypingTypes_STARTED_TYPING,
			},
		})
	}
}

func (e *Engine) handleBrowserTakeover(src *libgm.Client) {
	e.mu.Lock()
	if e.paused || e.client == nil || (src != nil && e.client != src) || isInactiveStateLocked(e.state) {
		e.mu.Unlock()
		return
	}
	c := e.client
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
		go func(targetClient *libgm.Client, delay time.Duration) {
			select {
			case <-e.ctx.Done():
				return
			case <-time.After(delay):
			}
			ctx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
			defer cancel()
			_ = e.takeOverSession(ctx, targetClient, false)
		}(c, time.Duration(count*2)*time.Second)
	}
}

func (e *Engine) handleUserAlert(src *libgm.Client, evt *gmproto.UserAlertEvent) {
	e.mu.Lock()
	if e.paused || (src != nil && e.client != src) {
		e.mu.Unlock()
		return
	}
	inactive := isInactiveStateLocked(e.state)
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
		if !inactive {
			e.handleBrowserTakeover(src)
		}
		return
	case gmproto.AlertType_BROWSER_ACTIVE:
		e.mu.Unlock()
		if !inactive && e.confirmPhoneConnected(src, "Connected", true) {
			go e.FullSync(e.ctx)
			go e.flushOutbox()
		}
		return
	case gmproto.AlertType_MOBILE_DATABASE_SYNC_STARTED,
		gmproto.AlertType_MOBILE_DATABASE_SYNCING:
		e.phoneSyncing = true
	case gmproto.AlertType_MOBILE_DATABASE_SYNC_COMPLETE:
		e.phoneSyncing = false
		e.lastSyncAt = protocol.NowMs()
	default:
		e.mu.Unlock()
		return
	}
	shouldPromote := !inactive && (e.state == protocol.StateConnecting || e.state == protocol.StateReconnecting || e.state == protocol.StatePhoneOffline)
	e.mu.Unlock()
	if shouldPromote && e.confirmPhoneConnected(src, "Connected", false) {
		go e.FullSync(e.ctx)
		go e.flushOutbox()
		return
	}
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
	e.mu.Lock()
	c := e.client
	sessionCtx := e.clientCtx
	if c == nil || e.paused {
		e.mu.Unlock()
		return nil
	}
	// Allow a fresh post-reconnect FullSync to take over immediately if an older cancelled sync is still unwinding
	if e.fullSyncRunning {
		staleSync := e.fullSyncClient != c || (e.fullSyncSessionCtx != nil && e.fullSyncSessionCtx.Err() != nil)
		if !staleSync {
			e.mu.Unlock()
			return nil
		}
	}
	e.fullSyncRunning = true
	e.fullSyncClient = c
	e.fullSyncSessionCtx = sessionCtx
	e.mu.Unlock()
	syncEpoch := e.store.Epoch()

	syncCtx, syncCancel := context.WithCancel(ctx)
	defer syncCancel()
	if sessionCtx != nil {
		stop := context.AfterFunc(sessionCtx, syncCancel)
		defer stop()
	}

	var inboxSynced bool
	e.broadcastStatus()
	defer func() {
		e.mu.Lock()
		stillOwner := e.fullSyncClient == c && e.fullSyncSessionCtx == sessionCtx
		if stillOwner {
			e.fullSyncRunning = false
			e.fullSyncClient = nil
			e.fullSyncSessionCtx = nil
		}
		clientAlive := e.client == c && !e.paused
		active := clientAlive && inboxSynced
		if active {
			e.lastSyncAt = protocol.NowMs()
		}
		e.mu.Unlock()
		// Always clear the UI syncing spinner when the owning sync finishes (even on context timeout)
		if stillOwner && clientAlive {
			e.broadcastStatus()
		}
		if active {
			e.broadcast(protocol.Event{Type: "sync_complete", Timestamp: protocol.NowMs()})
		}
	}()

	// 0. Flush any queued MarkRead calls from while paused/offline BEFORE listing conversations
	// so the phone does not overwrite them back to unread during FullSync.
	e.flushPendingMarkReads(syncCtx, c)

	// 1. Sync Inbox conversations (bounded to 15s so an unreachable phone fails fast and honestly)
	syncStartedAt := time.Now()
	inboxCtx, inboxCancel := context.WithTimeout(syncCtx, 15*time.Second)
	inboxResp, err := c.ListConversations(inboxCtx, &gmproto.ListConversationsRequest{
		Count:  75,
		Folder: gmproto.ListConversationsRequest_INBOX,
	})
	inboxCancel()
	if err != nil {
		e.logger.Warn().Err(err).Msg("Failed to list inbox conversations")
		if e.isClientActive(c, syncCtx) {
			if isAuthExpiredError(err) {
				e.setStateIfActiveClient(c, protocol.StateAuthExpired, "Google session expired — please sign in again")
			} else if isTimeoutOrUnresponsiveError(err) {
				e.markPhoneUnreachable(c, "Couldn't connect to your phone — open Google Messages on Android")
			} else {
				e.mu.RLock()
				connecting := e.state == protocol.StateConnecting || e.state == protocol.StateReconnecting
				e.mu.RUnlock()
				if connecting {
					e.markPhoneUnreachable(c, "Couldn't connect to your phone — check your internet connection")
				}
			}
		}
		return err
	}
	if !e.isClientActive(c, syncCtx) {
		return nil
	}
	inboxSynced = true
	if e.confirmPhoneConnected(c, "Connected", false) {
		go e.flushOutbox()
	}
	type backfillCandidate struct {
		id     string
		lastTS int64
		hasGap bool
	}
	var candidates []backfillCandidate
	seenConvIDs := make(map[string]bool)
	var minUnpinnedInboxTS int64
	for _, rc := range inboxResp.GetConversations() {
		if !e.isClientActive(c, syncCtx) {
			return nil
		}
		if rc.GetStatus() == gmproto.ConversationStatus_DELETED {
			if id := rc.GetConversationID(); id != "" {
				if !e.store.RunIfEpoch(syncEpoch, func() {
					_ = e.store.DeleteConversation(id)
				}) {
					return nil
				}
				e.broadcast(protocol.Event{Type: "conversation_deleted", Timestamp: protocol.NowMs(), ConversationID: id})
			}
			continue
		}
		conv := e.mergeExistingConversation(convertConversation(rc))
		var hasGap bool
		if !e.store.RunIfEpoch(syncEpoch, func() {
			_ = e.store.UpsertConversation(conv)
			hasGap = e.store.ConversationHasSyncGap(conv)
		}) {
			return nil
		}
		seenConvIDs[conv.ID] = true
		candidates = append(candidates, backfillCandidate{
			id:     conv.ID,
			lastTS: conv.LastMessageTimestamp,
			hasGap: hasGap,
		})
		// Only compute the pruning floor across UNPINNED threads so an old pinned chat never wipes threads #76+
		if !conv.IsPinned && conv.LastMessageTimestamp > 0 && (minUnpinnedInboxTS == 0 || conv.LastMessageTimestamp < minUnpinnedInboxTS) {
			minUnpinnedInboxTS = conv.LastMessageTimestamp
		}
	}

	// 2. Sync Archived conversations
	archiveSynced := false
	if archResp, err := c.ListConversations(syncCtx, &gmproto.ListConversationsRequest{
		Count:  40,
		Folder: gmproto.ListConversationsRequest_ARCHIVE,
	}); err == nil && e.isClientActive(c, syncCtx) {
		archiveSynced = true
		for _, rc := range archResp.GetConversations() {
			if !e.isClientActive(c, syncCtx) {
				return nil
			}
			if rc.GetStatus() == gmproto.ConversationStatus_DELETED {
				if id := rc.GetConversationID(); id != "" {
					if !e.store.RunIfEpoch(syncEpoch, func() {
						_ = e.store.DeleteConversation(id)
					}) {
						return nil
					}
					e.broadcast(protocol.Event{Type: "conversation_deleted", Timestamp: protocol.NowMs(), ConversationID: id})
				}
				continue
			}
			conv := convertConversation(rc)
			conv.IsArchived = true
			conv = e.mergeExistingConversation(conv)
			if !e.store.RunIfEpoch(syncEpoch, func() {
				_ = e.store.UpsertConversation(conv)
			}) {
				return nil
			}
			seenConvIDs[conv.ID] = true
		}
	}

	if !e.isClientActive(c, syncCtx) {
		return nil
	}

	// Prune local inbox threads within the synced unpinned window that Android deleted (e.g. auto-deleted OTPs),
	// protecting any brand-new/active conversations that arrived live or have in-flight sends while FullSync was in flight.
	if archiveSynced && minUnpinnedInboxTS > 0 && len(candidates) > 0 {
		for _, liveID := range e.liveConversationsSince(syncStartedAt.Add(-5 * time.Second)) {
			seenConvIDs[liveID] = true
		}
		for _, inFlightConvID := range e.snapshotInFlightConversations() {
			seenConvIDs[inFlightConvID] = true
		}
		pruneFloor := minUnpinnedInboxTS
		if len(inboxResp.GetConversations()) >= 75 {
			// Avoid pruning an un-fetched page-2 inbox thread sharing the exact boundary millisecond
			pruneFloor = minUnpinnedInboxTS + 1
		}
		var pruned []string
		var pruneErr error
		if !e.store.RunIfEpoch(syncEpoch, func() {
			pruned, pruneErr = e.store.DeleteInboxConversationsNotInWindow(pruneFloor, seenConvIDs)
		}) {
			return nil
		}
		if pruneErr == nil {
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
	if !e.store.RunIfEpoch(syncEpoch, func() {
		e.cleanupMisclassifiedDeletedOTPs()
	}) {
		return nil
	}

	// Notify clients immediately once inbox + archive conversation metadata (previews, timestamps, SMS/RCS flags)
	// are up-to-date in SQLite, instead of making the sidebar wait for Step 4's multi-thread message backfill.
	if e.isClientActive(c, syncCtx) {
		e.broadcast(protocol.Event{Type: "conversations_synced", Timestamp: protocol.NowMs()})
	}

	// 3. Sync Google Contacts for fast autocomplete (bound to session context)
	contactCtx := sessionCtx
	if contactCtx == nil {
		contactCtx = e.ctx
	}
	go e.syncContacts(contactCtx, c)

	// 4. Backfill recent messages prioritizing threads with detected sync gaps first,
	// then most recently active conversations (sorted by LastMessageTimestamp DESC, not pinned-first).
	sort.SliceStable(candidates, func(i, j int) bool {
		if candidates[i].hasGap != candidates[j].hasGap {
			return candidates[i].hasGap
		}
		return candidates[i].lastTS > candidates[j].lastTS
	})
	limit := min(len(candidates), 25)
	if limit > 0 {
		workCh := make(chan string, limit)
		for i := 0; i < limit; i++ {
			workCh <- candidates[i].id
		}
		close(workCh)
		workers := min(2, limit)
		var wg sync.WaitGroup
		wg.Add(workers)
		for w := 0; w < workers; w++ {
			go func() {
				defer wg.Done()
				for convID := range workCh {
					if !e.isClientActive(c, syncCtx) {
						return
					}
					perConvCtx, perConvCancel := context.WithTimeout(syncCtx, 12*time.Second)
					_, _ = e.FetchMessagesFromPhone(perConvCtx, convID, 40)
					perConvCancel()
				}
			}()
		}
		wg.Wait()
	}

	return nil
}

func (e *Engine) syncContacts(ctx context.Context, c *libgm.Client) {
	contactEpoch := e.store.Epoch()
	if c == nil || !e.isClientActive(c, ctx) {
		return
	}
	var all []protocol.Contact
	seenTokens := make(map[string]struct{})
	pageToken := ""
	for page := 0; page < 100; page++ {
		if !e.isClientActive(c, ctx) {
			return
		}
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
		nextToken := resp.GetNextPageToken()
		if nextToken == "" {
			break
		}
		if _, dup := seenTokens[nextToken]; dup {
			break
		}
		seenTokens[nextToken] = struct{}{}
		pageToken = nextToken
	}
	if len(all) > 0 && e.isClientActive(c, ctx) {
		wrote := false
		e.store.RunIfEpoch(contactEpoch, func() {
			if err := e.store.UpsertContacts(all); err == nil {
				wrote = true
			}
		})
		if wrote && e.isClientActive(c, ctx) {
			e.broadcast(protocol.Event{Type: "contacts_updated", Timestamp: protocol.NowMs()})
		}
	}
}

func (e *Engine) FetchMessagesFromPhone(ctx context.Context, convID string, count int64) ([]protocol.Message, error) {
	return e.FetchMessagesPageFromPhone(ctx, convID, count, "", 0)
}

func (e *Engine) FetchMessagesPageFromPhone(ctx context.Context, convID string, count int64, beforeID string, beforeTS int64) ([]protocol.Message, error) {
	if count <= 0 {
		count = 50
	}
	fetchEpoch := e.store.Epoch()
	e.mu.RLock()
	c := e.client
	fetchAccountGen := e.accountGen
	e.mu.RUnlock()
	if c == nil {
		return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
	}

	var cursor *gmproto.Cursor
	if beforeID != "" && beforeTS > 0 {
		cursor = &gmproto.Cursor{
			LastItemID:        beforeID,
			LastItemTimestamp: beforeTS,
		}
	}

	fetchStartedAt := time.Now()
	fetchCount := count
	resp, err := c.FetchMessages(ctx, convID, fetchCount, cursor)
	if err != nil {
		e.logger.Warn().Err(err).Str("conv_id", convID).Int64("count", fetchCount).Msg("FetchMessages failed")
		if fetchCount > 25 && ctx.Err() == nil && e.isClientActive(c, ctx) {
			fetchCount = 25
			resp, err = c.FetchMessages(ctx, convID, fetchCount, cursor)
			if err != nil {
				e.logger.Warn().Err(err).Str("conv_id", convID).Int64("count", fetchCount).Msg("FetchMessages fallback retry failed")
			}
		}
		if err != nil {
			return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
		}
	}
	if !e.isClientActive(c, ctx) || e.currentAccountGen() != fetchAccountGen {
		return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
	}
	conv, _ := e.store.GetConversation(convID)
	// Insert oldest-first so quoted replies can resolve earlier parent messages in the same batch
	rawMsgs := resp.GetMessages()
	fetchedIDs := make(map[string]bool, len(rawMsgs))
	type rehomedMsg struct {
		oldConvID string
		msgID     string
	}
	var rehomed []rehomedMsg
	var minFetchedTS int64
	var latestFetchedID string
	var latestFetchedTS int64
	var latestFetchedMsg *protocol.Message
	changed := false
	for i := len(rawMsgs) - 1; i >= 0; i-- {
		if !e.isClientActive(c, ctx) || e.currentAccountGen() != fetchAccountGen {
			return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
		}
		rm := rawMsgs[i]
		if isDeletedMessageStatus(rm.GetMessageStatus().GetStatus()) {
			if id := rm.GetMessageID(); id != "" {
				if !e.store.RunIfEpoch(fetchEpoch, func() {
					_ = e.store.DeleteMessage(id)
				}) {
					return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
				}
				changed = true
				e.broadcast(protocol.Event{Type: "message_deleted", Timestamp: protocol.NowMs(), ConversationID: convID, MessageID: id})
			}
			continue
		}
		var msg protocol.Message
		var msgChanged bool
		var movedFrom string
		if !e.store.RunIfEpoch(fetchEpoch, func() {
			msg = e.convertMessage(rm, conv)
			if msg.ConversationID == "" {
				msg.ConversationID = convID
			}
			prev, _ := e.store.GetMessage(msg.ID)
			if prev != nil && prev.ConversationID != "" && msg.ConversationID != "" && prev.ConversationID != msg.ConversationID {
				movedFrom = prev.ConversationID
			}
			isNew, err := e.store.UpsertMessage(msg)
			if err == nil && (isNew || prev == nil || messageMateriallyChanged(*prev, msg)) {
				msgChanged = true
			}
		}) {
			return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
		}
		if movedFrom != "" {
			rehomed = append(rehomed, rehomedMsg{oldConvID: movedFrom, msgID: msg.ID})
		}
		if msgChanged {
			changed = true
		}
		fetchedIDs[msg.ID] = true
		if msg.Timestamp > 0 && (minFetchedTS == 0 || msg.Timestamp < minFetchedTS) {
			minFetchedTS = msg.Timestamp
		}
		if msg.ID != "" && !(msg.TmpID != "" && msg.ID == msg.TmpID) && !msg.IsSystem && msg.Timestamp >= latestFetchedTS {
			latestFetchedTS = msg.Timestamp
			latestFetchedID = msg.ID
			if !isEmptyIncomingMessage(msg) && !isIncomingDownloadingStatus(rm.GetMessageStatus().GetStatus()) {
				cp := msg
				latestFetchedMsg = &cp
			}
		}
	}
	for _, r := range rehomed {
		e.broadcast(protocol.Event{
			Type:           "message_deleted",
			Timestamp:      protocol.NowMs(),
			ConversationID: r.oldConvID,
			MessageID:      r.msgID,
		})
		e.refreshConversationPreviewAfterDelete(r.oldConvID, r.msgID, fetchEpoch)
	}
	if !e.isClientActive(c, ctx) || e.currentAccountGen() != fetchAccountGen {
		return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
	}
	// When fetching the latest page, mark history synced, prune deleted messages in [pruneMinTS, +inf)
	// (protecting any live messages arriving during the RPC via liveMessagesSince), and sweep stale >20s local "sending" rows.
	if beforeID == "" && beforeTS == 0 {
		for _, liveID := range e.liveMessagesSince(fetchStartedAt.Add(-5 * time.Second)) {
			fetchedIDs[liveID] = true
		}
		inFlight := e.snapshotInFlightSends()
		// If the phone returned the entire thread (< fetchCount messages and no next-page cursor), prune from timestamp 0 so deleted oldest messages prune too.
		// If the page is truncated (more pages exist), start pruning at minFetchedTS+1 so an un-fetched page-2 message sharing exact ms minFetchedTS is never deleted.
		hasMorePages := len(rawMsgs) >= int(fetchCount) || (resp.GetCursor() != nil && resp.GetCursor().GetLastItemID() != "")
		shouldPrune := !hasMorePages || minFetchedTS > 0
		pruneMinTS := int64(0)
		if hasMorePages {
			pruneMinTS = minFetchedTS + 1
		}
		var (
			pruned      []string
			pruneErr    error
			stale       []protocol.Message
			staleErr    error
			updatedConv *protocol.Conversation
		)
		if !e.store.RunIfEpoch(fetchEpoch, func() {
			_ = e.store.MarkConversationHistorySynced(convID)
			if shouldPrune {
				pruned, pruneErr = e.store.DeleteMessagesNotInWindow(convID, pruneMinTS, 0, fetchedIDs)
			}
			stale, staleErr = e.store.MarkStaleSendingInConversationAsFailed(convID, protocol.NowMs()-20_000, inFlight)
			// Keep conversation sidebar preview, timestamp, and SMS/RCS state aligned if fetched messages
			// are strictly newer than the stored conversation header (never clobbering newer reaction previews).
			if latestFetchedMsg != nil {
				if curConv, err := e.store.GetConversation(convID); err == nil && curConv != nil {
					needsUpdate := latestFetchedMsg.Timestamp > curConv.LastMessageTimestamp ||
						(latestFetchedMsg.Timestamp == curConv.LastMessageTimestamp && (curConv.LastMessageID == "" || curConv.PreviewText == ""))
					if needsUpdate {
						curConv.LastMessageID = latestFetchedMsg.ID
						curConv.LastMessageTimestamp = latestFetchedMsg.Timestamp
						curConv.IsRCS = latestFetchedMsg.IsRCS
						if preview := formatMessagePreview(*latestFetchedMsg); preview != "" {
							curConv.PreviewText = preview
						}
						_ = e.store.UpsertConversation(*curConv)
						cp := *curConv
						updatedConv = &cp
					}
				}
			}
		}) {
			return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
		}
		if updatedConv != nil {
			e.broadcast(protocol.Event{
				Type:           "conversation",
				Timestamp:      protocol.NowMs(),
				ConversationID: updatedConv.ID,
				Conversation:   updatedConv,
			})
		}
		if shouldPrune && pruneErr == nil {
			if len(pruned) > 0 {
				changed = true
			}
			for _, id := range pruned {
				e.broadcast(protocol.Event{Type: "message_deleted", Timestamp: protocol.NowMs(), ConversationID: convID, MessageID: id})
			}
		}
		if staleErr == nil {
			if len(stale) > 0 {
				changed = true
			}
			for i := range stale {
				m := stale[i]
				e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &m})
			}
		}
		if changed {
			e.broadcast(protocol.Event{Type: "messages_synced", Timestamp: protocol.NowMs(), ConversationID: convID})
		}
		if latestFetchedID != "" {
			e.catchUpRecentMarkRead(c, convID, latestFetchedID, latestFetchedTS)
		}
	}
	return e.store.ListMessages(convID, int(count), beforeTS, beforeID)
}

func (e *Engine) scheduleConversationReconcile(src *libgm.Client, convID string, delay time.Duration, onlyIfGap bool) {
	if convID == "" {
		return
	}
	e.mu.Lock()
	c := e.client
	clientCtx := e.clientCtx
	if e.paused || c == nil || clientCtx == nil || (src != nil && c != src) {
		e.mu.Unlock()
		return
	}
	minInterval := max(delay, 3*time.Second)
	if last, ok := e.reconcilePending[convID]; ok && time.Since(last) < minInterval {
		e.mu.Unlock()
		return
	}
	e.reconcilePending[convID] = time.Now()
	if len(e.reconcilePending) > 256 {
		cutoff := time.Now().Add(-1 * time.Minute)
		for k, ts := range e.reconcilePending {
			if ts.Before(cutoff) {
				delete(e.reconcilePending, k)
			}
		}
	}
	e.mu.Unlock()

	go func() {
		if delay > 0 {
			timer := time.NewTimer(delay)
			defer timer.Stop()
			select {
			case <-clientCtx.Done():
				return
			case <-e.ctx.Done():
				return
			case <-timer.C:
			}
		}
		if !e.isClientActive(c, clientCtx) {
			return
		}
		if onlyIfGap {
			conv, err := e.store.GetConversation(convID)
			if err == nil && conv != nil && !e.store.ConversationHasSyncGap(*conv) {
				return
			}
		}
		fetchCtx, cancel := context.WithTimeout(clientCtx, 15*time.Second)
		_, _ = e.FetchMessagesFromPhone(fetchCtx, convID, 40)
		cancel()

		// If an MMS is still auto-downloading on Android after the first 3s check, schedule one final 8s follow-up
		if onlyIfGap && delay < 8*time.Second && e.isClientActive(c, clientCtx) &&
			e.store.HasRecentEmptyIncomingPlaceholder(convID, protocol.NowMs()-15*60*1000) {
			e.scheduleConversationReconcile(c, convID, 8*time.Second, true)
		}
	}()
}

func isIncomingDownloadingStatus(st gmproto.MessageStatusType) bool {
	return st == gmproto.MessageStatusType_INCOMING_AUTO_DOWNLOADING ||
		st == gmproto.MessageStatusType_INCOMING_RETRYING_AUTO_DOWNLOAD ||
		st == gmproto.MessageStatusType_INCOMING_AWAITING_AUTO_DOWNLOAD ||
		st == gmproto.MessageStatusType_INCOMING_MANUAL_DOWNLOADING ||
		st == gmproto.MessageStatusType_INCOMING_RETRYING_MANUAL_DOWNLOAD ||
		st == gmproto.MessageStatusType_INCOMING_YET_TO_MANUAL_DOWNLOAD
}

func isEmptyIncomingMessage(m protocol.Message) bool {
	return !m.IsFromMe &&
		!m.IsSystem &&
		strings.TrimSpace(m.Text) == "" &&
		strings.TrimSpace(m.Subject) == "" &&
		len(m.Attachments) == 0 &&
		m.LinkPreview == nil
}

func messageMateriallyChanged(prev, next protocol.Message) bool {
	if prev.ConversationID != next.ConversationID ||
		prev.Text != next.Text ||
		prev.Subject != next.Subject ||
		prev.Status != next.Status ||
		prev.StatusText != next.StatusText ||
		prev.Timestamp != next.Timestamp ||
		len(prev.Attachments) != len(next.Attachments) ||
		len(prev.Reactions) != len(next.Reactions) ||
		(prev.LinkPreview == nil) != (next.LinkPreview == nil) {
		return true
	}
	if len(prev.Reactions) > 0 {
		pb, _ := json.Marshal(prev.Reactions)
		nb, _ := json.Marshal(next.Reactions)
		if string(pb) != string(nb) {
			return true
		}
	}
	return false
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
				ctx, cancel := context.WithTimeout(e.ctx, 90*time.Second)
				_ = e.FullSync(ctx)
				cancel()
			}
		case <-cookieTicker.C:
			// Periodically hit FetchConfig so Google rotates & refreshes session cookies on disk,
			// keeping the Gaia login alive long-term without re-signing in.
			e.mu.RLock()
			c := e.client
			canRefresh := c != nil && c.IsLoggedIn() && !e.paused &&
				e.state != protocol.StateUnpaired && e.state != protocol.StatePairing && e.state != protocol.StateAuthExpired
			e.mu.RUnlock()
			if canRefresh {
				ctx, cancel := context.WithTimeout(e.ctx, 20*time.Second)
				if err := c.FetchConfig(ctx); err == nil && e.isClientActive(c, ctx) {
					_ = e.saveSessionForClient(c)
				}
				cancel()
			}
		}
	}
}

// SetDraft saves a conversation draft serialized under outboxClaimMu so stale/out-of-order
// HTTP draft requests (e.g., an in-flight debounce arriving after SendMessage or a newer edit)
// can never resurrect a sent or cleared draft in SQLite.
func (e *Engine) SetDraft(conversationID, text string, seq uint64) error {
	if conversationID == "" {
		return errors.New("conversationId is required")
	}
	e.outboxClaimMu.Lock()
	defer e.outboxClaimMu.Unlock()

	e.mu.RLock()
	st := e.state
	e.mu.RUnlock()
	if st == protocol.StateUnpaired || st == protocol.StatePairing || st == protocol.StateAuthExpired {
		return nil
	}
	if seq > 0 {
		if last := e.draftSeq[conversationID]; seq < last {
			return nil
		}
		e.draftSeq[conversationID] = seq
	}
	return e.store.SetDraft(conversationID, text)
}

// clearDraftForSendLocked clears a conversation's stored draft unless a strictly newer draft
// (higher seq) was already recorded after the send began. Caller must hold e.outboxClaimMu.
func (e *Engine) clearDraftForSendLocked(conversationID string, draftSeq uint64) bool {
	if draftSeq > 0 {
		if last := e.draftSeq[conversationID]; draftSeq < last {
			return false
		}
		e.draftSeq[conversationID] = draftSeq
	} else if cur := e.draftSeq[conversationID]; cur > 0 {
		e.draftSeq[conversationID] = cur + 1
	}
	_ = e.store.SetDraft(conversationID, "")
	return true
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

	e.mu.RLock()
	sendAccountGen := e.accountGen
	curState := e.state
	e.mu.RUnlock()
	if curState == protocol.StateUnpaired || curState == protocol.StatePairing || curState == protocol.StateAuthExpired {
		return nil, errors.New("not paired with Google Messages")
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
	e.outboxClaimMu.Lock()
	e.mu.RLock()
	genOK := e.accountGen == sendAccountGen
	curState = e.state
	e.mu.RUnlock()
	if !genOK || curState == protocol.StateUnpaired || curState == protocol.StatePairing || curState == protocol.StateAuthExpired {
		e.outboxClaimMu.Unlock()
		return nil, errors.New("not paired with Google Messages")
	}
	_, _ = e.store.UpsertMessage(optimistic)
	draftCleared := false
	if !req.PreserveDraft {
		draftCleared = e.clearDraftForSendLocked(req.ConversationID, req.DraftSeq)
	}
	if conv != nil {
		conv.PreviewText = "You: " + req.Text
		conv.LastMessageID = tmpID
		conv.LastMessageTimestamp = now
		conv.Unread = false
		conv.UnreadCount = 0
		if draftCleared {
			conv.Draft = ""
		} else if latest, _ := e.store.GetConversation(req.ConversationID); latest != nil {
			conv.Draft = latest.Draft
		}
		_ = e.store.UpsertConversation(*conv)
	}
	e.recordLiveConversation(req.ConversationID)
	e.markSendInFlight(tmpID, req.ConversationID)
	e.outboxClaimMu.Unlock()

	if conv != nil {
		convCopy := *conv
		e.broadcast(protocol.Event{Type: "conversation", Timestamp: now, ConversationID: convCopy.ID, Conversation: &convCopy})
	}
	initMsgCopy := optimistic
	e.broadcast(protocol.Event{Type: "message", Timestamp: now, ConversationID: req.ConversationID, Message: &initMsgCopy})

	sendResp, err := e.sendLiveText(ctx, req, tmpID, conv, sendAccountGen)
	// Abort without resurrecting rows into a wiped store if Unpair() or a new pairing ran mid-send
	if e.currentAccountGen() != sendAccountGen {
		e.clearSendInFlight(tmpID)
		return nil, errors.New("unpaired while sending")
	}
	// If the phone's long-poll echo already confirmed and replaced tmpID while SendMessage was in flight,
	// return that confirmed row without re-inserting tmpID or enqueueing a duplicate outbox send!
	if err != nil {
		// Serialize queued-row write, outbox enqueue, and clearing inFlightSends under outboxClaimMu
		// so DeleteMessage cannot slip between UpsertMessage("queued") and EnqueueOutbox.
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() != sendAccountGen {
			e.clearSendInFlight(tmpID)
			e.outboxClaimMu.Unlock()
			return nil, errors.New("unpaired while sending")
		}
		if confirmed, _ := e.store.GetConfirmedMessageByTmpID(tmpID); confirmed != nil {
			e.clearSendInFlight(tmpID)
			e.outboxClaimMu.Unlock()
			return confirmed, nil
		}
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
		e.clearSendInFlight(tmpID)
		e.outboxClaimMu.Unlock()
		queuedCopy := optimistic
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: req.ConversationID, Message: &queuedCopy})
		e.broadcastStatus()
		if isTimeoutOrUnresponsiveError(err) {
			e.recoverStaleSessionOnTimeout(nil)
		}
		retCopy := optimistic
		return &retCopy, nil
	}

	if confirmed, _ := e.store.GetConfirmedMessageByTmpID(tmpID); confirmed != nil {
		e.clearSendInFlight(tmpID)
		return confirmed, nil
	}

	if failReason := e.checkSendResponse(sendResp); failReason != "" {
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() != sendAccountGen {
			e.clearSendInFlight(tmpID)
			e.outboxClaimMu.Unlock()
			return nil, errors.New("unpaired while sending")
		}
		optimistic.Status = "failed"
		optimistic.StatusText = failReason
		_, _ = e.store.UpsertMessage(optimistic)
		e.clearSendInFlight(tmpID)
		e.outboxClaimMu.Unlock()
		failedCopy := optimistic
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: req.ConversationID, Message: &failedCopy})
		retCopy := optimistic
		return &retCopy, nil
	}

	// Keep status as "sending" until the phone's real remote echo confirms sent/delivered/read/failed!
	e.schedulePendingReconcile(req.ConversationID, tmpID)
	if cur, _ := e.store.GetMessage(tmpID); cur != nil {
		return cur, nil
	}
	return &optimistic, nil
}

func (e *Engine) sendLiveText(ctx context.Context, req protocol.SendMessageRequest, tmpID string, conv *protocol.Conversation, expectedAccountGen uint64) (*gmproto.SendMessageResponse, error) {
	e.mu.RLock()
	c := e.client
	genOK := e.accountGen == expectedAccountGen
	e.mu.RUnlock()
	if !genOK {
		return nil, errors.New("unpaired while sending")
	}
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

func (e *Engine) SendMedia(ctx context.Context, convID, caption, replyToID, fileName, mimeType string, data []byte, preserveDraft bool, draftSeq uint64) (*protocol.Message, error) {
	if convID == "" || len(data) == 0 {
		return nil, errors.New("conversationId and media data are required")
	}
	keepDraft := preserveDraft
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

	sendEpoch := e.store.Epoch()
	e.mu.RLock()
	c := e.client
	sendAccountGen := e.accountGen
	curState := e.state
	e.mu.RUnlock()
	if curState == protocol.StateUnpaired || curState == protocol.StatePairing || curState == protocol.StateAuthExpired {
		return nil, errors.New("not paired with Google Messages")
	}
	if c == nil {
		return nil, errors.New("not connected to Google Messages")
	}

	tmpID := gmutil.GenerateTmpID()
	mediaID := "local_" + uuid.NewString()
	localPath := filepath.Join(e.store.MediaDir(), mediaID+"_"+filepath.Base(fileName))
	var writeErr error
	if !e.store.RunIfEpoch(sendEpoch, func() {
		writeErr = atomicWriteFile(localPath, data, 0o600)
	}) {
		return nil, errors.New("unpaired while sending")
	}
	if writeErr != nil {
		return nil, writeErr
	}
	if e.currentAccountGen() != sendAccountGen {
		_ = os.Remove(localPath)
		return nil, errors.New("unpaired while sending")
	}

	conv, _ := e.store.GetConversation(convID)
	now := protocol.NowMs()

	var replyInfo *protocol.ReplyInfo
	if replyToID != "" {
		if orig, _ := e.store.GetMessage(replyToID); orig != nil {
			replyInfo = &protocol.ReplyInfo{
				MessageID: orig.ID,
				Sender:    orig.SenderName,
				Preview:   orig.Text,
			}
		}
	}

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
		ReplyTo:        replyInfo,
	}
	e.outboxClaimMu.Lock()
	e.mu.RLock()
	genOK := e.accountGen == sendAccountGen
	curState = e.state
	e.mu.RUnlock()
	if !genOK || curState == protocol.StateUnpaired || curState == protocol.StatePairing || curState == protocol.StateAuthExpired {
		e.outboxClaimMu.Unlock()
		_ = os.Remove(localPath)
		return nil, errors.New("not paired with Google Messages")
	}
	_, _ = e.store.UpsertMessage(msg)
	draftCleared := false
	if !keepDraft {
		draftCleared = e.clearDraftForSendLocked(convID, draftSeq)
	}
	if conv != nil {
		conv.LastMessageID = tmpID
		conv.LastMessageTimestamp = now
		conv.PreviewText = formatMessagePreview(msg)
		if draftCleared {
			conv.Draft = ""
		} else if latest, _ := e.store.GetConversation(convID); latest != nil {
			conv.Draft = latest.Draft
		}
		_ = e.store.UpsertConversation(*conv)
	}
	e.recordLiveConversation(convID)
	e.markSendInFlight(tmpID, convID)
	e.outboxClaimMu.Unlock()

	initMediaCopy := msg
	e.broadcast(protocol.Event{Type: "message", Timestamp: now, ConversationID: convID, Message: &initMediaCopy})
	if conv != nil {
		convCopy := *conv
		e.broadcast(protocol.Event{Type: "conversation", Timestamp: now, ConversationID: convID, Conversation: &convCopy})
	}

	mediaContent, err := c.UploadMedia(ctx, data, fileName, mimeType)
	if err != nil {
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() != sendAccountGen {
			e.clearSendInFlight(tmpID)
			e.outboxClaimMu.Unlock()
			_ = os.Remove(localPath)
			return nil, errors.New("unpaired while sending")
		}
		msg.Status = "failed"
		msg.StatusText = err.Error()
		_, _ = e.store.UpsertMessage(msg)
		e.clearSendInFlight(tmpID)
		e.outboxClaimMu.Unlock()
		failedCopy := msg
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &failedCopy})
		// Return persisted failed message (HTTP 200) so the timeline's Retry button is the single source of truth
		retCopy := msg
		return &retCopy, nil
	}
	if e.currentAccountGen() != sendAccountGen {
		e.clearSendInFlight(tmpID)
		_ = os.Remove(localPath)
		return nil, errors.New("unpaired while sending")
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
	if e.currentAccountGen() != sendAccountGen {
		e.clearSendInFlight(tmpID)
		_ = os.Remove(localPath)
		return nil, errors.New("unpaired while sending")
	}
	if confirmed, _ := e.store.GetConfirmedMessageByTmpID(tmpID); confirmed != nil {
		e.clearSendInFlight(tmpID)
		return confirmed, nil
	}
	if err != nil {
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() != sendAccountGen {
			e.clearSendInFlight(tmpID)
			e.outboxClaimMu.Unlock()
			return nil, errors.New("unpaired while sending")
		}
		msg.Status = "failed"
		msg.StatusText = err.Error()
		_, _ = e.store.UpsertMessage(msg)
		e.clearSendInFlight(tmpID)
		e.outboxClaimMu.Unlock()
		failedCopy := msg
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &failedCopy})
		retCopy := msg
		return &retCopy, nil
	}

	if failReason := e.checkSendResponse(sendResp); failReason != "" {
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() != sendAccountGen {
			e.clearSendInFlight(tmpID)
			e.outboxClaimMu.Unlock()
			return nil, errors.New("unpaired while sending")
		}
		msg.Status = "failed"
		msg.StatusText = failReason
		_, _ = e.store.UpsertMessage(msg)
		e.clearSendInFlight(tmpID)
		e.outboxClaimMu.Unlock()
		failedCopy := msg
		e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: convID, Message: &failedCopy})
		retCopy := msg
		return &retCopy, nil
	}

	// Stay in "sending" until the phone's real remote echo confirms sent/delivered/read/failed
	e.schedulePendingReconcile(convID, tmpID)
	if cur, _ := e.store.GetMessage(tmpID); cur != nil {
		return cur, nil
	}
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
// back by the phone, fetching the latest thread messages from the phone and marking it failed only if
// the phone was actively queried and still did not confirm the send.
func (e *Engine) schedulePendingReconcile(convID, tmpID string) {
	reconcileEpoch := e.store.Epoch()
	reconcileAccountGen := e.currentAccountGen()
	e.markSendInFlight(tmpID, convID)
	go func() {
		defer e.clearSendInFlight(tmpID)
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(18 * time.Second):
		}
		if e.currentAccountGen() != reconcileAccountGen {
			return
		}
		cur, err := e.store.GetMessage(tmpID)
		if err != nil || cur == nil || cur.Status != "sending" {
			return
		}
		e.mu.RLock()
		c := e.client
		connected := c != nil && !e.paused && e.state == protocol.StateConnected && e.accountGen == reconcileAccountGen
		e.mu.RUnlock()
		if !connected {
			// Paused or offline (e.g., screen locked or backgrounded) — do NOT falsely mark a sent message failed;
			// the next sync on resume will reconcile it.
			return
		}
		ctx, cancel := context.WithTimeout(e.ctx, 15*time.Second)
		resp, err := c.FetchMessages(ctx, convID, 15, nil)
		cancel()
		if err != nil || !e.isClientActive(c, e.ctx) || e.currentAccountGen() != reconcileAccountGen {
			return
		}
		conv, _ := e.store.GetConversation(convID)
		rawMsgs := resp.GetMessages()
		for i := len(rawMsgs) - 1; i >= 0; i-- {
			if !e.isClientActive(c, e.ctx) || e.currentAccountGen() != reconcileAccountGen {
				return
			}
			rm := rawMsgs[i]
			if isDeletedMessageStatus(rm.GetMessageStatus().GetStatus()) {
				continue
			}
			var (
				msg   protocol.Message
				isNew bool
			)
			if !e.store.RunIfEpoch(reconcileEpoch, func() {
				msg = e.convertMessage(rm, conv)
				isNew, _ = e.store.UpsertMessage(msg)
			}) {
				return
			}
			if isNew || msg.TmpID == tmpID {
				e.broadcast(protocol.Event{
					Type:           "message",
					Timestamp:      protocol.NowMs(),
					ConversationID: convID,
					Message:        &msg,
				})
			}
		}
		// Re-check atomically under outboxClaimMu: if the live phone fetch replaced tmpID with the real server message, GetMessage(tmpID) is nil.
		var failedMsg *protocol.Message
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() == reconcileAccountGen {
			stillTmp, err := e.store.GetMessage(tmpID)
			if err == nil && stillTmp != nil && stillTmp.Status == "sending" {
				stillTmp.Status = "failed"
				stillTmp.StatusText = "Not Delivered — phone did not confirm send"
				_, _ = e.store.UpsertMessage(*stillTmp)
				failedMsg = stillTmp
			}
		}
		e.clearSendInFlight(tmpID)
		e.outboxClaimMu.Unlock()
		if failedMsg != nil {
			e.broadcast(protocol.Event{
				Type:           "message",
				Timestamp:      protocol.NowMs(),
				ConversationID: convID,
				Message:        failedMsg,
			})
		}
	}()
}

func (e *Engine) SendReaction(ctx context.Context, req protocol.ReactionRequest) error {
	if req.MessageID == "" || req.Emoji == "" {
		return errors.New("messageId and emoji are required")
	}

	reactEpoch := e.store.Epoch()
	e.mu.RLock()
	c := e.client
	reactAccountGen := e.accountGen
	e.mu.RUnlock()
	if c == nil {
		return errors.New("not connected")
	}

	conv, _ := e.store.GetConversation(req.ConversationID)
	myID := resolveOutgoingParticipantID(conv)
	if myID == "" {
		myID = "me"
	}

	// Capture original reactions so we can roll back cleanly if the phone rejects the RPC
	var prevMsg *protocol.Message
	var prevReactions []protocol.Reaction
	var optimisticMsg *protocol.Message
	if !e.store.RunIfEpoch(reactEpoch, func() {
		if msg, _ := e.store.GetMessage(req.MessageID); msg != nil {
			cp := *msg
			prevMsg = &cp
			prevReactions = append([]protocol.Reaction(nil), msg.Reactions...)
			msg.Reactions = applyLocalReaction(msg.Reactions, myID, req.Emoji, req.Action)
			_, _ = e.store.UpsertMessage(*msg)
			optimisticMsg = msg
		}
	}) {
		return errors.New("unpaired")
	}
	if optimisticMsg != nil {
		e.broadcast(protocol.Event{
			Type:           "message",
			Timestamp:      protocol.NowMs(),
			ConversationID: optimisticMsg.ConversationID,
			Message:        optimisticMsg,
		})
	}

	rollback := func() {
		if prevMsg == nil || e.currentAccountGen() != reactAccountGen {
			return
		}
		rolledBack := false
		e.store.RunIfEpoch(reactEpoch, func() {
			// Never resurrect a message that was deleted while the reaction RPC was in flight
			if cur, _ := e.store.GetMessage(prevMsg.ID); cur == nil {
				return
			}
			prevMsg.Reactions = prevReactions
			_, _ = e.store.UpsertMessage(*prevMsg)
			rolledBack = true
		})
		if rolledBack {
			e.broadcast(protocol.Event{
				Type:           "message",
				Timestamp:      protocol.NowMs(),
				ConversationID: prevMsg.ConversationID,
				Message:        prevMsg,
			})
		}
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
		rollback()
		return err
	}
	if !resp.GetSuccess() {
		rollback()
		return errors.New("phone rejected reaction")
	}
	return nil
}

func (e *Engine) DeleteMessage(ctx context.Context, convID, messageID string) error {
	deleteEpoch := e.store.Epoch()
	// Atomically check inFlightSends vs outbox under outboxClaimMu so DeleteMessage cannot race with flushOutbox claiming the same item.
	e.outboxClaimMu.Lock()
	if e.isSendInFlight(messageID) {
		e.outboxClaimMu.Unlock()
		return errors.New("message is still sending — wait a moment and try again")
	}
	existing, _ := e.store.GetMessage(messageID)
	isQueued := e.store.HasOutbox(messageID)
	isLocalUnsent := isQueued
	if !isLocalUnsent && existing != nil {
		isTmpRow := strings.HasPrefix(messageID, "tmp_") || (existing.TmpID != "" && existing.ID == existing.TmpID)
		if isTmpRow {
			switch existing.Status {
			case "failed", "queued":
				isLocalUnsent = true
			case "sending":
				e.outboxClaimMu.Unlock()
				return errors.New("message is still sending — wait a moment and try again")
			}
		}
	} else if !isLocalUnsent && strings.HasPrefix(messageID, "tmp_") {
		isLocalUnsent = true
	}
	if isLocalUnsent {
		// Remove from outbox atomically while holding outboxClaimMu so flushOutbox cannot claim it
		_ = e.store.RemoveOutbox(messageID)
	}
	e.outboxClaimMu.Unlock()
	if !isLocalUnsent {
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c == nil {
			return errors.New("not connected to Google Messages")
		}
		resp, err := c.DeleteMessage(ctx, messageID)
		if err != nil {
			return err
		}
		if !resp.GetSuccess() {
			return errors.New("phone rejected message delete")
		}
	}

	if !e.store.RunIfEpoch(deleteEpoch, func() {
		_ = e.store.RemoveOutbox(messageID)
		_ = e.store.DeleteMessage(messageID)
	}) {
		return nil
	}
	e.broadcast(protocol.Event{
		Type:           "message_deleted",
		Timestamp:      protocol.NowMs(),
		ConversationID: convID,
		MessageID:      messageID,
	})
	if convID != "" {
		e.refreshConversationPreviewAfterDelete(convID, messageID, deleteEpoch)
	}
	e.broadcastStatus()
	return nil
}

const recentMarkReadTTL = 30 * time.Second

func (e *Engine) catchUpRecentMarkRead(c *libgm.Client, convID, latestMsgID string, latestMsgTS int64) {
	if c == nil || convID == "" || latestMsgID == "" {
		return
	}
	e.mu.Lock()
	wm, ok := e.recentMarkRead[convID]
	if !ok || time.Since(wm.markedAt) > recentMarkReadTTL {
		e.mu.Unlock()
		return
	}
	// If we marked this thread read before knowing its latest message ID (or with an older cached ID),
	// immediately follow up with the real latest server message ID so Android clears the unread flag.
	needsFollowUp := wm.messageID == "" || (wm.messageID != latestMsgID && (wm.timestamp == 0 || latestMsgTS <= wm.timestamp+2000))
	if !needsFollowUp {
		e.mu.Unlock()
		return
	}
	wm.messageID = latestMsgID
	if latestMsgTS > wm.timestamp {
		wm.timestamp = latestMsgTS
	}
	wm.markedAt = time.Now()
	e.recentMarkRead[convID] = wm
	connected := e.client == c && !e.paused && e.state == protocol.StateConnected
	if !connected {
		e.pendingMarkRead[convID] = latestMsgID
		e.mu.Unlock()
		return
	}
	e.mu.Unlock()

	go func() {
		reqCtx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
		defer cancel()
		if err := c.MarkRead(reqCtx, convID, latestMsgID); err != nil {
			e.mu.Lock()
			if e.client == c {
				e.pendingMarkRead[convID] = latestMsgID
			}
			e.mu.Unlock()
		}
	}()
}

func (e *Engine) applyRecentMarkReadGuard(conv *protocol.Conversation) {
	if conv == nil || conv.ID == "" || !conv.Unread {
		return
	}
	var (
		shouldFollowUp bool
		followUpClient *libgm.Client
		followUpMsgID  string
	)
	e.mu.Lock()
	_, hasPending := e.pendingMarkRead[conv.ID]
	wm, hasRecent := e.recentMarkRead[conv.ID]
	recentActive := hasRecent && time.Since(wm.markedAt) <= recentMarkReadTTL
	if hasRecent && !recentActive {
		delete(e.recentMarkRead, conv.ID)
	}
	if hasPending || recentActive {
		// Only let a genuinely NEWER incoming message override a recent/pending MarkRead.
		// Same message ID or timestamp <= marked watermark is a stale echo while Android processes MESSAGE_READ.
		isNewerMessage := wm.messageID != "" &&
			conv.LastMessageID != "" &&
			conv.LastMessageID != wm.messageID &&
			wm.timestamp > 0 &&
			conv.LastMessageTimestamp > wm.timestamp
		if isNewerMessage && !hasPending {
			delete(e.recentMarkRead, conv.ID)
		} else {
			conv.Unread = false
			conv.UnreadCount = 0
			// If we marked read before knowing the phone's real LastMessageID, send MarkRead now that we have it.
			if conv.LastMessageID != "" && wm.messageID == "" {
				wm.messageID = conv.LastMessageID
				if conv.LastMessageTimestamp > wm.timestamp {
					wm.timestamp = conv.LastMessageTimestamp
				}
				wm.markedAt = time.Now()
				e.recentMarkRead[conv.ID] = wm
				if e.client != nil && !e.paused && e.state == protocol.StateConnected {
					shouldFollowUp = true
					followUpClient = e.client
					followUpMsgID = conv.LastMessageID
				} else {
					e.pendingMarkRead[conv.ID] = conv.LastMessageID
				}
			}
		}
	}
	e.mu.Unlock()

	if shouldFollowUp && followUpClient != nil && followUpMsgID != "" {
		go func(convID, msgID string) {
			reqCtx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
			defer cancel()
			if err := followUpClient.MarkRead(reqCtx, convID, msgID); err != nil {
				e.mu.Lock()
				if e.client == followUpClient {
					e.pendingMarkRead[convID] = msgID
				}
				e.mu.Unlock()
			}
		}(conv.ID, followUpMsgID)
	}
}

func (e *Engine) flushPendingMarkReads(ctx context.Context, c *libgm.Client) {
	if c == nil || !e.isClientActive(c, ctx) {
		return
	}
	e.mu.Lock()
	if len(e.pendingMarkRead) == 0 {
		e.mu.Unlock()
		return
	}
	snapshot := make(map[string]string, len(e.pendingMarkRead))
	for k, v := range e.pendingMarkRead {
		snapshot[k] = v
	}
	e.mu.Unlock()

	for convID, msgID := range snapshot {
		if !e.isClientActive(c, ctx) {
			return
		}
		targetMsgID := msgID
		if targetMsgID == "" {
			if conv, _ := e.store.GetConversation(convID); conv != nil && conv.LastMessageID != "" {
				targetMsgID = conv.LastMessageID
			}
		}
		if targetMsgID == "" {
			if recent, _ := e.store.ListMessages(convID, 15, 0); len(recent) > 0 {
				for i := len(recent) - 1; i >= 0; i-- {
					if recent[i].ID != "" && !(recent[i].TmpID != "" && recent[i].ID == recent[i].TmpID) {
						targetMsgID = recent[i].ID
						break
					}
				}
			}
		}
		if targetMsgID == "" {
			continue
		}
		if err := c.MarkRead(ctx, convID, targetMsgID); err == nil {
			e.mu.Lock()
			if e.pendingMarkRead[convID] == msgID {
				delete(e.pendingMarkRead, convID)
			}
			// Refresh recentMarkRead right when flushing so the ListConversations immediately following
			// flushPendingMarkReads in FullSync doesn't overwrite it back to unread before Android processes MESSAGE_READ.
			wm := e.recentMarkRead[convID]
			wm.messageID = targetMsgID
			wm.markedAt = time.Now()
			e.recentMarkRead[convID] = wm
			e.mu.Unlock()
		}
	}
}

func (e *Engine) MarkRead(ctx context.Context, req protocol.MarkReadRequest) error {
	if req.ConversationID == "" {
		return errors.New("conversationId is required")
	}
	markEpoch := e.store.Epoch()
	e.mu.RLock()
	st := e.state
	e.mu.RUnlock()
	if st == protocol.StateUnpaired || st == protocol.StatePairing || st == protocol.StateAuthExpired {
		return nil
	}

	f := false
	var (
		updatedConv *protocol.Conversation
		convLastTS  int64
	)
	isLocalOptimistic := func(m protocol.Message) bool {
		return m.ID == "" || (m.TmpID != "" && m.ID == m.TmpID)
	}
	if !e.store.RunIfEpoch(markEpoch, func() {
		_ = e.store.SetConversationFlags(req.ConversationID, nil, nil, nil, &f, nil)
		if conv, _ := e.store.GetConversation(req.ConversationID); conv != nil {
			convCopy := *conv
			updatedConv = &convCopy
			convLastTS = conv.LastMessageTimestamp
			if req.MessageID == "" {
				req.MessageID = conv.LastMessageID
			}
		}
		var reqMsgTS int64
		if req.MessageID != "" {
			if m, _ := e.store.GetMessage(req.MessageID); m != nil {
				if isLocalOptimistic(*m) {
					req.MessageID = ""
				} else {
					reqMsgTS = m.Timestamp
				}
			}
		}
		// Pick the newest non-optimistic message from local cache if req.MessageID is empty OR older than our newest cached server message
		if recent, _ := e.store.ListMessages(req.ConversationID, 15, 0); len(recent) > 0 {
			for i := len(recent) - 1; i >= 0; i-- {
				if !isLocalOptimistic(recent[i]) {
					if req.MessageID == "" || (reqMsgTS > 0 && recent[i].Timestamp > reqMsgTS) {
						req.MessageID = recent[i].ID
						reqMsgTS = recent[i].Timestamp
					}
					if recent[i].Timestamp > convLastTS {
						convLastTS = recent[i].Timestamp
					}
					break
				}
			}
		}
	}) {
		return nil
	}
	if updatedConv != nil {
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: updatedConv.ID,
			Conversation:   updatedConv,
		})
	}
	e.broadcastStatus()

	e.mu.Lock()
	if e.store.Epoch() == markEpoch {
		e.recentMarkRead[req.ConversationID] = markReadWatermark{
			messageID: req.MessageID,
			timestamp: convLastTS,
			markedAt:  time.Now(),
		}
	}
	c := e.client
	connected := c != nil && !e.paused && e.state == protocol.StateConnected
	if !connected {
		if e.store.Epoch() == markEpoch {
			e.pendingMarkRead[req.ConversationID] = req.MessageID
		}
		e.mu.Unlock()
		return nil
	}
	e.mu.Unlock()

	if req.MessageID == "" {
		// Uncached thread with empty LastMessageID: resolve newest message ID from phone asynchronously and mark it read.
		go func(targetClient *libgm.Client, convID string) {
			fetchCtx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
			defer cancel()
			resp, err := targetClient.FetchMessages(fetchCtx, convID, 5, nil)
			if err != nil || !e.isClientActive(targetClient, fetchCtx) {
				return
			}
			var bestID string
			var bestTS int64
			for _, rm := range resp.GetMessages() {
				if id := rm.GetMessageID(); id != "" {
					ts := normalizeTimestampMs(rm.GetTimestamp())
					if bestID == "" || ts >= bestTS {
						bestID = id
						bestTS = ts
					}
				}
			}
			if bestID != "" {
				e.catchUpRecentMarkRead(targetClient, convID, bestID, bestTS)
			}
		}(c, req.ConversationID)
		return nil
	}

	if err := c.MarkRead(ctx, req.ConversationID, req.MessageID); err != nil {
		e.mu.Lock()
		if e.store.Epoch() == markEpoch {
			e.pendingMarkRead[req.ConversationID] = req.MessageID
		}
		e.mu.Unlock()
		return err
	}
	e.mu.Lock()
	if e.pendingMarkRead[req.ConversationID] == req.MessageID {
		delete(e.pendingMarkRead, req.ConversationID)
	}
	e.mu.Unlock()
	return nil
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
	updateEpoch := e.store.Epoch()
	t, f := true, false
	var (
		protoReq   *gmproto.UpdateConversationRequest
		applyLocal func()
	)

	switch req.Action {
	case "archive":
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, &t, nil, nil, nil, nil) }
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
		applyLocal = func() {
			e.recordLiveConversation(convID)
			_ = e.store.SetConversationFlags(convID, &f, nil, nil, nil, nil)
		}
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
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, nil, &t, nil, nil, nil) }
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_MUTE_CONVERSATION,
			Data: &gmproto.UpdateConversationRequest_DeleteData{
				DeleteData: &gmproto.DeleteConversationData{ConversationID: convID},
			},
		}
	case "unmute":
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, nil, &f, nil, nil, nil) }
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_UNMUTE_CONVERSATION,
			Data: &gmproto.UpdateConversationRequest_DeleteData{
				DeleteData: &gmproto.DeleteConversationData{ConversationID: convID},
			},
		}
	case "pin":
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, nil, nil, &t, nil, nil) }
	case "unpin":
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, nil, nil, &f, nil, nil) }
	case "mark_unread":
		e.mu.Lock()
		delete(e.pendingMarkRead, convID)
		delete(e.recentMarkRead, convID)
		e.mu.Unlock()
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, nil, nil, nil, &t, nil) }
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_MARK_UNREAD,
			Data: &gmproto.UpdateConversationRequest_DeleteData{
				DeleteData: &gmproto.DeleteConversationData{ConversationID: convID},
			},
		}
	case "rename":
		trimmedName := strings.TrimSpace(req.Name)
		if trimmedName == "" {
			return errors.New("group name cannot be empty")
		}
		applyLocal = func() { _ = e.store.SetConversationFlags(convID, nil, nil, nil, nil, &trimmedName) }
		protoReq = &gmproto.UpdateConversationRequest{
			ConversationID: convID,
			Action:         gmproto.ConversationActionStatus_RENAME_GROUP,
			Data: &gmproto.UpdateConversationRequest_RenameData{
				RenameData: &gmproto.RenameGroupData{Name: trimmedName},
			},
		}
	case "delete":
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c == nil {
			return errors.New("not connected to Google Messages")
		}
		conv, _ := e.store.GetConversation(convID)
		phone := ""
		if conv != nil {
			for _, p := range conv.Participants {
				if !p.IsMe && p.PhoneNumber != "" {
					phone = p.PhoneNumber
					break
				}
			}
		}
		if err := c.DeleteConversation(ctx, convID, phone); err != nil {
			return err
		}
		if e.store.RunIfEpoch(updateEpoch, func() {
			_ = e.store.DeleteConversation(convID)
		}) {
			e.broadcast(protocol.Event{
				Type:           "conversation_deleted",
				Timestamp:      protocol.NowMs(),
				ConversationID: convID,
			})
			e.broadcastStatus()
		}
		return nil
	default:
		return fmt.Errorf("unknown action: %s", req.Action)
	}

	if protoReq != nil {
		e.mu.RLock()
		c := e.client
		e.mu.RUnlock()
		if c == nil {
			return errors.New("not connected to Google Messages")
		}
		resp, err := c.UpdateConversation(ctx, protoReq)
		if err != nil {
			return err
		}
		if resp != nil && !resp.GetSuccess() {
			return fmt.Errorf("phone rejected %s action", req.Action)
		}
	}

	var updatedConv *protocol.Conversation
	if !e.store.RunIfEpoch(updateEpoch, func() {
		if applyLocal != nil {
			applyLocal()
		}
		updatedConv, _ = e.store.GetConversation(convID)
	}) {
		return nil
	}
	if updatedConv != nil {
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: updatedConv.ID,
			Conversation:   updatedConv,
		})
	}
	e.broadcastStatus()
	return nil
}

func (e *Engine) CreateConversation(ctx context.Context, req protocol.CreateConversationRequest) (*protocol.Conversation, error) {
	if len(req.Numbers) == 0 {
		return nil, errors.New("at least one phone number is required")
	}

	createEpoch := e.store.Epoch()
	e.mu.RLock()
	c := e.client
	createAccountGen := e.accountGen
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
	if e.currentAccountGen() != createAccountGen {
		return nil, errors.New("unpaired while creating conversation")
	}
	if resp.GetConversation() == nil {
		return nil, errors.New("phone returned empty conversation")
	}
	conv := e.mergeExistingConversation(convertConversation(resp.GetConversation()))
	if conv.ID == "" {
		return nil, errors.New("phone returned conversation without ID")
	}
	e.recordLiveConversation(conv.ID)
	if !e.store.RunIfEpoch(createEpoch, func() {
		_ = e.store.UpsertConversation(conv)
	}) {
		return nil, errors.New("unpaired while creating conversation")
	}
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
	c := e.client
	if c == nil {
		e.mu.Unlock()
		return
	}
	if _, seen := e.fullMediaRequested[key]; seen {
		e.mu.Unlock()
		return
	}
	e.fullMediaRequested[key] = struct{}{}
	e.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(e.ctx, 20*time.Second)
		defer cancel()
		if _, err := c.GetFullSizeImage(ctx, messageID, actionMessageID); err != nil {
			e.logger.Debug().Err(err).Str("message_id", messageID).Msg("GetFullSizeImage failed")
			e.mu.Lock()
			delete(e.fullMediaRequested, key)
			e.mu.Unlock()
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

func isSafeCacheToken(s string) bool {
	if s == "" || len(s) > 128 {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-') {
			return false
		}
	}
	return true
}

func safeMediaCacheKey(mediaID string) string {
	if isSafeCacheToken(mediaID) && (strings.HasPrefix(mediaID, "inline_") || strings.HasPrefix(mediaID, "local_")) && len(mediaID) > 7 {
		return mediaID
	}
	sum := sha256.Sum256([]byte(mediaID))
	return "m_" + hex.EncodeToString(sum[:])
}

func safeAvatarCacheKey(participantID string) string {
	sum := sha256.Sum256([]byte(participantID))
	return "a_" + hex.EncodeToString(sum[:])
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	tmp := path + ".tmp." + uuid.NewString()
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func extForMimeType(mimeType string) string {
	switch strings.ToLower(strings.TrimSpace(strings.Split(mimeType, ";")[0])) {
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
	case "image/avif":
		return ".avif"
	case "image/bmp":
		return ".bmp"
	case "image/tiff":
		return ".tiff"
	case "video/mp4", "video/x-m4v":
		return ".mp4"
	case "video/quicktime":
		return ".mov"
	case "video/3gpp":
		return ".3gp"
	case "video/3gpp2":
		return ".3g2"
	case "video/webm":
		return ".webm"
	case "video/x-matroska":
		return ".mkv"
	case "audio/mp4", "audio/x-m4a":
		return ".m4a"
	case "audio/mpeg":
		return ".mp3"
	case "audio/aac", "audio/x-aac":
		return ".aac"
	case "audio/amr", "audio/amr-wb":
		return ".amr"
	case "audio/x-caf", "audio/caf":
		return ".caf"
	case "audio/ogg", "audio/opus":
		return ".ogg"
	case "audio/wav", "audio/x-wav", "audio/wave":
		return ".wav"
	case "audio/flac":
		return ".flac"
	case "audio/aiff", "audio/x-aiff":
		return ".aiff"
	case "audio/3gpp":
		return ".3gp"
	case "application/pdf":
		return ".pdf"
	case "text/vcard", "text/x-vcard", "text/directory":
		return ".vcf"
	case "text/calendar", "text/x-calendar", "application/ics":
		return ".ics"
	case "text/plain":
		return ".txt"
	case "text/csv":
		return ".csv"
	case "application/json":
		return ".json"
	case "application/zip":
		return ".zip"
	case "application/vnd.apple.pkpass":
		return ".pkpass"
	}
	if exts, _ := mime.ExtensionsByType(mimeType); len(exts) > 0 {
		return exts[0]
	}
	return ".bin"
}

func (e *Engine) lookupCachedMedia(cacheKey, mimeType string) (string, string, bool) {
	entries, err := os.ReadDir(e.store.MediaDir())
	if err != nil {
		return "", "", false
	}
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		name := ent.Name()
		if strings.Contains(name, ".tmp.") {
			continue
		}
		matched := name == cacheKey ||
			strings.HasPrefix(name, cacheKey+".") ||
			(strings.HasPrefix(cacheKey, "local_") && strings.HasPrefix(name, cacheKey+"_"))
		if !matched {
			continue
		}
		path := filepath.Join(e.store.MediaDir(), name)
		if st, err := os.Stat(path); err == nil && st.Size() > 0 {
			resolved := mimeType
			if resolved == "" {
				resolved = mime.TypeByExtension(filepath.Ext(path))
			}
			return path, resolved, true
		}
	}
	return "", "", false
}

func (e *Engine) GetMediaFile(ctx context.Context, mediaID, keyB64, mimeType string) (string, string, error) {
	cacheKey := safeMediaCacheKey(mediaID)
	// 1. Check disk cache using exact prefix boundary (never glob-match metacharacters or sibling prefixes)
	if path, resolved, ok := e.lookupCachedMedia(cacheKey, mimeType); ok {
		return path, resolved, nil
	}

	// 2. Deduplicate concurrent downloads of the same media blob (e.g. AVURLAsset range probes + thumbnail + playback)
	e.mediaFetchMu.Lock()
	if call, exists := e.mediaInFlight[cacheKey]; exists {
		e.mediaFetchMu.Unlock()
		select {
		case <-call.done:
			if call.err != nil {
				return "", "", call.err
			}
			resolved := mimeType
			if resolved == "" {
				resolved = call.mime
			}
			return call.path, resolved, nil
		case <-ctx.Done():
			return "", "", ctx.Err()
		}
	}
	// Re-check disk cache under lock in case another goroutine just completed
	if path, resolved, ok := e.lookupCachedMedia(cacheKey, mimeType); ok {
		e.mediaFetchMu.Unlock()
		return path, resolved, nil
	}
	call := &mediaFetchCall{done: make(chan struct{})}
	e.mediaInFlight[cacheKey] = call
	e.mediaFetchMu.Unlock()

	// Run the shared download on an engine-scoped context so a single cancelled range probe
	// doesn't abort an in-progress large video download for concurrent/immediate follow-up requests.
	go func() {
		dlCtx, dlCancel := context.WithTimeout(e.ctx, 5*time.Minute)
		defer dlCancel()
		path, resolved, err := e.downloadAndCacheMedia(dlCtx, cacheKey, mediaID, keyB64, mimeType)
		call.path = path
		call.mime = resolved
		call.err = err
		e.mediaFetchMu.Lock()
		delete(e.mediaInFlight, cacheKey)
		e.mediaFetchMu.Unlock()
		close(call.done)
	}()

	select {
	case <-call.done:
		return call.path, call.mime, call.err
	case <-ctx.Done():
		return "", "", ctx.Err()
	}
}

func (e *Engine) downloadAndCacheMedia(ctx context.Context, cacheKey, mediaID, keyB64, mimeType string) (string, string, error) {
	mediaEpoch := e.store.Epoch()
	e.mu.RLock()
	c := e.client
	mediaAccountGen := e.accountGen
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

	// Stream directly to a temp file on disk instead of buffering multi-dozen-MB videos in Go RAM.
	if err := os.MkdirAll(e.store.MediaDir(), 0o700); err != nil {
		return "", "", err
	}
	tmp, err := os.CreateTemp(e.store.MediaDir(), cacheKey+".tmp.*")
	if err != nil {
		return "", "", err
	}
	tmpPath := tmp.Name()
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()
	_ = tmp.Chmod(0o600)

	var sniffBuf [512]byte
	sniffN := 0
	buf := make([]byte, 64*1024)
	var totalWritten int64
	for {
		n, readErr := reader.Read(buf)
		if n > 0 {
			if sniffN < len(sniffBuf) {
				copied := copy(sniffBuf[sniffN:], buf[:n])
				sniffN += copied
			}
			if _, wErr := tmp.Write(buf[:n]); wErr != nil {
				_ = tmp.Close()
				return "", "", wErr
			}
			totalWritten += int64(n)
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			_ = tmp.Close()
			return "", "", readErr
		}
	}
	if err := tmp.Close(); err != nil {
		return "", "", err
	}
	if totalWritten == 0 {
		return "", "", errors.New("empty media payload")
	}
	if e.currentAccountGen() != mediaAccountGen {
		return "", "", errors.New("unpaired while downloading media")
	}

	head := sniffBuf[:sniffN]
	if mimeType == "" || mimeType == "application/octet-stream" {
		detected := http.DetectContentType(head)
		if len(head) >= 12 && string(head[4:8]) == "ftyp" {
			brand := string(head[8:12])
			switch brand {
			case "heic", "heix", "hevc", "mif1":
				detected = "image/heic"
			case "avif", "avis":
				detected = "image/avif"
			case "qt  ":
				detected = "video/quicktime"
			case "M4A ":
				detected = "audio/mp4"
			case "3gp4", "3gp5", "3gp6", "3g2a":
				detected = "video/3gpp"
			case "mp41", "mp42", "isom", "M4V ", "avc1":
				detected = "video/mp4"
			}
		} else if len(head) >= 4 && string(head[:4]) == "caff" {
			detected = "audio/x-caf"
		} else if len(head) >= 5 && string(head[:5]) == "#!AMR" {
			detected = "audio/amr"
		} else if len(head) >= 4 && string(head[:4]) == "OggS" {
			detected = "audio/ogg"
		} else if len(head) >= 4 && string(head[:4]) == "fLaC" {
			detected = "audio/flac"
		} else if len(head) >= 5 && string(head[:5]) == "%PDF-" {
			detected = "application/pdf"
		} else if headStr := strings.TrimSpace(string(head)); strings.HasPrefix(headStr, "BEGIN:VCARD") {
			detected = "text/vcard"
		} else if strings.HasPrefix(headStr, "BEGIN:VCALENDAR") {
			detected = "text/calendar"
		}
		mimeType = detected
	}
	ext := extForMimeType(mimeType)
	outPath := filepath.Join(e.store.MediaDir(), cacheKey+ext)
	var renameErr error
	if !e.store.RunIfEpoch(mediaEpoch, func() {
		renameErr = os.Rename(tmpPath, outPath)
	}) {
		return "", "", errors.New("unpaired while downloading media")
	}
	if renameErr != nil {
		return "", "", renameErr
	}
	cleanupTmp = false
	return outPath, mimeType, nil
}

func (e *Engine) GetParticipantAvatar(ctx context.Context, participantID string) ([]byte, error) {
	if participantID == "" {
		return nil, errors.New("participantId required")
	}
	cachePath := filepath.Join(e.store.AvatarsDir(), safeAvatarCacheKey(participantID)+".jpg")
	if b, err := os.ReadFile(cachePath); err == nil && len(b) > 0 {
		return b, nil
	}
	avatarEpoch := e.store.Epoch()
	e.mu.RLock()
	c := e.client
	avatarAccountGen := e.accountGen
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
	if e.currentAccountGen() != avatarAccountGen {
		return nil, errors.New("unpaired while fetching avatar")
	}
	if !e.store.RunIfEpoch(avatarEpoch, func() {
		_ = atomicWriteFile(cachePath, data, 0o600)
	}) {
		return nil, errors.New("unpaired while fetching avatar")
	}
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
	if !e.outboxMu.TryLock() {
		return
	}
	defer e.outboxMu.Unlock()

	e.mu.RLock()
	c := e.client
	ready := e.state == protocol.StateConnected && c != nil
	flushAccountGen := e.accountGen
	e.mu.RUnlock()
	if !ready {
		return
	}
	items, err := e.store.ListOutbox()
	if err != nil || len(items) == 0 {
		return
	}
	for _, item := range items {
		// Atomically verify accountGen + outbox presence & mark in-flight under outboxClaimMu so neither
		// DeleteMessage nor Unpair/re-pair can race with claiming or sending this item.
		e.outboxClaimMu.Lock()
		if e.currentAccountGen() != flushAccountGen {
			e.outboxClaimMu.Unlock()
			return
		}
		if !e.store.HasOutbox(item.TmpID) {
			e.outboxClaimMu.Unlock()
			continue
		}
		if confirmed, _ := e.store.GetConfirmedMessageByTmpID(item.TmpID); confirmed != nil {
			_ = e.store.RemoveOutbox(item.TmpID)
			e.outboxClaimMu.Unlock()
			e.broadcastStatus()
			continue
		}
		e.recordLiveConversation(item.ConversationID)
		e.markSendInFlight(item.TmpID, item.ConversationID)
		e.outboxClaimMu.Unlock()

		conv, _ := e.store.GetConversation(item.ConversationID)
		// Allow >15s so libgm's internal pingShortCircuitTimeout fires before our context cancels
		ctx, cancel := context.WithTimeout(e.ctx, 25*time.Second)
		sendResp, err := e.sendLiveText(ctx, protocol.SendMessageRequest{
			ConversationID: item.ConversationID,
			Text:           item.Text,
			TmpID:          item.TmpID,
			ReplyToID:      item.ReplyToID,
			SIMNumber:      item.SIMNumber,
		}, item.TmpID, conv, flushAccountGen)
		cancel()

		if e.currentAccountGen() != flushAccountGen {
			e.clearSendInFlight(item.TmpID)
			return
		}

		if confirmed, _ := e.store.GetConfirmedMessageByTmpID(item.TmpID); confirmed != nil {
			e.outboxClaimMu.Lock()
			if e.currentAccountGen() == flushAccountGen {
				_ = e.store.RemoveOutbox(item.TmpID)
			}
			e.clearSendInFlight(item.TmpID)
			e.outboxClaimMu.Unlock()
			e.broadcastStatus()
			continue
		}

		if err == nil {
			if failReason := e.checkSendResponse(sendResp); failReason != "" {
				var failedMsg *protocol.Message
				e.outboxClaimMu.Lock()
				if e.currentAccountGen() == flushAccountGen {
					_ = e.store.RemoveOutbox(item.TmpID)
					if msg, _ := e.store.GetMessage(item.TmpID); msg != nil {
						msg.Status = "failed"
						msg.StatusText = failReason
						_, _ = e.store.UpsertMessage(*msg)
						failedMsg = msg
					}
				}
				e.clearSendInFlight(item.TmpID)
				e.outboxClaimMu.Unlock()
				if failedMsg != nil {
					e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: failedMsg.ConversationID, Message: failedMsg})
				}
			} else {
				var sendingMsg *protocol.Message
				e.outboxClaimMu.Lock()
				if e.currentAccountGen() != flushAccountGen {
					e.clearSendInFlight(item.TmpID)
					e.outboxClaimMu.Unlock()
					return
				}
				_ = e.store.RemoveOutbox(item.TmpID)
				if msg, _ := e.store.GetMessage(item.TmpID); msg != nil {
					msg.Status = "sending"
					msg.StatusText = ""
					msg.Timestamp = protocol.NowMs()
					_, _ = e.store.UpsertMessage(*msg)
					sendingMsg = msg
				}
				e.outboxClaimMu.Unlock()
				if sendingMsg != nil {
					e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: sendingMsg.ConversationID, Message: sendingMsg})
				}
				e.schedulePendingReconcile(item.ConversationID, item.TmpID)
			}
			e.broadcastStatus()
		} else {
			item.Attempts++
			item.LastError = err.Error()
			var exhaustedMsg *protocol.Message
			exhausted := false
			e.outboxClaimMu.Lock()
			if e.currentAccountGen() == flushAccountGen {
				if item.Attempts >= 10 {
					exhausted = true
					_ = e.store.RemoveOutbox(item.TmpID)
					if msg, _ := e.store.GetMessage(item.TmpID); msg != nil {
						msg.Status = "failed"
						msg.StatusText = err.Error()
						_, _ = e.store.UpsertMessage(*msg)
						exhaustedMsg = msg
					}
				} else {
					// Use UPDATE rather than INSERT so a message deleted mid-send is never resurrected into the outbox
					_ = e.store.UpdateOutboxAttempt(item.TmpID, item.Attempts, item.LastError)
				}
			}
			e.clearSendInFlight(item.TmpID)
			e.outboxClaimMu.Unlock()
			if exhaustedMsg != nil {
				e.broadcast(protocol.Event{Type: "message", Timestamp: protocol.NowMs(), ConversationID: exhaustedMsg.ConversationID, Message: exhaustedMsg})
			}
			if exhausted {
				e.broadcastStatus()
			}
			if isTimeoutOrUnresponsiveError(err) {
				// Avoid burning attempts on remaining queued items over a zombie session; reconnect once cleanly.
				e.recoverStaleSessionOnTimeout(c)
				break
			}
		}
	}
}

func isTimeoutOrUnresponsiveError(err error) bool {
	if err == nil {
		return false
	}
	return errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(err, libgm.ErrNoServerResponse) ||
		errors.Is(err, libgm.ErrPhoneNotResponding)
}

func (e *Engine) recoverStaleSessionOnTimeout(expectedClient *libgm.Client) {
	e.mu.Lock()
	if e.paused || e.client == nil || (expectedClient != nil && e.client != expectedClient) || isInactiveStateLocked(e.state) {
		e.mu.Unlock()
		return
	}
	c := e.client
	throttled := time.Since(e.lastStaleReconnect) < 45*time.Second
	if !throttled && e.state == protocol.StateConnected {
		e.lastStaleReconnect = time.Now()
		e.mu.Unlock()

		e.logger.Warn().Msg("Phone did not respond to send RPC — triggering automatic session reconnect")
		go func() {
			ctx, cancel := context.WithTimeout(e.ctx, 20*time.Second)
			defer cancel()
			_ = e.Reconnect(ctx)
		}()
		return
	}
	e.mu.Unlock()

	// Even when reconnect is throttled, never keep showing green Connected after a send timeout.
	e.markPhoneUnreachable(c, "Phone not responding — open Google Messages on Android")
}

// Protobuf -> Protocol Conversion

func (e *Engine) mergeExistingConversation(conv protocol.Conversation) protocol.Conversation {
	if conv.ID == "" {
		return conv
	}
	e.applyRecentMarkReadGuard(&conv)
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

func (e *Engine) refreshConversationPreviewAfterDelete(convID, deletedMsgID string, expectedEpoch uint64) {
	var updated *protocol.Conversation
	if !e.store.RunIfEpoch(expectedEpoch, func() {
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
		} else {
			conv.LastMessageID = ""
			conv.PreviewText = ""
		}
		_ = e.store.SetConversationPreview(conv.ID, conv.LastMessageID, conv.PreviewText, conv.LastMessageTimestamp)
		cp := *conv
		updated = &cp
	}) {
		return
	}
	if updated != nil {
		e.broadcast(protocol.Event{
			Type:           "conversation",
			Timestamp:      protocol.NowMs(),
			ConversationID: updated.ID,
			Conversation:   updated,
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

func normalizePhoneDigits(raw string) string {
	var b strings.Builder
	b.Grow(len(raw))
	for i := 0; i < len(raw); i++ {
		if raw[i] >= '0' && raw[i] <= '9' {
			b.WriteByte(raw[i])
		}
	}
	digits := b.String()
	if len(digits) == 11 && digits[0] == '1' {
		return digits[1:]
	}
	return digits
}

// normalizeConversationParticipants ensures duplicate self-profile records returned by
// Google Messages (e.g. contactId == "profile" or another participantID sharing the user's
// own phone number with isMe == false) are consistently marked IsMe = true while keeping
// every participant ID intact for historical message/reaction sender attribution.
func normalizeConversationParticipants(parts []protocol.Participant, defaultOutgoingID string) {
	selfPhones := make(map[string]bool)
	for _, p := range parts {
		if p.IsMe || (defaultOutgoingID != "" && p.ID == defaultOutgoingID) || p.ContactID == "profile" {
			phone := p.PhoneNumber
			if phone == "" {
				phone = p.FormattedNumber
			}
			if d := normalizePhoneDigits(phone); d != "" {
				selfPhones[d] = true
			}
		}
	}
	for i := range parts {
		if parts[i].IsMe {
			continue
		}
		if (defaultOutgoingID != "" && parts[i].ID == defaultOutgoingID) || parts[i].ContactID == "profile" {
			parts[i].IsMe = true
			continue
		}
		phone := parts[i].PhoneNumber
		if phone == "" {
			phone = parts[i].FormattedNumber
		}
		if d := normalizePhoneDigits(phone); d != "" && selfPhones[d] {
			parts[i].IsMe = true
		}
	}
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
	normalizeConversationParticipants(parts, rc.GetDefaultOutgoingID())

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
				// Skip empty Apple iMessage plugin stubs (e.g. URLBalloonProvider) and RCS bot metadata stubs that carry no actual media
				lowerResolved := strings.ToLower(resolvedMime)
				isMetadataStub := strings.HasPrefix(lowerResolved, "apple/plugin:") ||
					strings.HasPrefix(lowerResolved, "application/vnd.gsma.bot")
				if isMetadataStub &&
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

				// Persist inline protobuf thumbnail/media bytes directly to local cache.
				// Google Messages frequently sends small JPEG preview bytes even for videos,
				// so sniff the actual inline bytes for the file extension (never save JPEG bytes as .mov).
				if len(mc.GetMediaData()) > 0 {
					inlineBytes := mc.GetMediaData()
					detectedInlineMime := http.DetectContentType(inlineBytes)
					if att.MimeType == "" || att.MimeType == "application/octet-stream" {
						att.MimeType = detectedInlineMime
					}
					ext := extForMimeType(detectedInlineMime)
					if ext == ".bin" {
						ext = ".jpg"
					}
					inlineSum := sha256.Sum256([]byte(fmt.Sprintf("%s_%d", rm.GetMessageID(), idx)))
					inlineID := "inline_" + hex.EncodeToString(inlineSum[:12])
					localPath := filepath.Join(e.store.MediaDir(), inlineID+ext)
					if _, err := os.Stat(localPath); os.IsNotExist(err) {
						_ = atomicWriteFile(localPath, inlineBytes, 0o600)
					}
					att.LocalPath = localPath
					if att.MediaID == "" && att.ThumbnailMediaID == "" {
						att.MediaID = inlineID
					}
				}

				// If we only have a thumbnail/inline preview or stub for media/attachments, ask the phone in the background for full-size media
				lowerMime := strings.ToLower(att.MimeType)
				isAutoFetchable := strings.HasPrefix(lowerMime, "image/") ||
					strings.HasPrefix(lowerMime, "video/") ||
					strings.HasPrefix(lowerMime, "audio/") ||
					lowerMime == "application/pdf" ||
					lowerMime == "text/vcard" ||
					lowerMime == "text/x-vcard" ||
					lowerMime == "text/calendar" ||
					lowerMime == "text/x-calendar" ||
					lowerMime == ""
				if mc.GetMediaID() == "" && info.GetActionMessageID() != "" && isAutoFetchable {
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

	convID := rm.GetConversationID()
	if convID == "" && conv != nil {
		convID = conv.ID
	}

	isRCS := status == "read"
	switch rm.GetType() {
	case 3, 4:
		isRCS = true
	case 1, 2:
		// Explicit SMS (1) or MMS (2) — do not inherit a stale conv.IsRCS=true when a thread falls back from RCS to SMS
	default:
		if conv != nil && conv.IsRCS {
			isRCS = true
		}
	}

	return protocol.Message{
		ID:             rm.GetMessageID(),
		TmpID:          rm.GetTmpID(),
		ConversationID: convID,
		SenderID:       senderID,
		SenderName:     senderName,
		SenderNumber:   senderNumber,
		IsFromMe:       isFromMe,
		Timestamp:      ts,
		Text:           text,
		Subject:        rm.GetSubject(),
		Status:         status,
		StatusText:     rm.GetMessageStatus().GetStatusText(),
		IsRCS:          isRCS,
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
	case st == gmproto.MessageStatusType_OUTGOING_COMPLETE,
		st == gmproto.MessageStatusType_OUTGOING_NOT_DELIVERED_YET:
		return "sent", true, false
	case st == gmproto.MessageStatusType_OUTGOING_SCHEDULED:
		return "scheduled", true, false
	case st == gmproto.MessageStatusType_OUTGOING_SENDING,
		st == gmproto.MessageStatusType_OUTGOING_RESENDING,
		st == gmproto.MessageStatusType_OUTGOING_YET_TO_SEND,
		st == gmproto.MessageStatusType_OUTGOING_SEND_AFTER_PROCESSING,
		st == gmproto.MessageStatusType_OUTGOING_VALIDATING,
		st == gmproto.MessageStatusType_OUTGOING_AWAITING_RETRY,
		st == gmproto.MessageStatusType_OUTGOING_REVOCATION_PENDING,
		st == gmproto.MessageStatusType_OUTGOING_DRAFT:
		return "sending", true, false
	case st >= 1 && st < 100:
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
	case strings.Contains(name, "QUICKTIME"):
		return "video/quicktime"
	case strings.Contains(name, "3GP") && strings.Contains(name, "VIDEO"):
		return "video/3gpp"
	case strings.Contains(name, "WEBM"):
		return "video/webm"
	case strings.Contains(name, "MP4") && strings.Contains(name, "AUDIO"):
		return "audio/mp4"
	case strings.Contains(name, "MP4"):
		return "video/mp4"
	case strings.Contains(name, "AMR"):
		return "audio/amr"
	case strings.Contains(name, "OGG"):
		return "audio/ogg"
	case strings.Contains(name, "MP3"), strings.Contains(name, "MPEG"):
		return "audio/mpeg"
	case strings.Contains(name, "WAV"):
		return "audio/wav"
	case strings.Contains(name, "AUDIO"), strings.Contains(name, "AAC"):
		return "audio/mp4"
	case strings.Contains(name, "VCARD"):
		return "text/vcard"
	case strings.Contains(name, "CAL"), strings.Contains(name, "ICS"), strings.Contains(name, "VCS"):
		return "text/calendar"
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
	mimeLower := strings.ToLower(att.MimeType)
	extLower := strings.ToLower(filepath.Ext(att.FileName))
	switch {
	case strings.HasPrefix(mimeLower, "image/gif") || extLower == ".gif":
		return "GIF"
	case strings.HasPrefix(mimeLower, "image/"):
		return "Picture"
	case strings.HasPrefix(mimeLower, "video/") || extLower == ".mp4" || extLower == ".mov" || extLower == ".m4v":
		return "Video"
	case strings.HasPrefix(mimeLower, "audio/") || extLower == ".caf" || extLower == ".amr" || extLower == ".m4a" || extLower == ".mp3" || extLower == ".wav":
		return "Voice message"
	case mimeLower == "text/vcard" || mimeLower == "text/x-vcard" || extLower == ".vcf":
		return "Contact card"
	case mimeLower == "text/calendar" || mimeLower == "text/x-calendar" || extLower == ".ics" || extLower == ".vcs":
		return "Calendar invite"
	case mimeLower == "application/pdf" || extLower == ".pdf":
		return "PDF document"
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
