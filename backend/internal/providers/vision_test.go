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

func TestVisionGatesLocalImages(t *testing.T) {
	var probes, deliveries atomic.Int32
	const id = "ollama/tiny:1b"
	img := []byte{1, 2, 3, 4}
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" || r.Header.Get("x-goog-api-key") != "" {
			t.Error("shared cloud credential")
		}
		switch r.URL.Path {
		case "/api/show":
			raw, _ := io.ReadAll(r.Body)
			if string(raw) != `{"model":"tiny:1b"}` {
				t.Error("probe must not include user content")
			}
			switch probes.Add(1) {
			case 1:
				io.WriteString(w, `{"model_info":{"size":2},"capabilities":["vision"],"remote_host":"elsewhere"}`)
			case 2:
				io.WriteString(w, `{"model_info":{"size":2},"capabilities":["completion"]}`)
			case 3:
				io.WriteString(w, `{"model_info":{"size":2},"capabilities":["vision"]} {}`)
			default:
				io.WriteString(w, `{"model_info":{"size":2},"capabilities":["vision"]}`)
			}
		case "/api/chat":
			deliveries.Add(1)
			var p struct {
				Model    string
				Messages []struct {
					Role, Content string
					Images        [][]byte
				}
				Stream bool
			}
			if json.NewDecoder(r.Body).Decode(&p) != nil || p.Model != "tiny:1b" || !p.Stream || len(p.Messages) != 1 ||
				p.Messages[0].Content != "what?" || p.Messages[0].Role != "user" || len(p.Messages[0].Images) != 1 ||
				!bytes.Equal(p.Messages[0].Images[0], img) {
				t.Error("bad local image request")
			}
			io.WriteString(w, `{"message":{"content":"a cup"},"done":true}`)
		default:
			t.Error("unexpected endpoint")
		}
	})
	run := func(in harness.Input) error {
		var s strings.Builder
		_, err := c.Generate(t.Context(), in, func(delta string) error { s.WriteString(delta); return nil })
		if err == nil && s.String() != "a cup" {
			t.Error("missing answer")
		}
		return err
	}
	req := harness.Input{Model: id, Prompt: "what?", ImageJPEG: img}
	if run(req) == nil {
		t.Fatal("vision enabled by default")
	}
	for _, bad := range []string{"tiny:1b,", "tiny:1b,tiny:1b", "missing", "gpt-test", "tiny:cloud"} {
		if c.ConfigureVision(bad) == nil {
			t.Fatal("accepted invalid vision config", bad)
		}
	}
	if err := c.ConfigureVision("tiny:1b"); err != nil {
		t.Fatal(err)
	}
	c.VisionModels()[0] = "changed"
	if !slices.Equal(c.VisionModels(), []string{id}) {
		t.Fatal("mutable config")
	}
	for _, model := range c.Models() {
		if model == id {
			continue
		}
		r := req
		r.Model = model
		if run(r) == nil {
			t.Fatal("cloud model received image")
		}
		if _, err := c.GenerateMetered(t.Context(), r, func(string) error { return nil }); err == nil {
			t.Fatal("metered vision")
		}
	}
	history := req
	history.History = []harness.Message{{Role: "user", Content: "previous"}}
	if run(history) == nil || probes.Load() != 0 {
		t.Fatal("bad requests reached upstream")
	}
	for range 3 {
		if run(req) == nil || deliveries.Load() != 0 {
			t.Fatal("unverified model received a photo")
		}
	}
	if err := run(req); err != nil || deliveries.Load() != 1 {
		t.Fatal(err)
	}
}
