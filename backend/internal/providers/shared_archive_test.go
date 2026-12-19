//go:build evalmodel

package providers

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

type sharedQuestion struct {
	ID, Query string
	Notes     []string
}

func sharedFixtures(t *testing.T, extra bool) ([]sharedQuestion, []string) {
	t.Helper()
	var questions []sharedQuestion
	var texts []string
	for i := 1; i <= 768; i++ {
		texts = append(texts, fmt.Sprintf("日常记录：晚间散步第%d段。", i))
	}
	type file struct{ name, sha string }
	files := []file{
		{"memory", "98a36fc8e3051e777e128bd44d5b70482aec31f4d1eb5cc6053d468f3fc4157e"},
		{"holdout", "0e891ce08f546657b29bbbd52916311bca7f76dd2db5b5c8495f97054e84db14"},
		{"confirmation", "bf674e4585424c36bfd6b76208747dd45a4b2d868a99860a942de62adec50c6a"},
		{"growth", "5294cd5d6230bef6b634a6bcf2c26fa62d5e68b7e7089f1bb96be6d5e8b911f6"},
	}
	if extra {
		files = append(files, file{"scope", "7d299b5d736fa106ab3f2b826afe283aea897ebee741291622b65fc4be502311"})
	}
	for _, f := range files {
		data, err := os.ReadFile(filepath.Join("..", "gateway", "testdata", "local-"+f.name+".json"))
		var items []sharedQuestion
		if err != nil || fmt.Sprintf("%x", sha256.Sum256(data)) != f.sha || json.Unmarshal(data, &items) != nil {
			t.Fatal("shared fixture changed")
		}
		for _, q := range items {
			for _, s := range q.Notes {
				if s == "" || slices.Contains(texts, s) {
					t.Fatal("empty or duplicate note")
				}
				texts = append(texts, s)
			}
		}
		questions = append(questions, items...)
	}
	if extra && len(questions) == 128 && len(texts) == 1407 {
		return questions[88:], texts
	}
	if extra || len(questions) != 88 || len(texts) != 1207 {
		t.Fatal("incomplete synthetic corpus")
	}
	return questions, texts
}

func openTrialStore(t *testing.T, texts []string) *storage.Store {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "shared.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('phone','synthetic',x'11')"); err != nil {
		t.Fatal(err)
	}
	store, err := memory.Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	n, err := memory.SeedEvaluationArchive(db.DB, "phone")
	if err != nil || n != 768 {
		t.Fatal("archive seed", err)
	}
	for _, s := range texts[n:] {
		entry, err := store.Save("phone", "", memory.Edit{Text: s})
		if err != nil || entry.Text != s || entry.State != "confirmed" || entry.Archived || entry.LocalOnly || entry.Contested {
			t.Fatal("unexpected fixture state", err)
		}
	}
	var count int
	if db.DB.QueryRow("SELECT count(*) FROM memories WHERE owner='phone' AND state='confirmed'").Scan(&count) != nil || count != len(texts) {
		t.Fatal("seed count")
	}
	return db
}

func TestSharedFixtures(t *testing.T) {
	for _, extra := range []bool{false, true} {
		_, texts := sharedFixtures(t, extra)
		openTrialStore(t, texts)
	}
}

func trialLog(t *testing.T, item map[string]any) {
	t.Helper()
	body, err := json.Marshal(item)
	if err != nil {
		t.Fatal(err)
	}
	t.Log("PA_EVAL " + string(body))
}

// All requests are synchronous. Read the receipt after the response closes,
// before the next request. TrialData never contains a copy of embeddings.
func (p *SyntheticProbe) take(t *testing.T) TrialData {
	p.mu.Lock()
	defer p.mu.Unlock()
	data := p.data
	if data.Invalid || data.JPEGBytes != 0 {
		t.Fatal("invalid trial receipt")
	}
	p.data = TrialData{Evidence: []string{}}
	return data
}

// Use the same monotonic microsecond clock as the archive microbenchmarks.
// On Windows a short no-match query can run within one time.Since tick.
func (a *archiveTrial) elapsed(start float64) float64 {
	return (a.now() - start) / 1e3
}

type archiveTrial struct {
	now     func() float64
	client  *Client
	probe   *SyntheticProbe
	runtime *harness.Runtime
	db      *storage.Store
	index   []trialRow
	answers bool
	scope   bool
}

func (a *archiveTrial) embed(t *testing.T, texts []string) ([][]float64, *TrialCall) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	vecs, err := a.client.embedBatch(ctx, texts, func() bool { return ctx.Err() == nil })
	data := a.probe.take(t)
	if err != nil || data.Chat != nil || data.Rank == nil || data.Rank.Count != len(texts) || len(vecs) != len(texts) {
		t.Fatal("fixed embedding trial failed", err)
	}
	if len(a.index) > 0 && len(vecs[0]) != len(a.index[0].full) {
		t.Fatal("dimension changed")
	}
	return vecs, data.Rank
}

func (a *archiveTrial) build(t *testing.T, texts []string) {
	start := a.now()
	var batches []*TrialCall
	for group := range slices.Chunk(texts, 16) {
		vecs, call := a.embed(t, group)
		batches = append(batches, call)
		for i, vec := range vecs {
			a.index = append(a.index, encodeTrial(group[i], vec))
		}
	}
	trialLog(t, map[string]any{"id": "index", "count": len(a.index), "dimensions": len(a.index[0].full), "batches": batches, "build_ms": a.elapsed(start)})
}

type selection struct {
	name  string
	texts []string
	took  float64
	rank  *TrialCall
	scan  float64
}

func (a *archiveTrial) retrieve(t *testing.T, prompt string) ([]selection, string) {
	ctx := t.Context()
	topic, instruction := harness.EvaluationTopic(prompt)
	lookup := func(name, q string) selection {
		start := a.now()
		notes, err := memory.RecallLocalContext(ctx, a.db.DB, "phone", q)
		if err != nil {
			t.Fatal(err)
		}
		return selection{name: name, texts: notes, took: a.elapsed(start)}
	}
	plain := lookup("default", prompt)
	var focus selection
	if !a.scope {
		focus = lookup("focus", topic)
	}
	var notes []string
	var replay func() []string
	var route string
	var err error
	start := a.now()
	if a.scope {
		notes, route, replay, err = a.runtime.EvaluationScope(ctx, "phone", prompt)
	} else {
		notes, route, err = a.runtime.EvaluationHybrid(ctx, "phone", prompt)
	}
	if err != nil {
		t.Fatal(err)
	}
	hybrid := selection{name: "hybrid", texts: notes, took: a.elapsed(start), rank: a.probe.take(t).Rank}

	// Share the exact query vector across index variants to isolate the
	// effect of the representation. Charge its cost once to each user.
	start = a.now()
	vecs, receipt := a.embed(t, []string{instruction})
	q := make([]float32, len(vecs[0]))
	for i, x := range vecs[0] {
		q[i] = float32(x)
	}
	queryMS := a.elapsed(start)
	search := func(name string, packed bool) selection {
		start := a.now()
		hits := searchTrial(a.index, q, packed)
		scan := a.elapsed(start)
		return selection{name: name, texts: hits, took: queryMS + scan, rank: receipt, scan: scan}
	}
	if a.scope {
		packed := search("packed", true)
		window := func(name string, narrow bool) selection {
			start := a.now()
			hits := harness.EvaluationWindow(topic, packed.texts, narrow)
			return selection{name: name, texts: hits, took: packed.took + a.elapsed(start), rank: packed.rank}
		}
		start := a.now()
		hits := replay()
		scoped := selection{name: "scoped_hybrid", texts: hits, took: hybrid.took + a.elapsed(start), rank: hybrid.rank}
		return []selection{plain, hybrid, scoped, packed, window("compact", false), window("scoped_packed", true)}, route
	}
	dense := search("dense", false)
	packed := search("packed", true)
	start = a.now()
	hits := fuseTrial(focus.texts, packed.texts)
	fusion := selection{name: "fusion", texts: hits, took: packed.took + focus.took + a.elapsed(start), rank: receipt}
	selective := focus
	if len(focus.texts) == 0 || len(focus.texts) >= 4 {
		selective = fusion
		selective.texts = selective.texts[:2]
	}
	selective.name = "selective"
	return []selection{plain, focus, hybrid, dense, packed, fusion, selective}, route
}

func (a *archiveTrial) generate(t *testing.T, prompt string, s selection, row map[string]any) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	in := harness.Input{Model: a.client.Models()[0], Prompt: harness.EvaluationPrompt(prompt, s.texts, s.name != "default")}
	var answer strings.Builder
	start := a.now()
	var first float64
	response, err := a.client.Generate(ctx, in, func(token string) error {
		if first == 0 && strings.TrimSpace(token) != "" {
			first = a.elapsed(start)
		}
		answer.WriteString(token)
		return nil
	})
	row["answer_ms"] = a.elapsed(start)
	data := a.probe.take(t)
	if data.Rank != nil || data.Chat != nil && !slices.Equal(data.Evidence, s.texts) {
		t.Fatal("evidence differs at chat request")
	}
	row["first_ms"], row["output"], row["chat"] = first, answer.String(), data.Chat
	row["terminal"] = "failed"
	row["finish"] = ""
	if data.Chat != nil {
		row["finish"] = data.Chat.Done
	}
	if err == nil && response.Tool == "" && data.Chat != nil {
		row["terminal"] = "succeeded"
	}
}

func TestSharedArchive(t *testing.T) {
	if os.Getenv("PA_SHARED_TRIAL") != "offline-synthetic-only" {
		t.Skip("run via scripts/eval_archive.py")
	}
	name, rank := os.Getenv("PA_NATIVE_CHAT"), os.Getenv("PA_NATIVE_RANK")
	if name == "" || strings.Contains(name, ",") || rank == "" {
		t.Fatal("select local tags")
	}
	p, err := New("", "", name, "", func(string) string { return "" })
	if err != nil || p.ConfigureEmbedding(rank) != nil {
		t.Fatal("invalid local trial configuration")
	}
	probe, err := p.ObserveSyntheticTrial()
	if err != nil {
		t.Fatal(err)
	}
	probe.singleQuery = true
	scope := os.Getenv("PA_SHARED_SCOPE")
	if scope != "" && scope != "original" && scope != "new" {
		t.Fatal("scope cohort")
	}
	questions, texts := sharedFixtures(t, scope == "new")
	db := openTrialStore(t, texts)
	rt := harness.NewLive(db, p, p.Models())
	defer rt.Close()
	a := archiveTrial{scope: scope != "", now: benchclock.New(), client: p, probe: probe, runtime: rt, db: db, answers: os.Getenv("PA_SHARED_ANSWERS") == "yes"}
	a.build(t, texts)
	// Adjacent methods may select identical prompts. In the optional
	// cache control, leave an entire sweep between repeats of a question.
	separate := os.Getenv("PA_SHARED_SEPARATE") == "yes"
	only := os.Getenv("PA_SHARED_ANSWER_METHOD")
	if only != "" && (separate || !a.answers) {
		t.Fatal("select one generation schedule")
	}
	if separate && !a.answers {
		t.Fatal("separate requires generation")
	}
	type pending struct {
		prompt string
		choice selection
		row    map[string]any
	}
	var sweeps [][]pending
	for i, q := range questions {
		prompt := q.Query + "只答简短结论。记录中找不到答案时只说不知道。"
		choices, route := a.retrieve(t, prompt)
		if only != "" && !slices.ContainsFunc(choices, func(s selection) bool { return s.name == only }) {
			t.Fatal("unsupported answer method")
		}
		if separate && i == 0 {
			sweeps = make([][]pending, len(choices))
		}
		for j := range choices {
			s := choices[(i+j)%len(choices)]
			row := map[string]any{"id": q.ID, "variant": s.name, "evidence": append([]string{}, s.texts...), "lookup_ms": s.took, "rank": s.rank}
			if s.name == "hybrid" || s.name == "scoped_hybrid" {
				row["route"] = route
			}
			if s.name == "dense" || s.name == "packed" {
				row["scan_ms"] = s.scan
			}
			if separate {
				sweeps[j] = append(sweeps[j], pending{prompt, s, row})
				continue
			}
			if a.answers && (only == "" || s.name == only) {
				a.generate(t, prompt, s, row)
			}
			trialLog(t, row)
		}
	}
	for _, sweep := range sweeps {
		for _, item := range sweep {
			a.generate(t, item.prompt, item.choice, item.row)
			trialLog(t, item.row)
		}
	}
}
