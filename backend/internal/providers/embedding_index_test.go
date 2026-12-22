package providers

import (
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"

	"phoneassistant/internal/retrieval"
)

func TestIndexedBindDigestAndGuard(t *testing.T) {
	digest := strings.Repeat("a3", 32)
	var swapped atomic.Bool
	var received atomic.Int32
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" || r.Header.Get("x-goog-api-key") != "" {
			t.Error("cloud credentials on local route")
		}
		switch r.URL.Path {
		case "/api/tags":
			if r.Method != "GET" || r.ContentLength != 0 || r.URL.RawQuery != "" {
				t.Error("bad local lookup")
			}
			rev := digest
			if swapped.Load() {
				rev = strings.Repeat("a4", 32)
			}
			fmt.Fprintf(w, `{"models":[{"name":"bge-m3:latest","model":"bge-m3:latest","digest":"%s"}]}`, rev)
		case "/api/show":
			fmt.Fprint(w, `{"model_info":{"n":2},"capabilities":["embedding"]}`)
		case "/api/embed":
			if received.Add(1) > 1 {
				swapped.Store(true)
			}
			fmt.Fprint(w, `{"model":"bge-m3","embeddings":[[1,0]]}`)
		default:
			t.Error("unexpected route")
		}
	})
	if _, err := c.Revision(t.Context()); err == nil {
		t.Fatal("no embedding model")
	}
	if err := c.ConfigureEmbedding("bge-m3"); err != nil {
		t.Fatal(err)
	}
	rev, err := c.Revision(t.Context())
	if err != nil || rev != digest {
		t.Fatal("revision", err)
	}
	embed := func(allowed bool) error {
		_, err := c.Encode(t.Context(), rev, []string{"one"}, func() bool { return allowed })
		return err
	}
	if !errors.Is(embed(false), retrieval.ErrChanged) || received.Load() != 0 {
		t.Fatal("consent ignored")
	}
	if err = embed(true); err != nil {
		t.Fatal(err)
	}
	if embed(true) == nil || embed(true) == nil || received.Load() != 2 {
		t.Fatal("accepted mutable alias")
	}
}

func TestIndexedRejectAmbiguousTags(t *testing.T) {
	entry := `{"name":"doc:latest","digest":"` + strings.Repeat("a", 64) + `"}`
	for _, raw := range []string{"", entry + "," + entry, strings.Replace(entry, "doc:latest", "doc:3", 1), strings.Replace(entry, "aaa", "qqq", 1),
		strings.Replace(entry, `"name"`, `"remote_host":"host","name"`, 1), strings.Replace(entry, `"name"`, `"model":"other","name"`, 1)} {
		c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/api/tags" {
				t.Error("sent prompt before checking tag")
			}
			fmt.Fprint(w, `{"models":[`+raw+`]}`)
		})
		if err := c.ConfigureEmbedding("doc"); err != nil {
			t.Fatal(err)
		}
		if _, err := c.Revision(t.Context()); err == nil {
			t.Fatal("accepted bad or ambiguous version")
		}
	}
}
