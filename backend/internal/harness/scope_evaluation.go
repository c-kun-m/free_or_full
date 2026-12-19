//go:build evalmodel

package harness

import (
	"cmp"
	"context"
	"regexp"
	"slices"
	"strings"
	"unicode"
)

// Test-only replay of a completed eligible batch. Never makes another
// request or broadens the production candidate set.
type trialRanker struct {
	Provider
	localRanker
	input   []string
	vectors [][]float64
}

func (p *trialRanker) EmbedLocal(ctx context.Context, input []string, check func() bool) ([][]float64, error) {
	vectors, err := p.localRanker.EmbedLocal(ctx, input, check)
	if err == nil {
		p.input = input[1:]
		p.vectors = vectors
	}
	return vectors, err
}

func (rt *Runtime) EvaluationScope(ctx context.Context, owner, prompt string) ([]string, string, func() []string, error) {
	p := &trialRanker{Provider: rt.model, localRanker: rt.model.(localRanker)}
	tmp := NewLive(rt.db, p, rt.allowed)
	defer tmp.Close()
	original, route, err := tmp.recallHybrid(ctx, owner, prompt, nil)
	if err != nil {
		return nil, "", nil, err
	}
	q := retrievalTopic(prompt)
	replay := func() []string {
		if route != "reranked" || len(p.vectors) != 1+len(p.input) {
			return scopeTrial(q, original, true)
		}
		// Recompute the original similarity order before applying the window.
		// This retains a note that only a conflicting subject pushed out.
		type hit struct {
			text  string
			score float64
		}
		var ranked []hit
		for i, body := range p.input {
			var score float64
			for j, x := range p.vectors[0] {
				score += x * p.vectors[i+1][j]
			}
			ranked = append(ranked, hit{body, score})
		}
		slices.SortStableFunc(ranked, func(a, b hit) int { return cmp.Compare(b.score, a.score) })
		rankedText := make([]string, len(ranked))
		for i, x := range ranked {
			rankedText[i] = x.text
		}
		kept := scopeTrial(q, rankedText, true)
		if len(kept) == len(rankedText) {
			return original
		}
		if len(kept) < 3 {
			return kept
		}
		vectors := [][]float64{p.vectors[0]}
		for _, text := range kept {
			vectors = append(vectors, p.vectors[1+slices.Index(p.input, text)])
		}
		if selected := rankedNotes(q, kept, vectors); len(selected) > 0 {
			return selected
		}
		return kept[:2]
	}
	return original, route, replay, nil
}

func EvaluationWindow(q string, items []string, narrow bool) []string {
	out := scopeTrial(q, items, narrow)
	return out[:min(2, len(out))]
}

func scopeTrial(query string, items []string, narrow bool) []string {
	out := make([]string, 0, len(items))
	for _, s := range items {
		if !otherPeriod(query, s) {
			out = append(out, s)
		}
	}
	if !narrow {
		return out
	}
	anchor := trialAnchor(query, out)
	who := trialRole(query)
	return slices.DeleteFunc(out, func(text string) bool {
		if anchor != "" && !strings.Contains(text, anchor) {
			return true
		}
		owner := trialRole(text)
		return who != "" && owner != "" && who != owner
	})
}

// A repeated Chinese prefix is only a heuristic. Names need not be prefixes
// and overlapping place names can cause false negatives. Keep this off-device
// experiment separate from the deployed entry points.
func trialAnchor(query string, items []string) string {
	counts := map[string]int{}
	best := ""
	size := 0
	for _, s := range items {
		if slices.ContainsFunc(uninformative, func(prefix string) bool { return strings.HasPrefix(s, prefix) }) {
			continue
		}
		chars := []rune(s)
		for i, c := range chars {
			if i >= 10 || !unicode.Is(unicode.Han, c) || strings.ContainsRune("这那我他的在给是", c) {
				break
			}
			if i < 2 {
				continue
			}
			candidate := string(chars[:i+1])
			if !strings.Contains(query, candidate) {
				break
			}
			counts[candidate]++
			if counts[candidate] >= 2 && (i+1 > size || i+1 == size && counts[candidate] > counts[best]) {
				best = candidate
				size = i + 1
			}
		}
	}
	return best
}

var relationTrial = regexp.MustCompile(`(?:我的?)?(朋友|同学|同事|爸爸|妈妈|哥哥|姐姐|弟弟|妹妹|哥|姐|弟|妹)`)

func trialRole(text string) string {
	matches := relationTrial.FindAllStringSubmatch(text, -1)
	rest := relationTrial.ReplaceAllString(text, "")
	if len(matches) > 1 || len(matches) > 0 && strings.Contains(rest, "我") {
		return ""
	}
	if len(matches) == 1 {
		role := matches[0][1]
		if role == "哥" || role == "姐" || role == "弟" || role == "妹" {
			return role + role
		}
		return role
	}
	if strings.Contains(rest, "我") {
		return "我"
	}
	return ""
}
