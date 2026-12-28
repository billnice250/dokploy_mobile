package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"strings"
	"testing"
)

func TestDokployDisplayIdentityAndPrivacy(t *testing.T) {
	g, f, h := fixture(t)
	_, management, sub, delivery := registerFixture(t, h)
	var logs bytes.Buffer
	old := slog.Default()
	slog.SetDefault(slog.New(slog.NewJSONHandler(&logs, nil)))
	t.Cleanup(func() { slog.SetDefault(old) })
	path := "/v1/hooks/dokploy/" + sub
	cases := []struct{ payload, title, body string }{
		{`{"title":"Build Success","type":"build","status":"success","projectName":"NorthProject","applicationName":"api-service","applicationType":"application","timestamp":"2026-01-01T10:00:00Z","domains":"https://confidential.example","buildLink":"https://private.example","message":"secret-build-log"}`, "api-service · Deployment completed", "Project: NorthProject"},
		{`{"title":"Build Error","type":"build","status":"error","projectName":"SouthProject","applicationName":"api-service","applicationType":"compose","errorMessage":"secret-build-log","buildLink":"https://private.example","timestamp":"2026-01-01T10:00:00Z"}`, "api-service · Deployment failed", "Project: SouthProject"},
		{`{"title":"Database Backup Failed","projectName":"NorthProject","applicationName":"postgres","databaseType":"postgres","databaseName":"orders-db","type":"error","status":"error","errorMessage":"secret-build-log"}`, "postgres · Database backup failed", "Database: orders-db · Project: NorthProject"},
		{`{"title":"Volume Backup Successful","projectName":"NorthProject","applicationName":"files","volumeName":"media-vol","serviceType":"application","type":"success","status":"success"}`, "files · Volume backup completed", "Volume: media-vol"},
		{`{"title":"Server CPU Alert","serverName":"server-north","type":"CPU","status":"alert","alertType":"server-threshold","message":"secret-build-log"}`, "server-north · Server CPU threshold reached", "Open DployGo"},
		{`{"title":"Test Notification","message":"Hi, From Dokploy"}`, "Dokploy test notification", "Open DployGo"},
		{`{"type":"build","status":"success","applicationName":"a\u202eb\nc"}`, "abc · Deployment completed", "Open DployGo"},
	}
	for _, test := range cases {
		response := request(t, h, "POST", path, delivery, test.payload, 202)
		if response["jobId"] == "" {
			t.Fatal("missing job trace ID")
		}
		g.deliverOne(context.Background())
		if f.n.Title != test.title || !strings.Contains(f.n.Body, test.body) {
			t.Fatalf("unexpected title/body: %q / %q", f.n.Title, f.n.Body)
		}
		wire, _ := json.Marshal(fcmMessage(target, f.n))
		for _, secret := range []string{"secret-build-log", "private.example", "confidential.example"} {
			if bytes.Contains(wire, []byte(secret)) {
				t.Fatal("raw payload field forwarded")
			}
		}
		if !strings.Contains(logs.String(), response["jobId"]) {
			t.Fatal("missing job ID in diagnostics")
		}
	}
	request(t, h, "POST", path, management, cases[0].payload, 404)
	request(t, h, "POST", path, delivery, "{", 400)
	output := logs.String()
	for _, bad := range []string{target, management, delivery, sub, "api-service", "NorthProject", "server-north", "secret-build-log", "private.example", "confidential.example"} {
		if strings.Contains(output, bad) {
			t.Fatalf("private value logged: %s", bad)
		}
	}
	for _, need := range []string{"notification queued", "notification sending", "accepted_by_fcm", "POST /v1/hooks/dokploy/{subscriptionId}", "invalid_json", "not_found"} {
		if !strings.Contains(output, need) {
			t.Fatalf("missing diagnostic %q", need)
		}
	}
}

func TestDedupSeparatesProjectsAndPreservesQuota(t *testing.T) {
	g, _, h := fixture(t)
	_, _, sub, delivery := registerFixture(t, h)
	path := "/v1/hooks/dokploy/" + sub
	payload := `{"type":"build","status":"success","timestamp":"2026-01-01T00:00:00Z","applicationName":"api","projectName":"project1"}`
	request(t, h, "POST", path, delivery, payload, 202)
	for i := 0; i < 75; i++ {
		if result := request(t, h, "POST", path, delivery, payload, 202); result["status"] != "duplicate" {
			t.Fatal("retry not deduplicated")
		}
	}
	request(t, h, "POST", path, delivery, strings.Replace(payload, "project1", "project2", 1), 202)
	if len(g.s.data.Jobs) != 2 {
		t.Fatal("different project event deduplicated or quota exhausted")
	}
}

func TestDeliveryRetryDiagnostics(t *testing.T) {
	g, f, h := fixture(t)
	_, _, sub, delivery := registerFixture(t, h)
	var logs bytes.Buffer
	old := slog.Default()
	slog.SetDefault(slog.New(slog.NewJSONHandler(&logs, nil)))
	t.Cleanup(func() { slog.SetDefault(old) })
	response := request(t, h, "POST", "/v1/push/"+sub, delivery, `{"title":"Test","body":"Private message"}`, 202)
	f.err = responseFailure(503, strings.NewReader(`{"error":{"status":"UNAVAILABLE","message":"secret response"}}`))
	g.deliverOne(context.Background())
	for _, field := range []string{response["jobId"], "retry_scheduled", "UNAVAILABLE", `"fcm_http_status":503`, "next_attempt"} {
		if !strings.Contains(logs.String(), field) {
			t.Fatalf("missing retry diagnostic %s", field)
		}
	}
	if strings.Contains(logs.String(), "secret response") || strings.Contains(logs.String(), "Private message") {
		t.Fatal("private message in logs")
	}
}
