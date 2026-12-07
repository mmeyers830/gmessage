package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"gmessage-core/api"
	"gmessage-core/engine"
	"gmessage-core/store"
)

func main() {
	port := flag.Int("port", 0, "TCP port on 127.0.0.1 (0 for ephemeral port)")
	dataDir := flag.String("data-dir", defaultDataDir(), "Data directory for SQLite store, media cache, and session")
	token := flag.String("token", "", "Bearer token required for API requests")
	debug := flag.Bool("debug", false, "Enable debug logging")
	watchStdin := flag.Bool("watch-stdin", false, "Exit cleanly when stdin closes (parent process death detection)")
	flag.Parse()

	level := zerolog.DebugLevel
	if !*debug {
		level = zerolog.InfoLevel
	}
	var logWriter io.Writer = os.Stderr
	_ = os.MkdirAll(*dataDir, 0o700)
	logPath := filepath.Join(*dataDir, "core.log")
	if info, err := os.Stat(logPath); err == nil && info.Size() > 5*1024*1024 {
		_ = os.Truncate(logPath, 0)
	}
	if lf, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
		defer lf.Close()
		logWriter = io.MultiWriter(os.Stderr, lf)
	}
	logger := zerolog.New(logWriter).Level(level).With().Timestamp().Logger()

	st, err := store.Open(*dataDir)
	if err != nil {
		logger.Fatal().Err(err).Str("data_dir", *dataDir).Msg("Failed to open local store")
	}
	defer st.Close()

	eng := engine.New(st, logger)
	defer eng.Close()

	if err := eng.Start(); err != nil {
		logger.Warn().Err(err).Msg("Initial session restore returned error")
	}

	srv := api.NewServer(eng, *token)
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", *port))
	if err != nil {
		logger.Fatal().Err(err).Msg("Failed to listen on loopback")
	}

	httpServer := &http.Server{
		Handler:           srv,
		ReadHeaderTimeout: 15 * time.Second,
	}

	go func() {
		if err := httpServer.Serve(ln); err != nil && err != http.ErrServerClosed {
			logger.Fatal().Err(err).Msg("HTTP server failed")
		}
	}()

	// Emit machine-readable startup line on stdout for the Swift macOS host app
	readyPayload, _ := json.Marshal(map[string]any{
		"ready":   true,
		"addr":    ln.Addr().String(),
		"dataDir": *dataDir,
	})
	fmt.Println(string(readyPayload))

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	stdinClosed := make(chan struct{})
	if *watchStdin {
		go func() {
			_, _ = io.Copy(io.Discard, os.Stdin)
			close(stdinClosed)
		}()
	}

	select {
	case <-sigCh:
	case <-stdinClosed:
		logger.Info().Msg("Parent stdin closed — exiting gmessage-core")
	}

	logger.Info().Msg("Shutting down gmessage-core")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(ctx)
}

func defaultDataDir() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ".gmessage"
	}
	return filepath.Join(home, "Library", "Application Support", "GMessage")
}
