package harness

import (
	"context"
	"math"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"phoneassistant/internal/memory"
)

// The caller pins both local model names. The additional model may see a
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

const embeddingBudget = 1200 * time.Millisecond
const queryInstruction = "Instruct: Given the user's current question, retrieve personal notes that directly answer it.\nQuery: "

func (rt *Runtime) recallHybrid(ctx context.Context, owner, query string, history []Message) ([]string, string, error) {
	return rt.recallWithBudget(ctx, owner, query, history, embeddingBudget)
}

func (rt *Runtime) hybridLexical(ctx context.Context, owner, query string, history []Message) ([]string, error) {
	lookup := func(q string) ([]string, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return memory.RecallLocal(rt.db.DB, owner, q)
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
	_, selected, err := tiedEvidence(query, previous, items, lookup)
	return selected, err
}

// A provider may spend time waiting for /api/show. Recheck consent at
// dispatch without sending another batch or calling a model a second time.
func (rt *Runtime) memoryGuard(ctx context.Context, owner, query string, history []Message, local bool, route string, facts []string) func() bool {
	return func() bool {
		if ctx.Err() != nil {
			return false
		}
		if route == "reranked" && local {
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
		case !local:
			fresh, err = memory.Recall(rt.db.DB, owner, query)
		case route == "":
			fresh, err = memory.RecallLocal(rt.db.DB, owner, query)
		default:
			fresh, err = rt.hybridLexical(ctx, owner, query, history)
		}
		return err == nil && ctx.Err() == nil && slices.Equal(facts, fresh)
	}
}

func (rt *Runtime) recallWithBudget(ctx context.Context, owner, query string, history []Message, budget time.Duration) ([]string, string, error) {
	base, err := rt.hybridLexical(ctx, owner, query, history)
	if err != nil || len(base) != 4 || ctx.Err() != nil || utf8.RuneCountInString(query) > 512 || memory.Sensitive(query) {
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
		fresh, err := rt.hybridLexical(ctx, owner, query, history)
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
		if !staleForQuestion(query, item.Text) && !memory.Sensitive(item.Text) && !slices.Contains(candidates, item.Text) {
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
	out := semanticTopTwo(candidates, vectors)
	if len(out) != 2 {
		return recheck()
	}
	return out, "reranked", nil
}

// The local provider normalizes embeddings. Stable ties keep the original
// lexical rank. Invalid, uninformative or non-positive results fall back.
func semanticTopTwo(candidates []string, vectors [][]float64) []string {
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
	return []string{ranked[0].text, ranked[1].text}
}
