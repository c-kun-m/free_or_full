//go:build evalmodel

package providers

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/localrag"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/storage"
)

// No labels, user accounts or real generation clients enter this process.
// Questions and passages come from fixed synthetic files in the repository.
type auditGroup struct {
	id        string
	notes     []string
	questions []sharedQuestion
}

func ragGroups(t *testing.T, suite string) []auditGroup {
	t.Helper()
	var out []auditGroup
	// All case files share a schema. The Go side only decodes query
	// text and synthetic notes, never the evaluator's required sources.
	type spec struct {
		file             string
		notes, questions int
	}
	reviews := map[string]spec{
		"fresh":       {"rag_cases.json", 84, 84},
		"parts_dev":   {"parts_dev.json", 60, 24},
		"parts_check": {"parts_check.json", 240, 96},
	}
	if src, ok := reviews[suite]; ok {
		var group struct {
			Notes     []string
			Questions []sharedQuestion
		}
		raw, err := os.ReadFile(filepath.Join("..", "..", "..", "scripts", "evalkit", src.file))
		if err != nil || json.Unmarshal(raw, &group) != nil || len(group.Notes) != src.notes || len(group.Questions) != src.questions {
			t.Fatal("invalid review cases")
		}
		for i, q := range group.Questions {
			group.Questions[i].ID = suite + "/" + q.ID
		}
		return []auditGroup{{suite, group.Notes, group.Questions}}
	}
	if suite != "regression" && suite != "shared" {
		t.Fatal("unknown evaluation cohort")
	}
	var all []sharedQuestion
	for _, name := range []string{"memory", "holdout", "confirmation", "growth", "scope"} {
		var rows []sharedQuestion
		raw, err := os.ReadFile(filepath.Join("..", "gateway", "testdata", "local-"+name+".json"))
		if err != nil || json.Unmarshal(raw, &rows) != nil {
			t.Fatal("invalid legacy cohort")
		}
		for _, row := range rows {
			row.ID = name + "/" + row.ID
			all = append(all, row)
			out = append(out, auditGroup{row.ID, row.Notes, []sharedQuestion{row}})
		}
	}
	if len(all) != 128 {
		t.Fatal("incomplete legacy cohort")
	}
	if suite == "shared" {
		_, texts := sharedFixtures(t, true)
		return []auditGroup{{suite, texts, all}}
	}
	return out
}

// Wrap only the local models and intercept the final prompt just before a
// provider would send it. The harness still uses a real thread, database,
// recall guard and committed chat receipt.
type ragAudit struct {
	retrieval.Encoder
	mu                 sync.Mutex
	now                func() float64
	active             bool
	documents, batches int
	observation        auditTurn
}

type auditTurn struct {
	timestamp                     float64
	prompt                        string
	checks, calls, queries, pairs int
	vector                        []byte
	inputs                        []string
	logits                        []float64
	embedMS, pairMS               float64
}

func (p *ragAudit) Encode(ctx context.Context, rev string, texts []string, allowed func() bool) ([][]float64, error) {
	start := p.now()
	v, err := p.Encoder.Encode(ctx, rev, texts, allowed)
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.active {
		p.documents += len(texts)
		p.batches++
	} else {
		p.observation.queries++
		p.observation.embedMS += (p.now() - start) / 1000
		if len(v) == 1 && len(texts) == 1 {
			p.observation.vector, _ = retrieval.Pack(v[0])
		}
	}
	return v, err
}

func (p *ragAudit) ScorePairs(ctx context.Context, rev, q string, texts []string, allowed func() bool) ([]float64, error) {
	pairs, ok := p.Encoder.(retrieval.PairScorer)
	if !ok {
		return nil, retrieval.ErrUnavailable
	}
	start := p.now()
	v, err := pairs.ScorePairs(ctx, rev, q, texts, allowed)
	p.mu.Lock()
	defer p.mu.Unlock()
	p.observation.pairs++
	p.observation.pairMS += (p.now() - start) / 1000
	p.observation.inputs = slices.Clone(texts)
	p.observation.logits = slices.Clone(v)
	return v, err
}

func (p *ragAudit) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	if in.Model != modelid.Flash || len(in.History) != 0 || in.ToolResult != "" || len(in.ImageJPEG) != 0 {
		return harness.Response{}, errors.New("nonisolated evaluation")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.observation.calls++
	if in.MemoryAllowed != nil {
		p.observation.checks++
		if !in.MemoryAllowed() {
			return harness.Response{}, errors.New("stale evaluation context")
		}
	}
	p.observation.timestamp = p.now()
	p.observation.prompt = in.Prompt
	return harness.Response{}, emit("captured")
}

func (p *ragAudit) turn(t *testing.T, db *storage.Store, rt *harness.Runtime, cmd storage.Command) (storage.Record, auditTurn, float64) {
	t.Helper()
	p.mu.Lock()
	p.active = true
	p.observation = auditTurn{}
	p.mu.Unlock()
	start := p.now()
	rec, err := rt.Submit("phone", "chat", cmd)
	if err != nil {
		t.Fatal("failed to submit", err)
	}
	timer := time.NewTimer(8 * time.Second)
	defer timer.Stop()
	for {
		wake := db.Changes()
		rec, err = db.Get("phone", "chat", rec.ID)
		if err != nil {
			t.Fatal(err)
		}
		if rec.Status == "succeeded" {
			break
		}
		if rec.Status != "running" {
			t.Fatal("failed during capture", rec.Status)
		}
		select {
		case <-wake:
		case <-timer.C:
			t.Fatal("missing durable receipt")
		}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.active = false
	got := p.observation
	if got.calls != 1 || got.timestamp < start || rec.Output != "captured" || rec.Temporary {
		t.Fatal("invalid capture")
	}
	return rec, got, (got.timestamp - start) / 1000
}

func auditEncoder(t *testing.T) retrieval.Encoder {
	switch os.Getenv("PA_RAG_MODE") {
	case "local":
		dir := os.Getenv("PA_RAG_DIR")
		if !filepath.IsAbs(dir) {
			t.Fatal("require absolute model directory")
		}
		model, err := localrag.Open(t.Context(), dir)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { model.Close() })
		return model
	case "ollama":
		// No tokens, paid client or user-supplied host. Only BGE-M3 on
		// the operator's trusted offline daemon is queried for this trial.
		client, err := New("", "", "unused", "", func(string) string { return "" })
		if err != nil || client.ConfigureEmbedding("bge-m3") != nil {
			t.Fatal("local embedding configuration")
		}
		return client
	default:
		t.Fatal("choose local or ollama")
	}
	return nil
}

func TestRAGAudit(t *testing.T) {
	suite := os.Getenv("PA_RAG_AUDIT")
	if suite == "" {
		t.Skip("requires scripts/eval_rag.py")
	}
	groups := ragGroups(t, suite)
	now := benchclock.New()
	start := now()
	encoder := auditEncoder(t)
	modelMS := (now() - start) / 1000
	rev, err := encoder.Revision(t.Context())
	if err != nil || len(rev) != 64 {
		t.Fatal("unavailable model revision")
	}
	trialLog(t, map[string]any{"id": "models", "models": encoder.ModelsForIndex(), "revision": rev, "load_ms": modelMS, "suite": suite})
	for _, group := range groups {
		t.Run(group.id, func(t *testing.T) { measureGroup(t, group, &ragAudit{Encoder: encoder, now: now}) })
	}
}

func measureGroup(t *testing.T, g auditGroup, p *ragAudit) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "audit.sqlite"))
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
	ids := map[string]int{}
	for i, note := range g.notes {
		if _, found := positions[note]; found {
			t.Fatal("duplicated note")
		}
		item, err := m.Save("phone", "", memory.Edit{Text: note})
		if err != nil || item.Text != note || item.Contested || item.State != "confirmed" || utf8.RuneCountInString(note) > 140 {
			t.Fatal("invalid synthetic note")
		}
		positions[note] = i
		ids[item.ID] = i
	}
	rt := harness.NewLive(db, p, []string{modelid.Flash})
	rt.UseIndex(p)
	defer rt.Close()
	index := rt.MemoryIndex()
	start := p.now()
	s, err := index.Status(t.Context(), "phone")
	if err != nil || s.Passages != len(g.notes) || s.Indexed != 0 {
		t.Fatal("unexpected initial index", err, s)
	}
	builds := 0
	for s.Indexed < s.Passages {
		prev := s.Indexed
		s, err = index.Build(t.Context(), "phone", s.Snapshot)
		builds++
		if err != nil || s.Indexed <= prev || s.Indexed > prev+memory.BuildLimit {
			t.Fatal("index stalled", err)
		}
	}
	buildMS := (p.now() - start) / 1000
	start = p.now()
	unchanged, err := index.Build(t.Context(), "phone", s.Snapshot)
	if err != nil || s != unchanged || p.documents != len(g.notes) {
		t.Fatal("repeated indexing", err)
	}
	refreshMS := (p.now() - start) / 1000
	passages, bytes := storedPassages(t, db, positions)
	trialLog(t, map[string]any{"id": "build/" + g.id, "documents": p.documents, "batches": p.batches, "builds": builds, "bytes": bytes, "build_ms": buildMS, "refresh_ms": refreshMS})
	for _, q := range g.questions {
		for _, variant := range []string{"baseline", "focused", "indexed"} {
			cmd := storage.Command{RequestID: storage.ID(), Prompt: q.Query, ModelID: modelid.Flash, UseMemory: true, FocusedMemory: variant == "focused"}
			if variant == "indexed" {
				cmd.MemoryIndex = s.Snapshot
			}
			rec, seen, ms := p.turn(t, db, rt, cmd)
			refs, chars := evidencePositions(t, seen.prompt, q.Query, positions)
			row := map[string]any{"id": q.ID, "variant": variant, "route": rec.RecallRoute, "refs": refs, "chars": chars, "extra": utf8.RuneCountInString(seen.prompt) - utf8.RuneCountInString(q.Query),
				"calls": seen.calls, "checks": seen.checks, "queries": seen.queries, "pairs": seen.pairs, "pair_count": len(seen.inputs), "query_ms": seen.embedMS, "pair_ms": seen.pairMS, "ms": ms}
			if variant == "indexed" {
				if len(rec.RecallSources) != len(refs) {
					t.Fatal("missing sources")
				}
				for j, source := range rec.RecallSources {
					idx, found := ids[source.ID]
					if !found || idx != refs[j] || source.Version != 1 || source.Part != 0 {
						t.Fatal("wrong chat source")
					}
				}
				if len(refs) > 0 {
					review, err := index.Sources(t.Context(), "phone", s.Snapshot, rec.RecallSources)
					if err != nil || len(review) != len(refs) {
						t.Fatal("evidence review failed")
					}
					for j, body := range review {
						if body != g.notes[refs[j]] {
							t.Fatal("wrong source excerpt")
						}
					}
				}
				row["ranks"] = auditRanks(t, passages, positions, q.Query, seen.vector, p.Encoder)
				paired := []int{}
				for _, s := range seen.inputs {
					i, ok := positions[s]
					if !ok {
						t.Fatal("unknown pair source")
					}
					paired = append(paired, i)
				}
				row["pair_refs"] = paired
				row["logits"] = append([]float64{}, seen.logits...)
			}
			trialLog(t, row)
		}
	}
}

func storedPassages(t *testing.T, db *storage.Store, positions map[string]int) ([]retrieval.Passage, int) {
	rows, err := db.DB.Query(`SELECT m.id,m.body,v.data FROM memories m JOIN memory_vectors v ON v.id=m.id AND v.owner=m.owner
		WHERE m.owner='phone' ORDER BY m.updated DESC,m.rowid DESC`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var passages []retrieval.Passage
	bytes := 0
	for rows.Next() {
		var part retrieval.Passage
		if err = rows.Scan(&part.Source, &part.Text, &part.Vector); err != nil {
			t.Fatal(err)
		}
		bytes += len(part.Vector)
		passages = append(passages, part)
	}
	if len(passages) != len(positions) || rows.Err() != nil {
		t.Fatal("incomplete vector scan")
	}
	return passages, bytes
}

// Compare first-stage orders before thresholding or question-specific
// exclusion. Reuse the production query vector when one was computed.
func auditRanks(t *testing.T, passages []retrieval.Passage, positions map[string]int, q string, v []byte, model retrieval.Encoder) map[string][]int {
	if len(passages) > 0 && len(v) == 0 {
		// Only for a turn with all candidates excluded before model dispatch.
		// Outside the measured path, never part of the recorded request counts.
		rev, err := model.Revision(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		values, err := retrieval.EncodeBatch(t.Context(), model, rev, []string{retrieval.QueryInput(model.ModelsForIndex().Vector, q)}, func() bool { return true })
		if err != nil {
			t.Fatal(err)
		}
		v = values[0]
	}
	out := map[string][]int{}
	for name, method := range map[string]retrieval.Method{"bm25": retrieval.Lexical, "vector": retrieval.Semantic, "rrf": retrieval.Reciprocal, "relative": retrieval.Relative} {
		ranked, err := retrieval.Rank(t.Context(), q, passages, v, method)
		if err != nil {
			t.Fatal(err)
		}
		refs := []int{}
		for _, h := range ranked[:min(len(ranked), retrieval.PairLimit)] {
			refs = append(refs, positions[passages[h.Index].Text])
		}
		out[name] = refs
	}
	return out
}

func evidencePositions(t *testing.T, prompt, query string, positions map[string]int) ([]int, int) {
	refs := []int{}
	chars := 0
	if prompt == query || prompt == "本次没有找到相关记忆。个人事实不可猜测。\n用户当前的问题：\n"+query {
		return refs, 0
	}
	before, ok := strings.CutSuffix(prompt, "\n用户当前的问题：\n"+query)
	_, array, found := strings.Cut(before, "\n")
	var excerpts []string
	if !ok || !found || json.Unmarshal([]byte(array), &excerpts) != nil || len(excerpts) < 1 || len(excerpts) > 4 {
		t.Fatal("unexpected prompt shape")
	}
	for _, item := range excerpts {
		position, ok := positions[item]
		if !ok || slices.Contains(refs, position) {
			t.Fatal("ambiguous or repeated excerpt")
		}
		refs = append(refs, position)
		chars += utf8.RuneCountInString(item)
	}
	return refs, chars
}
