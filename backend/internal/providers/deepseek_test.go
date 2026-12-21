package providers

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/modelid"
)

func TestSelectedDeepSeekCredentials(t *testing.T) {
	for _, tc := range []struct{ standard, alias, want string }{{"  primary  ", "alias", "primary"}, {" ", "  alias  ", "alias"}, {"", "", ""}} {
		c, err := New("", "", "", modelid.DefaultDeepSeek, func(key string) string {
			switch key {
			case "DEEPSEEK_API_KEY":
				return tc.standard
			case "ds-apikey":
				if tc.want == "primary" {
					t.Fatal("unnecessary fallback lookup")
				}
				return tc.alias
			default:
				t.Fatal("unrelated provider credential")
			}
			return ""
		})
		if tc.want == "" {
			if err == nil {
				t.Fatal("accepted missing credential")
			}
			continue
		}
		if err != nil || c.deepSeekKey != tc.want || !slices.Equal(c.Background(), []string{"builtin/extractive"}) || len(c.VisionModels()) != 0 {
			t.Fatal("unexpected default routing or credential resolution")
		}
	}
	if _, err := New("", "", "local", "", func(string) string { t.Fatal("read cloud credential for local chat"); return "" }); err != nil {
		t.Fatal(err)
	}
}

func TestFlashImagesAndProReasoning(t *testing.T) {
	var calls atomic.Int32
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		data, _ := io.ReadAll(r.Body)
		var input struct {
			Model    string
			Thinking struct{ Type string }
			Effort   string `json:"reasoning_effort"`
			Stream   bool
			Limit    int `json:"max_tokens"`
			Options  struct {
				Usage bool `json:"include_usage"`
			} `json:"stream_options"`
			Messages []struct {
				Role    string
				Content json.RawMessage
			}
		}
		if json.Unmarshal(data, &input) != nil || !input.Options.Usage || !input.Stream || input.Limit != 2048 ||
			r.URL.Path != "/chat/completions" || len(input.Messages) != 1 || input.Messages[0].Role != "user" {
			t.Error("incorrect request contract")
			return
		}
		switch input.Model {
		case modelid.ProName:
			if input.Thinking.Type != "enabled" || input.Effort != "low" || string(input.Messages[0].Content) != `"ask"` {
				t.Error("incorrect Pro options")
			}
		case modelid.FlashName:
			var parts []struct {
				Type, Text string
				Image      struct{ URL string } `json:"image_url"`
			}
			if input.Thinking.Type != "disabled" || input.Effort != "" ||
				json.Unmarshal(input.Messages[0].Content, &parts) != nil || len(parts) != 2 || parts[0].Type != "text" ||
				parts[0].Text != "ask" || parts[1].Type != "image_url" || parts[1].Image.URL != "data:image/jpeg;base64,AQID" {
				t.Error("incorrect single-image payload")
			}
		default:
			t.Error("unexpected model")
		}
		fmt.Fprintf(w, "data: "+`{"choices":[{"delta":{"reasoning_content":"do not display"}}]}`+"\n\n")
		fmt.Fprintf(w, "data: "+`{"model":%q,"error":null,"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":12,"total_tokens":23}}`+"\n\ndata: [DONE]\n\n", input.Model)
	})
	c.models = append(c.models, modelid.Pro)
	image := harness.Input{Model: modelid.Flash, Prompt: "ask", ImageJPEG: []byte{1, 2, 3}}
	reject := func(in harness.Input) {
		t.Helper()
		if _, err := c.Generate(t.Context(), in, func(string) error { return nil }); !errors.Is(err, harness.ErrInvalid) {
			t.Fatal("unexpected photo dispatch", err)
		}
	}
	reject(image)
	if err := c.EnableDeepSeekVision(); err != nil {
		t.Fatal(err)
	}
	bad := image
	bad.Model = modelid.Pro
	reject(bad)
	bad = image
	bad.History = []harness.Message{{Role: "assistant", Content: "private"}}
	reject(bad)
	bad = image
	bad.MemoryAllowed = func() bool { return true }
	reject(bad)
	bad = image
	bad.ToolResult = "private"
	reject(bad)
	for _, in := range []harness.Input{image, {Model: modelid.Pro, Prompt: "ask"}} {
		var usage []harness.Usage
		in.ReportUsage = func(u harness.Usage) { usage = append(usage, u) }
		var text strings.Builder
		_, err := c.Generate(t.Context(), in, func(delta string) error { text.WriteString(delta); return nil })
		if err != nil || text.String() != "ok" || len(usage) != 1 || usage[0].InputTokens != 11 || usage[0].OutputTokens != 12 {
			t.Fatal("incorrect visible text or usage", err)
		}
	}
	if calls.Load() != 2 {
		t.Fatal("implicit retry or permission bypass")
	}
}

func TestDeepSeekUsageOnlyOnVerifiedFinalResponse(t *testing.T) {
	stop := `{"model":"deepseek-flash","choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":12,"total_tokens":23}}`
	length := strings.ReplaceAll(strings.ReplaceAll(stop, `"stop"`, `"length"`), `"content":"ok"`, `"reasoning_content":"internal"`)
	done := "data: [DONE]\n\n"
	for _, tc := range []struct {
		label, event, suffix string
		expectError, usage   bool
	}{
		{"valid", stop, done, false, true},
		{"length", length, done, true, true},
		{"wrong-model", strings.Replace(stop, "deepseek-flash", "different", 1), done, false, false},
		{"bad-sum", strings.Replace(stop, "23", "24", 1), done, false, false},
		{"bad-count", strings.Replace(stop, `"completion_tokens":12`, `"completion_tokens":null`, 1), done, false, false},
		{"incomplete", stop, "", true, false},
		{"extra-frame", stop, "data: {}\n\n" + done, true, false},
		{"error-frame", strings.Replace(stop, `"choices"`, `"error":{"message":"sensitive"},"choices"`, 1), done, true, false},
	} {
		t.Run(tc.label, func(t *testing.T) {
			c := fixture(t, func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "data: "+tc.event+"\n\n"+tc.suffix) })
			seen := 0
			var visible strings.Builder
			_, err := c.Generate(t.Context(), harness.Input{Model: modelid.Flash, Prompt: "ask", ReportUsage: func(u harness.Usage) { seen++ }}, func(s string) error { visible.WriteString(s); return nil })
			if (err != nil) != tc.expectError || (seen == 1) != tc.usage || seen > 1 || strings.Contains(visible.String(), "internal") {
				t.Fatal("unexpected usage or result", err, seen)
			}
			if tc.label == "length" && !errors.Is(err, outputLimit) {
				t.Fatal("missing actionable limit error")
			}
		})
	}
}
