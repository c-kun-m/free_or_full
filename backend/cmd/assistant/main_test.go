package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/modelid"
)

func TestStartupValidationBeforeSideEffects(t *testing.T) {
	for _, k := range []string{"DEEPSEEK_API_KEY", "ds-apikey", "OPENAI_API_KEY", "GEMINI_API_KEY"} {
		t.Setenv(k, "")
	}
	for _, args := range [][]string{
		{}, {"--version", "--demo"}, {"--unknown"}, {"--demo", "trailing"},
		{"--demo", "--deepseek-vision"}, {"--ollama-local", "eye", "--deepseek-vision"},
		{"--demo", "--deepseek", "deepseek-flash"}, {"--demo", "--research-dir", "."},
		{"--demo", "--rag-dir", "none"}, {"--demo", "--rag-ollama"},
		{"--ollama-local", "test", "--research-index"}, {"--ollama-local", "test", "--rag-ollama"},
		{"--ollama-local", "test", "--rag-dir="}, {"--ollama-local", "test", "--rag-dir", "missing"},
		{"--ollama-local", "test", "--rag-ollama", "--ollama-embedding", "bge-m3", "--rag-dir", "none"},
		{"--ollama-local", "test", "--rag-ollama", "--ollama-embedding", "bge-m3", "--research-index", "--research-dir", "."},
		{"--demo", "--ollama-vision", "eye"}, {"--demo", "--ollama-embedding", "rank"},
		{"--ollama-local", "chat", "--ollama-vision", "eye"},
		{"--ollama-local", "chat", "--ollama-vision", "chat,chat"},
		{"--ollama-local", "chat", "--ollama-embedding", "remote:cloud"},
		{"--ollama-local", "chat", "--ollama-embedding", "one,two"},
		{"--demo", "--usd-daily-cents", "1"}, {"--demo", "--web-daily", "4"},
		{"--demo", "--codex-bin", "dummy"}, {"--demo", "--deepseek-daily-fen", "500"},
		{"--deepseek", "deepseek-flash"}, {"--ollama-local", "tiny", "--deepseek-daily-fen", "500", "--deepseek-monthly-fen", "3000"},
		{"--ollama-local", "tiny", "--usd-models", "openai/gpt-5-nano-2025-08-07", "--usd-daily-cents", "5", "--usd-monthly-cents", "50"},
		{"--ollama-local", "tiny", "--research-web", "http://localhost", "--web-daily", "1"},
		{"--ollama-local", "tiny", "--research-dir", "missing"},
		{"--ollama-local", "tiny", "--codex-bin", "relative", "--codex-profile-dir", "fake", "--codex-model", "test", "--codex-daily", "1"},
		{"--revoke-device", ""}, {"--list-devices"}, {"--list-devices", "--revoke-device", "foo"},
		{"--demo", "--revoke-device", "foo", "--openai", "small"}, {"--list-devices", "--listen", "127.0.0.1:0"},
	} {
		dir := filepath.Join(t.TempDir(), "data")
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		if err := run(ctx, append([]string{"--data", dir}, args...), io.Discard); err == nil {
			t.Fatalf("accepted %q", args)
		}
		if _, err := os.Stat(dir); !os.IsNotExist(err) {
			t.Fatalf("side effect for %q", args)
		}
	}
	var b bytes.Buffer
	if err := run(t.Context(), []string{"--version"}, &b); err != nil || !strings.HasPrefix(b.String(), "Phone Assistant 0.11.0 ") {
		t.Fatal("incorrect version output")
	}
}

func TestPrepareLocalNeverEntersServiceMode(t *testing.T) {
	// A cancelled valid command cannot reach the network or initialize a
	// pairing, even when all the unselected provider keys exist.
	for _, key := range []string{"OPENAI_API_KEY", "DEEPSEEK_API_KEY", "GEMINI_API_KEY"} {
		t.Setenv(key, "unselected-dummy")
	}
	dir := t.TempDir()
	t.Chdir(dir)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	for _, args := range [][]string{
		{}, {"--demo"}, {"--openai", "trial"}, {"--ollama-local", "one,two"},
		{"--ollama-local", "one", "--data", "data"}, {"--ollama-local", "one", "--listen", "127.0.0.1:0"},
		{"--ollama-local", "one", "--ollama-vision", "two"}, {"--ollama-local", "one", "--ollama-embedding", "rank:cloud"},
		{"--ollama-local", "one", "--deepseek", "deepseek-flash"}, {"--ollama-local", "one", "--gemini", "trial"},
		{"--ollama-local", "one", "--list-devices"}, {"--ollama-local", "one", "--prepare-local=false"},
		{"--ollama-local", "one", "extra"}, {"--ollama-local", "one", "--ollama-embedding="},
	} {
		var output bytes.Buffer
		err := run(ctx, append([]string{"--prepare-local"}, args...), &output)
		if err == nil || errors.Is(err, context.Canceled) || output.Len() != 0 {
			t.Fatalf("invalid local preparation reached a provider or service: %q", args)
		}
	}
	err := run(ctx, []string{"--prepare-local", "--ollama-local", "one", "--ollama-vision", "one", "--ollama-embedding", "rank"}, io.Discard)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("did not propagate interrupt: %v", err)
	}
	if files, err := os.ReadDir(dir); err != nil || len(files) != 0 {
		t.Fatal("preparation created a database, identity or config directory")
	}
}

type running struct {
	address, code, pin string
	client             *http.Client
	stop               context.CancelFunc
	done               chan error
}

func (s *running) close(t *testing.T) {
	t.Helper()
	if s.done == nil {
		return
	}
	s.stop()
	if s.client != nil {
		s.client.CloseIdleConnections()
	}
	select {
	case err := <-s.done:
		s.done = nil
		if err != nil {
			t.Error(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("slow shutdown")
	}
}

func start(t *testing.T, dir, mode string, extra ...string) *running {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	s := &running{stop: cancel, done: make(chan error, 1)}
	t.Cleanup(func() { s.close(t) })
	r, w := io.Pipe()
	defer r.Close()
	args := append([]string{"--data", dir, "--listen", "127.0.0.1:0"}, extra...)
	if mode == "demo" {
		args = append(args, "--demo")
	}
	go func() {
		err := run(ctx, args, w)
		w.CloseWithError(err)
		s.done <- err
	}()
	lines := bufio.NewScanner(r)
	durableDemo := false
	for lines.Scan() {
		line := lines.Text()
		if line == "SQLite: journal=wal synchronous=2" {
			durableDemo = true
		}
		if strings.HasPrefix(line, "Pairing code (one use, 5 minutes): ") {
			s.code = strings.TrimPrefix(line, "Pairing code (one use, 5 minutes): ")
		}
		if strings.HasPrefix(line, "TLS certificate SHA-256: ") {
			s.pin = strings.TrimPrefix(line, "TLS certificate SHA-256: ")
		}
		if strings.HasPrefix(line, "Address: ") {
			s.address = strings.TrimPrefix(line, "Address: ")
			break
		}
	}
	if lines.Err() != nil {
		t.Fatal(lines.Err())
	}
	if durableDemo != (mode == "demo") {
		t.Fatal("unexpected demo persistence mode")
	}
	if s.code == "" || !strings.HasPrefix(s.address, "https://127.0.0.1:") || len(s.pin) != 64 {
		t.Fatal("incomplete pairing output")
	}
	pair, err := certificate(filepath.Join(dir, mode+"-identity.pem"))
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(pair.Certificate[0])
	if hex.EncodeToString(digest[:]) != s.pin {
		t.Fatal("wrong certificate fingerprint")
	}
	cert, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	s.client = &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}}, Timeout: 4 * time.Second}
	return s
}

func (s *running) request(t *testing.T, method, path, body, token string, want int) []byte {
	t.Helper()
	r, err := http.NewRequestWithContext(t.Context(), method, s.address+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("Content-Type", "application/json")
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := s.client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	value, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil || resp.StatusCode != want {
		t.Fatalf("%s: got %d, want %d (%v)", path, resp.StatusCode, want, err)
	}
	return value
}

func TestRealStartupPairRestartAndOfflineRevocation(t *testing.T) {
	dir := t.TempDir()
	s := start(t, dir, "demo")
	body := fmt.Sprintf(`{"code":"%s","name":"test"}`, s.code)
	var paired struct {
		ID    string `json:"device_id"`
		Token string `json:"token"`
	}
	raw := s.request(t, "POST", "/v1/pairings/claim", body, "", 201)
	if json.Unmarshal(raw, &paired) != nil || paired.ID == "" || paired.Token == "" {
		t.Fatal("pairing failed")
	}
	s.request(t, "POST", "/v1/pairings/claim", body, "", 401)
	s.request(t, "GET", "/v1/info", "", paired.Token, 200)
	s.close(t)
	base := []string{"--data", dir, "--demo"}
	var b bytes.Buffer
	if err := run(t.Context(), append(base, "--list-devices"), &b); err != nil ||
		!strings.Contains(b.String(), paired.ID) || strings.Contains(b.String(), paired.Token) || strings.Contains(b.String(), "digest") {
		t.Fatal("unexpected listing", err)
	}
	restarted := start(t, dir, "demo")
	if restarted.pin != s.pin || s.code == restarted.code {
		t.Fatal("wrong persistence boundary")
	}
	restarted.request(t, "GET", "/v1/info", "", paired.Token, 200)
	restarted.close(t)
	// Same directory under another mode must never silently use the demo identity.
	real := start(t, dir, "live", "--ollama-local", "test-fixture")
	if real.pin == s.pin {
		t.Fatal("identity reused across modes")
	}
	real.request(t, "GET", "/v1/info", "", paired.Token, 401)
	real.close(t)
	b.Reset()
	if err := run(t.Context(), append(base, "--revoke-device", paired.ID), &b); err != nil || !strings.Contains(b.String(), `"revoked":true`) {
		t.Fatal("offline revoke", err)
	}
	after := start(t, dir, "demo")
	after.request(t, "GET", "/v1/info", "", paired.Token, 401)
	after.close(t)
}

func TestDamagedIdentityIsNotSilentlyReplaced(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "demo-identity.pem")
	bad := []byte("incomplete")
	if err := os.WriteFile(file, bad, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := certificate(file); err == nil {
		t.Fatal("invalid identity accepted")
	}
	after, err := os.ReadFile(file)
	if err != nil || !bytes.Equal(bad, after) {
		t.Fatal("identity unexpectedly overwritten")
	}
}

func TestDesktopDefaultsAndCredentialIsolation(t *testing.T) {
	t.Setenv("DEEPSEEK_API_KEY", "")
	t.Setenv("ds-apikey", "synthetic-alias-only")
	t.Setenv("OPENAI_API_KEY", "synthetic-not-selected")
	for _, arg := range []string{"--ollama-local=", "--ollama-vision=", "--ollama-embedding=", "--ollama-embedding=rank", "--deepseek=", "--openai="} {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		if err := run(ctx, []string{arg, "--listen", "127.0.0.1:0", "--data", t.TempDir()}, io.Discard); err == nil {
			t.Fatalf("empty or partial option enabled implicit cloud chat: %s", arg)
		}
	}
	cases := []struct {
		label     string
		args      []string
		chat      []string
		vision    []string
		rank      string
		recommend string
	}{
		{"defaults", nil, []string{modelid.Flash, modelid.Pro}, nil, "", modelid.Flash},
		{"photos", []string{"--deepseek-vision"}, []string{modelid.Flash, modelid.Pro}, []string{modelid.Flash}, "", modelid.Flash},
		{"rank-only", []string{"--deepseek", modelid.DefaultDeepSeek, "--ollama-embedding", "rank"}, []string{modelid.Flash, modelid.Pro}, nil, "ollama/rank", modelid.Flash},
		{"only-pro", []string{"--deepseek", modelid.ProName}, []string{modelid.Pro}, nil, "", ""},
		{"local-only", []string{"--ollama-local", "tiny"}, []string{"ollama/tiny"}, nil, "", ""},
		{"explicit-other", []string{"--openai", "tiny"}, []string{"openai/tiny"}, nil, "", ""},
	}
	for _, tc := range cases {
		t.Run(tc.label, func(t *testing.T) {
			s := start(t, t.TempDir(), "live", tc.args...)
			claim := fmt.Sprintf(`{"code":"%s","name":"test"}`, s.code)
			var paired struct{ Token string }
			if json.Unmarshal(s.request(t, "POST", "/v1/pairings/claim", claim, "", 201), &paired) != nil || paired.Token == "" {
				t.Fatal("pair")
			}
			raw := s.request(t, "GET", "/v1/info", "", paired.Token, 200)
			var info struct {
				Assistant struct {
					Chat        []string `json:"chat_models"`
					Vision      []string `json:"vision_models"`
					Hybrid      []string `json:"hybrid_models"`
					Embedding   string   `json:"embedding_model"`
					Recommended string   `json:"recommended_model"`
				}
			}
			if bytes.Contains(raw, []byte("synthetic-")) || json.Unmarshal(raw, &info) != nil {
				t.Fatal("invalid public settings")
			}
			got := info.Assistant
			if !slices.Equal(got.Chat, tc.chat) || !slices.Equal(got.Vision, tc.vision) || got.Embedding != tc.rank || got.Recommended != tc.recommend {
				t.Fatal("capability mismatch", got)
			}
			if tc.rank != "" && !slices.Equal(got.Hybrid, tc.chat) || tc.rank == "" && len(got.Hybrid) > 0 {
				t.Fatal("unexpected hybrid choices")
			}
		})
	}
}
