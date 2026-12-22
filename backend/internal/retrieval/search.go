package retrieval

import (
	"cmp"
	"context"
	"errors"
	"math"
	"slices"
	"strings"
	"time"
)

const (
	QueryBudget = 1200 * time.Millisecond
	Strategy    = Relative
)

type Request struct {
	Accept   func(string) bool
	Query    string
	Passages []Passage
	Model    Encoder
	Revision string
	Allowed  func() bool
	Limit    int
	// Documents must not be selected twice merely because two windows
	// from the same file contain the same sentence.
	OnePerSource bool
	Personal     bool
}

type Result struct {
	Hits   []Hit
	Dense  bool
	Paired bool
}

// Search treats the embedding and optional cross-encoder as a bounded
// optimization. Never retry on an authorization failure or caller cancellation.
// If only the model times out, run BM25 over the same authorized passages.
func Search(ctx context.Context, r Request) (Result, error) {
	return search(ctx, r, false)
}

// Browse returns potential matches for human inspection only. Never use
// these unverified neighbors as evidence in a generation request.
func Browse(ctx context.Context, r Request) (Result, error) {
	return search(ctx, r, true)
}

func search(ctx context.Context, r Request, browsing bool) (Result, error) {
	if err := ctx.Err(); err != nil {
		return Result{}, err
	}
	if len(r.Passages) == 0 || strings.TrimSpace(r.Query) == "" || r.Limit <= 0 {
		return Result{}, nil
	}
	if r.Allowed == nil {
		return Result{}, ErrChanged
	}
	if r.Model != nil && r.Revision != "" && ValidQuery(r.Query) {
		attempt, stop := context.WithTimeout(ctx, QueryBudget)
		result, err := denseSearch(attempt, r, browsing)
		stop()
		if ctx.Err() != nil {
			return Result{}, ctx.Err()
		}
		if err == nil {
			return result, nil
		}
		if errors.Is(err, ErrChanged) {
			return Result{}, ErrChanged
		}
	}
	if !r.Allowed() {
		return Result{}, ErrChanged
	}
	ranked, err := Rank(ctx, r.Query, r.Passages, nil, Lexical)
	if err != nil {
		return Result{}, err
	}
	if browsing {
		return Result{Hits: neighbors(r, ranked)}, ctx.Err()
	}
	return Result{Hits: Select(r, Shortlist(consistent(r, ranked), r.Passages), false, false)}, ctx.Err()
}

func neighbors(r Request, ranked []Hit) []Hit {
	limit := min(r.Limit, 4)
	seenSource, seenText := map[string]bool{}, map[string]bool{}
	var out []Hit
	for _, h := range ranked {
		p := r.Passages[h.Index]
		if h.CodeRequired && !h.CodeMatch || seenSource[p.Source] || seenText[p.Text] {
			continue
		}
		out = append(out, h)
		seenSource[p.Source] = true
		seenText[p.Text] = true
		if len(out) == limit {
			break
		}
	}
	return out
}

func denseSearch(ctx context.Context, r Request, browsing bool) (Result, error) {
	input := QueryInput(r.Model.ModelsForIndex().Vector, r.Query)
	vector, err := EncodeBatch(ctx, r.Model, r.Revision, []string{input}, r.Allowed)
	if err != nil {
		return Result{}, err
	}
	ranked, err := Rank(ctx, r.Query, r.Passages, vector[0], Strategy)
	if err != nil {
		return Result{}, err
	}
	if browsing {
		return Result{Hits: neighbors(r, ranked), Dense: true}, ctx.Err()
	}
	candidates := Shortlist(consistent(r, ranked), r.Passages)
	paired := false
	if r.Model.ModelsForIndex().Reranker != "" && len(candidates) > 0 {
		scorer, ok := r.Model.(PairScorer)
		if !ok {
			return Result{}, ErrUnavailable
		}
		texts := make([]string, len(candidates))
		for i, h := range candidates {
			texts[i] = r.Passages[h.Index].Input()
		}
		if !ValidBatch(texts) {
			return Result{}, ErrVector
		}
		values, err := scorer.ScorePairs(ctx, r.Revision, r.Query, texts, r.Allowed)
		if err != nil {
			return Result{}, err
		}
		if len(values) != len(texts) {
			return Result{}, ErrVector
		}
		for i, value := range values {
			if math.IsNaN(value) || math.IsInf(value, 0) {
				return Result{}, ErrVector
			}
			candidates[i].PairScore = value
		}
		paired = true
	}
	if err := ctx.Err(); err != nil {
		return Result{}, err
	}
	return Result{Hits: Select(r, candidates, true, paired), Dense: true, Paired: paired}, nil
}

// Thresholds are in the native units of the local model. The cross-encoder
// emits logits, not probabilities. A top rank alone is never evidence that
// the corpus answers a question.
func Select(r Request, candidates []Hit, dense, paired bool) []Hit {
	if len(candidates) == 0 || r.Limit <= 0 {
		return nil
	}
	if paired {
		slices.SortStableFunc(candidates, func(a, b Hit) int { return cmp.Compare(b.PairScore, a.PairScore) })
	}
	limit := min(r.Limit, 4)
	multiple := multiQuestion(r.Query)
	threshold := 1.5
	// A convincing separation between two real candidates can rescue
	// paraphrases with few matching words. Do not extrapolate from one item.
	if paired && len(candidates) >= 2 && candidates[0].PairScore-candidates[1].PairScore >= 4 {
		threshold = -1
	}
	if !multiple {
		limit = min(limit, 2)
	}
	gap := 1.5
	if multiple {
		gap = 3
	}
	out := make([]Hit, 0, limit)
	seen := map[string]bool{}
	for _, h := range candidates {
		p := r.Passages[h.Index]
		if h.CodeRequired && !h.CodeMatch || seen[p.Source] && r.OnePerSource {
			continue
		}
		switch {
		case paired:
			if h.PairScore < threshold || candidates[0].PairScore-h.PairScore > gap {
				continue
			}
		case dense:
			if !h.CodeMatch && h.Cosine < .72 && !(h.Coverage >= .52 && h.Terms >= 2) {
				continue
			}
			if !multiple && h.Score < candidates[0].Score*.70 {
				continue
			}
		default:
			if !h.CodeMatch && (h.Terms == 0 || h.Coverage < .20) {
				continue
			}
			if !multiple && h.Score < candidates[0].Score*.65 {
				continue
			}
		}
		seen[p.Source] = true
		out = append(out, h)
		if len(out) == limit {
			break
		}
	}
	if paired && multiple {
		return completeDetails(r, candidates, out)
	}
	return out
}
