package main

import (
	"context"
	"encoding/base64"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const defaultBase = "https://notify-dploygo.billnice.it"

type config struct {
	base, listen, statePath, enrollment string
	showDevices                         bool
	maxDevices                          int
}

func env(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}
func settings() (config, []byte, error) {
	c := config{base: strings.TrimRight(env("PUBLIC_BASE_URL", defaultBase), "/"), listen: env("LISTEN_ADDR", ":8080"), statePath: env("STATE_FILE", "./data/state.json"), enrollment: os.Getenv("ENROLLMENT_TOKEN"), showDevices: os.Getenv("SHOW_REGISTERED_DEVICES") == "true", maxDevices: 10000}
	if s := os.Getenv("MAX_DEVICES"); s != "" {
		v, e := strconv.Atoi(s)
		if e != nil || v < 1 || v > 100000 {
			return c, nil, errors.New("invalid MAX_DEVICES")
		}
		c.maxDevices = v
	}
	u, e := url.Parse(c.base)
	if e != nil || u.Scheme != "https" || u.Host == "" || u.User != nil || u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return c, nil, errors.New("PUBLIC_BASE_URL must be an HTTPS origin")
	}
	k, e := base64.StdEncoding.DecodeString(os.Getenv("STATE_ENCRYPTION_KEY"))
	if e != nil || len(k) != 32 {
		return c, nil, errors.New("STATE_ENCRYPTION_KEY must be 32 random bytes, standard Base64")
	}
	if c.enrollment != "" && len(c.enrollment) < 32 {
		return c, nil, errors.New("ENROLLMENT_TOKEN must be at least 32 characters")
	}
	return c, k, nil
}
func main() {
	var level slog.Level
	if err := level.UnmarshalText([]byte(env("LOG_LEVEL", "INFO"))); err != nil {
		slog.Error("invalid LOG_LEVEL (use DEBUG, INFO, WARN or ERROR)")
		os.Exit(1)
	}
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: level})))
	if err := run(); err != nil {
		slog.Error("gateway startup or shutdown failed", "error", err.Error())
		os.Exit(1)
	}
}
func run() error {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	c, k, e := settings()
	if e != nil {
		return e
	}
	s, e := openStore(c.statePath, k)
	if e != nil {
		return errors.New("open gateway storage failed")
	}
	f, e := newFCM(ctx, os.Getenv("FCM_PROJECT_ID"), os.Getenv("FCM_CREDENTIALS_FILE"), os.Getenv("FCM_CREDENTIALS_BASE64"))
	if e != nil {
		return e
	}
	g := newGateway(c, s, f)
	admin, e := newAdmin(ctx, c.base, g)
	if e != nil {
		return e
	}
	mux := g.routes()
	admin.routes(mux)
	srv := &http.Server{Addr: c.listen, Handler: secureHeaders(mux), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 12 * time.Second, WriteTimeout: 20 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 16384}
	go g.worker(ctx)
	go func() {
		<-ctx.Done()
		stop, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		_ = srv.Shutdown(stop)
	}()
	s.mu.Lock()
	slog.Info("gateway started", "registered_devices", len(s.data.Devices),
		"subscriptions", len(s.data.Subscriptions), "pending_jobs", len(s.data.Jobs))
	s.mu.Unlock()
	if e = srv.ListenAndServe(); !errors.Is(e, http.ErrServerClosed) {
		return errors.New("gateway server failed")
	}
	return nil
}
func secureHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
		w.Header().Set("Strict-Transport-Security", "max-age=31536000")
		next.ServeHTTP(w, r)
	})
}
