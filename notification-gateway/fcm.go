package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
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

// Preserve classification for the retry worker, not provider error messages
// (those may contain registration tokens, request contents or credentials).
type fcmFailure struct {
	status int
	code   string
	cause  error
}

func (e *fcmFailure) Error() string { return "FCM delivery failed: " + e.code }
func (e *fcmFailure) Unwrap() error { return e.cause }

func deliveryDiagnostic(err error) (int, string) {
	var failure *fcmFailure
	switch {
	case err == nil:
		return 0, "accepted"
	case errors.As(err, &failure):
		return failure.status, failure.code
	case errors.Is(err, errUnregistered):
		return 0, "UNREGISTERED"
	case errors.Is(err, errPermanent):
		return 0, "permanent_failure"
	default:
		return 0, "delivery_failed"
	}
}

func fcmErrorCode(v string) string {
	switch v {
	case "UNREGISTERED", "INVALID_ARGUMENT", "SENDER_ID_MISMATCH",
		"QUOTA_EXCEEDED", "UNAVAILABLE", "INTERNAL", "THIRD_PARTY_AUTH_ERROR",
		"APNS_AUTH_ERROR", "UNAUTHENTICATED", "PERMISSION_DENIED",
		"NOT_FOUND", "RESOURCE_EXHAUSTED", "DEADLINE_EXCEEDED":
		return v
	default:
		return ""
	}
}

func responseFailure(status int, body io.Reader) error {
	var payload struct {
		Error struct {
			Status  string `json:"status"`
			Details []struct {
				ErrorCode string `json:"errorCode"`
			} `json:"details"`
		} `json:"error"`
	}
	// Only inspect structured error codes. Never log the body or message field.
	code := ""
	if json.NewDecoder(io.LimitReader(body, 16384)).Decode(&payload) == nil {
		for _, detail := range payload.Error.Details {
			if safe := fcmErrorCode(detail.ErrorCode); safe != "" {
				code = safe
				break
			}
		}
		if code == "" {
			code = fcmErrorCode(payload.Error.Status)
		}
	}
	var cause error
	if status == http.StatusNotFound && code == "UNREGISTERED" {
		cause = errUnregistered
	} else if status == http.StatusBadRequest {
		cause = errPermanent
	}
	if code == "" {
		code = "http_error"
	}
	return &fcmFailure{status: status, code: code, cause: cause}
}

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
	// All these are user-visible alerts, not silent background updates.
	// Request timely transport, while reserving interruption level/channel
	// and system-critical sound exclusively for the opted-in events.
	android := map[string]any{"priority": "HIGH", "notification": map[string]string{"sound": "default"}}
	aps := map[string]any{"sound": "default"}
	if n.Critical {
		android["notification"] = map[string]string{"channel_id": "dploygo_critical", "sound": "default"}
		aps["interruption-level"] = "time-sensitive"
		if n.AppleCritical {
			aps["interruption-level"] = "critical"
			aps["sound"] = map[string]any{"critical": 1, "name": "default", "volume": 1}
		}
	}
	msg["android"] = android
	msg["apns"] = map[string]any{"headers": map[string]string{"apns-priority": "10", "apns-push-type": "alert"}, "payload": map[string]any{"aps": aps}}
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
		// OAuth credential retrieval can fail before an FCM request exists.
		// Do not return or log the raw error, response body or token endpoint.
		var auth *oauth2.RetrieveError
		if errors.As(err, &auth) && auth.Response != nil {
			return &fcmFailure{status: auth.Response.StatusCode, code: "oauth_token_failed"}
		}
		if errors.Is(err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return &fcmFailure{code: "timeout"}
		}
		return &fcmFailure{code: "transport_failed"}
	}
	defer r.Body.Close()
	if r.StatusCode >= 200 && r.StatusCode < 300 {
		return nil
	}
	// Distinguish invalid tokens from a misconfigured Firebase project.
	return responseFailure(r.StatusCode, r.Body)
}
