package research

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// Explicit local contract test. Only a fresh, unsigned profile is used. A
// loopback Responses fixture supplies the entire reply, without model keys.
func TestCodexOfflineContract(t *testing.T) {
	exe := os.Getenv("PA_TEST_CODEX")
	if exe == "" {
		t.Skip("set PA_TEST_CODEX to the absolute trusted CLI executable for a local test")
	}
	home := t.TempDir()
	if err := os.Chmod(home, 0700); err != nil {
		t.Fatal(err)
	}
	c, err := NewCodex(exe, home, "fixture-analysis")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var calls int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/responses" || r.Method != "POST" || r.Header.Get("Authorization") != "" {
			http.Error(w, "fixture only", 400)
			return
		}
		var input struct {
			Model string                        `json:"model"`
			Tools []struct{ Name, Type string } `json:"tools"`
		}
		if e := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&input); e != nil || input.Model != "fixture-analysis" {
			t.Error("unexpected fixture request", e)
			http.Error(w, "invalid", 400)
			return
		}
		mu.Lock()
		calls++
		mu.Unlock()
		var tools []string
		for _, item := range input.Tools {
			if item.Type != "namespace" || item.Name != "message_user" {
				t.Errorf("unexpected capability %s:%s", item.Type, item.Name)
			}
			tools = append(tools, item.Type+":"+item.Name)
		}
		t.Log("advertised tools", tools)
		w.Header().Set("Content-Type", "text/event-stream")
		const text = "fixture-ok"
		id := "msg_1"
		for _, event := range []map[string]any{
			{"type": "response.created", "response": map[string]any{"id": "r_fixture", "status": "in_progress"}},
			{"type": "response.output_item.added", "output_index": 0, "item": map[string]any{"id": id, "type": "message", "role": "assistant", "status": "in_progress", "content": []any{}}},
			{"type": "response.output_text.delta", "item_id": id, "output_index": 0, "content_index": 0, "delta": text},
			{"type": "response.output_item.done", "output_index": 0, "item": map[string]any{"id": id, "type": "message", "role": "assistant", "status": "completed", "content": []any{map[string]any{"type": "output_text", "text": text}}}},
			{"type": "response.completed", "response": map[string]any{"id": "r_fixture", "status": "completed", "usage": map[string]any{"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}},
		} {
			b, _ := json.Marshal(event)
			fmt.Fprintf(w, "event: %s\ndata: %s\n\n", event["type"], b)
		}
	}))
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	cmd := c.command(ctx, t.TempDir(), "fixture")
	cmd.Args = slices.Insert(cmd.Args, len(cmd.Args)-1,
		"-c", `model_provider="local_fixture"`,
		"-c", `model_providers.local_fixture.name="Fixture"`,
		"-c", "model_providers.local_fixture.base_url="+strconv.Quote(server.URL+"/v1"),
		"-c", `model_providers.local_fixture.wire_api="responses"`,
		"-c", `model_providers.local_fixture.request_max_retries=0`,
		"-c", `model_providers.local_fixture.stream_max_retries=0`,
		"-c", `check_for_update_on_startup=false`)
	cmd.Env = append(cmd.Env, "HTTPS_PROXY=http://127.0.0.1:1", "HTTP_PROXY=http://127.0.0.1:1", "NO_PROXY=127.0.0.1")
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	answer, err := invoke(ctx, cmd)
	mu.Lock()
	defer mu.Unlock()
	if err != nil || calls != 1 || answer != "fixture-ok" {
		msg := strings.ReplaceAll(stderr.String(), home, "<profile>")
		t.Fatalf("local CLI calls=%d err=%v diagnostics=%s", calls, err, msg[:min(len(msg), 800)])
	}
}
