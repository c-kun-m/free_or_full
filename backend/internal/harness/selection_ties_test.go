package harness

import (
	"slices"
	"testing"
)

var evaluationSelectors = append(slices.Clone(evidenceVariants), "B3")

func evaluateSelector(variant, query, history string, items []string, lookup lookupFacts) ([]string, []string, error) {
	if variant != "B3" {
		return transformEvidence(variant, query, history, items, lookup)
	}
	return tiedEvidence(query, history, items, lookup)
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
