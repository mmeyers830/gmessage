package api

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"gmessage-core/engine"
	"gmessage-core/protocol"
)

type Server struct {
	engine *engine.Engine
	token  string
	mux    *http.ServeMux
}

func NewServer(eng *engine.Engine, token string) *Server {
	s := &Server{
		engine: eng,
		token:  token,
		mux:    http.NewServeMux(),
	}
	s.registerRoutes()
	return s
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// Health endpoint does not leak user data, allows fast readiness checks
	if r.URL.Path == "/health" {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	}

	if s.token != "" {
		provided := ""
		auth := r.Header.Get("Authorization")
		if strings.HasPrefix(auth, "Bearer ") {
			provided = strings.TrimPrefix(auth, "Bearer ")
		} else if q := r.URL.Query().Get("token"); q != "" {
			provided = q
		}
		if subtle.ConstantTimeCompare([]byte(provided), []byte(s.token)) != 1 {
			writeError(w, http.StatusUnauthorized, "unauthorized")
			return
		}
	}
	s.mux.ServeHTTP(w, r)
}

func (s *Server) registerRoutes() {
	s.mux.HandleFunc("GET /api/status", s.handleStatus)
	s.mux.HandleFunc("GET /api/events", s.handleSSE)

	// Pairing & session lifecycle
	s.mux.HandleFunc("POST /api/pair/gaia", s.handleStartGaiaPair)
	s.mux.HandleFunc("POST /api/pair/qr", s.handleStartQRPair)
	s.mux.HandleFunc("POST /api/pair/cancel", s.handleCancelPair)
	s.mux.HandleFunc("POST /api/unpair", s.handleUnpair)
	s.mux.HandleFunc("POST /api/reconnect", s.handleReconnect)
	s.mux.HandleFunc("POST /api/takeover", s.handleTakeover)
	s.mux.HandleFunc("POST /api/pause", s.handlePause)
	s.mux.HandleFunc("POST /api/resume", s.handleResume)
	s.mux.HandleFunc("POST /api/sync", s.handleSync)

	// Conversations
	s.mux.HandleFunc("GET /api/conversations", s.handleListConversations)
	s.mux.HandleFunc("POST /api/conversations", s.handleCreateConversation)
	s.mux.HandleFunc("GET /api/conversations/{id}/messages", s.handleListMessages)
	s.mux.HandleFunc("POST /api/conversations/{id}/read", s.handleMarkRead)
	s.mux.HandleFunc("POST /api/conversations/{id}/typing", s.handleTyping)
	s.mux.HandleFunc("POST /api/conversations/{id}/action", s.handleConversationAction)
	s.mux.HandleFunc("POST /api/conversations/{id}/draft", s.handleSaveDraft)
	s.mux.HandleFunc("POST /api/conversations/{id}/leave", s.handleLeaveGroup)

	// Messages & Media
	s.mux.HandleFunc("POST /api/messages/send", s.handleSendMessage)
	s.mux.HandleFunc("POST /api/messages/send-media", s.handleSendMedia)
	s.mux.HandleFunc("POST /api/messages/react", s.handleSendReaction)
	s.mux.HandleFunc("DELETE /api/messages/{id}", s.handleDeleteMessage)
	s.mux.HandleFunc("GET /api/media", s.handleGetMedia)
	s.mux.HandleFunc("GET /api/media/{mediaId...}", s.handleGetMedia)
	s.mux.HandleFunc("POST /api/media/request-full", s.handleRequestFullMedia)
	s.mux.HandleFunc("GET /api/avatars/{participantId}", s.handleGetAvatar)

	// Search & Contacts
	s.mux.HandleFunc("GET /api/search", s.handleSearch)
	s.mux.HandleFunc("GET /api/contacts", s.handleListContacts)
	s.mux.HandleFunc("GET /api/google-cookies", s.handleGoogleCookies)
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.engine.Status())
}

func (s *Server) handleSSE(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming unsupported")
		return
	}

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)

	// Send initial status immediately
	st := s.engine.Status()
	initEvt := protocol.Event{Type: "status", Timestamp: protocol.NowMs(), Status: &st}
	if b, err := json.Marshal(initEvt); err == nil {
		_, _ = fmt.Fprintf(w, "data: %s\n\n", b)
		flusher.Flush()
	}

	ch := s.engine.Subscribe()
	defer s.engine.Unsubscribe(ch)

	heartbeat := time.NewTicker(20 * time.Second)
	defer heartbeat.Stop()

	for {
		select {
		case <-r.Context().Done():
			return
		case <-heartbeat.C:
			_, _ = fmt.Fprint(w, ": heartbeat\n\n")
			flusher.Flush()
		case evt, ok := <-ch:
			if !ok {
				return
			}
			b, err := json.Marshal(evt)
			if err != nil {
				continue
			}
			_, _ = fmt.Fprintf(w, "data: %s\n\n", b)
			flusher.Flush()
		}
	}
}

func (s *Server) handleStartGaiaPair(w http.ResponseWriter, r *http.Request) {
	var req protocol.GaiaPairRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	st, err := s.engine.StartGaiaPairing(req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleStartQRPair(w http.ResponseWriter, r *http.Request) {
	st, err := s.engine.StartQRPairing()
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleCancelPair(w http.ResponseWriter, r *http.Request) {
	s.engine.CancelPairing()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleUnpair(w http.ResponseWriter, r *http.Request) {
	if err := s.engine.Unpair(r.Context()); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.engine.Status())
}

func (s *Server) handleReconnect(w http.ResponseWriter, r *http.Request) {
	if err := s.engine.Reconnect(r.Context()); err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.engine.Status())
}

func (s *Server) handleTakeover(w http.ResponseWriter, r *http.Request) {
	if err := s.engine.TakeOverSession(r.Context()); err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.engine.Status())
}

func (s *Server) handlePause(w http.ResponseWriter, r *http.Request) {
	var req protocol.PauseSessionRequest
	_ = json.NewDecoder(r.Body).Decode(&req)
	if err := s.engine.Pause(req.Reason); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.engine.Status())
}

func (s *Server) handleResume(w http.ResponseWriter, r *http.Request) {
	if err := s.engine.Resume(r.Context()); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.engine.Status())
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request) {
	go func() {
		ctx, cancel := context.WithTimeout(s.engine.Context(), 60*time.Second)
		defer cancel()
		_ = s.engine.FullSync(ctx)
	}()
	writeJSON(w, http.StatusAccepted, map[string]any{"ok": true})
}

func (s *Server) handleListConversations(w http.ResponseWriter, r *http.Request) {
	folder := r.URL.Query().Get("folder")
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	convs, err := s.engine.Store().ListConversations(folder, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, convs)
}

func (s *Server) handleCreateConversation(w http.ResponseWriter, r *http.Request) {
	var req protocol.CreateConversationRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	conv, err := s.engine.CreateConversation(r.Context(), req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, conv)
}

func (s *Server) handleListMessages(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 {
		limit = 80
	}
	before, _ := strconv.ParseInt(r.URL.Query().Get("before"), 10, 64)
	beforeID := r.URL.Query().Get("beforeId")
	refresh := r.URL.Query().Get("refresh") == "1"

	var msgs []protocol.Message
	var err error
	if refresh {
		msgs, err = s.engine.FetchMessagesFromPhone(r.Context(), id, int64(limit))
	} else {
		msgs, err = s.engine.Store().ListMessages(id, limit, before, beforeID)
		needsFetch := len(msgs) == 0 || !s.engine.Store().IsConversationHistorySynced(id)
		if err == nil && before == 0 && !needsFetch {
			if conv, cerr := s.engine.Store().GetConversation(id); cerr == nil && conv != nil {
				needsFetch = s.engine.Store().ConversationHasSyncGap(*conv)
			}
		}
		if err == nil && before == 0 && needsFetch {
			msgs, err = s.engine.FetchMessagesFromPhone(r.Context(), id, int64(limit))
		} else if err == nil && before > 0 && beforeID != "" && len(msgs) < limit/2 {
			// Pull older page directly from the paired phone when local SQLite runs out
			msgs, err = s.engine.FetchMessagesPageFromPhone(r.Context(), id, int64(limit), beforeID, before)
		}
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, msgs)
}

func (s *Server) handleMarkRead(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var req protocol.MarkReadRequest
	_ = json.NewDecoder(r.Body).Decode(&req)
	req.ConversationID = id
	if err := s.engine.MarkRead(r.Context(), req); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleTyping(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var req protocol.TypingRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	req.ConversationID = id
	_ = s.engine.SetTyping(r.Context(), req)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleConversationAction(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var req protocol.UpdateConversationRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := s.engine.UpdateConversation(r.Context(), id, req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleSaveDraft(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var req protocol.DraftRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := s.engine.SetDraft(id, req.Text, req.Seq); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleLeaveGroup(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if err := s.engine.LeaveRCSGroup(r.Context(), id); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleSendMessage(w http.ResponseWriter, r *http.Request) {
	var req protocol.SendMessageRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	msg, err := s.engine.SendMessage(r.Context(), req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, msg)
}

func (s *Server) handleSendMedia(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseMultipartForm(100 << 20); err != nil {
		writeError(w, http.StatusBadRequest, "invalid multipart form: "+err.Error())
		return
	}
	convID := r.FormValue("conversationId")
	caption := r.FormValue("caption")
	replyToID := r.FormValue("replyToId")
	file, header, err := r.FormFile("file")
	if err != nil {
		writeError(w, http.StatusBadRequest, "missing file field")
		return
	}
	defer file.Close()
	data, err := io.ReadAll(file)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	mimeType := r.FormValue("mimeType")
	if mimeType == "" {
		mimeType = header.Header.Get("Content-Type")
	}
	preserveDraft := r.FormValue("preserveDraft") == "1" || r.FormValue("preserveDraft") == "true"
	var draftSeq uint64
	if rawSeq := strings.TrimSpace(r.FormValue("draftSeq")); rawSeq != "" {
		if parsed, err := strconv.ParseUint(rawSeq, 10, 64); err == nil {
			draftSeq = parsed
		}
	}
	msg, err := s.engine.SendMedia(r.Context(), convID, caption, replyToID, header.Filename, mimeType, data, preserveDraft, draftSeq)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, msg)
}

func (s *Server) handleSendReaction(w http.ResponseWriter, r *http.Request) {
	var req protocol.ReactionRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := s.engine.SendReaction(r.Context(), req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleDeleteMessage(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	convID := r.URL.Query().Get("conversationId")
	if err := s.engine.DeleteMessage(r.Context(), convID, id); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleGetMedia(w http.ResponseWriter, r *http.Request) {
	mediaID := r.URL.Query().Get("id")
	if mediaID == "" {
		mediaID = r.PathValue("mediaId")
	}
	if mediaID == "" {
		writeError(w, http.StatusBadRequest, "media id is required")
		return
	}
	keyB64 := r.URL.Query().Get("key")
	mimeType := r.URL.Query().Get("mime")
	path, resolvedMime, err := s.engine.GetMediaFile(r.Context(), mediaID, keyB64, mimeType)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	if resolvedMime != "" {
		w.Header().Set("Content-Type", resolvedMime)
	}
	w.Header().Set("Cache-Control", "private, max-age=86400")
	f, err := os.Open(path)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	defer f.Close()
	modTime := time.Time{}
	if st, statErr := f.Stat(); statErr == nil {
		modTime = st.ModTime()
	}
	http.ServeContent(w, r, filepath.Base(path), modTime, f)
}

func (s *Server) handleRequestFullMedia(w http.ResponseWriter, r *http.Request) {
	var req struct {
		MessageID       string `json:"messageId"`
		ActionMessageID string `json:"actionMessageId"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if err := s.engine.RequestFullSizeImage(r.Context(), req.MessageID, req.ActionMessageID); err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleGetAvatar(w http.ResponseWriter, r *http.Request) {
	participantID := r.PathValue("participantId")
	data, err := s.engine.GetParticipantAvatar(r.Context(), participantID)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("Cache-Control", "private, max-age=86400")
	_, _ = w.Write(data)
}

func (s *Server) handleSearch(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query().Get("q")
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	res, err := s.engine.Store().Search(q, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleListContacts(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query().Get("q")
	contacts, err := s.engine.Store().ListContacts(q)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, contacts)
}

func (s *Server) handleGoogleCookies(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"cookies": s.engine.GoogleCookies(),
	})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}
