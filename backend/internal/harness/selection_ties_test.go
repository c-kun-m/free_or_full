package harness

import (
	"slices"
	"testing"
)

// Keep B1/B2 frozen. B3 adds only a selection guard, after the same bounded
// lookups and permission checks as B2. A shared subject is not proof that two
// snippets contain the same claim. Never discard a distinct best-scoring tie.
var evaluationSelectors = append(slices.Clone(evidenceVariants), "B3")

func evaluateSelector(variant, query, history string, items []string, lookup lookupFacts) ([]string, []string, error) {
	if variant != "B3" {
		return transformEvidence(variant, query, history, items, lookup)
	}
	ranked, selected, err := transformEvidence("B2", query, history, items, lookup)
	if err != nil || len(ranked) < 2 || len(selected) == 0 || len(selected) == len(ranked) {
		return ranked, selected, err
	}
	if expanded := expandQuery(query, history); expanded != "" {
		query += " " + expanded
	}
	words := concepts(query)
	type candidate struct {
		text string
		hits int
	}
	best := 0
	choices := make([]candidate, 0, len(ranked))
	for _, original := range ranked {
		if staleForQuestion(query, original) {
			continue
		}
		snippet := compactEvidence(original, words)
		hits := len(matchesIn(snippet, words))
		best = max(best, hits)
		choices = append(choices, candidate{snippet, hits})
	}
	tied := 0
	for _, c := range choices {
		if c.hits == best {
			tied++
		}
	}
	if best == 0 || tied < 2 {
		return ranked, selected, nil
	}
	out := make([]string, 0, len(choices))
	for _, c := range choices {
		if (c.hits == best || slices.Contains(selected, c.text)) && !slices.Contains(out, c.text) {
			out = append(out, c.text)
		}
	}
	return ranked, out, nil
}

func TestDistinctFactsWithSameSubject(t *testing.T) {
	first := "美术馆售票处周三休息。"
	second := "美术馆售票处位于走廊尽头。"
	past := "去年美术馆售票处在大厅。"
	q := "今年美术馆售票处在哪里"
	for _, items := range [][]string{{first, second}, {first, first, second, past}, {second, first, past}} {
		raw, selected, err := evaluateSelector("B3", q, "", slices.Clone(items), nil)
		if err != nil || len(raw) != len(items) || len(selected) != 2 || !slices.Contains(selected, first) || !slices.Contains(selected, second) {
			t.Fatal("expected two different current facts", selected, err)
		}
	}
}
