package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync"
	"time"
)

type device struct {
	AwaitingToken  bool
	AppleCritical  bool
	ID             string
	Platform       string
	ManagementHash string
	Target         string
	TargetHash     string
	CreatedAt      time.Time
}
type subscription struct {
	ID             string
	DeviceID       string
	Name           string
	DeliveryHash   string
	CreatedAt      time.Time
	LastEventAt    time.Time
	CriticalEvents []string
}
type job struct {
	AppleCritical  bool
	ID             string
	SubscriptionID string
	DeviceID       string
	Payload        string
	CreatedAt      time.Time
	Due            time.Time
	Attempts       int
	Critical       bool
	CriticalEvent  string
}
type state struct {
	Devices       map[string]device
	Subscriptions map[string]subscription
	Jobs          map[string]job
	Seen          map[string]time.Time
	Delivered     uint64
	Failed        uint64
}
type store struct {
	mu        sync.Mutex
	file      string
	aead      cipher.AEAD
	targetKey []byte
	data      state
}

func openStore(path string, key []byte) (*store, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	s := &store{file: path, aead: aead, targetKey: key, data: state{Devices: map[string]device{}, Subscriptions: map[string]subscription{}, Jobs: map[string]job{}, Seen: map[string]time.Time{}}}
	if err = os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return nil, err
	}
	b, err := os.ReadFile(path)
	if err == nil {
		if err = json.Unmarshal(b, &s.data); err != nil {
			return nil, err
		}
		if s.data.Devices == nil || s.data.Subscriptions == nil || s.data.Jobs == nil || s.data.Seen == nil {
			return nil, errors.New("invalid database")
		}
		// Fail closed on wrong or missing encryption key before accepting events.
		for _, d := range s.data.Devices {
			if _, err = s.decrypt(d.Target, d.ID); err != nil {
				return nil, errors.New("invalid stored device encryption key")
			}
		}
		for _, j := range s.data.Jobs {
			if _, err = s.decrypt(j.Payload, j.ID); err != nil {
				return nil, errors.New("invalid stored job encryption key")
			}
		}
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	return s, nil
}

func (s *store) change(f func(*state) error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	b, err := json.Marshal(s.data)
	if err != nil {
		return err
	}
	var next state
	if err = json.Unmarshal(b, &next); err != nil {
		return err
	}
	if err = f(&next); err != nil {
		return err
	}
	b, err = json.Marshal(next)
	if err != nil {
		return err
	}
	fpath, err := os.CreateTemp(filepath.Dir(s.file), ".gateway-*")
	if err != nil {
		return err
	}
	defer os.Remove(fpath.Name())
	if _, err = fpath.Write(b); err != nil {
		fpath.Close()
		return err
	}
	if err = fpath.Sync(); err != nil {
		fpath.Close()
		return err
	}
	if err = fpath.Close(); err != nil {
		return err
	}
	if err = os.Rename(fpath.Name(), s.file); err != nil {
		return err
	}
	s.data = next
	if dir, e := os.Open(filepath.Dir(s.file)); e == nil {
		_ = dir.Sync()
		dir.Close()
	}
	return nil
}
func (s *store) encrypt(v, aad string) (string, error) {
	nonce := make([]byte, s.aead.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return "", err
	}
	return base64.RawStdEncoding.EncodeToString(s.aead.Seal(nonce, nonce, []byte(v), []byte(aad))), nil
}
func (s *store) decrypt(v, aad string) (string, error) {
	b, err := base64.RawStdEncoding.DecodeString(v)
	if err != nil || len(b) < s.aead.NonceSize() {
		return "", errors.New("invalid cipher text")
	}
	n := s.aead.NonceSize()
	out, err := s.aead.Open(nil, b[:n], b[n:], []byte(aad))
	return string(out), err
}
func randomToken(n int) (string, error) {
	b := make([]byte, n)
	_, err := io.ReadFull(rand.Reader, b)
	return base64.RawURLEncoding.EncodeToString(b), err
}
func tokenHash(v string) string { s := sha256.Sum256([]byte(v)); return hex.EncodeToString(s[:]) }
func matches(hash, v string) bool {
	return len(v) >= 32 && subtle.ConstantTimeCompare([]byte(hash), []byte(tokenHash(v))) == 1
}
func revokeSubscription(d *state, id string) {
	delete(d.Subscriptions, id)
	for k, j := range d.Jobs {
		if j.SubscriptionID == id {
			delete(d.Jobs, k)
		}
	}
}
func revokeDevice(d *state, id string) {
	delete(d.Devices, id)
	for k, s := range d.Subscriptions {
		if s.DeviceID == id {
			revokeSubscription(d, k)
		}
	}
}

func (s *store) targetHash(target string) string {
	h := hmac.New(sha256.New, s.targetKey)
	h.Write([]byte("dploygo-target-v1\x00"))
	h.Write([]byte(target))
	return hex.EncodeToString(h.Sum(nil))
}
