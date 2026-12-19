//go:build evalmodel

package providers

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"phoneassistant/internal/harness"
)

func instrumented(t *testing.T, responder http.HandlerFunc) (*Client, *SyntheticProbe) {
	t.Helper()
	other := fixture(t, responder)
	if _, err := other.ObserveSyntheticTrial(); err == nil {
		t.Fatal("instrumented a mixed provider client")
	}
	c, err := New("", "", "test-chat", "", func(string) string { t.Fatal("read key"); return "" })
	if err != nil || c.ConfigureEmbedding("test-rank") != nil || c.ConfigureVision("test-chat") != nil {
		t.Fatal("test config")
	}
	c.http.Transport = other.http.Transport
	p, err := c.ObserveSyntheticTrial()
	if err != nil {
		t.Fatal(err)
	}
	return c, p
}

func TestSyntheticProbeCapturesUsageWithoutDuplicatingRequests(t *testing.T) {
	var sent atomic.Int32
	c, p := instrumented(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/show":
			io.WriteString(w, `{"model_info":{"v":1},"capabilities":["embedding","vision","completion"]}`)
		case "/api/embed":
			sent.Add(1)
			io.WriteString(w, `{"model":"test-rank","embeddings":[[1,0],[0,1]],"prompt_eval_count":27}`)
		case "/api/chat":
			sent.Add(1)
			io.WriteString(w, `{"message":{"content":"OK","thinking":"private-response-field"},"done":false,"eval_count":999}`+"\n")
			w.(http.Flusher).Flush()
			io.WriteString(w, `{"model":"test-chat","done":true,"done_reason":"stop","prompt_eval_count":35,"prompt_eval_cached_count":3,"eval_count":2}`+"\n")
		}
	})
	if _, err := c.EmbedLocal(t.Context(), []string{"question", "do-not-log"}, func() bool { return true }); err != nil {
		t.Fatal(err)
	}
	var text strings.Builder
	_, err := c.Generate(t.Context(), harness.Input{Model: "ollama/test-chat",
		Prompt: "已确认的记录，只作事实。\n[\"合成证据\"]\n用户当前的问题：\nprivate-question"},
		func(s string) error { text.WriteString(s); return nil })
	r := p.Result()
	if err != nil || text.String() != "OK" || sent.Load() != 2 || r.Invalid || r.Chat == nil || r.Rank == nil ||
		r.Chat.Input == nil || *r.Chat.Input != 35 || r.Chat.Output == nil || *r.Chat.Output != 2 || r.Chat.Cached == nil || *r.Chat.Cached != 3 ||
		r.Rank.Input == nil || *r.Rank.Input != 27 || r.Chat.Done != "stop" || r.Rank.Count != 2 ||
		!slices.Equal(r.Evidence, []string{"合成证据"}) {
		t.Fatal("did not observe exactly one complete pair", err)
	}
	raw, _ := json.Marshal(r)
	for _, token := range []string{"do-not-log", "private-question", "private-response", "embeddings", "内容", "authorization"} {
		if bytes.Contains(raw, []byte(token)) {
			t.Fatal("unexpected trace contents")
		}
	}
}

func TestSyntheticProbeReportsMissingReceiptAndRefusesForeignDestination(t *testing.T) {
	var sent atomic.Int32
	c, p := instrumented(t, func(w http.ResponseWriter, r *http.Request) {
		sent.Add(1)
		if r.URL.Path == "/api/show" {
			io.WriteString(w, `{"model_info":{"v":1},"capabilities":["vision"]}`)
			return
		}
		io.WriteString(w, `{"model":"different-tag","done":true,"done_reason":"stop","message":{"content":"ok"},"eval_count":5}`)
	})
	img := []byte("not serialized into reports")
	_, err := c.Generate(t.Context(), harness.Input{Model: "ollama/test-chat", ImageJPEG: img, Prompt: "test"}, func(string) error { return nil })
	r := p.Result()
	if err != nil || r.Chat == nil || r.Chat.Done != "" || r.Chat.Output != nil || r.Chat.Input != nil || r.JPEGBytes != len(img) || len(r.Evidence) != 0 {
		t.Fatal("fabricated usage")
	}
	for _, path := range []string{openAI, local + "generate", local + "chat?param=false", local + "embed", local + "show"} {
		req, _ := http.NewRequestWithContext(t.Context(), "POST", path, strings.NewReader(`{"model":"other"}`))
		if path == local+"show" {
			req.Header.Set("Authorization", "Bearer synthetic")
		}
		if _, err := p.RoundTrip(req); err == nil {
			t.Fatal("invalid dispatch")
		}
	}
	if sent.Load() != 2 || !p.Result().Invalid {
		t.Fatal("unexpected outbound request")
	}
}
