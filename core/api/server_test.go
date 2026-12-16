package api

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/rs/zerolog"

	"gmessage-core/engine"
	"gmessage-core/store"
)

func TestHandleGetMediaSupportsByteRangesAndHead(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(dir)
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	eng := engine.New(st, zerolog.New(io.Discard))
	defer eng.Close()

	// Seed a cached video file matching safeMediaCacheKey("vid-123/abc") -> "m_<sha256>.mp4"
	mediaID := "vid-123/abc"
	sum := sha256.Sum256([]byte(mediaID))
	cacheKey := "m_" + hex.EncodeToString(sum[:])
	payload := []byte("0123456789abcdefghijklmnopqrstuvwxyz")
	if err := os.WriteFile(filepath.Join(st.MediaDir(), cacheKey+".mp4"), payload, 0o600); err != nil {
		t.Fatalf("write cached video: %v", err)
	}

	srv := NewServer(eng, "test-token")

	// 1. AVFoundation-style byte-range probe (bytes=0-3) on /api/media/video.mp4?id=...
	req := httptest.NewRequest(http.MethodGet, "/api/media/video.mp4?id=vid-123/abc&mime=video/mp4&token=test-token", nil)
	req.Header.Set("Range", "bytes=0-3")
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, req)

	if rec.Code != http.StatusPartialContent {
		t.Fatalf("expected 206 Partial Content for Range request, got %d (%s)", rec.Code, rec.Body.String())
	}
	if got := rec.Header().Get("Accept-Ranges"); got != "bytes" {
		t.Fatalf("expected Accept-Ranges: bytes, got %q", got)
	}
	if got := rec.Header().Get("Content-Range"); got != "bytes 0-3/36" {
		t.Fatalf("expected Content-Range bytes 0-3/36, got %q", got)
	}
	if got := rec.Header().Get("Content-Type"); got != "video/mp4" {
		t.Fatalf("expected Content-Type video/mp4, got %q", got)
	}
	if got := rec.Body.String(); got != "0123" {
		t.Fatalf("expected range body '0123', got %q", got)
	}

	// 2. HEAD request returns Content-Length and Accept-Ranges with empty body
	headReq := httptest.NewRequest(http.MethodHead, "/api/media/video.mp4?id=vid-123/abc&mime=video/mp4&token=test-token", nil)
	headRec := httptest.NewRecorder()
	srv.ServeHTTP(headRec, headReq)

	if headRec.Code != http.StatusOK {
		t.Fatalf("expected 200 OK for HEAD, got %d", headRec.Code)
	}
	if got := headRec.Header().Get("Content-Length"); got != "36" {
		t.Fatalf("expected Content-Length 36, got %q", got)
	}
	if headRec.Body.Len() != 0 {
		t.Fatalf("expected empty HEAD body, got %d bytes", headRec.Body.Len())
	}
}
