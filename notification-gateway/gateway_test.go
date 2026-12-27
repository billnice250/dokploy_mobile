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
	for _, secret := range []string{target, management, delivery, "secret-test-log", "private.example"} {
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
	if f.count != 1 || f.target != target || f.n.Title != "Deployment failed" || f.n.SubscriptionID != s || strings.Contains(f.n.Body, "secret") {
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
