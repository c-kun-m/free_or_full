package providers

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"reflect"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/harness"
)

const (
	modelID         = "deepseek/deepseek-flash"
	completeReceipt = `{
        "id":"test", "model":"deepseek-flash",
        "choices":[{"message":{"role":"assistant","content":"摘要","reasoning_content":"private"},"finish_reason":"stop"}],
        "usage":{"prompt_tokens":7,"completion_tokens":11,"total_tokens":18,
                 "prompt_cache_hit_tokens":2,"prompt_cache_miss_tokens":5}
    }`
)

func TestMeteredRequestIsBoundedAndStandalone(t *testing.T) {
	var calls atomic.Int32
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Host != "api.deepseek.com" || r.URL.RequestURI() != "/chat/completions" || r.Method != "POST" ||
			r.Header.Get("Authorization") != "Bearer dummy-DEEPSEEK_API_KEY" || r.Header.Get("x-goog-api-key") != "" {
			t.Error("unexpected endpoint or credentials")
		}
		var body map[string]any
		expected := map[string]any{
			"model": "deepseek-flash", "stream": false, "max_tokens": float64(1024),
			"thinking": map[string]any{"type": "disabled"},
			"messages": []any{map[string]any{"role": "user", "content": "整理资料"}},
		}
		if json.NewDecoder(r.Body).Decode(&body) != nil || !reflect.DeepEqual(body, expected) {
			t.Error("unexpected prompt, options or tools")
		}
		io.WriteString(w, completeReceipt)
	})
	var got []string
	in := harness.Input{Model: modelID, Prompt: "整理资料"}
	usage, err := c.GenerateMetered(t.Context(), in, func(text string) error { got = append(got, text); return nil })
	if err != nil || usage.InputTokens != 7 || usage.OutputTokens != 11 || !reflect.DeepEqual(got, []string{"摘要"}) || calls.Load() != 1 {
		t.Fatalf("invalid usage or response %v %v", usage, err)
	}
}

func TestMeteredRejectsUnapprovedInputBeforeSending(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) { t.Error("request reached upstream") })
	emit := func(string) error { t.Error("unexpected response"); return nil }
	for _, in := range []harness.Input{
		{Model: "openai/gpt-test", Prompt: "hello"},
		{Model: "deepseek/deepseek-v4-pro", Prompt: "hello"},
		{Model: modelID, Prompt: " "},
		{Model: modelID, Prompt: "hello", ToolResult: "tool"},
		{Model: modelID, Prompt: "hello", History: []harness.Message{{Role: "user", Content: "private"}}},
	} {
		if usage, err := c.GenerateMetered(t.Context(), in, emit); !errors.Is(err, harness.ErrInvalid) || usage != (harness.Usage{}) {
			t.Fatalf("accepted forbidden request: %v %v", usage, err)
		}
	}
	in := harness.Input{Model: modelID, Prompt: "hello"}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := c.GenerateMetered(ctx, in, emit); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	c.models = []string{"deepseek/deepseek-v4-pro"}
	if _, err := c.GenerateMetered(t.Context(), in, emit); !errors.Is(err, harness.ErrInvalid) {
		t.Fatal("undeclared model")
	}
}

func TestMeteredInvalidEvidenceKeepsReservation(t *testing.T) {
	replace := func(old, next string) string {
		if !strings.Contains(completeReceipt, old) {
			t.Fatal("stale fixture")
		}
		return strings.Replace(completeReceipt, old, next, 1)
	}
	for _, tc := range []struct {
		name, reply string
		status      int
	}{
		{"missing usage", replace(`"usage"`, `"other"`), 200},
		{"missing completion", replace(`"completion_tokens":11`, `"unused":11`), 200},
		{"null completion", replace(`"completion_tokens":11`, `"completion_tokens":null`), 200},
		{"negative prompt", replace(`"prompt_tokens":7`, `"prompt_tokens":-1`), 200},
		{"wrong total", replace(`"total_tokens":18`, `"total_tokens":19`), 200},
		{"wrong cache", replace(`"prompt_cache_hit_tokens":2`, `"prompt_cache_hit_tokens":3`), 200},
		{"excess output", replace(`"completion_tokens":11,"total_tokens":18`, `"completion_tokens":1025,"total_tokens":1032`), 200},
		{"model mismatch", replace("deepseek-flash", "deepseek-v4-pro"), 200},
		{"unexpected tool use", replace(`"usage":{`, `"usage":{"server_tool_use":{"tool_search":1},`), 200},
		{"extra object", completeReceipt + "{}", 200},
		{"truncated", completeReceipt[:len(completeReceipt)-1], 200},
		{"oversized", completeReceipt + strings.Repeat(" ", maxReceiptBytes), 200},
		{"error inside payload", replace(`"id":"test"`, `"error":{"message":"private"}`), 200},
		{"invalid credentials", "private", 401},
		{"insufficient balance", "private", 402},
		{"redirect", "private", 307},
		{"rate limit", "private", 429},
		{"provider failure", "private", 503},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if tc.status == 307 {
					w.Header().Set("Location", "/redirect")
				}
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.reply)
			})
			usage, err := c.GenerateMetered(t.Context(), harness.Input{Model: modelID, Prompt: "test"}, func(string) error { t.Error("unverified response emitted"); return nil })
			if usage != (harness.Usage{}) || err == nil || strings.Contains(err.Error(), "private") || calls.Load() != 1 {
				t.Fatalf("incorrect usage, retry or error disclosure: %v %v %d", usage, err, calls.Load())
			}
		})
	}
}

func TestMeteredUsageSurvivesUnusableAnswer(t *testing.T) {
	for _, tc := range []struct{ name, old, next string }{
		{"truncated", "stop", "length"},
		{"refusal", "stop", "content_filter"},
		{"empty", "摘要", " "},
		{"not text", `"摘要"`, "{}"},
		{"unexpected tools", `"content":"摘要"`, `"content":"摘要","tool_calls":[{}]`},
		{"credential reflection", "摘要", "dummy-DEEPSEEK_API_KEY"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
				io.WriteString(w, strings.Replace(completeReceipt, tc.old, tc.next, 1))
			})
			usage, err := c.GenerateMetered(t.Context(), harness.Input{Model: modelID, Prompt: "test"}, func(string) error { t.Error("unusable answer emitted"); return nil })
			if !errors.Is(err, incomplete) || usage.InputTokens != 7 || usage.OutputTokens != 11 {
				t.Fatalf("lost usage: %v %v", usage, err)
			}
		})
	}

	c := fixture(t, func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, completeReceipt) })
	consumerErr := errors.New("consumer failed")
	usage, err := c.GenerateMetered(t.Context(), harness.Input{Model: modelID, Prompt: "test"}, func(string) error { return consumerErr })
	if !errors.Is(err, consumerErr) || usage.InputTokens != 7 || usage.OutputTokens != 11 {
		t.Fatalf("consumer error: %v %v", usage, err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	usage, err = c.GenerateMetered(ctx, harness.Input{Model: modelID, Prompt: "test"}, func(string) error { cancel(); return nil })
	if !errors.Is(err, context.Canceled) || usage.InputTokens != 7 || usage.OutputTokens != 11 {
		t.Fatalf("cancelled answer: %v %v", usage, err)
	}
}

func TestMeteredRefusalWithExplicitZeroOutput(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"model":"deepseek-flash","choices":[{"finish_reason":"content_filter"}],
			"usage":{"prompt_tokens":7,"completion_tokens":0,"total_tokens":7}}`)
	})
	usage, err := c.GenerateMetered(t.Context(), harness.Input{Model: modelID, Prompt: "test"}, func(string) error {
		t.Error("refusal emitted")
		return nil
	})
	if !errors.Is(err, incomplete) || usage.InputTokens != 7 || usage.OutputTokens != 0 {
		t.Fatalf("lost charge for input tokens: %v %v", usage, err)
	}
}

func TestMeteredPrematureEOFRejectsEvenCompleteJSON(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", strconv.Itoa(len(completeReceipt)+1))
		io.WriteString(w, completeReceipt)
	})
	usage, err := c.GenerateMetered(t.Context(), harness.Input{Model: modelID, Prompt: "test"}, func(string) error { t.Error("emitted response after disconnect"); return nil })
	if err == nil || usage != (harness.Usage{}) {
		t.Fatalf("premature EOF: %v %v", usage, err)
	}
}

// The response can already be buffered when the user taps Pause. Its usage
// remains verifiable even though no answer may reach the caller.
type cancelOnReceipt struct{ cancel context.CancelFunc }

func (tr cancelOnReceipt) RoundTrip(req *http.Request) (*http.Response, error) {
	req.Body.Close()
	tr.cancel()
	return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(completeReceipt))}, nil
}

func TestMeteredCancelAfterResponseKeepsUsage(t *testing.T) {
	c, err := New("", "", "", "deepseek-flash", func(string) string { return "dummy-DEEPSEEK_API_KEY" })
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c.http.Transport = cancelOnReceipt{cancel: cancel}
	usage, err := c.GenerateMetered(ctx, harness.Input{Model: modelID, Prompt: "test"}, func(string) error {
		t.Error("emitted cancelled answer")
		return nil
	})
	if !errors.Is(err, context.Canceled) || usage.InputTokens != 7 || usage.OutputTokens != 11 {
		t.Fatalf("lost usage for buffered response after cancellation: %v %v", usage, err)
	}
}

func TestMeteredCancelClosesReader(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	disconnected := make(chan struct{})
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		io.WriteString(w, `{"model":"deepseek-flash",`)
		w.(http.Flusher).Flush()
		cancel()
		select {
		case <-r.Context().Done():
			close(disconnected)
		case <-time.After(4 * time.Second):
		}
	})
	usage, err := c.GenerateMetered(ctx, harness.Input{Model: modelID, Prompt: "test"}, func(string) error { t.Error("emitted cancelled answer"); return nil })
	if !errors.Is(err, context.Canceled) || usage != (harness.Usage{}) {
		t.Fatalf("cancelled read: %v %v", usage, err)
	}
	select {
	case <-disconnected:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream still running")
	}
}
