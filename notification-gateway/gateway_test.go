package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeSender struct {
	target string
	n      notification
	count  int
	err    error
}

func (f *fakeSender) send(_ context.Context, t string, n notification) error {
	f.target = t
	f.n = n
	f.count++
	return f.err
}
func fixture(t *testing.T) (*gateway, *fakeSender, http.Handler) {
	t.Helper()
	s, e := openStore(filepath.Join(t.TempDir(), "state.json"), bytes.Repeat([]byte{7}, 32))
	if e != nil {
		t.Fatal(e)
	}
	f := &fakeSender{}
	g := newGateway(config{base: defaultBase, maxDevices: 100}, s, f)
	return g, f, secureHeaders(g.routes())
}
func request(t *testing.T, h http.Handler, method, path, token, body string, want int) map[string]string {
	t.Helper()
	r := httptest.NewRequest(method, "https://attacker.example"+path, strings.NewReader(body))
	if body != "" {
		r.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != want {
		t.Fatalf("%s %s got %d want %d: %s", method, path, w.Code, want, w.Body.String())
	}
	out := map[string]string{}
	if w.Body.Len() > 0 {
		_ = json.Unmarshal(w.Body.Bytes(), &out)
	}
	return out
}

const target = "fake-token-only-used-in-local-test-1234"

func registerFixture(t *testing.T, h http.Handler) (string, string, string, string) {
	d := request(t, h, "POST", "/v1/devices/register", "", `{"pushToken":"`+target+`","platform":"ios"}`, 201)
	if d["deviceId"] == "" || d["managementToken"] == "" {
		t.Fatal("missing registration")
	}
	sub := request(t, h, "POST", "/v1/devices/"+d["deviceId"]+"/subscriptions", d["managementToken"], `{"name":"test"}`, 201)
	if sub["subscriptionId"] == "" || sub["deliveryToken"] == "" || sub["deliveryToken"] == d["managementToken"] || !strings.HasPrefix(sub["pushUrl"], defaultBase+"/v1/push/") || !strings.HasPrefix(sub["webhookUrl"], defaultBase+"/v1/hooks/dokploy/") {
		t.Fatal("invalid subscription")
	}
	return d["deviceId"], d["managementToken"], sub["subscriptionId"], sub["deliveryToken"]
}
func TestGatewayLifecycle(t *testing.T) {
	g, f, h := fixture(t)
	d, management, s, delivery := registerFixture(t, h)
	path := "/v1/devices/" + d + "/subscriptions/" + s
	request(t, h, "POST", "/v1/devices/register", "", `{"pushToken":"`+target+`","platform":"ios"}`, 409)
	request(t, h, "GET", path, delivery, "", 404)
	request(t, h, "GET", path, management, "", 200)
	event := `{"title":"Build failed","type":"build","status":"error","timestamp":"2026-01-01T00:00:00Z","message":"secret-test-log","applicationName":"private","buildLink":"https://private.example"}`
	request(t, h, "POST", "/v1/hooks/dokploy/"+s, management, event, 404)
	request(t, h, "POST", "/v1/hooks/dokploy/"+s, delivery, event, 202)
	request(t, h, "POST", "/v1/hooks/dokploy/"+s, delivery, event, 202)
	if len(g.s.data.Jobs) != 1 {
		t.Fatal("duplicate job")
	}
	b, _ := os.ReadFile(g.s.file)
	for _, secret := range []string{target, management, delivery, "secret-test-log", "private.example", "private · Deployment failed"} {
		if bytes.Contains(b, []byte(secret)) {
			t.Fatal("secret leaked to durable state")
		}
	}
	// Verify durable reload and wrong-key rejection.
	if _, e := openStore(g.s.file, bytes.Repeat([]byte{8}, 32)); e == nil {
		t.Fatal("wrong key accepted")
	}
	reload, e := openStore(g.s.file, bytes.Repeat([]byte{7}, 32))
	if e != nil {
		t.Fatal(e)
	}
	g.s = reload
	g.deliverOne(context.Background())
	if f.count != 1 || f.target != target || f.n.Title != "private · Deployment failed" || f.n.SubscriptionID != s || strings.Contains(f.n.Body, "secret") {
		t.Fatalf("bad normalized delivery: %+v", f.n)
	}
	if len(g.s.data.Jobs) != 0 || g.s.data.Delivered != 1 {
		t.Fatal("job not delivered")
	}
	request(t, h, "PATCH", "/v1/devices/"+d, management, `{"pushToken":"updated-token-123456789012345"}`, 204)
	request(t, h, "POST", path+"/test", management, "", 202)
	g.deliverOne(context.Background())
	if f.target != "updated-token-123456789012345" || f.n.Type != "test" {
		t.Fatal("refresh/test delivery failed")
	}
	request(t, h, "DELETE", path, management, "", 204)
	request(t, h, "POST", "/v1/push/"+s, delivery, `{"title":"x","body":"y"}`, 404)
	request(t, h, "DELETE", "/v1/devices/"+d, management, "", 204)
	request(t, h, "PATCH", "/v1/devices/"+d, management, `{"pushToken":"updated-token-123456789012345"}`, 404)
}
func TestGatewayRetryAndLimits(t *testing.T) {
	g, f, h := fixture(t)
	d, m, s, v := registerFixture(t, h)
	request(t, h, "POST", "/v1/push/"+s, v, `{"title":"hello","body":"world","eventId":"1"}`, 202)
	f.err = errPermanent
	g.deliverOne(context.Background())
	if len(g.s.data.Jobs) != 0 || g.s.data.Failed != 1 {
		t.Fatal("permanent failure not counted")
	}
	request(t, h, "POST", "/v1/push/"+s, v, `{"title":"hello","body":"world","eventId":"2"}`, 202)
	f.err = errNotFound
	g.deliverOne(context.Background())
	for _, j := range g.s.data.Jobs {
		if j.Attempts != 1 || !j.Due.After(time.Now()) {
			t.Fatal("retry not scheduled")
		}
	}
	request(t, h, "DELETE", "/v1/devices/"+d, m, "", 204)
	if len(g.s.data.Jobs) != 0 {
		t.Fatal("revocation left queued job")
	}
	for i := 0; i < 30; i++ {
		if i == 29 {
			request(t, h, "POST", "/v1/devices/register", "", `{}`, 429)
		} else {
			request(t, h, "POST", "/v1/devices/register", "", `{}`, 400)
		}
	}
}
func TestEnrollmentAndDashboardPrivacy(t *testing.T) {
	g, _, h := fixture(t)
	g.cfg.enrollment = "long-random-enrollment-token-for-test"
	request(t, h, "POST", "/v1/devices/register", "", `{"pushToken":"`+target+`","platform":"ios"}`, 401)
	g.cfg.enrollment = ""
	d, _, s, _ := registerFixture(t, h)
	a := &admin{g: g, sessions: map[string]session{}, states: map[string]oidcState{}}
	mux := g.routes()
	a.routes(mux)
	request(t, mux, "GET", "/admin", "", "", 503)
	request(t, mux, "GET", "/metrics", "", "", 403)
	request(t, mux, "POST", "/admin/revoke-subscription", "", "", 403)
	data := a.snapshot(session{})
	var html bytes.Buffer
	if e := dashboard.ExecuteTemplate(&html, "dashboard.html", data); e != nil {
		t.Fatal(e)
	}
	if strings.Contains(html.String(), d) || !strings.Contains(html.String(), s) {
		t.Fatal("hidden device ID leaked or subscription missing")
	}
	g.cfg.showDevices = true
	html.Reset()
	if e := dashboard.ExecuteTemplate(&html, "dashboard.html", a.snapshot(session{})); e != nil {
		t.Fatal(e)
	}
	if !strings.Contains(html.String(), d) {
		t.Fatal("enabled device list missing")
	}
}

func TestOIDCFailClosedAndCSRF(t *testing.T) {
	g, _, h := fixture(t)
	_, _, sub, _ := registerFixture(t, h)
	t.Setenv("OIDC_ISSUER", "http://insecure.example")
	t.Setenv("OIDC_CLIENT_ID", "fixture")
	t.Setenv("OIDC_CLIENT_SECRET", "fixture")
	t.Setenv("OIDC_ADMIN_EMAILS", "admin@example.org")
	if _, e := newAdmin(context.Background(), defaultBase, g); e == nil {
		t.Fatal("insecure OIDC accepted")
	}
	t.Setenv("OIDC_ISSUER", "")
	t.Setenv("OIDC_CLIENT_ID", "")
	t.Setenv("OIDC_CLIENT_SECRET", "")
	t.Setenv("OIDC_ADMIN_EMAILS", "")
	a, e := newAdmin(context.Background(), defaultBase, g)
	if e != nil {
		t.Fatal(e)
	}
	mux := g.routes()
	a.routes(mux)
	a.sessions["test"] = session{csrf: "csrf-value", expires: time.Now().Add(time.Hour)}
	// Management must not allow cross-site writes with only an authenticated session.
	for _, check := range []struct {
		body   string
		status int
	}{{"id=" + sub, 403}, {"id=" + sub + "&csrf=wrong", 403}, {"id=" + sub + "&csrf=csrf-value", 303}} {
		r := httptest.NewRequest("POST", defaultBase+"/admin/revoke-subscription", strings.NewReader(check.body))
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.AddCookie(&http.Cookie{Name: "__Host-gateway-session", Value: "test"})
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		if w.Code != check.status {
			t.Fatalf("expected %d, got %d", check.status, w.Code)
		}
	}
	if len(g.s.data.Subscriptions) != 0 {
		t.Fatal("admin revocation failed")
	}
}

func TestCriticalPolicyAndDelivery(t *testing.T) {
	g, f, h := fixture(t)
	d, m, s, v := registerFixture(t, h)
	path := "/v1/devices/" + d + "/subscriptions/" + s
	policy := func(method, token, body string, want int) []string {
		t.Helper()
		r := httptest.NewRequest(method, "https://attacker.example"+path, strings.NewReader(body))
		if body != "" {
			r.Header.Set("Content-Type", "application/json")
		}
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("status %d want %d: %s", w.Code, want, w.Body.String())
		}
		if want != 200 {
			return nil
		}
		var data struct {
			CriticalEvents []string `json:"criticalEvents"`
		}
		if err := json.Unmarshal(w.Body.Bytes(), &data); err != nil || data.CriticalEvents == nil {
			t.Fatalf("expected valid criticalEvents array: %s", w.Body.String())
		}
		return data.CriticalEvents
	}
	emit := func(endpoint, event string, want bool) {
		t.Helper()
		request(t, h, "POST", endpoint+s, v, event, 202)
		g.deliverOne(context.Background())
		if f.n.Critical != want {
			t.Fatalf("critical = %v want %v for %s", f.n.Critical, want, event)
		}
	}
	hook, push := "/v1/hooks/dokploy/", "/v1/push/"
	if len(policy("GET", m, "", 200)) != 0 {
		t.Fatal("default must be opt-in")
	}
	emit(hook, `{"title":"Build failed","type":"build","status":"error"}`, false)
	// Authorization is scoped to the management token, not the webhook bearer.
	policy("PATCH", v, `{"criticalEvents":["deployment_failure"]}`, 404)
	policy("PATCH", m, `{"criticalEvents":["unsupported"]}`, 400)
	policy("PATCH", m, `{"criticalEvents":["deployment_failure","deployment_failure"]}`, 400)
	policy("PATCH", m, `{}`, 400)
	policy("PATCH", m, `{"criticalEvents":null}`, 400)
	all := `{"criticalEvents":["deployment_failure","database_backup_failure","volume_backup_failure","dokploy_backup_failure","server_cpu_threshold","server_memory_threshold"]}`
	if len(policy("PATCH", m, all, 200)) != 6 {
		t.Fatal("policy not updated")
	}
	emit(hook, `{"title":"Build failed","type":"build","status":"error"}`, true)
	emit(hook, `{"title":"Database Backup Failed","type":"error","status":"error","databaseType":"postgres","databaseName":"example","errorMessage":"log"}`, true)
	emit(hook, `{"title":"Volume Backup Failed","type":"error","status":"error","volumeName":"example","serviceType":"application"}`, true)
	emit(hook, `{"title":"Dokploy backup failed","type":"dokploy-backup","status":"error"}`, true)
	emit(hook, `{"title":"Server CPU Alert","type":"CPU","status":"alert","alertType":"server-threshold","currentValue":99}`, true)
	emit(hook, `{"title":"Server Memory Alert","type":"Memory","status":"alert","alertType":"server-threshold"}`, true)
	emit(hook, `{"title":"Database Backup Successful","type":"success","status":"success","databaseType":"postgres","databaseName":"example","critical":true}`, false)
	emit(hook, `{"title":"Server CPU Alert","type":"CPU","status":"alert"}`, false)
	emit(hook, `{"title":"Database Backup Failed","type":"error","status":"error"}`, false)
	emit(hook, `{"title":"Database Backup Failed","type":"error","status":"error","databaseType":"postgres","databaseName":"example","volumeName":"example","serviceType":"application"}`, false)
	emit(hook, `{"title":"Build Error critical","type":"build","status":"success","critical":true,"priority":"HIGH"}`, false)
	emit(push, `{"title":"Critical","body":"Please check","type":"other","status":"error","critical":true,"criticalEvent":"deployment_failure"}`, false)
	emit(push, `{"title":"Critical","body":"Please check","type":"build","status":"error","alertType":"unrecognized"}`, false)
	emit(push, `{"title":"Backup failed","body":"Please check","type":"database-backup","status":"error","critical":false}`, true)
	emit(push, `{"title":"CPU threshold","body":"Please check","type":"CPU","status":"alert","alertType":"server-threshold"}`, true)
	// Revoking urgency downgrades an already queued critical event.
	request(t, h, "POST", hook+s, v, `{"title":"Build failed","type":"build","status":"error"}`, 202)
	policy("PATCH", m, `{"criticalEvents":[]}`, 200)
	g.deliverOne(context.Background())
	if f.n.Critical {
		t.Fatal("queued event escaped revoked policy")
	}
	reload, e := openStore(g.s.file, bytes.Repeat([]byte{7}, 32))
	if e != nil {
		t.Fatal(e)
	}
	g.s = reload
	if len(policy("GET", m, "", 200)) != 0 {
		t.Fatal("policy did not persist")
	}
	// Enqueue ordinary then opt in, never retroactively escalate pending events.
	request(t, h, "POST", hook+s, v, `{"title":"Build failed","type":"build","status":"error"}`, 202)
	policy("PATCH", m, all, 200)
	g.deliverOne(context.Background())
	if f.n.Critical {
		t.Fatal("ordinary queued event was escalated")
	}
	emit(hook, `{"title":"Build failed","type":"build","status":"error"}`, true)  // tenth urgency in this window
	emit(hook, `{"title":"Build failed","type":"build","status":"error"}`, false) // capped but still delivered
}
func TestCreateCriticalPolicy(t *testing.T) {
	_, _, h := fixture(t)
	d := request(t, h, "POST", "/v1/devices/register", "", `{"pushToken":"`+target+`","platform":"ios"}`, 201)
	url := "/v1/devices/" + d["deviceId"] + "/subscriptions"
	request(t, h, "POST", url, d["managementToken"], `{"name":"invalid","criticalEvents":["unsupported"]}`, 400)
	sub := request(t, h, "POST", url, d["managementToken"], `{"name":"configured","criticalEvents":["deployment_failure"]}`, 201)
	r := httptest.NewRequest("GET", "https://example.test"+url+"/"+sub["subscriptionId"], nil)
	r.Header.Set("Authorization", "Bearer "+d["managementToken"])
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"criticalEvents":["deployment_failure"]`) {
		t.Fatal(w.Body.String())
	}
}
func TestFCMCriticalPayload(t *testing.T) {
	ordinary, _ := json.Marshal(fcmMessage(target, notification{Title: "Test", Body: "Ordinary"}))
	text := string(ordinary)
	if !strings.Contains(text, `"critical":"false"`) || strings.Contains(text, "time-sensitive") || strings.Contains(text, "dploygo_critical") {
		t.Fatal(text)
	}
	urgent, _ := json.Marshal(fcmMessage(target, notification{Title: "Failure", Body: "Urgent", Critical: true}))
	text = string(urgent)
	for _, expected := range []string{`"critical":"true"`, `"priority":"HIGH"`, `"channel_id":"dploygo_critical"`, `"interruption-level":"time-sensitive"`, `"sound":"default"`} {
		if !strings.Contains(text, expected) {
			t.Fatalf("missing %s: %s", expected, text)
		}
	}
	if strings.Contains(text, `"interruption-level":"critical"`) || strings.Contains(text, `"critical":1`) {
		t.Fatal("missing device opt-in must retain Time Sensitive delivery")
	}
}

func TestCriticalSchedulingRespectsDueTimeAndPolicy(t *testing.T) {
	g, f, h := fixture(t)
	d, m, s, v := registerFixture(t, h)
	path := "/v1/devices/" + d + "/subscriptions/" + s
	request(t, h, "PATCH", path, m, `{"criticalEvents":["deployment_failure"]}`, 200)
	push := "/v1/push/" + s
	request(t, h, "POST", push, v, `{"title":"Normal","body":"Normal","type":"build","status":"success"}`, 202)
	request(t, h, "POST", push, v, `{"title":"Urgent","body":"Urgent","type":"build","status":"error"}`, 202)
	g.deliverOne(context.Background())
	if !f.n.Critical || f.n.Title != "Urgent" {
		t.Fatal("urgent should precede older ordinary due job")
	}
	request(t, h, "POST", push, v, `{"title":"Future","body":"Future","type":"build","status":"error"}`, 202)
	if err := g.s.change(func(s *state) error {
		for id, j := range s.Jobs {
			if j.Critical {
				j.Due = time.Now().Add(time.Hour)
				s.Jobs[id] = j
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	g.deliverOne(context.Background())
	if f.n.Critical || f.n.Title != "Normal" {
		t.Fatal("future urgent retry must not block due normal job")
	}
}

func TestExpiredCriticalWorkIsNotDelivered(t *testing.T) {
	g, f, h := fixture(t)
	d, m, s, v := registerFixture(t, h)
	request(t, h, "PATCH", "/v1/devices/"+d+"/subscriptions/"+s, m, `{"criticalEvents":["deployment_failure"]}`, 200)
	request(t, h, "POST", "/v1/push/"+s, v, `{"title":"Expired critical","body":"Old","type":"build","status":"error"}`, 202)
	if err := g.s.change(func(s *state) error {
		for id, j := range s.Jobs {
			j.CreatedAt = time.Now().Add(-2 * time.Hour)
			s.Jobs[id] = j
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	g.deliverOne(context.Background())
	if f.count != 0 || len(g.s.data.Jobs) != 0 || g.s.data.Failed != 1 {
		t.Fatal("expired work should be discarded and counted")
	}
}

func TestAppleCriticalAuthorization(t *testing.T) {
	g, f, h := fixture(t)
	d, m, s, v := registerFixture(t, h)
	path := "/v1/devices/" + d
	optIn := `{"pushToken":"` + target + `","appleCritical":true}`
	request(t, h, "PATCH", path, v, optIn, 404)
	request(t, h, "PATCH", path, m, optIn, 200)
	send := func(title string, want bool) {
		request(t, h, "POST", "/v1/push/"+s, v, `{"title":"`+title+`","type":"build","status":"error","body":"failed","appleCritical":true}`, 202)
		g.deliverOne(context.Background())
		b, _ := json.Marshal(fcmMessage(target, f.n))
		if strings.Contains(string(b), `"interruption-level":"critical"`) != want || strings.Contains(string(b), `"critical":1`) != want {
			t.Fatal(string(b))
		}
	}
	send("No category", false)
	request(t, h, "PATCH", path+"/subscriptions/"+s, m, `{"criticalEvents":["deployment_failure"]}`, 200)
	send("Allowed", true)
	request(t, h, "PATCH", path, m, `{"pushToken":"`+target+`"}`, 204)
	send("Revoked", false)
}

func TestTokenRecovery(t *testing.T) {
	g, f, h := fixture(t)
	d, m, s, _ := registerFixture(t, h)
	path := "/v1/devices/" + d + "/subscriptions/" + s + "/test"
	request(t, h, "POST", path, m, "", 202)
	f.err = errUnregistered
	g.deliverOne(context.Background())
	request(t, h, "POST", path, m, "", 503)
	request(t, h, "PATCH", "/v1/devices/"+d, m, `{"pushToken":"`+target+`"}`, 422)
	request(t, h, "PATCH", "/v1/devices/"+d, m, `{"pushToken":"replacement-token-123456789012345"}`, 204)
	request(t, h, "POST", path, m, "", 202)
	f.err = nil
	g.deliverOne(context.Background())
	if f.count != 2 || f.target != "replacement-token-123456789012345" || f.n.SubscriptionID != s {
		t.Fatal("pairing lost")
	}
}
