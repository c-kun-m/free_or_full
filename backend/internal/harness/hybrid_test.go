package harness

import (
	"context"
	"errors"
	"fmt"
	"math"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/storage"
)

const testEmbedding = "ollama/local-embedding"

func TestLexicalFallbackDoesNotTreatSubjectOverlapAsRedundancy(t *testing.T) {
	rt, store, p, _ := crowded(t)
	saved := []string{"北岭图书室上午八点开门。", "北岭图书室晚六点停止接待。"}
	for _, s := range saved {
		if _, err := store.Save("a", "", memory.Edit{Text: s}); err != nil {
			t.Fatal(err)
		}
	}
	out, route, err := rt.recallHybrid(t.Context(), "a", "北岭图书室开放到几点？", nil)
	if err != nil || route != "lexical" || len(out) != 2 || !slices.Contains(out, saved[0]) || !slices.Contains(out, saved[1]) || p.calls.Load() != 0 {
		t.Fatal("lost an independent fact or called the reranker for two notes", out, route, err)
	}
}

func TestRelativePeriodFilterPreservesComparisons(t *testing.T) {
	for _, c := range []struct {
		query, item string
		skip        bool
	}{
		{"本月开支", "下个月要去买书", true},
		{"这月开支", "本月车费", false},
		{"上星期去了哪里", "下周去散步", true},
		{"这周要做什么", "本周三上课", false},
		{"明日行程", "今天听讲座", true},
		{"今天行程", "今天和明天都去听课", false},
		{"比较上一年和今年", "今年开通会员", false},
		{"比较上月和这个月", "上个月去看海", false},
		{"现在的地点", "以前在南边", true},
		{"今年的活动", "周四上课", false},
		{"平常的活动", "今天没有课程", false},
	} {
		if otherPeriod(c.query, c.item) != c.skip {
			t.Errorf("unexpected period filter: %q %q", c.query, c.item)
		}
	}
}

func TestRankedNotesOnlyTrimsClearlySeparatedSingleFacts(t *testing.T) {
	items := []string{"primary", "secondary", "other"}
	score := func(x float64) []float64 { return []float64{x, math.Sqrt(1 - x*x)} }
	vectors := func(first, second, third float64) [][]float64 {
		return [][]float64{score(1), score(first), score(second), score(third)}
	}
	for _, c := range []struct {
		query  string
		scores [][]float64
		want   int
	}{
		{"最后一场电影几点开始？", vectors(.84, .70, .68), 1},
		{"我在哪里集合?", vectors(.80, .795, .79), 2},
		{"我在哪里集合？", vectors(.86, .8, .55), 2},
		{"在哪里集合？几点开始？", vectors(.84, .70, .68), 2},
		{"哪里集合，带哪些用品？", vectors(.84, .70, .68), 2},
		{"游泳课和烘焙课分别几点开始？", vectors(.84, .70, .68), 2},
		{"哪个计划更好？", vectors(.84, .70, .68), 2},
		{"请帮我写一份读书报告", vectors(.84, .70, .68), 2},
		{"集合地点", vectors(.84, .70, .68), 2},
		{"投票站在哪里？", vectors(.82, .82, .60), 2},
		{"投票站在哪里？", vectors(.82, .61, .61), 0},
		{"投票站在哪里？", vectors(.82, -.01, -.03), 0},
	} {
		got := rankedNotes(c.query, items, c.scores)
		if !slices.Equal(got, items[:c.want]) {
			t.Errorf("wrong selection for %s: %v", c.query, got)
		}
	}
}

type fakeRanker struct {
	inputCapture
	calls atomic.Int32
	rank  func(context.Context, []string, func() bool) ([][]float64, error)
}

func (p *fakeRanker) EmbeddingModel() string { return testEmbedding }
func (p *fakeRanker) EmbedLocal(ctx context.Context, batch []string, valid func() bool) ([][]float64, error) {
	p.calls.Add(1)
	return p.rank(ctx, batch, valid)
}

func rankNotes(batch []string) [][]float64 {
	vectors := make([][]float64, len(batch))
	for i, s := range batch {
		score := 0.1
		if i == 0 || strings.Contains(s, "最早") {
			score = 1
		}
		if strings.Contains(s, "备用") {
			score = 0.8
		}
		vectors[i] = []float64{score, math.Sqrt(1 - score*score)}
	}
	return vectors
}

func crowded(t *testing.T) (*Runtime, *memory.Store, *fakeRanker, []memory.Entry) {
	t.Helper()
	model := &fakeRanker{inputCapture: make(inputCapture, 8)}
	rt, store := evaluationRuntime(t, model, "ollama/chat", "openai/test")
	seed := func(owner, text string, private bool) memory.Entry {
		item, err := store.Save(owner, "", memory.Edit{Text: "茶园 " + text, Profile: &memory.Profile{Kind: "fact", Certainty: "explicit", Private: private}})
		if err != nil {
			t.Fatal(err)
		}
		return item
	}
	seed("b", "other_owner", false)
	seed("a", "private_item", true)
	marked := seed("a", "local_only_item", false)
	if _, err := store.DB.Exec("UPDATE memories SET local_only=1 WHERE id=?", marked.ID); err != nil {
		t.Fatal(err)
	}
	removed := seed("a", "gone", false)
	if _, err := store.Remove("a", removed.ID, false); err != nil {
		t.Fatal(err)
	}
	var notes []memory.Entry
	for _, s := range []string{"最早去南门", "备用去西门", "有红茶", "可以散步", "可以停车", "午后休息"} {
		notes = append(notes, seed("a", s, false))
	}
	return rt, store, model, notes
}

func TestHybridAcrossCommonWordArchive(t *testing.T) {
	rt, store, p, notes := crowded(t)
	_, err := store.DB.Exec(`UPDATE memories SET body='收藏 '||body WHERE state='confirmed';
		INSERT INTO memories(id,owner,category,body,state,version,updated,topic,stance) VALUES
		('claim1','a','memory','收藏 茶园 one','confirmed',1,'2025-01-01','claim','one'),
		('claim2','a','memory','收藏 茶园 two','confirmed',1,'2025-01-01','claim','two');
		INSERT INTO memory_terms(owner,term,id) SELECT owner,'收藏',id FROM memories WHERE state='confirmed';
		INSERT INTO memory_terms(owner,term,id) SELECT owner,'茶园',id FROM memories WHERE topic='claim';
		WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<768)
		INSERT INTO memories(id,owner,category,body,state,version,updated)
		SELECT 'filler-'||x,'a','memory','记录 '||x,'confirmed',1,'2024-01-01' FROM n;
		INSERT INTO memory_terms(owner,term,id) SELECT owner,'记录',id FROM memories WHERE id LIKE 'filler-%';`)
	if err != nil {
		t.Fatal(err)
	}
	query := "收藏 茶园 记录"
	p.rank = func(_ context.Context, texts []string, valid func() bool) ([][]float64, error) {
		if !valid() || len(texts) != 7 || texts[0] != queryInstruction+query {
			t.Fatal("unexpected archive batch", texts)
		}
		for _, note := range notes {
			if !slices.Contains(texts, "收藏 "+note.Text) {
				t.Fatal("wrong archive note", texts)
			}
		}
		return rankNotes(texts), nil
	}
	for _, q := range []string{"茶园 记录", "记录"} {
		if _, route, err := rt.recallHybrid(t.Context(), "a", q, nil); err != nil || route != "lexical" || p.calls.Load() != 0 {
			t.Fatal("no strictly proved prefix", route, err)
		}
	}
	got, route, err := rt.recallHybrid(t.Context(), "a", query, nil)
	if err != nil || route != "reranked" || len(got) != 2 || p.calls.Load() != 1 {
		t.Fatal(route, err, got)
	}
	valid := rt.memoryGuard(t.Context(), "a", query, nil, true, route, got)
	if !valid() {
		t.Fatal("eligible note blocked")
	}
	if _, err = store.DB.Exec("UPDATE memories SET private=1 WHERE id=?", notes[0].ID); err != nil {
		t.Fatal(err)
	}
	if valid() || p.calls.Load() != 1 {
		t.Fatal("private note sent or extra batch dispatched")
	}
}

func TestHybridOneBatchAndStrictOptIn(t *testing.T) {
	rt, _, p, _ := crowded(t)
	p.rank = func(_ context.Context, batch []string, valid func() bool) ([][]float64, error) {
		if !valid() || len(batch) != 7 || batch[0] != queryInstruction+"茶园" {
			t.Error("unexpected request", batch)
		}
		for _, s := range []string{"other_owner", "private_item", "local_only_item", "gone"} {
			if strings.Contains(strings.Join(batch, " "), s) {
				t.Error("eligibility violation", s)
			}
		}
		return rankNotes(batch), nil
	}
	cmd := storage.Command{Prompt: "茶园", ModelID: "ollama/chat", EmbeddingModel: testEmbedding, UseMemory: true, RequestID: "rank-1"}
	for i, change := range []func(*storage.Command){
		func(c *storage.Command) { c.Temporary = true },
		func(c *storage.Command) { c.UseMemory = false },
		func(c *storage.Command) { c.ModelID = "openai/test" },
		func(c *storage.Command) { c.EmbeddingModel = "ollama/missing" },
		func(c *storage.Command) { c.Prompt = "茶园 Bearer synthetic-example" },
	} {
		bad := cmd
		change(&bad)
		if _, err := rt.Submit("a", "chat", bad); !errors.Is(err, ErrInvalid) {
			t.Fatal(i, err)
		}
	}
	run := func(cmd storage.Command) storage.Record {
		record, err := rt.Submit("a", "chat", cmd)
		if err != nil {
			t.Fatal(err)
		}
		final := waitRecord(t, rt, record.ID, 3*time.Second)
		if final.Status != "succeeded" {
			t.Fatal(final.Status)
		}
		return final
	}
	ranked := run(cmd)
	if ranked.RecallRoute != "reranked" || !strings.Contains(ranked.Output, "最早") || !strings.Contains(ranked.Output, "备用") ||
		strings.Contains(ranked.Output, "午后") {
		t.Fatal("incorrect reranking", ranked.Output, ranked.RecallRoute)
	}
	if replay := run(cmd); replay.ID != ranked.ID {
		t.Fatal("retry launched duplicate job")
	}
	cmd.EmbeddingModel = ""
	if _, err := rt.Submit("a", "chat", cmd); !errors.Is(err, ErrConflict) {
		t.Fatal("retry removed authorization", err)
	}
	cmd.RequestID = "default"
	plain := run(cmd)
	if plain.RecallRoute != "" || strings.Contains(plain.Output, "最早") || !strings.Contains(plain.Output, "午后") {
		t.Fatal("default changed", plain.Output)
	}
	for i, q := range []string{"不相干的内容", "茶园和车站分别在哪", "茶园" + strings.Repeat("甲", 513)} {
		cmd.RequestID = fmt.Sprintf("short-%d", i)
		cmd.Prompt, cmd.EmbeddingModel = q, testEmbedding
		if got := run(cmd); got.RecallRoute != "lexical" {
			t.Fatal("unexpected route", q, got.RecallRoute)
		}
	}
	if p.calls.Load() != 1 {
		t.Fatal("unexpected number of embedding batches", p.calls.Load())
	}
}

func TestHybridGuardChecksAgainAfterRanking(t *testing.T) {
	for _, mutation := range []string{"private=1", "local_only=1", "expires=1", "archived=1", "tentative=1", "body='茶园 新地点'"} {
		t.Run(mutation, func(t *testing.T) {
			rt, store, p, notes := crowded(t)
			p.rank = func(_ context.Context, batch []string, valid func() bool) ([][]float64, error) {
				if !valid() {
					return nil, ErrConflict
				}
				return rankNotes(batch), nil
			}
			facts, route, err := rt.recallHybrid(t.Context(), "a", "茶园", nil)
			if err != nil || route != "reranked" || len(facts) < 1 {
				t.Fatal(route, err)
			}
			allowed := rt.memoryGuard(t.Context(), "a", "茶园", nil, true, route, facts)
			if !allowed() {
				t.Fatal("valid notes withheld")
			}
			if _, err = store.DB.Exec("UPDATE memories SET "+mutation+" WHERE id=?", notes[0].ID); err != nil {
				t.Fatal(err)
			}
			if allowed() || p.calls.Load() != 1 {
				t.Fatal("withdrawn fact dispatched or second batch ran")
			}
		})
	}
}

func TestMemoryGuardForUnrankedAndFallback(t *testing.T) {
	rt, store, _, notes := crowded(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var checks []func() bool
	for _, route := range []string{"", "lexical", "fallback"} {
		for _, local := range []bool{true, false} {
			var facts []string
			var err error
			switch {
			case route != "":
				facts, err = rt.hybridLexical(ctx, "a", "茶园", nil, local)
			case local:
				facts, err = memory.RecallLocal(store.DB, "a", "茶园")
			default:
				facts, err = memory.Recall(store.DB, "a", "茶园")
			}
			if err != nil || len(facts) == 0 {
				t.Fatal("missing eligible notes", err)
			}
			allowed := rt.memoryGuard(ctx, "a", "茶园", nil, local, route, facts)
			if !allowed() {
				t.Fatal("rejected valid result", route, local)
			}
			checks = append(checks, allowed)
		}
	}
	if _, err := store.Remove("a", notes[len(notes)-1].ID, false); err != nil {
		t.Fatal(err)
	}
	for _, allowed := range checks {
		if allowed() {
			t.Fatal("withdrawn fact reached the model")
		}
	}
	cancel()
	if rt.memoryGuard(ctx, "a", "no-match", nil, true, "lexical", nil)() {
		t.Fatal("cancelled operation still authorized")
	}
}

func TestHybridRechecksConsentAndHandlesFailure(t *testing.T) {
	for _, scenario := range []string{"withdraw-before", "withdraw-during", "timeout", "cancel", "unavailable", "invalid", "tie"} {
		t.Run(scenario, func(t *testing.T) {
			rt, store, p, notes := crowded(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			p.rank = func(call context.Context, texts []string, valid func() bool) ([][]float64, error) {
				switch scenario {
				case "withdraw-before", "withdraw-during":
					if _, err := store.Remove("a", notes[5].ID, false); err != nil {
						t.Fatal(err)
					}
					if scenario == "withdraw-before" {
						if valid() {
							t.Fatal("stale batch uploaded")
						}
						return nil, ErrConflict
					}
					// Simulate an upstream which returns results after withdrawal.
					return rankNotes(texts), nil
				case "timeout":
					<-call.Done()
					return rankNotes(texts), nil
				case "cancel":
					cancel()
					return nil, call.Err()
				case "unavailable":
					return nil, errors.New("offline")
				case "invalid":
					return [][]float64{{1, 2}}, nil
				case "tie":
					vectors := rankNotes(texts)
					for i := range vectors {
						vectors[i] = []float64{1, 0}
					}
					return vectors, nil
				}
				panic("unknown case")
			}
			timeout := time.Second
			if scenario == "timeout" {
				timeout = 50 * time.Millisecond
			}
			out, route, err := rt.recallWithBudget(ctx, "a", "茶园", nil, timeout, true)
			if scenario == "cancel" {
				if !errors.Is(err, context.Canceled) || len(out) != 0 {
					t.Fatal("cancelled retrieval leaked", err, out)
				}
				return
			}
			if err != nil || route != "fallback" || p.calls.Load() != 1 || len(out) != 4 {
				t.Fatal(route, err, out)
			}
			if strings.HasPrefix(scenario, "withdraw") && strings.Contains(strings.Join(out, ","), "午后") {
				t.Fatal("deleted note sent", out)
			}
		})
	}
}
func TestHybridBudgetAndUpdatedPrivacy(t *testing.T) {
	rt, store, p, notes := crowded(t)
	p.rank = func(context.Context, []string, func() bool) ([][]float64, error) {
		t.Fatal("unsafe embedding")
		return nil, nil
	}
	for _, stmt := range []string{"priority=5", "priority=1,private=1", "private=0,local_only=1"} {
		if _, err := store.DB.Exec("UPDATE memories SET "+stmt+" WHERE id=?", notes[5].ID); err != nil {
			t.Fatal(err)
		}
		out, route, err := rt.recallHybrid(t.Context(), "a", "茶园", nil)
		if err != nil || route != "lexical" || !slices.Contains(out, "茶园 午后休息") {
			t.Fatal(stmt, route, err, out)
		}
	}
}

func TestDeepSeekMemoryRoutesRespectCloudEligibility(t *testing.T) {
	for _, name := range []string{modelid.Flash, modelid.Pro} {
		t.Run(name, func(t *testing.T) {
			rt, store, p, notes := crowded(t)
			rt.allowed = append(rt.allowed, name)
			if !slices.Equal(rt.HybridModels(), []string{"ollama/chat", name}) {
				t.Fatal("incorrect ranking choices")
			}
			eligible := func(s string) {
				t.Helper()
				for _, blocked := range []string{"private_item", "other_owner", "gone", "local_only_item"} {
					if strings.Contains(s, blocked) {
						t.Error("ineligible memory at dispatch", blocked)
					}
				}
			}
			p.rank = func(_ context.Context, batch []string, valid func() bool) ([][]float64, error) {
				if !valid() {
					t.Error("no valid ranking batch")
				}
				eligible(strings.Join(batch, " "))
				if p.calls.Load() == 2 {
					return nil, errors.New("ranker unavailable")
				}
				return rankNotes(batch), nil
			}
			for i, route := range []string{"reranked", "fallback", "lexical", ""} {
				cmd := storage.Command{RequestID: fmt.Sprintf("deep-%d", i), ModelID: name, Prompt: "茶园", UseMemory: true, EmbeddingModel: testEmbedding}
				if route == "lexical" {
					cmd.Prompt = "茶园和车站分别在哪"
				}
				if route == "" {
					cmd.EmbeddingModel = ""
				}
				r, err := rt.Submit("a", "chat", cmd)
				if err != nil {
					t.Fatal(err)
				}
				answer := waitRecord(t, rt, r.ID, 3*time.Second)
				if answer.Status != "succeeded" || answer.RecallRoute != route {
					t.Fatal(route, answer.RecallRoute, answer.Status)
				}
				eligible(answer.Output)
				if route == "reranked" && !strings.Contains(answer.Output, "最早") {
					t.Fatal("ranked fact missing")
				}
				if route == "fallback" && !strings.Contains(answer.Output, "午后") {
					t.Fatal("missing lexical fallback")
				}
			}
			guard := rt.memoryGuard(t.Context(), "a", "茶园", nil, false, "reranked", []string{notes[0].Text})
			if !guard() {
				t.Fatal("eligible note withheld")
			}
			if _, err := store.DB.Exec("UPDATE memories SET local_only=1 WHERE id=?", notes[0].ID); err != nil {
				t.Fatal(err)
			}
			if guard() || p.calls.Load() != 2 {
				t.Fatal("eligibility changed before cloud dispatch or extra embedding batch")
			}
		})
	}
}
