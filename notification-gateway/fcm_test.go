package main

import (
	"context"
	"encoding/base64"
	"errors"
	"os"
	"strings"
	"testing"
)

func TestFCMCredentials(t *testing.T) {
	raw := []byte(`{"type":"service_account","token_uri":"https://oauth2.googleapis.com/token"}`)
	path := t.TempDir() + "/fcm.json"
	if err := os.WriteFile(path, raw, 0600); err != nil {
		t.Fatal(err)
	}
	encoded := base64.StdEncoding.EncodeToString(raw)
	for _, tc := range []struct {
		name, path, value string
		valid             bool
	}{
		{"file", path, "", true},
		{"inline", "", encoded, true},
		{"both", path, encoded, false},
		{"missing", "", "", false},
		{"invalid encoding", "", "!secret", false},
		{"invalid JSON", "", "YWJj", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := newFCM(context.Background(), "demo-project", tc.path, tc.value)
			if (err == nil) != tc.valid {
				t.Fatalf("unexpected result: %v", err)
			}
		})
	}
}

func TestFCMResponseDiagnostics(t *testing.T) {
	for _, tc := range []struct {
		status        int
		payload, code string
		want          error
	}{
		{404, `{"error":{"details":[{"errorCode":"UNREGISTERED"}],"message":"sensitive-token"}}`, "UNREGISTERED", errUnregistered},
		{404, `{"error":{"status":"NOT_FOUND","message":"sensitive-token"}}`, "NOT_FOUND", nil},
		{400, `{"error":{"status":"INVALID_ARGUMENT","message":"sensitive-token"}}`, "INVALID_ARGUMENT", errPermanent},
		{403, `{"error":{"details":[{"errorCode":"SENDER_ID_MISMATCH"}]}}`, "SENDER_ID_MISMATCH", nil},
		{401, `{"error":{"details":[{"errorCode":"THIRD_PARTY_AUTH_ERROR"}]}}`, "THIRD_PARTY_AUTH_ERROR", nil},
		{503, `{"error":{"status":"UNAVAILABLE"}}`, "UNAVAILABLE", nil},
		{429, `{"error":{"status":"sensitive-token","details":[{"errorCode":"sensitive-token"}]}}`, "http_error", nil},
	} {
		err := responseFailure(tc.status, strings.NewReader(tc.payload))
		status, code := deliveryDiagnostic(err)
		if status != tc.status || code != tc.code || (tc.want != nil && !errors.Is(err, tc.want)) ||
			(tc.want == nil && (errors.Is(err, errUnregistered) || errors.Is(err, errPermanent))) ||
			strings.Contains(err.Error(), "sensitive-token") {
			t.Fatalf("unexpected diagnosis: %d %q %v", status, code, err)
		}
	}
}
