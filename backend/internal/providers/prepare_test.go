package providers

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image/jpeg"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/harness"
)

func TestLocalPreparationIsExplicitBoundedAndSynthetic(t *testing.T) {
	var mu sync.Mutex
	var order []string
	var batches [][]string
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.Header.Get("Authorization") != "" || r.Header.Get("x-goog-api-key") != "" {
			t.Error("unexpected authentication or method")
		}
		var body struct {
			Model    string
			Stream   bool
			Options  map[string]int
			Messages []struct {
				Role, Content string
				Images        [][]byte
			}
			Input    []string
			Truncate *bool
		}
		d := json.NewDecoder(r.Body)
		d.DisallowUnknownFields()
		if d.Decode(&body) != nil {
			t.Error("unexpected input")
			w.WriteHeader(400)
			return
		}
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/api/show":
			if body.Messages != nil || body.Input != nil {
				t.Error("unnecessary inference data")
			}
			io.WriteString(w, `{"model_info":{"local":true},"capabilities":["completion","embedding","vision"]}`)
		case "/api/chat":
			if body.Model != "tiny:1b" || !body.Stream || body.Options["num_predict"] != 32 || len(body.Messages) != 1 ||
				body.Messages[0].Role != "user" || !strings.HasPrefix(body.Messages[0].Content, "本机合成测试。") {
				t.Error("invalid probe")
				w.WriteHeader(400)
				return
			}
			if len(body.Messages[0].Images) > 0 {
				images := body.Messages[0].Images
				config, err := jpeg.DecodeConfig(bytes.NewReader(images[0]))
				if err != nil || len(images) != 1 || config.Width != 256 || config.Height != 192 || len(images[0]) > 8192 {
					t.Error("wrong synthetic image")
				}
				order = append(order, "image")
			} else {
				order = append(order, "text")
			}
			io.WriteString(w, `{"message":{"content":"never print me"},"done_reason":"stop","done":true}`)
		case "/api/embed":
			if body.Model != "rank" || len(body.Input) != 7 || body.Truncate == nil || *body.Truncate || body.Messages != nil {
				t.Error("invalid batch")
			}
			order = append(order, "rank")
			batches = append(batches, body.Input)
			io.WriteString(w, `{"model":"rank","embeddings":[[1,0],[1,0],[0,1],[1,1],[0,1],[1,1],[0,1]]}`)
		default:
			t.Error("unexpected path")
		}
	})
	if _, err := c.PrepareLocal(t.Context()); err == nil {
		t.Fatal("accepted cloud client")
	}
	c.models = []string{"ollama/tiny:1b"}
	first, err := c.PrepareLocal(t.Context())
	if err != nil || first.SyntheticImage || first.Ranking != nil {
		t.Fatal("unexpected default preparation", err)
	}
	if c.ConfigureVision("tiny:1b") != nil || c.ConfigureEmbedding("rank") != nil {
		t.Fatal("configuration")
	}
	report, err := c.PrepareLocal(t.Context())
	if err != nil || !report.SyntheticImage || report.Ranking == nil || report.Ranking.BudgetMS != harness.EmbeddingBudget.Milliseconds() {
		t.Fatal("incomplete report", err)
	}
	summary, _ := json.Marshal(report)
	if bytes.Contains(summary, []byte("never print")) || bytes.Contains(summary, []byte("本机合成")) {
		t.Fatal("diagnostics exposed a prompt or answer")
	}
	mu.Lock()
	defer mu.Unlock()
	if !slices.Equal(order, []string{"text", "image", "rank", "text", "rank"}) || len(batches) != 2 || slices.Equal(batches[0], batches[1]) {
		t.Fatal("probes were skipped, duplicated or reused")
	}
}

func TestLocalPreparationFailsClosed(t *testing.T) {
	for _, scenario := range []string{"remote-rank", "remote-chat", "no-vision", "empty", "truncated", "cancel-during-recheck"} {
		t.Run(scenario, func(t *testing.T) {
			var calls, ranking atomic.Int32
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
				var query struct{ Model string }
				if json.NewDecoder(r.Body).Decode(&query) != nil {
					w.WriteHeader(400)
					return
				}
				switch r.URL.Path {
				case "/api/show":
					if scenario == "remote-rank" && query.Model == "rank" || scenario == "remote-chat" && query.Model == "tiny:1b" {
						io.WriteString(w, `{"remote_model":"external","model_info":{"a":1},"capabilities":["embedding","vision"]}`)
					} else if scenario == "no-vision" {
						io.WriteString(w, `{"model_info":{"a":1},"capabilities":["completion","embedding"]}`)
					} else {
						io.WriteString(w, `{"model_info":{"a":1},"capabilities":["embedding","vision"]}`)
					}
				case "/api/chat":
					calls.Add(1)
					if scenario == "empty" {
						io.WriteString(w, `{"message":{"content":" "},"done":true}`)
						return
					}
					if scenario == "truncated" {
						io.WriteString(w, `{"message":{"content":"partial"},"done":true,"done_reason":"length"}`)
						return
					}
					io.WriteString(w, `{"message":{"content":"complete"},"done":true}`)
				case "/api/embed":
					calls.Add(1)
					if ranking.Add(1) == 2 {
						cancel()
						select {
						case <-r.Context().Done():
						case <-time.After(time.Second):
							t.Error("downstream request not cancelled")
						}
						return
					}
					io.WriteString(w, `{"model":"rank","embeddings":[[1,0],[1,0],[0,1],[1,1],[0,1],[1,1],[0,1]]}`)
				}
			})
			c.models = []string{"ollama/tiny:1b"}
			if c.ConfigureVision("tiny:1b") != nil || c.ConfigureEmbedding("rank") != nil {
				t.Fatal("configuration")
			}
			_, err := c.PrepareLocal(ctx)
			if err == nil {
				t.Fatal("false readiness")
			}
			switch scenario {
			case "empty", "truncated":
				if calls.Load() != 1 {
					t.Fatal("repeated failed probe")
				}
			case "cancel-during-recheck":
				if !errors.Is(err, context.Canceled) || calls.Load() != 4 {
					t.Fatal("cancel did not propagate", err)
				}
			default:
				if calls.Load() != 0 {
					t.Fatal("incompatible model reached inference")
				}
			}
		})
	}
}
