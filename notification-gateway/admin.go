package main

import (
	"context"
	"crypto/subtle"
	"embed"
	"errors"
	"fmt"
	"html/template"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

//go:embed web/*
var assets embed.FS
var dashboard = template.Must(template.ParseFS(assets, "web/dashboard.html"))

type oidcState struct {
	nonce, verifier string
	expires         time.Time
}
type session struct {
	csrf    string
	expires time.Time
}
type admin struct {
	g        *gateway
	oauth    *oauth2.Config
	verifier *oidc.IDTokenVerifier
	allowed  map[string]bool
	mu       sync.Mutex
	states   map[string]oidcState
	sessions map[string]session
}

func newAdmin(ctx context.Context, base string, g *gateway) (*admin, error) {
	a := &admin{g: g, allowed: map[string]bool{}, states: map[string]oidcState{}, sessions: map[string]session{}}
	issuer := os.Getenv("OIDC_ISSUER")
	clientID := os.Getenv("OIDC_CLIENT_ID")
	secret := os.Getenv("OIDC_CLIENT_SECRET")
	emails := os.Getenv("OIDC_ADMIN_EMAILS")
	if issuer == "" && clientID == "" && secret == "" && emails == "" {
		return a, nil
	}
	u, e := url.Parse(issuer)
	if e != nil || u.Scheme != "https" || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || clientID == "" || secret == "" || emails == "" {
		return nil, errors.New("incomplete or invalid OIDC configuration")
	}
	for _, email := range strings.Split(emails, ",") {
		email = strings.ToLower(strings.TrimSpace(email))
		if email != "" && strings.Contains(email, "@") {
			a.allowed[email] = true
		}
	}
	if len(a.allowed) == 0 {
		return nil, errors.New("OIDC_ADMIN_EMAILS required")
	}
	// Bound provider discovery and token exchange to prevent stalled admin connections.
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	discover, cancel := context.WithTimeout(oidc.ClientContext(ctx, client), 15*time.Second)
	defer cancel()
	p, e := oidc.NewProvider(discover, issuer)
	if e != nil {
		return nil, errors.New("OIDC discovery failed")
	}
	endpoints := p.Endpoint()
	for _, s := range []string{endpoints.AuthURL, endpoints.TokenURL} {
		u, e := url.Parse(s)
		if e != nil || u.Scheme != "https" || u.Host == "" || u.User != nil {
			return nil, errors.New("OIDC endpoint must use HTTPS")
		}
	}
	a.oauth = &oauth2.Config{ClientID: clientID, ClientSecret: secret, Endpoint: endpoints, RedirectURL: base + "/oidc/callback", Scopes: []string{oidc.ScopeOpenID, "email"}}
	a.verifier = p.Verifier(&oidc.Config{ClientID: clientID})
	return a, nil
}
func (a *admin) routes(m *http.ServeMux) {
	m.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, "/admin", http.StatusSeeOther) })
	m.HandleFunc("GET /admin", a.page)
	m.HandleFunc("GET /admin/style.css", func(w http.ResponseWriter, r *http.Request) {
		b, _ := assets.ReadFile("web/style.css")
		w.Header().Set("Content-Type", "text/css; charset=utf-8")
		_, _ = w.Write(b)
	})
	m.HandleFunc("GET /oidc/login", a.login)
	m.HandleFunc("GET /oidc/callback", a.callback)
	m.HandleFunc("POST /admin/logout", a.logout)
	m.HandleFunc("POST /admin/revoke-subscription", a.revokeSub)
	m.HandleFunc("POST /admin/revoke-device", a.revokeDevice)
	m.HandleFunc("GET /metrics", a.metrics)
}
func secureCookie(w http.ResponseWriter, name, value string, seconds int) {
	http.SetCookie(w, &http.Cookie{Name: name, Value: value, Path: "/", MaxAge: seconds, HttpOnly: true, Secure: true, SameSite: http.SameSiteLaxMode})
}
func cookie(r *http.Request, name string) string {
	c, e := r.Cookie(name)
	if e != nil {
		return ""
	}
	return c.Value
}
func equal(a, b string) bool {
	return len(a) > 0 && subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}
func (a *admin) login(w http.ResponseWriter, r *http.Request) {
	if a.oauth == nil {
		http.Error(w, "Management is disabled.", 503)
		return
	}
	if !a.g.limit.allow("oidc-login", 100, time.Minute) {
		http.Error(w, "Try again later.", 429)
		return
	}
	state, e := randomToken(32)
	if e != nil {
		http.Error(w, "Unavailable.", 503)
		return
	}
	nonce, e := randomToken(32)
	if e != nil {
		http.Error(w, "Unavailable.", 503)
		return
	}
	verifier := oauth2.GenerateVerifier()
	a.mu.Lock()
	now := time.Now()
	for k, v := range a.states {
		if now.After(v.expires) {
			delete(a.states, k)
		}
	}
	if len(a.states) >= 1000 {
		a.mu.Unlock()
		http.Error(w, "Try again later.", 429)
		return
	}
	a.states[state] = oidcState{nonce, verifier, now.Add(10 * time.Minute)}
	a.mu.Unlock()
	secureCookie(w, "__Host-gateway-state", state, 600)
	http.Redirect(w, r, a.oauth.AuthCodeURL(state, oidc.Nonce(nonce), oauth2.S256ChallengeOption(verifier)), http.StatusSeeOther)
}
func (a *admin) callback(w http.ResponseWriter, r *http.Request) {
	if a.oauth == nil {
		http.Error(w, "Management is disabled.", 503)
		return
	}
	state := r.URL.Query().Get("state")
	if !equal(cookie(r, "__Host-gateway-state"), state) {
		http.Error(w, "Invalid sign-in.", 400)
		return
	}
	secureCookie(w, "__Host-gateway-state", "", -1)
	a.mu.Lock()
	st, ok := a.states[state]
	delete(a.states, state)
	a.mu.Unlock()
	if !ok || time.Now().After(st.expires) || r.URL.Query().Get("code") == "" {
		http.Error(w, "Invalid sign-in.", 400)
		return
	}
	ctx, cancel := context.WithTimeout(oidc.ClientContext(r.Context(), &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}), 12*time.Second)
	defer cancel()
	token, e := a.oauth.Exchange(ctx, r.URL.Query().Get("code"), oauth2.VerifierOption(st.verifier))
	if e != nil {
		http.Error(w, "Sign-in failed.", 403)
		return
	}
	raw, ok := token.Extra("id_token").(string)
	if !ok {
		http.Error(w, "Sign-in failed.", 403)
		return
	}
	id, e := a.verifier.Verify(ctx, raw)
	if e != nil || !equal(id.Nonce, st.nonce) {
		http.Error(w, "Sign-in failed.", 403)
		return
	}
	var claims struct {
		Email           string `json:"email"`
		Verified        bool   `json:"email_verified"`
		AuthorizedParty string `json:"azp"`
	}
	if id.Claims(&claims) != nil || !claims.Verified || !a.allowed[strings.ToLower(claims.Email)] || (len(id.Audience) > 1 && claims.AuthorizedParty != a.oauth.ClientID) || (claims.AuthorizedParty != "" && claims.AuthorizedParty != a.oauth.ClientID) {
		http.Error(w, "Access denied.", 403)
		return
	}
	sess, e := randomToken(32)
	if e != nil {
		http.Error(w, "Unavailable.", 503)
		return
	}
	csrf, e := randomToken(32)
	if e != nil {
		http.Error(w, "Unavailable.", 503)
		return
	}
	a.mu.Lock()
	now := time.Now()
	for k, v := range a.sessions {
		if now.After(v.expires) {
			delete(a.sessions, k)
		}
	}
	if len(a.sessions) >= 500 {
		a.mu.Unlock()
		http.Error(w, "Unavailable.", 503)
		return
	}
	delete(a.sessions, cookie(r, "__Host-gateway-session"))
	a.sessions[sess] = session{csrf, now.Add(8 * time.Hour)}
	a.mu.Unlock()
	secureCookie(w, "__Host-gateway-session", sess, 28800)
	http.Redirect(w, r, "/admin", http.StatusSeeOther)
}
func (a *admin) authenticate(r *http.Request) (session, bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	k := cookie(r, "__Host-gateway-session")
	s, ok := a.sessions[k]
	if !ok || time.Now().After(s.expires) {
		delete(a.sessions, k)
		return session{}, false
	}
	return s, true
}

type publicDevice struct {
	ID, Platform string
	Created      time.Time
}
type publicSub struct {
	ID, DeviceID, Name string
	Created, Last      time.Time
}
type pageData struct {
	DeviceCount, SubscriptionCount, Pending              int
	Delivered, Failed, Requests, Denied, Accepted, Dedup uint64
	Devices                                              []publicDevice
	Subs                                                 []publicSub
	ShowDevices                                          bool
	CSRF                                                 string
}

func (a *admin) snapshot(s session) pageData {
	a.g.s.mu.Lock()
	defer a.g.s.mu.Unlock()
	st := a.g.s.data
	p := pageData{DeviceCount: len(st.Devices), SubscriptionCount: len(st.Subscriptions), Pending: len(st.Jobs), Delivered: st.Delivered, Failed: st.Failed, Requests: a.g.requests.Load(), Denied: a.g.denied.Load(), Accepted: a.g.accepted.Load(), Dedup: a.g.dedup.Load(), ShowDevices: a.g.cfg.showDevices, CSRF: s.csrf}
	for _, sub := range st.Subscriptions {
		if len(p.Subs) >= 1000 {
			break
		}
		p.Subs = append(p.Subs, publicSub{sub.ID, sub.DeviceID, sub.Name, sub.CreatedAt, sub.LastEventAt})
	}
	if p.ShowDevices {
		for _, d := range st.Devices {
			if len(p.Devices) >= 1000 {
				break
			}
			p.Devices = append(p.Devices, publicDevice{d.ID, d.Platform, d.CreatedAt})
		}
	}
	return p
}
func (a *admin) page(w http.ResponseWriter, r *http.Request) {
	if a.oauth == nil {
		http.Error(w, "Management disabled: configure OIDC.", 503)
		return
	}
	sess, ok := a.authenticate(r)
	if !ok {
		http.Redirect(w, r, "/oidc/login", http.StatusSeeOther)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_ = dashboard.ExecuteTemplate(w, "dashboard.html", a.snapshot(sess))
}
func (a *admin) post(w http.ResponseWriter, r *http.Request) bool {
	sess, ok := a.authenticate(r)
	if !ok {
		http.Error(w, "Access denied.", 403)
		return false
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	if r.ParseForm() != nil || !equal(sess.csrf, r.PostForm.Get("csrf")) {
		http.Error(w, "Invalid request.", 403)
		return false
	}
	return true
}
func (a *admin) logout(w http.ResponseWriter, r *http.Request) {
	if !a.post(w, r) {
		return
	}
	a.mu.Lock()
	delete(a.sessions, cookie(r, "__Host-gateway-session"))
	a.mu.Unlock()
	secureCookie(w, "__Host-gateway-session", "", -1)
	w.WriteHeader(200)
	_, _ = w.Write([]byte("Signed out."))
}
func (a *admin) revokeSub(w http.ResponseWriter, r *http.Request) {
	if !a.post(w, r) {
		return
	}
	id := r.PostForm.Get("id")
	if a.g.s.change(func(s *state) error { revokeSubscription(s, id); return nil }) != nil {
		http.Error(w, "Unavailable.", 503)
		return
	}
	http.Redirect(w, r, "/admin", 303)
}
func (a *admin) revokeDevice(w http.ResponseWriter, r *http.Request) {
	if !a.post(w, r) {
		return
	}
	if !a.g.cfg.showDevices {
		http.Error(w, "Device inventory disabled.", 403)
		return
	}
	id := r.PostForm.Get("id")
	if a.g.s.change(func(s *state) error { revokeDevice(s, id); return nil }) != nil {
		http.Error(w, "Unavailable.", 503)
		return
	}
	http.Redirect(w, r, "/admin", 303)
}
func (a *admin) metrics(w http.ResponseWriter, r *http.Request) {
	s, ok := a.authenticate(r)
	if !ok {
		http.Error(w, "Access denied.", 403)
		return
	}
	p := a.snapshot(s)
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	fmt.Fprintf(w, "# TYPE dploygo_devices gauge\ndploygo_devices %d\n# TYPE dploygo_subscriptions gauge\ndploygo_subscriptions %d\n# TYPE dploygo_queue_depth gauge\ndploygo_queue_depth %d\n# TYPE dploygo_delivered_total counter\ndploygo_delivered_total %d\n# TYPE dploygo_failed_total counter\ndploygo_failed_total %d\n# TYPE dploygo_requests_total counter\ndploygo_requests_total %d\n# TYPE dploygo_denied_total counter\ndploygo_denied_total %d\n# TYPE dploygo_accepted_total counter\ndploygo_accepted_total %d\n# TYPE dploygo_deduplicated_total counter\ndploygo_deduplicated_total %d\n", p.DeviceCount, p.SubscriptionCount, p.Pending, p.Delivered, p.Failed, p.Requests, p.Denied, p.Accepted, p.Dedup)
}
