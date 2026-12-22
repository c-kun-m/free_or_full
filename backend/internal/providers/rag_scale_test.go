//go:build evalmodel

package providers

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/storage"
)

// Each run uses the same review questions and the same 84 original notes.
// Distractors have deterministic sizes. Only the evaluator reads labels.
func TestRAGScale(t *testing.T) {
	if os.Getenv("PA_RAG_SCALE") != "yes" || os.Getenv("PA_RAG_MODE") != "local" {
		t.Skip("use scripts/eval_rag_scale.py with an isolated offline worker")
	}
	now := benchclock.New()
	start := now()
	encoder := auditEncoder(t)
	loaded := (now() - start) / 1000
	revision, err := encoder.Revision(t.Context())
	if err != nil || len(revision) != 64 {
		t.Fatal("model revision")
	}
	trialLog(t, map[string]any{"id": "setup", "revision": revision, "load_ms": loaded})
	g := ragGroups(t, "fresh")[0]
	for _, cfg := range []struct{ size, width int }{{84, 0}, {1407, 24}, {4096, 24}, {4096, 224}} {
		name := fmt.Sprintf("%d-%d", cfg.size, cfg.width)
		t.Run(name, func(t *testing.T) {
			p := &ragAudit{Encoder: encoder, now: now}
			measureScale(t, name, g, p, cfg.size, cfg.width)
		})
	}
}

func scaleBytes(t *testing.T, db *sql.DB) int64 {
	t.Helper()
	var bytes int64
	err := db.QueryRow(`SELECT (page_count - freelist_count)*page_size FROM pragma_page_count(),pragma_freelist_count(),pragma_page_size()`).Scan(&bytes)
	if err != nil {
		t.Fatal(err)
	}
	return bytes
}

func scaleNotes(g auditGroup, count, width int) []string {
	texts := slices.Clone(g.notes)
	padding := strings.Repeat("。傍晚沿河道步行，风吹芦苇，沿途看见白鹭和水鸟。记下天气与路线，天色渐暗时原路返回", 7)
	for len(texts) < count {
		text := fmt.Sprintf("日常散步笔记第%04d条%s", len(texts), padding)
		texts = append(texts, string([]rune(text)[:width]))
	}
	return texts
}

func measureScale(t *testing.T, name string, g auditGroup, p *ragAudit, count, width int) {
	t.Helper()
	texts := scaleNotes(g, count, width)
	db, err := storage.Open(filepath.Join(t.TempDir(), "scale.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('phone','synthetic',x'11')"); err != nil {
		t.Fatal(err)
	}
	m, err := memory.Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	positions := map[string]int{}
	var last memory.Entry
	for j, text := range texts {
		if _, exists := positions[text]; exists || utf8.RuneCountInString(text) > retrieval.MaxRunes {
			t.Fatal("invalid fixture")
		}
		last, err = m.Save("phone", "", memory.Edit{Text: text})
		if err != nil || last.Text != text || last.Contested || last.State != "confirmed" {
			t.Fatal("fixture rejected", err)
		}
		positions[text] = j
	}
	rt := harness.NewLive(db, p, []string{modelid.Flash})
	rt.UseIndex(p)
	defer rt.Close()
	idx := rt.MemoryIndex()
	ctx := t.Context()
	before := scaleBytes(t, db.DB)
	start := p.now()
	s, err := idx.Status(ctx, "phone")
	if err != nil || s.Eligible != count || s.Passages != count || s.Indexed != 0 || s.Overflow {
		t.Fatal("initial status", err)
	}
	var batches []float64
	for !s.Ready {
		prev := s
		b := p.now()
		s, err = idx.Build(ctx, "phone", prev.Snapshot)
		batches = append(batches, (p.now()-b)/1000)
		if err != nil || s.Indexed != min(prev.Indexed+memory.BuildLimit, count) || s.Corpus != prev.Corpus {
			t.Fatal("index failed", s.Indexed, err)
		}
	}
	built := (p.now() - start) / 1000
	delta := scaleBytes(t, db.DB) - before
	var bytes int64
	if err = db.DB.QueryRow("SELECT sum(length(data)) FROM memory_vectors WHERE owner='phone'").Scan(&bytes); err != nil {
		t.Fatal(err)
	}
	start = p.now()
	again, err := idx.Build(ctx, "phone", s.Snapshot)
	refresh := (p.now() - start) / 1000
	if err != nil || again != s || p.documents != count || !s.CanLookup {
		t.Fatal("repeated embedding or wrong corpus", err)
	}
	trialLog(t, map[string]any{"id": "build", "name": name, "documents": p.documents, "batches": p.batches, "times": batches,
		"bytes": bytes, "db_delta": delta, "build_ms": built, "refresh_ms": refresh})
	for n, q := range g.questions {
		// Alternate to avoid systematically warming SQLite for one arm.
		var preview scalePreview
		if n%2 == 0 {
			preview = lookupScale(t, ctx, p, idx, s.Snapshot, q.Query, positions)
		}
		cmd := storage.Command{RequestID: storage.ID(), Prompt: q.Query, ModelID: modelid.Flash, UseMemory: true, MemoryIndex: s.Snapshot}
		rec, seen, ms := p.turn(t, db, rt, cmd)
		refs, chars := evidencePositions(t, seen.prompt, q.Query, positions)
		if len(refs) != len(rec.RecallSources) || seen.queries != 1 || !strings.HasPrefix(rec.RecallRoute, "indexed_") || strings.Contains(rec.RecallRoute, "fallback") {
			t.Fatal("retrieval changed", q.ID)
		}
		if n%2 == 1 {
			preview = lookupScale(t, ctx, p, idx, s.Snapshot, q.Query, positions)
		}
		trialLog(t, map[string]any{"id": q.ID, "name": name, "ms": ms, "chars": chars, "checks": seen.checks, "calls": seen.calls, "pairs": seen.pairs,
			"pair_count": len(seen.inputs), "pair_ms": seen.pairMS, "query_ms": seen.embedMS, "queries": seen.queries,
			"route": rec.RecallRoute, "refs": refs, "preview": preview})
	}
	if p.documents != count {
		t.Fatal("unrequested document processing")
	}
	edited, err := m.Save("phone", last.ID, memory.Edit{Text: "这条合成散步笔记已经订正。", Version: last.Version})
	if err != nil || edited.Version != last.Version+1 {
		t.Fatal("one-edit fixture", err)
	}
	start = p.now()
	changed, err := idx.Status(ctx, "phone")
	if err != nil || changed.Ready || changed.Indexed != count-1 || changed.Corpus == s.Corpus {
		t.Fatal("edited passage not invalidated")
	}
	patched, err := idx.Build(ctx, "phone", changed.Snapshot)
	if err != nil || !patched.Ready || patched.Indexed != count || p.documents != count+1 {
		t.Fatal("incremental indexing", err)
	}
	update := (p.now() - start) / 1000
	start = p.now()
	after, err := idx.Clear(ctx, "phone", patched.Snapshot)
	if err != nil || after.Stored != 0 || after.Passages != count {
		t.Fatal("cleanup", err)
	}
	trialLog(t, map[string]any{"id": "edit", "name": name, "changed": p.documents - count, "update_ms": update, "clear_ms": (p.now() - start) / 1000})
}

type scalePreview struct {
	MS       float64 `json:"ms"`
	Refs     []int   `json:"refs"`
	VectorMS float64 `json:"vector_ms"`
}

func lookupScale(t *testing.T, ctx context.Context, p *ragAudit, idx *memory.VectorIndex, token, query string, positions map[string]int) scalePreview {
	t.Helper()
	p.mu.Lock()
	p.active = true
	p.observation = auditTurn{}
	p.mu.Unlock()
	start := p.now()
	result, err := idx.Lookup(ctx, "phone", token, query)
	ms := (p.now() - start) / 1000
	p.mu.Lock()
	p.active = false
	seen := p.observation
	p.mu.Unlock()
	if err != nil || !result.Semantic || seen.pairs != 0 || seen.queries != 1 || seen.calls != 0 {
		t.Fatal("preview exceeded scope or used fallback", err)
	}
	out := scalePreview{MS: ms, VectorMS: seen.embedMS, Refs: []int{}}
	for _, text := range result.Excerpts {
		n, ok := positions[text]
		if !ok {
			t.Fatal("unknown preview")
		}
		out.Refs = append(out.Refs, n)
	}
	return out
}
