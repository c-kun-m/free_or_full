package harness

import (
	"context"
	"math"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/modelid"
)

// The caller pins the chat model and the local embedding model. The latter may see a
// bounded batch only after its local status and the notes have been rechecked.
type localRanker interface {
	EmbeddingModel() string
	EmbedLocal(context.Context, []string, func() bool) ([][]float64, error)
}

func (rt *Runtime) EmbeddingModel() string {
	if p, ok := rt.model.(localRanker); ok && !rt.Demo() && strings.HasPrefix(p.EmbeddingModel(), "ollama/") {
		return p.EmbeddingModel()
	}
	return ""
}

func (rt *Runtime) HybridModels() []string {
	if rt.EmbeddingModel() == "" {
		return nil
	}
	var models []string
	for _, name := range rt.allowed {
		if strings.HasPrefix(name, "ollama/") || modelid.DeepSeekChat(name) {
			models = append(models, name)
		}
	}
	return models
}

// EmbeddingBudget includes candidate selection and the optional local call.
const EmbeddingBudget = 1200 * time.Millisecond
const queryInstruction = "Instruct: Find personal notes answering this question.\nQuery: "

func (rt *Runtime) recallHybrid(ctx context.Context, owner, query string, history []Message) ([]string, string, error) {
	return rt.recallWithBudget(ctx, owner, query, history, EmbeddingBudget, true)
}

func (rt *Runtime) hybridLexical(ctx context.Context, owner, query string, history []Message, localChat bool) ([]string, error) {
	lookup := func(q string) ([]string, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		// The chat recipient controls eligibility. A local reranker must
		// never expand what a cloud model may receive, even on timeout.
		if !localChat {
			return memory.RecallContext(ctx, rt.db.DB, owner, q)
		}
		return memory.RecallLocalContext(ctx, rt.db.DB, owner, q)
	}
	// Bound the selector's work on very long questions. Never embed an
	// unrelated previous response or the entire conversation.
	items, err := lookup(query)
	if err != nil || utf8.RuneCountInString(query) > 512 {
		return items, err
	}
	previous := ""
	for i := len(history) - 1; i >= 0; i-- {
		if history[i].Role == "user" {
			previous = history[i].Content
			break
		}
	}
	ranked, _, err := rankedEvidence(query, previous, items, lookup)
	if err != nil {
		return nil, err
	}
	// The words shared by two notes often identify a subject. They do not
	// tell us that one claim subsumes another ("opens" vs "closes"). Keep
	// distinct claims until a semantic ranking is actually available.
	words := concepts(query)
	var out []string
	for _, item := range ranked {
		if otherPeriod(query, item) {
			continue
		}
		snippet := compactEvidence(item, words)
		if !slices.Contains(out, snippet) {
			out = append(out, snippet)
		}
	}
	return out, nil
}

// Only rule out an explicitly different relative period. Keep a note
// mentioning both periods, as well as comparisons requested by the user.
func otherPeriod(query, item string) bool {
	for _, periods := range [][3][]string{
		{{"昨天", "昨日"}, {"今天", "今日"}, {"明天", "明日"}},
		{{"上周", "上星期"}, {"这周", "本周", "这星期"}, {"下周", "下星期"}},
		{{"上月", "上个月"}, {"本月", "这月", "这个月"}, {"下月", "下个月"}},
		{{"去年"}, {"今年"}, {"明年"}},
		{{"以前"}, {"现在"}, nil},
	} {
		mask := func(text string) int {
			m := 0
			for i, variants := range periods {
				for _, word := range variants {
					if strings.Contains(text, word) {
						m |= 1 << i
						break
					}
				}
			}
			return m
		}
		if q := mask(query); q != 0 {
			if m := mask(item); m != 0 && m&q == 0 {
				return true
			}
		}
	}
	return false
}

// A provider may spend time waiting for /api/show. Recheck consent at
// dispatch without sending another batch or calling a model a second time.
func (rt *Runtime) memoryGuard(ctx context.Context, owner, query string, history []Message, local bool, route string, facts []string) func() bool {
	if route != "" && route != "focused" {
		query = retrievalTopic(query)
	}
	return func() bool {
		if ctx.Err() != nil {
			return false
		}
		if route == "reranked" {
			// RankingPool always enforces external eligibility even when
			// both models run on the computer.
			current, err := memory.RankingPool(ctx, rt.db.DB, owner, query)
			if err != nil {
				return false
			}
			for _, text := range facts {
				if !slices.ContainsFunc(current, func(item memory.RankNote) bool { return item.Text == text }) {
					return false
				}
			}
			return ctx.Err() == nil
		}
		var fresh []string
		var err error
		switch {
		case route == "focused":
			fresh, err = rt.recallFocused(ctx, owner, query, history, local)
		case route != "":
			fresh, err = rt.hybridLexical(ctx, owner, query, history, local)
		case !local:
			fresh, err = memory.RecallContext(ctx, rt.db.DB, owner, query)
		default:
			fresh, err = memory.RecallLocalContext(ctx, rt.db.DB, owner, query)
		}
		return err == nil && ctx.Err() == nil && slices.Equal(facts, fresh)
	}
}

func (rt *Runtime) recallWithBudget(ctx context.Context, owner, query string, history []Message, budget time.Duration, localChat bool) ([]string, string, error) {
	raw := query
	query = retrievalTopic(query)
	base, err := rt.hybridLexical(ctx, owner, query, history, localChat)
	if err != nil || len(base) != 4 || ctx.Err() != nil || utf8.RuneCountInString(raw) > 512 || memory.Sensitive(raw) {
		return base, "lexical", err
	}
	// A comparison or multi-part question may need all four facts.
	if strings.ContainsAny(query, "和与、，,") || strings.Contains(query, "分别") || strings.Contains(query, "比较") {
		return base, "lexical", nil
	}
	provider, ok := rt.model.(localRanker)
	if !ok || rt.EmbeddingModel() == "" {
		return base, "lexical", nil
	}
	recheck := func() ([]string, string, error) {
		fresh, err := rt.hybridLexical(ctx, owner, query, history, localChat)
		return fresh, "fallback", err
	}
	limited, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	pool, err := memory.RankingPool(limited, rt.db.DB, owner, query)
	if err != nil {
		return recheck()
	}
	candidates := make([]string, 0, len(pool))
	for _, item := range pool {
		// A deliberate priority difference should not be silently demoted.
		if item.Priority != pool[0].Priority {
			return base, "lexical", nil
		}
		if !otherPeriod(query, item.Text) && !memory.Sensitive(item.Text) && !slices.Contains(candidates, item.Text) {
			candidates = append(candidates, item.Text)
		}
	}
	if len(candidates) <= len(base) {
		return base, "lexical", nil
	}
	for _, snippet := range base {
		if !slices.ContainsFunc(candidates, func(s string) bool { return strings.Contains(s, snippet) }) {
			return base, "lexical", nil
		}
	}
	stillValid := func() bool {
		if limited.Err() != nil {
			return false
		}
		current, err := memory.RankingPool(limited, rt.db.DB, owner, query)
		return err == nil && slices.Equal(pool, current) && limited.Err() == nil
	}
	batch := append([]string{queryInstruction + query}, candidates...)
	vectors, err := provider.EmbedLocal(limited, batch, stillValid)
	if err != nil || !stillValid() {
		return recheck()
	}
	out := rankedNotes(query, candidates, vectors)
	if len(out) == 0 {
		return recheck()
	}
	return out, "reranked", nil
}

// The local provider normalizes embeddings. Stable ties keep the original
// lexical rank. Invalid, uninformative or non-positive results fall back.
func rankedNotes(query string, candidates []string, vectors [][]float64) []string {
	if len(vectors) != len(candidates)+1 || len(vectors[0]) < 2 {
		return nil
	}
	type score struct {
		text       string
		similarity float64
	}
	var ranked []score
	for i, body := range candidates {
		vec := vectors[i+1]
		if len(vec) != len(vectors[0]) {
			return nil
		}
		dot := 0.0
		for j, x := range vectors[0] {
			dot += x * vec[j]
		}
		if math.IsNaN(dot) || math.IsInf(dot, 0) {
			return nil
		}
		ranked = append(ranked, score{body, dot})
	}
	slices.SortStableFunc(ranked, func(a, b score) int {
		switch {
		case a.similarity > b.similarity:
			return -1
		case a.similarity < b.similarity:
			return 1
		default:
			return 0
		}
	})
	if len(ranked) < 3 || ranked[1].similarity <= 0 || ranked[1].similarity <= ranked[2].similarity {
		return nil
	}
	// For a single, specific question only, a distant second result can
	// distract the answer model. Never trim a close tie, comparison or list.
	gap := ranked[0].similarity - ranked[1].similarity
	if gap >= 0.02 && gap > ranked[1].similarity-ranked[2].similarity && singleFact(query) {
		return []string{ranked[0].text}
	}
	return []string{ranked[0].text, ranked[1].text}
}

func singleFact(query string) bool {
	if strings.Count(query, "?")+strings.Count(query, "？") != 1 || strings.ContainsAny(query, "、，,；;和与") {
		return false
	}
	for _, term := range []string{"哪些", "多少次", "几个", "多种", "所有", "全部", "总结", "分析", "分别", "比较", "对比", "列出", "以及", "还有", "一起", "总共", "合计", "计划", "建议", "步骤", "或者", "还是"} {
		if strings.Contains(query, term) {
			return false
		}
	}
	for _, term := range []string{"哪里", "哪儿", "在哪", "哪个", "哪种", "哪本", "哪天", "哪位", "是谁", "几点", "几月", "几号", "什么时候", "叫什么", "什么颜色", "多少钱"} {
		if strings.Contains(query, term) {
			return true
		}
	}
	return false
}
