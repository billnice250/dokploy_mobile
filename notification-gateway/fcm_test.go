package main

import (
	"context"
	"encoding/base64"
	"os"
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
