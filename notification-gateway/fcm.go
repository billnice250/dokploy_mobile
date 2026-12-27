package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"time"

	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"
)

type notification struct {
	AppleCritical  bool   `json:"-"`
	Title          string `json:"title"`
	Body           string `json:"body"`
	EventID        string `json:"eventId,omitempty"`
	SubscriptionID string `json:"subscriptionId,omitempty"`
	Type           string `json:"type,omitempty"`
	Status         string `json:"status,omitempty"`
	AlertType      string `json:"alertType,omitempty"`
	Critical       bool   `json:"critical"`
}
type sender interface {
	send(context.Context, string, notification) error
}

var errUnregistered = errors.New("FCM device unregistered")
var errPermanent = errors.New("FCM message rejected")

type fcm struct {
	client  *http.Client
	project string
}

func newFCM(ctx context.Context, project, path, encoded string) (sender, error) {
	if !regexp.MustCompile(`^[a-z][a-z0-9-]{4,62}$`).MatchString(project) {
		return nil, errors.New("missing or invalid FCM_PROJECT_ID")
	}
	var raw []byte
	var err error
	switch {
	case encoded != "" && path != "":
		return nil, errors.New("set only one of FCM_CREDENTIALS_BASE64 or FCM_CREDENTIALS_FILE")
	case encoded != "":
		raw, err = base64.StdEncoding.DecodeString(encoded)
		if err != nil {
			return nil, errors.New("invalid FCM_CREDENTIALS_BASE64 encoding")
		}
	case path != "":
		raw, err = os.ReadFile(path)
		if err != nil {
			return nil, errors.New("read FCM service account file failed")
		}
	default:
		return nil, errors.New("FCM_CREDENTIALS_BASE64 or FCM_CREDENTIALS_FILE required")
	}
	cfg, err := google.JWTConfigFromJSON(raw, "https://www.googleapis.com/auth/firebase.messaging")
	if err != nil {
		return nil, errors.New("invalid FCM service account")
	}
	if cfg.TokenURL != "https://oauth2.googleapis.com/token" {
		return nil, errors.New("unexpected OAuth token endpoint")
	}
	httpClient := &http.Client{Timeout: 15 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	c := cfg.Client(context.WithValue(ctx, oauth2.HTTPClient, httpClient))
	c.Timeout = 15 * time.Second
	// Credentials must never be forwarded to a redirected destination.
	c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	return &fcm{c, project}, nil
}
func fcmMessage(target string, n notification) map[string]any {
	// Include only validated non-routing fields; do not forward arbitrary URLs.
	data := map[string]string{"type": n.Type, "status": n.Status, "subscriptionId": n.SubscriptionID, "critical": strconv.FormatBool(n.Critical)}
	if n.AlertType != "" {
		data["alertType"] = n.AlertType
	}
	if n.EventID != "" {
		data["eventId"] = n.EventID
	}
	msg := map[string]any{"token": target, "notification": map[string]string{"title": n.Title, "body": n.Body}, "data": data}
	if n.Critical {
		msg["android"] = map[string]any{"priority": "HIGH", "notification": map[string]string{"channel_id": "dploygo_critical", "sound": "default"}}
		aps := map[string]any{"interruption-level": "time-sensitive", "sound": "default"}
		if n.AppleCritical {
			aps["interruption-level"] = "critical"
			aps["sound"] = map[string]any{"critical": 1, "name": "default"}
		}
		msg["apns"] = map[string]any{"headers": map[string]string{"apns-priority": "10", "apns-push-type": "alert"}, "payload": map[string]any{"aps": aps}}
	}
	return map[string]any{"message": msg}
}
func (f *fcm) send(ctx context.Context, target string, n notification) error {
	b, _ := json.Marshal(fcmMessage(target, n))
	req, err := http.NewRequestWithContext(ctx, "POST", "https://fcm.googleapis.com/v1/projects/"+f.project+"/messages:send", bytes.NewReader(b))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	r, err := f.client.Do(req)
	if err != nil {
		return errors.New("FCM transport failed")
	}
	defer r.Body.Close()
	if r.StatusCode >= 200 && r.StatusCode < 300 {
		return nil
	}
	if r.StatusCode == 404 {
		// A 404 can also mean misconfigured project; never revoke unless the FCM code is explicit.
		var e struct {
			Error struct {
				Details []struct {
					ErrorCode string `json:"errorCode"`
				} `json:"details"`
			} `json:"error"`
		}
		_ = json.NewDecoder(http.MaxBytesReader(nil, r.Body, 16384)).Decode(&e)
		for _, d := range e.Error.Details {
			if d.ErrorCode == "UNREGISTERED" {
				return errUnregistered
			}
		}
	}
	if r.StatusCode == 400 {
		return errPermanent
	}
	return errors.New("FCM delivery failed")
}
