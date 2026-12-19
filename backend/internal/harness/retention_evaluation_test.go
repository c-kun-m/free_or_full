//go:build evalmodel && evalsemantic

package harness

import (
	"fmt"
	"slices"
	"testing"

	"phoneassistant/internal/memory"
)

// Hold the topic fixed and move only the answer's position in the owner's
// recent items. Neither the original nor the noise has a higher priority.
func olderFact(i, related, unrelated int) memoryCase {
	c := collisionQuestion(i, overlapTopics[i], related)
	for j := 0; j < unrelated; j++ {
		c.Documents = append(c.Documents, evalDocument{Key: fmt.Sprintf("extra%d", j), Text: fmt.Sprintf("晨跑随记：河畔散步路线编号 L-%02d。", j)})
	}
	return c
}

func (v *vectorClient) expanded(fallback []string) evalReranker {
	return func(t *testing.T, store *memory.Store, q, previous string, temporary bool, check func([]string)) ([]string, map[string]any) {
		return v.selectFrom(t, store, q, previous, temporary, check, fallback)
	}
}

func TestSemanticArchiveBoundary(t *testing.T) {
	for i := range overlapTopics {
		for _, unrelated := range []int{12, 13} {
			c := olderFact(i, 3, unrelated)
			t.Run(fmt.Sprintf("%s_extra%d", c.ID, unrelated), func(t *testing.T) {
				_, store := evaluationRuntime(t, &retrievalProbe{}, "eval/local")
				seedMemoryCase(t, store, c)
				recent, err := memory.EvaluationRecent(store.DB, "a")
				if err != nil || len(recent) != 16 || slices.Contains(recent, c.Documents[0].Text) != (unrelated == 12) {
					t.Fatal("unexpected age boundary", err)
				}
				observeSpans(t, c, recent, false)
				match, err := memory.EvaluationMatching(store.DB, "a", c.Query)
				if err != nil || len(match) != 4 || !slices.Contains(match, c.Documents[0].Text) {
					t.Fatal("lost older fact", len(match), err)
				}
				observeSpans(t, c, match, false)
				gate := useIfFull((*vectorClient)(nil).expanded)
				got, stats := gate(t, store, c.Query, "", false, nil)
				if stats["calls"] != 0 || stats["route"] != "lexical" || !slices.Contains(got, c.Documents[0].Text) {
					t.Fatal("expected safe fallback without embedding", stats)
				}
			})
		}
	}
}

func TestSemanticExpansionUsesOnlyEligibleSources(t *testing.T) {
	for _, split := range []string{"dev", "holdout"} {
		for _, c := range readMemoryCases(t, split) {
			t.Run(c.ID, func(t *testing.T) {
				if c.Temporary {
					items, stats := useIfFull((*vectorClient)(nil).expanded)(t, nil, c.Query, "", true, nil)
					if stats["route"] != "bypass" || stats["calls"] != 0 || len(items) != 0 {
						t.Fatal("temporary context used")
					}
					return
				}
				_, store := evaluationRuntime(t, &retrievalProbe{}, "eval/local")
				seedMemoryCase(t, store, c)
				items, err := memory.EvaluationMatching(store.DB, "a", c.Query)
				if err != nil || len(items) > 16 {
					t.Fatal("bad pool", err)
				}
				observeSpans(t, c, items, false)
			})
		}
	}
}

// This separate matrix does not amend the frozen M or X scores. Rotate which
// method gets to go first. The lexical arm uses its normal provider boundary.
func TestEvaluationArchive(t *testing.T) {
	v := newVectorClient(t)
	methods := []string{"B3", "D", "E"}
	gates := map[string]evalReranker{"D": onCrowding(v.selectEvidence), "E": useIfFull(v.expanded)}
	for i := range overlapTopics {
		for _, n := range []int{3, 4} {
			c := olderFact(i, n, 13)
			split := fmt.Sprintf("related%d", n)
			for j := range methods {
				method := methods[(i+j+n)%len(methods)]
				t.Run(c.ID+"_"+method+"_"+split, func(t *testing.T) {
					runLocalMemoryWith(t, c, split, method, gates[method])
				})
			}
		}
	}
}
