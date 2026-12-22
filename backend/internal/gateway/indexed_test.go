package gateway

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

type ragProbe struct {
	embeddings                     chan []string
	generated                      chan harness.Input
	blocked                        chan struct{}
	release                        chan struct{}
	stallBuild, stallChat, offline atomic.Bool
}

func (p *ragProbe) ModelsForIndex() retrieval.Models {
	return retrieval.Models{Vector: "local/fixture", Reranker: "local/pairs"}
}
func (p *ragProbe) Revision(context.Context) (string, error) { return "fixture", nil }
func (p *ragProbe) Encode(ctx context.Context, rev string, texts []string, allowed func() bool) ([][]float64, error) {
	if !allowed() {
		return nil, retrieval.ErrChanged
	}
	if p.stallBuild.Load() {
		close(p.blocked)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if p.offline.Load() {
		return nil, retrieval.ErrUnavailable
	}
	p.embeddings <- slices.Clone(texts)
	var out [][]float64
	for _, s := range texts {
		if s == "加餐是面包" || s == "半夜想吃点东西" {
			out = append(out, []float64{1, 0})
		} else {
			out = append(out, []float64{0, 1})
		}
	}
	return out, nil
}
func (p *ragProbe) ScorePairs(_ context.Context, rev, question string, texts []string, allowed func() bool) ([]float64, error) {
	if !allowed() {
		return nil, retrieval.ErrChanged
	}
	out := make([]float64, len(texts))
	for j, s := range texts {
		if s == "加餐是面包" && question == "半夜想吃点东西" {
			out[j] = 5
		}
	}
	return out, nil
}
func (p *ragProbe) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	if p.stallChat.Load() {
		close(p.blocked)
		select {
		case <-ctx.Done():
			return harness.Response{}, ctx.Err()
		case <-p.release:
		}
	}
	if in.MemoryAllowed != nil && !in.MemoryAllowed() {
		return harness.Response{}, errors.New("blocked stale disclosure")
	}
	p.generated <- in
	return harness.Response{}, emit("回答")
}

func indexService(t *testing.T) (*client, *ragProbe) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "rag.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	p := &ragProbe{embeddings: make(chan []string, 10), generated: make(chan harness.Input, 10), blocked: make(chan struct{}), release: make(chan struct{})}
	rt := harness.NewLive(db, p, []string{modelid.Flash, modelid.Pro, "ollama/local", "openai/test"})
	rt.UseIndex(p)
	jobs, err := scheduler.NewLocal(db.DB, p, []string{scheduler.Extractive})
	if err != nil {
		t.Fatal(err)
	}
	api, code := New(t.Context(), db, rt)
	api.RegisterAnalysis(jobs)
	c := &client{t: t, api: api}
	t.Cleanup(func() { jobs.Close(); rt.Close(); db.DB.Close() })
	c.call("GET", "/v2/memory-index", nil, 401, nil)
	c.pair(code)
	return c, p
}

func readyIndex(c *client, p *ragProbe) memory.IndexStatus {
	c.t.Helper()
	var info struct {
		Assistant struct {
			Index  bool     `json:"memory_index"`
			Models []string `json:"indexed_models"`
			Legacy string   `json:"embedding_model"`
		} `json:"assistant"`
	}
	c.call("GET", "/v1/info", nil, 200, &info)
	if !info.Assistant.Index || !slices.Equal(info.Assistant.Models, []string{modelid.Flash, modelid.Pro, "ollama/local"}) || info.Assistant.Legacy != "" {
		c.t.Fatal(info)
	}
	c.call("POST", "/v2/memories", memory.Edit{Text: "加餐是面包"}, 200, nil)
	c.call("POST", "/v2/memories", memory.Edit{Text: "早晨去跑步"}, 200, nil)
	var s memory.IndexStatus
	c.call("GET", "/v2/memory-index", nil, 200, &s)
	if s.Ready || len(p.embeddings) != 0 || s.Eligible != 2 || s.Stored != 0 {
		c.t.Fatal(s)
	}
	c.call("POST", "/v2/memory-index/build", map[string]string{"snapshot": s.Snapshot, "url": "invalid"}, 400, nil)
	c.call("POST", "/v2/memory-index/build", map[string]string{"snapshot": strings.Repeat("c", 64)}, 409, nil)
	c.call("POST", "/v2/memory-index/build", map[string]string{"snapshot": s.Snapshot}, 200, &s)
	if !s.Ready || s.Indexed != 2 || len(p.embeddings) != 1 || len(<-p.embeddings) != 2 {
		c.t.Fatal(s)
	}
	return s
}

func TestIndexedChatEndToEndAndSources(t *testing.T) {
	c, p := indexService(t)
	s := readyIndex(c, p)
	cmd := storage.Command{RequestID: storage.ID(), Prompt: "半夜想吃点东西", ModelID: modelid.Flash, UseMemory: true, MemoryIndex: s.Snapshot}
	for n := range 6 {
		bad := cmd
		switch n {
		case 0:
			bad.UseMemory = false
		case 1:
			bad.Temporary = true
		case 2:
			bad.EmbeddingModel = "local/fixture"
		case 3:
			bad.FocusedMemory = true
		case 4:
			bad.MemoryIndex = "unbound"
		case 5:
			bad.ModelID = "openai/test"
		}
		c.call("POST", "/v1/chats", bad, 400, nil)
	}
	rec := c.chat(cmd)
	in := <-p.generated
	if len(rec.RecallSources) != 1 || rec.RecallRoute != "indexed_reranked" || in.MemoryAllowed == nil || !strings.Contains(in.Prompt, "加餐是面包") || strings.Contains(in.Prompt, "跑步") || !slices.Equal(<-p.embeddings, []string{cmd.Prompt}) {
		t.Fatal("bad selection", rec, in.Prompt)
	}
	if again := c.chat(cmd); again.ID != rec.ID || len(p.embeddings) > 0 || len(p.generated) > 0 {
		t.Fatal("attempt replayed")
	}
	cmd.MemoryIndex = ""
	c.call("POST", "/v1/chats", cmd, 409, nil)
	var excerpts []string
	path := "/v2/memory-index/sources/" + rec.ID
	c.call("GET", path, nil, 200, &excerpts)
	if !slices.Equal(excerpts, []string{"加餐是面包"}) || len(p.embeddings) > 0 {
		t.Fatal(excerpts)
	}
	cmd.RequestID = storage.ID()
	cmd.ConversationID = rec.ConversationID
	cmd.UseMemory = false
	c.chat(cmd)
	plain := <-p.generated
	if plain.MemoryAllowed != nil || len(plain.History) != 0 || plain.Prompt != cmd.Prompt || len(p.embeddings) != 0 {
		t.Fatal("permission carried forward", plain.Prompt)
	}
	cmd.UseMemory = true
	cmd.MemoryIndex = s.Snapshot
	cmd.Prompt = "早晨跑步在哪里集合"
	cmd.RequestID = storage.ID()
	refusal := c.chat(cmd)
	if in = <-p.generated; !strings.HasSuffix(refusal.RecallRoute, "_empty") || len(refusal.RecallSources) != 0 || in.MemoryAllowed != nil || !strings.Contains(in.Prompt, "不可猜测") {
		t.Fatal(refusal, in.Prompt)
	}
	p.offline.Store(true)
	cmd.RequestID = storage.ID()
	cmd.Prompt = "加餐"
	if next := c.chat(cmd); next.RecallRoute != "indexed_fallback" || len(next.RecallSources) != 1 {
		t.Fatal(next)
	}
	c.call("POST", "/v2/memory-index/clear", map[string]string{"snapshot": s.Snapshot}, 200, &s)
	if s.Ready || s.Stored != 0 || s.Eligible != 2 {
		t.Fatal(s)
	}
	c.call("GET", path, nil, 409, nil)
}

func TestLookupIsReadOnlyAndUsesOnlyQueryEmbedding(t *testing.T) {
	c, p := indexService(t)
	s := readyIndex(c, p)
	if !s.CanLookup {
		t.Fatal("ready index did not enable human review")
	}
	query := "半夜想吃点东西"
	path := "/v2/memory-index/lookup"
	var out memory.Lookup
	for _, invalid := range []string{"", "  ", strings.Repeat("词", retrieval.MaxQueryRunes+1), "Bearer " + strings.Repeat("x", 18)} {
		c.call("POST", path, map[string]string{"snapshot": s.Snapshot, "q": invalid}, 400, nil)
	}
	c.call("POST", path, map[string]string{"snapshot": s.Snapshot, "q": query, "model": "other"}, 400, nil)
	c.call("POST", path, map[string]string{"snapshot": s.Corpus, "q": query}, 409, nil)
	if len(p.embeddings) != 0 {
		t.Fatal("invalid lookup reached a model")
	}
	c.call("POST", path, map[string]string{"snapshot": s.Snapshot, "q": query}, 200, &out)
	if !out.Semantic || out.Snapshot != s.Snapshot || !slices.Equal(out.Excerpts, []string{"加餐是面包"}) ||
		len(p.embeddings) != 1 || !slices.Equal(<-p.embeddings, []string{query}) {
		t.Fatal("wrong semantic lookup", out)
	}
	p.offline.Store(true)
	c.call("POST", path, map[string]string{"snapshot": s.Snapshot, "q": "跑步"}, 200, &out)
	if out.Semantic || !slices.Equal(out.Excerpts, []string{"早晨去跑步"}) {
		t.Fatal("wrong lexical fallback", out)
	}
	c.call("POST", "/v2/memory-index/clear", map[string]string{"snapshot": s.Snapshot}, 200, nil)
	c.call("POST", path, map[string]string{"snapshot": s.Snapshot, "q": query}, 409, nil)
	for _, table := range []string{"records", "dream_sources"} {
		var n int
		if err := c.api.db.DB.QueryRow("SELECT count(*) FROM " + table).Scan(&n); err != nil || n != 0 || len(p.generated) != 0 {
			t.Fatal("read-only query persisted or generated text", table, err, n)
		}
	}
}

func TestRevokeDoesNotWaitForBlockedIndex(t *testing.T) {
	for _, action := range []string{"build", "lookup"} {
		t.Run(action, func(t *testing.T) { revokeDuringIndexWork(t, action) })
	}
}

func revokeDuringIndexWork(t *testing.T, action string) {
	c, p := indexService(t)
	c.call("POST", "/v2/memories", memory.Edit{Text: "早餐"}, 200, nil)
	var s memory.IndexStatus
	c.call("GET", "/v2/memory-index", nil, 200, &s)
	payload := map[string]string{"snapshot": s.Snapshot}
	if action == "lookup" {
		c.call("POST", "/v2/memory-index/build", payload, 200, &s)
		<-p.embeddings
		payload = map[string]string{"snapshot": s.Snapshot, "q": "早餐"}
	}
	p.stallBuild.Store(true)
	data, _ := json.Marshal(payload)
	req := httptest.NewRequest("POST", "/v2/memory-index/"+action, bytes.NewReader(data))
	req.Header.Set("Authorization", "Bearer "+c.token)
	res := httptest.NewRecorder()
	done := make(chan struct{})
	go func() { defer close(done); c.api.ServeHTTP(res, req) }()
	select {
	case <-p.blocked:
	case <-time.After(2 * time.Second):
		t.Fatal("build did not start")
	}
	start := time.Now()
	c.call("POST", "/v2/device/revoke", map[string]bool{"confirm": true}, 200, nil)
	if time.Since(start) > time.Second {
		t.Fatal("build delayed revocation")
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("inference was not cancelled")
	}
	if res.Code != 401 || len(p.embeddings) > 0 {
		t.Fatal(res.Code)
	}
	c.call("GET", "/v2/memory-index", nil, 401, nil)
}

func TestClearBeforeGenerationPreventsStaleAnswer(t *testing.T) {
	c, p := indexService(t)
	s := readyIndex(c, p)
	p.stallChat.Store(true)
	var rec storage.Record
	cmd := storage.Command{RequestID: storage.ID(), Prompt: "半夜想吃点东西", ModelID: modelid.Flash, UseMemory: true, MemoryIndex: s.Snapshot}
	c.call("POST", "/v1/chats", cmd, 202, &rec)
	select {
	case <-p.blocked:
	case <-time.After(2 * time.Second):
		t.Fatal("did not reach final guard")
	}
	c.call("POST", "/v2/memory-index/clear", map[string]string{"snapshot": s.Snapshot}, 200, nil)
	close(p.release)
	for range 60 {
		c.call("GET", "/v1/chats/"+rec.ID, nil, 200, &rec)
		if rec.Status == "failed" {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if rec.Status != "failed" || len(p.generated) > 0 || len(rec.RecallSources) > 0 {
		t.Fatal("stale evidence", rec)
	}
}
