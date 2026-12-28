package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
)

var errNotFound = errors.New("not found")
var errStaleToken = errors.New("stale token")
var errAwaitingToken = errors.New("awaiting token")
var errLimit = errors.New("capacity reached")
var errDuplicate = errors.New("duplicate")
var errDeviceExists = errors.New("device already registered")

type counter struct {
	count   int
	expires time.Time
}
type limiter struct {
	mu    sync.Mutex
	items map[string]counter
}

func (l *limiter) allow(key string, limit int, window time.Duration) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	c, ok := l.items[key]
	if !ok || now.After(c.expires) {
		if len(l.items) > 20000 {
			for k, v := range l.items {
				if now.After(v.expires) {
					delete(l.items, k)
				}
			}
		}
		if len(l.items) > 25000 {
			return false
		}
		c = counter{expires: now.Add(window)}
	}
	if c.count >= limit {
		return false
	}
	c.count++
	l.items[key] = c
	return true
}

type gateway struct {
	cfg                               config
	s                                 *store
	fcm                               sender
	limit                             limiter
	requests, denied, accepted, dedup atomic.Uint64
	storageFailed                     atomic.Bool
}

func newGateway(c config, s *store, f sender) *gateway {
	return &gateway{cfg: c, s: s, fcm: f, limit: limiter{items: map[string]counter{}}}
}
func (g *gateway) routes() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { jsonOut(w, 200, map[string]string{"status": "ok"}) })
	m.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		if g.storageFailed.Load() {
			problem(w, 503, "storage_unavailable")
			return
		}
		jsonOut(w, 200, map[string]string{"status": "ready"})
	})
	m.HandleFunc("POST /v1/devices/register", g.api(g.register))
	m.HandleFunc("PATCH /v1/devices/{deviceId}", g.api(g.refresh))
	m.HandleFunc("DELETE /v1/devices/{deviceId}", g.api(g.deleteDevice))
	m.HandleFunc("POST /v1/devices/{deviceId}/subscriptions", g.api(g.subscribe))
	m.HandleFunc("GET /v1/devices/{deviceId}/subscriptions/{subscriptionId}", g.api(g.status))
	m.HandleFunc("PATCH /v1/devices/{deviceId}/subscriptions/{subscriptionId}", g.api(g.updateSubscription))
	m.HandleFunc("DELETE /v1/devices/{deviceId}/subscriptions/{subscriptionId}", g.api(g.deleteSub))
	m.HandleFunc("POST /v1/devices/{deviceId}/subscriptions/{subscriptionId}/test", g.api(g.test))
	m.HandleFunc("POST /v1/hooks/dokploy/{subscriptionId}", g.api(g.hook))
	m.HandleFunc("POST /v1/push/{subscriptionId}", g.api(g.push))
	return m
}
func jsonOut(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
func problem(w http.ResponseWriter, status int, message string) {
	if result, ok := w.(*apiResponse); ok {
		result.reason = message
	}
	jsonOut(w, status, map[string]string{"error": message})
}

// Only log the mux's route template, never URL paths, headers, IPs or bodies.
type apiResponse struct {
	http.ResponseWriter
	status int
	reason string
}

func (w *apiResponse) WriteHeader(status int) {
	w.status = status
	w.ResponseWriter.WriteHeader(status)
}

func (g *gateway) api(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		g.requests.Add(1)
		start := time.Now()
		requestID, _ := randomToken(12)
		w.Header().Set("X-Request-ID", requestID)
		result := &apiResponse{ResponseWriter: w, status: 200}
		w = result
		defer func() {
			level := slog.LevelInfo
			if result.status >= 400 {
				level = slog.LevelWarn
			} else if r.Method == http.MethodGet {
				level = slog.LevelDebug
			}
			slog.Log(r.Context(), level, "gateway request",
				"request_id", requestID, "route", r.Pattern,
				"status", result.status, "reason", result.reason,
				"duration_ms", time.Since(start).Milliseconds())
		}()
		if g.storageFailed.Load() {
			problem(w, 503, "unavailable")
			return
		}
		// RemoteAddr deliberately ignores spoofable Forwarded headers. Behind a reverse proxy
		// implement an independent trusted ingress rate limit as documented.
		ip, _, _ := net.SplitHostPort(r.RemoteAddr)
		if ip == "" {
			ip = r.RemoteAddr
		}
		if !g.limit.allow("global", 1200, time.Minute) || !g.limit.allow("ip:"+ip, 600, time.Minute) {
			g.denied.Add(1)
			problem(w, 429, "rate_limited")
			return
		}

		deviceID, subID := r.PathValue("deviceId"), r.PathValue("subscriptionId")
		if deviceID != "" || subID != "" {
			g.s.mu.Lock()
			allowed := false
			if deviceID != "" && subID != "" {
				allowed = managedSub(&g.s.data, deviceID, subID, bearer(r))
			} else if deviceID != "" {
				allowed = management(&g.s.data, deviceID, bearer(r))
			} else {
				allowed = delivery(&g.s.data, subID, bearer(r))
			}
			g.s.mu.Unlock()
			if !allowed {
				g.storeError(w, errNotFound)
				return
			}
			if deviceID != "" && !g.limit.allow("device:"+deviceID, 120, time.Minute) {
				problem(w, 429, "rate_limited")
				return
			}
		}
		h(w, r)
	}
}
func bearer(r *http.Request) string {
	a := r.Header.Get("Authorization")
	if !strings.HasPrefix(a, "Bearer ") || len(a) > 256 {
		return ""
	}
	return strings.TrimPrefix(a, "Bearer ")
}
func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	if !strings.HasPrefix(strings.ToLower(r.Header.Get("Content-Type")), "application/json") {
		problem(w, 415, "json_required")
		return false
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32<<10))
	if dec.Decode(v) != nil {
		problem(w, 400, "invalid_json")
		return false
	}
	var extra any
	if dec.Decode(&extra) != io.EOF {
		problem(w, 400, "invalid_json")
		return false
	}
	return true
}
func validTarget(t string) bool {
	return len(t) >= 20 && len(t) <= 4096 && !strings.ContainsFunc(t, unicode.IsSpace)
}
func (g *gateway) register(w http.ResponseWriter, r *http.Request) {
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	if !g.limit.allow("register-global", 100, time.Hour) || !g.limit.allow("register-ip:"+ip, 30, time.Hour) {
		problem(w, 429, "registration_limited")
		return
	}
	if g.cfg.enrollment != "" && !matches(tokenHash(g.cfg.enrollment), r.Header.Get("X-Enrollment-Token")) {
		problem(w, 401, "unauthorized")
		return
	}
	var p struct {
		PushToken string `json:"pushToken"`
		Platform  string `json:"platform"`
	}
	if !decode(w, r, &p) {
		return
	}
	if !validTarget(p.PushToken) || (p.Platform != "android" && p.Platform != "ios") {
		problem(w, 400, "invalid_device")
		return
	}
	id, e := randomToken(18)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	tok, e := randomToken(32)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	target, e := g.s.encrypt(p.PushToken, id)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	e = g.s.change(func(s *state) error {
		if len(s.Devices) >= g.cfg.maxDevices {
			return errLimit
		}
		hash := g.s.targetHash(p.PushToken)
		for _, d := range s.Devices {
			if d.TargetHash == hash {
				return errDeviceExists
			}
		}
		s.Devices[id] = device{ID: id, Platform: p.Platform, ManagementHash: tokenHash(tok), Target: target, TargetHash: hash, CreatedAt: time.Now().UTC()}
		return nil
	})
	if e != nil {
		g.storeError(w, e)
		return
	}
	jsonOut(w, 201, map[string]string{"deviceId": id, "managementToken": tok})
}
func management(s *state, id, token string) bool {
	d, ok := s.Devices[id]
	return ok && matches(d.ManagementHash, token)
}
func delivery(s *state, id, token string) bool {
	sub, ok := s.Subscriptions[id]
	return ok && matches(sub.DeliveryHash, token)
}
func (g *gateway) storeError(w http.ResponseWriter, e error) {
	switch {
	case errors.Is(e, errNotFound):
		g.denied.Add(1)
		problem(w, 404, "not_found")
	case errors.Is(e, errDeviceExists):
		problem(w, 409, "device_already_registered")
	case errors.Is(e, errStaleToken):
		problem(w, 422, "stale_push_token")
	case errors.Is(e, errAwaitingToken):
		problem(w, 503, "awaiting_token")
	case errors.Is(e, errLimit):
		problem(w, 429, "capacity_limited")
	default:
		g.storageFailed.Store(true)
		slog.Error("gateway storage write failed")
		problem(w, 503, "unavailable")
	}
}
func (g *gateway) refresh(w http.ResponseWriter, r *http.Request) {
	var p struct {
		AppleCritical bool   `json:"appleCritical"`
		PushToken     string `json:"pushToken"`
	}
	if !decode(w, r, &p) {
		return
	}
	if !validTarget(p.PushToken) {
		problem(w, 400, "invalid_device")
		return
	}
	id := r.PathValue("deviceId")
	target, e := g.s.encrypt(p.PushToken, id)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	e = g.s.change(func(s *state) error {
		if !management(s, id, bearer(r)) {
			return errNotFound
		}
		d := s.Devices[id]
		hash := g.s.targetHash(p.PushToken)
		for k, other := range s.Devices {
			if k != id && other.TargetHash == hash {
				return errDeviceExists
			}
		}
		d.AppleCritical = d.Platform == "ios" && p.AppleCritical
		if d.AwaitingToken && d.TargetHash == hash {
			return errStaleToken
		}
		d.AwaitingToken = false
		d.Target = target
		d.TargetHash = hash
		s.Devices[id] = d
		return nil
	})
	if e != nil {
		g.storeError(w, e)
		return
	}
	if p.AppleCritical {
		jsonOut(w, 200, map[string]string{"status": "updated"})
		return
	}
	w.WriteHeader(204)
}
func (g *gateway) deleteDevice(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("deviceId")
	e := g.s.change(func(s *state) error {
		if !management(s, id, bearer(r)) {
			return errNotFound
		}
		revokeDevice(s, id)
		return nil
	})
	if e != nil {
		g.storeError(w, e)
		return
	}
	w.WriteHeader(204)
}
func (g *gateway) subscribe(w http.ResponseWriter, r *http.Request) {
	var p struct {
		Name           string   `json:"name"`
		CriticalEvents []string `json:"criticalEvents"`
	}
	if !decode(w, r, &p) {
		return
	}
	events, valid := normalizeCriticalEvents(p.CriticalEvents)
	if !valid {
		problem(w, 400, "invalid_critical_events")
		return
	}
	name := clean(p.Name, 80)
	if name == "" {
		problem(w, 400, "invalid_name")
		return
	}
	id, e := randomToken(18)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	token, e := randomToken(32)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	deviceID := r.PathValue("deviceId")
	e = g.s.change(func(s *state) error {
		if !management(s, deviceID, bearer(r)) {
			return errNotFound
		}
		count := 0
		for _, sub := range s.Subscriptions {
			if sub.DeviceID == deviceID {
				count++
			}
		}
		if count >= 20 || len(s.Subscriptions) >= g.cfg.maxDevices*10 {
			return errLimit
		}
		s.Subscriptions[id] = subscription{ID: id, DeviceID: deviceID, Name: name, DeliveryHash: tokenHash(token), CreatedAt: time.Now().UTC(), CriticalEvents: events}
		return nil
	})
	if e != nil {
		g.storeError(w, e)
		return
	}
	jsonOut(w, 201, map[string]string{"subscriptionId": id, "deliveryToken": token, "webhookUrl": g.cfg.base + "/v1/hooks/dokploy/" + id, "pushUrl": g.cfg.base + "/v1/push/" + id})
}
func managedSub(s *state, deviceID, id, token string) bool {
	sub, ok := s.Subscriptions[id]
	return ok && sub.DeviceID == deviceID && management(s, deviceID, token)
}
func (g *gateway) status(w http.ResponseWriter, r *http.Request) {
	g.s.mu.Lock()
	defer g.s.mu.Unlock()
	id := r.PathValue("subscriptionId")
	if !managedSub(&g.s.data, r.PathValue("deviceId"), id, bearer(r)) {
		g.storeError(w, errNotFound)
		return
	}
	sub := g.s.data.Subscriptions[id]
	jsonOut(w, 200, subscriptionStatus(sub))
}
func subscriptionStatus(sub subscription) map[string]any {
	events, _ := normalizeCriticalEvents(sub.CriticalEvents)
	if events == nil {
		events = []string{}
	}
	out := map[string]any{"status": "active", "criticalEvents": events}
	if !sub.LastEventAt.IsZero() {
		out["lastEventAt"] = sub.LastEventAt
	}
	return out
}
func (g *gateway) updateSubscription(w http.ResponseWriter, r *http.Request) {
	var p struct {
		CriticalEvents *[]string `json:"criticalEvents"`
	}
	if !decode(w, r, &p) {
		return
	}
	if p.CriticalEvents == nil {
		problem(w, 400, "invalid_critical_events")
		return
	}
	events, valid := normalizeCriticalEvents(*p.CriticalEvents)
	if !valid {
		problem(w, 400, "invalid_critical_events")
		return
	}
	id := r.PathValue("subscriptionId")
	var updated subscription
	e := g.s.change(func(s *state) error {
		if !managedSub(s, r.PathValue("deviceId"), id, bearer(r)) {
			return errNotFound
		}
		updated = s.Subscriptions[id]
		updated.CriticalEvents = events
		s.Subscriptions[id] = updated
		return nil
	})
	if e != nil {
		g.storeError(w, e)
		return
	}
	jsonOut(w, 200, subscriptionStatus(updated))
}
func (g *gateway) deleteSub(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("subscriptionId")
	e := g.s.change(func(s *state) error {
		if !managedSub(s, r.PathValue("deviceId"), id, bearer(r)) {
			return errNotFound
		}
		revokeSubscription(s, id)
		return nil
	})
	if e != nil {
		g.storeError(w, e)
		return
	}
	w.WriteHeader(204)
}
func clean(s string, n int) string {
	s = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.In(r, unicode.Cf) {
			return -1
		}
		return r
	}, s))
	rs := []rune(s)
	if len(rs) > n {
		s = string(rs[:n])
	}
	return s
}
func (g *gateway) push(w http.ResponseWriter, r *http.Request) {
	var n notification
	if !decode(w, r, &n) {
		return
	}
	g.queue(w, r, n, false)
}
func (g *gateway) hook(w http.ResponseWriter, r *http.Request) {
	// Parse only explicitly used fields. Never forward raw event, URLs, credentials or logs.
	var p struct {
		Title           string `json:"title"`
		Type            string `json:"type"`
		Status          string `json:"status"`
		AlertType       string `json:"alertType"`
		DatabaseType    string `json:"databaseType"`
		DatabaseName    string `json:"databaseName"`
		VolumeName      string `json:"volumeName"`
		ServiceType     string `json:"serviceType"`
		ServerName      string `json:"serverName"`
		Timestamp       string `json:"timestamp"`
		EventID         string `json:"eventId"`
		ApplicationName string `json:"applicationName"`
		ApplicationType string `json:"applicationType"`
		ProjectName     string `json:"projectName"`
	}
	if !decode(w, r, &p) {
		return
	}
	if p.Title == "" && p.Type == "" && p.Status == "" {
		problem(w, 400, "invalid_event")
		return
	}
	title := "Dokploy notification"
	body := "Open DployGo to view details."
	typ := strings.ToLower(strings.TrimSpace(p.Type))
	status := strings.ToLower(strings.TrimSpace(p.Status))
	alertType := strings.ToLower(strings.TrimSpace(p.AlertType))
	// Dokploy 0.32 uses type=error/success for both DB and volume backups;
	// identify by structural fields from the actual custom webhook adapters.
	// Reject ambiguous combinations as ordinary notifications.
	if (typ == "error" || typ == "success") && typ == status {
		db := p.DatabaseType != "" && p.DatabaseName != ""
		volume := p.VolumeName != "" && p.ServiceType != ""
		if db && !volume && p.VolumeName == "" && p.ServiceType == "" {
			typ = "database-backup"
		} else if volume && !db && p.DatabaseType == "" && p.DatabaseName == "" {
			typ = "volume-backup"
		}
	}
	event := notification{Type: typ, Status: status, AlertType: alertType}
	normalizeEvent(&event)
	typ, status, alertType = event.Type, event.Status, event.AlertType
	switch typ {
	case "build":
		if status == "error" || status == "failed" {
			title = "Deployment failed"
		} else if status == "success" {
			title = "Deployment completed"
		} else {
			title = "Deployment update"
		}
	case "database-backup", "dokploy-backup", "volume-backup", "backup":
		switch typ {
		case "database-backup":
			title = "Database backup"
		case "dokploy-backup":
			title = "Dokploy backup"
		case "volume-backup":
			title = "Volume backup"
		default:
			title = "Backup"
		}
		switch status {
		case "success":
			title += " completed"
		case "failed", "error":
			title += " failed"
		default:
			title += " update"
		}
	case "docker-cleanup":
		title = "Docker cleanup"
	case "server-threshold":
		title = "Server threshold"
	case "cpu", "memory":
		if alertType == "server-threshold" && status == "alert" {
			if typ == "cpu" {
				title = "Server CPU threshold reached"
			} else {
				title = "Server memory threshold reached"
			}
		}
	case "dokploy-restart":
		title = "Dokploy restart"
	default:
		typ = "other"
	}
	if p.Type == "" && p.Status == "" && strings.Contains(strings.ToLower(p.Title), "test") {
		title = "Dokploy test notification"
		typ = "test"
	}
	// The native Dokploy v0.32 webhook explicitly supplies these display
	// names. Keep them bounded and never include raw messages/errors/URLs.
	// Generic proxy senders remain responsible for their own redaction.
	var subject, detail string
	switch typ {
	case "build", "database-backup", "volume-backup":
		subject = clean(p.ApplicationName, 65)
		if typ == "database-backup" {
			if subject == "" {
				subject = clean(p.DatabaseName, 65)
			} else if p.DatabaseName != p.ApplicationName {
				detail = displayField("Database", p.DatabaseName)
			}
		} else if typ == "volume-backup" {
			if subject == "" {
				subject = clean(p.VolumeName, 65)
			} else if p.VolumeName != p.ApplicationName {
				detail = displayField("Volume", p.VolumeName)
			}
		}
		project := displayField("Project", p.ProjectName)
		if project != "" {
			if detail != "" {
				detail += " · "
			}
			detail += project
		}
	case "cpu", "memory", "server-threshold":
		subject = clean(p.ServerName, 65)
	}
	if subject != "" {
		title = subject + " · " + title
	}
	if detail != "" {
		body = detail + ". Open DployGo to view details."
	}

	eventID := p.EventID
	// Deduplicate retries without storing identity fields in the Seen index.
	if eventID == "" && p.Timestamp != "" {
		// Include project and application type: two apps can share a name
		// and finish at the same timestamp in separate projects.
		fields, _ := json.Marshal([]string{p.Timestamp, p.Type, p.Status,
			p.ProjectName, p.ApplicationName, p.ApplicationType, p.DatabaseType,
			p.DatabaseName, p.VolumeName, p.ServiceType, p.AlertType, p.ServerName})
		eventID = tokenHash(string(fields))
	}
	slog.Debug("Dokploy event classified", "request_id", w.Header().Get("X-Request-ID"),
		"event_type", typ, "event_status", status, "has_subject", subject != "",
		"has_project", clean(p.ProjectName, 65) != "")
	g.queue(w, r, notification{Title: title, Body: body, Type: typ, Status: status, AlertType: alertType, EventID: eventID}, false)
}
func displayField(label, value string) string {
	if name := clean(value, 65); name != "" {
		return label + ": " + name
	}
	return ""
}
func (g *gateway) test(w http.ResponseWriter, r *http.Request) {
	g.queue(w, r, notification{Title: "DployGo test notification", Body: "Your push notification gateway is working.", Type: "test"}, true)
}
func (g *gateway) queue(w http.ResponseWriter, r *http.Request, n notification, managed bool) {
	id := r.PathValue("subscriptionId")
	n.SubscriptionID = id
	n.Title = clean(n.Title, 100)
	n.Body = clean(n.Body, 240)
	normalizeEvent(&n)
	// Never accept sender-provided urgency, even in generic push payloads.
	n.Critical = false
	n.EventID = clean(n.EventID, 128)
	if n.Title == "" || n.Body == "" {
		problem(w, 400, "invalid_notification")
		return
	}
	// No untrusted identifiers are given the meaning of navigation routes.
	if n.EventID != "" {
		n.EventID = tokenHash(n.EventID)
	}
	jID, e := randomToken(18)
	if e != nil {
		problem(w, 503, "unavailable")
		return
	}
	e = g.s.change(func(s *state) error {
		if managed {
			if !managedSub(s, r.PathValue("deviceId"), id, bearer(r)) {
				return errNotFound
			}
		} else if !delivery(s, id, bearer(r)) {
			return errNotFound
		}
		sub := s.Subscriptions[id]
		if s.Devices[sub.DeviceID].AwaitingToken {
			return errAwaitingToken
		}
		now := time.Now().UTC()
		for k, t := range s.Seen {
			if now.Sub(t) > 24*time.Hour {
				delete(s.Seen, k)
			}
		}
		if n.EventID != "" {
			key := id + ":" + n.EventID
			if _, ok := s.Seen[key]; ok {
				return errDuplicate
			}
			if len(s.Seen) >= 100000 {
				return errLimit
			}
			s.Seen[key] = now
		}
		if len(s.Jobs) >= 10000 {
			return errLimit
		}
		// A duplicate retry does not consume quota for a distinct event.
		if !g.limit.allow("sub:"+id, 60, time.Hour) {
			return errLimit
		}
		event := criticalEvent(n.Type, n.Status, n.AlertType)
		if event != "" && slices.Contains(sub.CriticalEvents, event) && g.limit.allow("critical-device:"+sub.DeviceID, 10, time.Hour) {
			n.Critical = true
		}
		b, err := json.Marshal(n)
		if err != nil {
			return err
		}
		payload, err := g.s.encrypt(string(b), jID)
		if err != nil {
			return err
		}
		admittedEvent := ""
		if n.Critical {
			admittedEvent = event
		}
		s.Jobs[jID] = job{ID: jID, DeviceID: sub.DeviceID, SubscriptionID: id, Payload: payload, CreatedAt: now, Due: now, Critical: n.Critical, CriticalEvent: admittedEvent, AppleCritical: n.Critical && s.Devices[sub.DeviceID].AppleCritical}
		sub.LastEventAt = now
		s.Subscriptions[id] = sub
		return nil
	})
	if errors.Is(e, errDuplicate) {
		g.dedup.Add(1)
		slog.Info("notification duplicate", "request_id", w.Header().Get("X-Request-ID"), "event_type", n.Type, "event_status", n.Status)
		jsonOut(w, 202, map[string]string{"status": "duplicate"})
		return
	}
	if e != nil {
		g.storeError(w, e)
		return
	}
	g.accepted.Add(1)
	slog.Info("notification queued", "request_id", w.Header().Get("X-Request-ID"), "job_id", jID,
		"event_type", n.Type, "event_status", n.Status, "critical", n.Critical)
	jsonOut(w, 202, map[string]string{"status": "queued", "jobId": jID})
}
func (g *gateway) worker(ctx context.Context) {
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			g.deliverOne(ctx)
		}
	}
}
func (g *gateway) deliverOne(ctx context.Context) {
	if g.storageFailed.Load() {
		return
	}
	g.s.mu.Lock()
	var selected job
	var d device
	now := time.Now()
	selectedPriority := false
	for _, j := range g.s.data.Jobs {
		if now.Before(j.Due) {
			continue
		}
		sub := g.s.data.Subscriptions[j.SubscriptionID]
		priority := j.Critical && now.Sub(j.CreatedAt) < time.Hour && slices.Contains(sub.CriticalEvents, j.CriticalEvent)
		if selected.ID == "" || (priority && !selectedPriority) || (priority == selectedPriority && j.Due.Before(selected.Due)) {
			selected = j
			selectedPriority = priority
			d = g.s.data.Devices[j.DeviceID]
		}
	}
	g.s.mu.Unlock()
	if selected.ID == "" {
		return
	}
	// After a long outage, discard expired work instead of alerting users about stale incidents.
	if time.Since(selected.CreatedAt) >= time.Hour {
		if err := g.s.change(func(s *state) error {
			if _, ok := s.Jobs[selected.ID]; ok {
				delete(s.Jobs, selected.ID)
				s.Failed++
			}
			return nil
		}); err != nil {
			g.storageFailed.Store(true)
			slog.Error("notification expiry persistence failed", "job_id", selected.ID)
		} else {
			slog.Warn("notification expired", "job_id", selected.ID)
		}
		return
	}
	target, e := g.s.decrypt(d.Target, d.ID)
	if e != nil {
		e = errPermanent
	}
	var n notification
	if e == nil {
		p, x := g.s.decrypt(selected.Payload, selected.ID)
		if x != nil || json.Unmarshal([]byte(p), &n) != nil {
			e = errPermanent
		}
	}
	if e == nil {
		// A queued event cannot gain urgency after enqueue; revoking the policy
		// immediately downgrades pending or retrying events.
		g.s.mu.Lock()
		sub, subOK := g.s.data.Subscriptions[selected.SubscriptionID]
		_, jobOK := g.s.data.Jobs[selected.ID]
		n.Critical = n.Critical && subOK && time.Since(selected.CreatedAt) < time.Hour && slices.Contains(sub.CriticalEvents, criticalEvent(n.Type, n.Status, n.AlertType))
		current := g.s.data.Devices[selected.DeviceID]
		n.AppleCritical = selected.AppleCritical && n.Critical && current.Platform == "ios" && current.AppleCritical && current.TargetHash == d.TargetHash
		g.s.mu.Unlock()
		if !subOK || !jobOK {
			slog.Info("notification cancelled", "job_id", selected.ID)
			return
		}
		slog.Info("notification sending", "job_id", selected.ID, "platform", d.Platform,
			"event_type", n.Type, "event_status", n.Status, "attempt", selected.Attempts+1,
			"critical", n.Critical, "apple_critical", n.AppleCritical)
		call, cancel := context.WithTimeout(ctx, 15*time.Second)
		e = g.fcm.send(call, target, n)
		cancel()
	}
	action := "cancelled"
	var nextAttempt time.Time
	persistErr := g.s.change(func(s *state) error {
		j, ok := s.Jobs[selected.ID]
		if !ok {
			return nil
		}
		if e == nil {
			delete(s.Jobs, j.ID)
			s.Delivered++
			action = "accepted_by_fcm"
			return nil
		}
		j.Attempts++
		if errors.Is(e, errUnregistered) {
			// Token may have been refreshed while this job was in flight.
			if current := s.Devices[d.ID]; current.TargetHash == d.TargetHash {
				// FCM invalidated a transport token, not the user's pairing.
				action = "awaiting_token"
				current.AwaitingToken = true
				s.Devices[d.ID] = current
				for id, pending := range s.Jobs {
					if pending.DeviceID == d.ID {
						delete(s.Jobs, id)
						s.Failed++
					}
				}
				return nil
			}
		}
		if errors.Is(e, errPermanent) || j.Attempts >= 5 || time.Since(j.CreatedAt) > time.Hour {
			delete(s.Jobs, j.ID)
			s.Failed++
			action = "dropped"
			return nil
		}
		j.Due = time.Now().Add(time.Duration(1<<j.Attempts) * 15 * time.Second)
		s.Jobs[j.ID] = j
		action = "retry_scheduled"
		nextAttempt = j.Due
		return nil
	})
	if persistErr != nil {
		g.storageFailed.Store(true)
		slog.Error("delivery result persistence failed", "job_id", selected.ID)
		return
	}
	statusCode, code := deliveryDiagnostic(e)
	level := slog.LevelInfo
	if e != nil {
		level = slog.LevelWarn
	}
	slog.Log(ctx, level, "notification delivery result", "job_id", selected.ID,
		"result", action, "attempt", selected.Attempts+1, "fcm_http_status", statusCode,
		"fcm_code", code, "next_attempt", nextAttempt)
}
