package retrieval

import (
	"cmp"
	"context"
	"slices"
	"strings"
)

// Method selects the candidate order. Keep the ablations here so evaluations
// exercise the same tokenizer, vector decoder and deterministic tie breaks.
type Method uint8

const (
	Relative Method = iota
	Reciprocal
	Lexical
	Semantic
	poolLimit = 32
)

type Hit struct {
	Index                   int
	BM25, Cosine, Coverage  float64
	Terms                   int
	CodeRequired, CodeMatch bool
	WordRank, VectorRank    int
	Score, PairScore        float64
}

func before(a, b Hit, passages []Passage, score func(Hit) float64) int {
	if c := cmp.Compare(score(b), score(a)); c != 0 {
		return c
	}
	if c := cmp.Compare(passages[b.Index].Priority, passages[a.Index].Priority); c != 0 {
		return c
	}
	return cmp.Compare(a.Index, b.Index)
}

// Rank runs two independent first-stage searches. No lexical candidate
// selection happens before the exact dense scan. Only the union of their
// shortlists advances to fusion. A zero-length query vector means BM25 only.
func Rank(ctx context.Context, query string, passages []Passage, vector []byte, method Method) ([]Hit, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if len(passages) == 0 || strings.TrimSpace(query) == "" {
		return nil, nil
	}
	if method > Semantic || method == Semantic && len(vector) == 0 {
		return nil, ErrVector
	}
	hits := make([]Hit, len(passages))
	for i, p := range passages {
		if i%32 == 0 && ctx.Err() != nil {
			return nil, ctx.Err()
		}
		hits[i].Index = i
		if len(vector) > 0 && method != Lexical {
			sim, err := Similarity(vector, p.Vector)
			if err != nil {
				return nil, err
			}
			hits[i].Cosine = sim
		}
	}
	if err := lexical(ctx, query, passages, hits); err != nil {
		return nil, err
	}
	if len(vector) == 0 {
		method = Lexical
	}
	// Scores from the two models use different units. Normalize each
	// against the full eligible population, including zero lexical scores.
	for _, wordSide := range []bool{true, false} {
		if wordSide && method == Semantic || !wordSide && method == Lexical {
			continue
		}
		value := func(h Hit) float64 {
			if wordSide {
				return h.BM25
			}
			return h.Cosine
		}
		order := make([]int, len(hits))
		for i := range order {
			order[i] = i
		}
		slices.SortFunc(order, func(a, b int) int { return before(hits[a], hits[b], passages, value) })
		lo, hi := value(hits[order[len(order)-1]]), value(hits[order[0]])
		for i, index := range order[:min(len(order), poolLimit)] {
			h := &hits[index]
			v := value(*h)
			if v <= 0 {
				break
			}
			if wordSide {
				h.WordRank = i + 1
			} else {
				h.VectorRank = i + 1
			}
			switch method {
			case Reciprocal:
				h.Score += 1 / float64(60+i+1)
			case Relative:
				relative := 1.0
				if hi > lo {
					relative = (v - lo) / (hi - lo)
				}
				weight := .85
				if wordSide {
					weight = 1 - weight
				}
				h.Score += relative * weight
			default:
				h.Score = v
			}
		}
	}
	out := hits[:0]
	for _, h := range hits {
		if h.WordRank != 0 || h.VectorRank != 0 {
			out = append(out, h)
		}
	}
	slices.SortFunc(out, func(a, b Hit) int { return before(a, b, passages, func(h Hit) float64 { return h.Score }) })
	return out, ctx.Err()
}

// Shortlist removes exact replicas before the expensive stage. One long
// source cannot consume the entire pair budget when other sources qualify.
func Shortlist(ranked []Hit, passages []Passage) []Hit {
	out := make([]Hit, 0, PairLimit)
	seen := map[string]bool{}
	counts := map[string]int{}
	// Reserve room for each route's best independently supported hit.
	// Otherwise a dense cluster can displace even a rare literal match
	// from the small cross-encoder batch (or the reverse).
	lexical, semantic := -1, -1
	for j, h := range ranked {
		if h.CodeRequired && !h.CodeMatch {
			continue
		}
		if h.WordRank > 0 && (h.CodeMatch || h.Terms > 0 && h.Coverage >= .2) &&
			(lexical < 0 || h.WordRank < ranked[lexical].WordRank) {
			lexical = j
		}
		if h.VectorRank > 0 && (semantic < 0 || h.VectorRank < ranked[semantic].VectorRank) {
			semantic = j
		}
	}
	add := func(j int) {
		if j < 0 || len(out) == PairLimit {
			return
		}
		h := ranked[j]
		if h.CodeRequired && !h.CodeMatch {
			return
		}
		p := passages[h.Index]
		key := strings.ToLower(strings.Join(strings.Fields(p.Input()), " "))
		if seen[key] || counts[p.Source] >= 2 {
			return
		}
		seen[key] = true
		counts[p.Source]++
		out = append(out, h)
	}
	if len(ranked) > PairLimit {
		add(lexical)
		add(semantic)
	}
	for j := range ranked {
		add(j)
		if len(out) == PairLimit {
			break
		}
	}
	// Preserve fused order, including the original priority tie break.
	slices.SortFunc(out, func(a, b Hit) int { return before(a, b, passages, func(h Hit) float64 { return h.Score }) })
	return out
}
