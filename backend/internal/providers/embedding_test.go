package providers

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"phoneassistant/internal/harness"
)

func TestCheckConsentAfterReadinessBeforeDispatch(t *testing.T) {
	var confirmed, changed atomic.Bool
	var disclosures atomic.Int32
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/show" {
			metadata, _ := io.ReadAll(r.Body)
			if strings.Contains(string(metadata), "not-for-model") {
				t.Error("notes leaked during readiness probe")
			}
			changed.Store(true)
			io.WriteString(w, `{"model_info":{"general.architecture":"test"},"capabilities":["completion"]}`)
			return
		}
		disclosures.Add(1)
	})
	for _, model := range []string{"ollama/tiny:1b", "openai/gpt-test", "gemini/gemini-test", "deepseek/deepseek-flash"} {
		confirmed.Store(false)
		changed.Store(false)
		in := harness.Input{Model: model, Prompt: "not-for-model", MemoryAllowed: func() bool {
			if strings.HasPrefix(model, "ollama/") && !changed.Load() {
				t.Error("checked before model readiness")
			}
			confirmed.Store(true)
			return false
		}}
		_, err := c.Generate(t.Context(), in, func(string) error { return nil })
		if err == nil || !confirmed.Load() || disclosures.Load() != 0 {
			t.Fatal("stale data crossed provider boundary", model)
		}
	}
}

func TestEmbeddingLocalOnlyBoundedAndValidated(t *testing.T) {
	var shows, calls atomic.Int32
	answers := []string{
		`{"model":"lookup","embeddings":[[1,2]]}`,
		`{"model":"lookup","embeddings":[[1,2],[1]]}`,
		`{"model":"lookup","embeddings":[[1,2],[0,0]]}`,
		`{"model":"other","embeddings":[[1,2],[3,4]]}`,
		`{"model":"lookup","embeddings":[[1,2],[1e400,3]]}`,
		`{"model":"lookup","embeddings":[[1,2],[3,4]],"error":"internal"}`,
		`{"model":"lookup","embeddings":[[1,2],[3,4]]} {}`,
		`{"model":"lookup","embeddings":[[1,2],[3,4]]}` + strings.Repeat(" ", 2<<20),
		`{"model":"lookup","embeddings":[[0,3],[3,4]]}`,
	}
	texts := []string{"question", "note"}
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" || r.Header.Get("x-goog-api-key") != "" {
			t.Error("credential on local request")
		}
		switch r.URL.Path {
		case "/api/show":
			data, _ := io.ReadAll(r.Body)
			if string(data) != `{"model":"lookup"}` {
				t.Error("user data in preflight")
			}
			switch shows.Add(1) {
			case 1:
				fmt.Fprint(w, `{"model_info":{"n":2},"remote_model":"external","capabilities":["embedding"]}`)
			case 2:
				fmt.Fprint(w, `{"model_info":{"n":2},"capabilities":["completion"]}`)
			default:
				fmt.Fprint(w, `{"model_info":{"n":2},"capabilities":["embedding"]}`)
			}
		case "/api/embed":
			var b struct {
				Model    string
				Input    []string
				Truncate *bool
			}
			if json.NewDecoder(r.Body).Decode(&b) != nil || b.Truncate == nil || *b.Truncate || b.Model != "lookup" || !slices.Equal(b.Input, texts) {
				t.Error("unbounded input")
			}
			i := int(calls.Add(1)) - 1
			if i >= len(answers) {
				t.Error("unexpected retry")
				return
			}
			fmt.Fprint(w, answers[i])
		default:
			t.Error("wrong URL")
		}
	})
	yes := func() bool { return true }
	run := func() ([][]float64, error) { return c.EmbedLocal(t.Context(), texts, yes) }
	if _, err := run(); err == nil {
		t.Fatal("enabled without flag")
	}
	for _, bad := range []string{"", "../../file", "cloud:1", "m1,m2", "sk-not-a-model", "x y"} {
		if c.ConfigureEmbedding(bad) == nil {
			t.Fatal("accepted", bad)
		}
	}
	if err := c.ConfigureEmbedding("lookup"); err != nil {
		t.Fatal(err)
	}
	if c.EmbeddingModel() != "ollama/lookup" || slices.Contains(c.Background(), c.EmbeddingModel()) || slices.Contains(c.Models(), c.EmbeddingModel()) {
		t.Fatal("embedding configuration changed chat choices")
	}
	for _, bad := range [][]string{{"only one"}, make([]string, 18), {" ", "x"}, {strings.Repeat("x", 3073), "y"}} {
		if _, err := c.EmbedLocal(t.Context(), bad, yes); err == nil {
			t.Fatal("accepted malformed batch")
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := c.EmbedLocal(ctx, texts, yes); err == nil || shows.Load() != 0 {
		t.Fatal("invalid requests reached daemon")
	}
	for range 2 {
		if _, err := run(); err == nil {
			t.Fatal("accepted unverified model")
		}
	}
	if _, err := c.EmbedLocal(t.Context(), texts, func() bool { return false }); err == nil || calls.Load() != 0 {
		t.Fatal("submitted withdrawn notes")
	}
	for i := 0; i < len(answers)-1; i++ {
		if _, err := run(); err == nil {
			t.Fatal("invalid response accepted", i)
		}
	}
	vectors, err := run()
	if err != nil || len(vectors) != 2 || !slices.Equal(vectors[0], []float64{0, 1}) || !slices.Equal(vectors[1], []float64{0.6, 0.8}) {
		t.Fatal("normalization", vectors, err)
	}
}
