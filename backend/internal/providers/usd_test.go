package providers

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
)

const openUsage = `{"model":"gpt-5-nano-2025-08-07","status":"completed","service_tier":"default","error":null,
"usage":{"input_tokens":40,"output_tokens":20,"total_tokens":60,"output_tokens_details":{"reasoning_tokens":8}},
"output":[{"type":"reasoning","content":[{"type":"reasoning_text","text":"hidden"}]},{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"整理完成"}]}]}`
const googleUsage = `{"modelVersion":"gemini-3.1-flash-lite","usageMetadata":{"promptTokenCount":40,"candidatesTokenCount":12,"thoughtsTokenCount":8,"totalTokenCount":60,"serviceTier":"standard"},"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":[{"thought":true,"text":"hidden"},{"text":"整理完成"}]}}]}`

func TestUSDTextRequestsAreBoundedAndReceiptIncludesThinking(t *testing.T) {
	for _, id := range []string{budget.GPTNano, budget.GPTMini, budget.GeminiLite} {
		t.Run(id, func(t *testing.T) {
			var calls atomic.Int32
			_, model, _ := strings.Cut(id, "/")
			c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				var got map[string]any
				if r.Method != "POST" || json.NewDecoder(r.Body).Decode(&got) != nil {
					t.Error("bad request")
				}
				if id == budget.GeminiLite {
					if r.Host != "generativelanguage.googleapis.com" || r.URL.RequestURI() != "/v1beta/models/"+model+":generateContent" ||
						r.Header.Get("Authorization") != "" || r.Header.Get("x-goog-api-key") != "dummy-GEMINI_API_KEY" {
						t.Error("Gemini authentication or path")
					}
					want := map[string]any{"contents": []any{map[string]any{"role": "user", "parts": []any{map[string]any{"text": "整理"}}}},
						"generationConfig": map[string]any{"maxOutputTokens": float64(1024), "candidateCount": float64(1)}}
					if !reflect.DeepEqual(got, want) {
						t.Error("unexpected Gemini request")
					}
					io.WriteString(w, googleUsage)
				} else {
					if r.Host != "api.openai.com" || r.URL.RequestURI() != "/v1/responses" || r.Header.Get("x-goog-api-key") != "" || r.Header.Get("Authorization") != "Bearer dummy-OPENAI_API_KEY" {
						t.Error("OpenAI authentication or path")
					}
					want := map[string]any{"model": model, "store": false, "stream": false, "service_tier": "default", "input": "整理", "max_output_tokens": float64(1024), "reasoning": map[string]any{"effort": "low"}}
					if !reflect.DeepEqual(got, want) {
						t.Error("unexpected OpenAI request")
					}
					io.WriteString(w, strings.Replace(openUsage, "gpt-5-nano-2025-08-07", model, 1))
				}
			})
			c.models = append(c.models, id)
			var answer string
			u, err := c.GenerateMetered(t.Context(), harness.Input{Model: id, Prompt: "整理"}, func(s string) error { answer += s; return nil })
			if err != nil || answer != "整理完成" || u.InputTokens != 40 || u.OutputTokens != 20 || calls.Load() != 1 {
				t.Fatal(err, answer, u, calls.Load())
			}
		})
	}
}
func TestUSDReceiptsFailClosed(t *testing.T) {
	for _, tc := range []struct {
		before, after string
		gemini, known bool
	}{
		{"-nano-", "-pro-", false, false}, {"default", "priority", false, false}, {`"output_tokens":20,`, "", false, false},
		{`"reasoning_tokens":8`, `"reasoning_tokens":21`, false, false},
		{"60", "61", false, false}, {"completed", "incomplete", false, true},
		{"message", "web_search_call", false, false}, {"output_text", "refusal", false, true},
		{"flash-lite", "pro", true, false}, {"standard", "priority", true, false}, {"60", "52", true, false},
		{`"thoughtsTokenCount":8`, `"thoughtsTokenCount":-1`, true, false},
		{`"promptTokenCount":40`, `"promptTokenCount":40,"toolUsePromptTokenCount":2`, true, false},
		{`"text":"整理完成"`, `"functionCall":{"name":"test"}`, true, false},
		{"STOP", "MAX_TOKENS", true, true}, {"整理完成", "dummy-OPENAI_API_KEY", true, true},
	} {
		raw, id := openUsage, budget.GPTNano
		if tc.gemini {
			raw, id = googleUsage, budget.GeminiLite
		}
		reply := strings.Replace(raw, tc.before, tc.after, 1)
		if raw == reply {
			t.Fatal("test input mismatch", tc.before)
		}
		c := fixture(t, func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, reply) })
		c.models = append(c.models, id)
		u, err := c.GenerateMetered(t.Context(), harness.Input{Model: id, Prompt: "整理"}, func(string) error { t.Error("invalid answer published"); return nil })
		if err == nil || (u.InputTokens != 0) != tc.known || strings.Contains(err.Error(), "dummy-") {
			t.Errorf("case %s: %v %v", tc.before, u, err)
		}
	}
}

func TestUSDBeforeDispatchCancellationAndBoundaries(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) { t.Error("unexpected request") })
	c.models = append(c.models, budget.GPTMini, budget.GeminiLite)
	emit := func(string) error { t.Fatal("unexpected emit"); return nil }
	for _, in := range []harness.Input{
		{Model: budget.GPTNano, Prompt: "absent"},
		{Model: budget.GPTMini, Prompt: "test", ToolResult: "untrusted"},
		{Model: budget.GeminiLite, Prompt: "test", History: []harness.Message{{Role: "assistant", Content: "other chat"}}},
		{Model: budget.GPTMini, Prompt: strings.Repeat("a", 24001)},
	} {
		if _, err := c.GenerateMetered(t.Context(), in, emit); !errors.Is(err, harness.ErrInvalid) {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := c.GenerateMetered(ctx, harness.Input{Model: budget.GeminiLite, Prompt: "test"}, emit); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}
