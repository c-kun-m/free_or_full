package providers

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/harness"
)

// Rewrite only the transport in tests, preserving headers, body, path,
// redirect policy and context. No production request can reach an external host.
type loopback struct {
	target *url.URL
	tr     http.RoundTripper
}

func (l loopback) RoundTrip(req *http.Request) (*http.Response, error) {
	copy := req.Clone(req.Context())
	copy.URL.Scheme = l.target.Scheme
	copy.URL.Host = l.target.Host
	return l.tr.RoundTrip(copy)
}
func fixture(t *testing.T, handler http.HandlerFunc) *Client {
	t.Helper()
	srv := httptest.NewTLSServer(handler)
	t.Cleanup(srv.Close)
	u, err := url.Parse(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	c, err := New("gpt-test", "gemini-test", "tiny:1b", "deepseek-flash", func(key string) string { return "dummy-" + key })
	if err != nil {
		t.Fatal(err)
	}
	c.http.Transport = loopback{u, srv.Client().Transport}
	return c
}

func TestDeepSeekIsExplicitChatOnly(t *testing.T) {
	if _, err := New("", "", "", "deepseek-flash", func(string) string { return "" }); err == nil {
		t.Fatal("missing key accepted")
	}
	c, err := New("", "", "", "deepseek-flash", func(key string) string {
		if key != "DEEPSEEK_API_KEY" {
			t.Fatal("unrequested credential")
		}
		return "dummy"
	})
	if err != nil || !slices.Equal(c.Background(), []string{"builtin/extractive"}) || !slices.Equal(c.Models(), []string{"deepseek/deepseek-flash"}) {
		t.Fatal("unexpected routing", err)
	}
}

func TestStreamingProtocols(t *testing.T) {
	var calls atomic.Int32
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		if r.Method != "POST" || json.Unmarshal(raw, &body) != nil || strings.Contains(string(raw), "dummy-") {
			t.Error("invalid request")
		}
		auth, google := r.Header.Get("Authorization"), r.Header.Get("x-goog-api-key")
		switch r.URL.RequestURI() {
		case "/chat/completions":
			if auth != "Bearer dummy-DEEPSEEK_API_KEY" || google != "" || body["model"] != "deepseek-flash" || body["stream"] != true || body["max_tokens"] != float64(maxTokens) || !strings.Contains(string(raw), `"type":"disabled"`) {
				t.Error("incorrect DeepSeek request")
			}
			io.WriteString(w, `: keep-alive

data: {"choices":[{"delta":{"reasoning_content":"hidden","content":"你好"},"finish_reason":null}]}

data: {"choices":[{"delta":{"content":"世界"},"finish_reason":"stop"}]}

data: [DONE]

`)
		case "/v1/responses":
			if auth != "Bearer dummy-OPENAI_API_KEY" || google != "" || body["model"] != "gpt-test" || body["store"] != false || body["stream"] != true || body["max_output_tokens"] != float64(maxTokens) || !strings.Contains(string(raw), `"role":"assistant"`) {
				t.Error("incorrect OpenAI request")
			}
			io.WriteString(w, `: ping

event: response.output_text.delta
data: {"type":"response.output_text.delta","delta":"你好"}

data: {"type":"response.reasoning_text.delta","delta":"secret"}

data: {"type":"response.output_text.delta",
data: "delta":"世界"}

data: {"type":"response.completed"}

`)
		case "/v1beta/models/gemini-test:streamGenerateContent?alt=sse":
			if auth != "" || google != "dummy-GEMINI_API_KEY" || !strings.Contains(string(raw), `"role":"model"`) || !strings.Contains(string(raw), `"maxOutputTokens":2048`) {
				t.Error("incorrect Gemini request")
			}
			io.WriteString(w, `data: {"candidates":[{"content":{"parts":[{"text":"secret","thought":true},{"text":"你好"}]}}]}

data: {"candidates":[{"content":{"parts":[{"text":"世界"}]},"finishReason":"STOP"}]}

`)
		case "/api/show":
			if auth != "" || google != "" || len(body) != 1 || body["model"] != "tiny:1b" {
				t.Error("local preflight leaked data")
			}
			io.WriteString(w, `{"model_info":{"general.architecture":"local"}}`)
		case "/api/chat":
			if auth != "" || google != "" || body["model"] != "tiny:1b" || !strings.Contains(string(raw), `"num_predict":2048`) {
				t.Error("incorrect local request")
			}
			io.WriteString(w, `{"message":{"thinking":"secret","content":"你好"},"done":false}
{"message":{"content":"世界"},"done":true,"done_reason":"stop"}
`)
		default:
			t.Errorf("unexpected path %q", r.URL.Path)
		}
	})
	if !slices.Equal(c.Background(), []string{"ollama/tiny:1b"}) {
		t.Fatal("unexpected background model")
	}
	for _, id := range c.Models() {
		var text strings.Builder
		in := harness.Input{Model: id, Prompt: "问题", History: []harness.Message{{Role: "user", Content: "1"}, {Role: "assistant", Content: "2"}}}
		_, err := c.Generate(t.Context(), in, func(part string) error { text.WriteString(part); return nil })
		if err != nil || text.String() != "你好世界" {
			t.Fatalf("%s: %v %q", id, err, text.String())
		}
	}
	if calls.Load() != 5 {
		t.Fatal(calls.Load())
	}
}

func TestRejectRedirectRemoteModelAndUnsafeConfig(t *testing.T) {
	for _, name := range []string{"a,b,a", "../a", "foo:cloud", "tiny-cloud", "a?b", "a\nb"} {
		if _, err := New("", "", name, "", nil); err == nil {
			t.Errorf("accepted %q", name)
		}
	}
	if _, err := New("gpt", "", "", "", func(string) string { return "" }); err == nil {
		t.Error("missing credential")
	}
	if _, err := New("", "", "tiny", "", func(string) string { t.Fatal("unexpected environment read"); return "" }); err != nil {
		t.Fatal(err)
	}
	var calls atomic.Int32
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		switch r.URL.Path {
		case "/chat/completions":
			http.Error(w, "dummy-SECRET", 402)
		case "/api/show":
			io.WriteString(w, `{"remote_host":"https://example.invalid","model_info":{"arch":"test"}}`)
		case "/v1/responses":
			http.Redirect(w, r, "/redirected", 307)
		case "/v1beta/models/gemini-test:streamGenerateContent":
			http.Error(w, "dummy-SECRET", 401)
		default:
			t.Error("followed redirect or called remote model")
		}
	})
	for _, id := range append(c.Models(), "openai/arbitrary") {
		_, err := c.Generate(t.Context(), harness.Input{Model: id, Prompt: "hello"}, func(string) error { t.Error("unexpected output"); return nil })
		if err == nil || strings.Contains(err.Error(), "dummy-") {
			t.Fatal(err)
		}
	}
	if calls.Load() != 4 {
		t.Fatal(calls.Load())
	}
}

func TestTruncatedResponsesAndInterruptedConsumer(t *testing.T) {
	for _, input := range []struct{ kind, stream string }{
		{"openai", "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\r\n\r\n"},
		{"openai", "data: {\"type\":\"response.incomplete\"}\n\n"},
		{"gemini", "data: {\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}\n\n"},
		{"ollama", `{"done":true,"done_reason":"length"}`},
		{"ollama", `{"done":true}`},
		{"deepseek", "data: [DONE]\n\n"},
		{"deepseek", "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":\"length\"}]}\n\n"},
		{"openai", "data: broken\n\n"},
	} {
		if readStream(strings.NewReader(input.stream), input.kind, func(string) error { return nil }) == nil {
			t.Fatal("accepted truncated reply")
		}
	}
	if err := readStream(strings.NewReader(`{"message":{"content":"x"},"done":true}`), "ollama", func(string) error { return context.Canceled }); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}

func TestCancelStopsNetworkReader(t *testing.T) {
	disconnected := make(chan struct{})
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		io.WriteString(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"first\"}\n\n")
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
			close(disconnected)
		case <-time.After(4 * time.Second):
		}
	})
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	_, err := c.Generate(ctx, harness.Input{Model: "openai/gpt-test", Prompt: "test"}, func(string) error { cancel(); return nil })
	if !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	select {
	case <-disconnected:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream not cancelled")
	}
}
