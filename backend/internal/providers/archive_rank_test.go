//go:build evalmodel

package providers

import (
	"cmp"
	"math"
	"slices"
	"testing"
)

// Only a numerical comparison on public, immutable test fixtures. Production
// does not build or load a durable vector index.
type trialRow struct {
	text   string
	full   []float32
	packed []int8
	unit   float32
}

func encodeTrial(text string, vec []float64) trialRow {
	row := trialRow{text: text, full: make([]float32, len(vec)), packed: make([]int8, len(vec))}
	largest := 0.0
	for i, x := range vec {
		row.full[i] = float32(x)
		largest = max(largest, math.Abs(x))
	}
	var sum float64
	for i, x := range vec {
		v := math.Round(x / largest * 127)
		row.packed[i] = int8(v)
		sum += v * v
	}
	row.unit = float32(1 / math.Sqrt(sum))
	return row
}

type trialHit struct {
	text  string
	score float64
}

// Return four hits, deterministic on equal scores. Keeping the short list in
// rank order avoids sorting the entire corpus for each question.
func searchTrial(index []trialRow, query []float32, packed bool) []string {
	best := make([]trialHit, 0, 5)
	for _, row := range index {
		var dot float32
		if packed {
			for i, x := range row.packed {
				dot += query[i] * float32(x)
			}
			dot *= row.unit
		} else {
			for i, x := range row.full {
				dot += query[i] * x
			}
		}
		i := len(best)
		for i > 0 && float64(dot) > best[i-1].score {
			i--
		}
		if i < 4 {
			best = slices.Insert(best, i, trialHit{row.text, float64(dot)})
			best = best[:min(len(best), 4)]
		}
	}
	res := make([]string, len(best))
	for i, x := range best {
		res[i] = x.text
	}
	return res
}

func fuseTrial(words, dense []string) []string {
	var hits []trialHit
	for _, group := range [][]string{dense, words} {
		for rank, s := range group {
			i := slices.IndexFunc(hits, func(hit trialHit) bool { return hit.text == s })
			if i < 0 {
				i = len(hits)
				hits = append(hits, trialHit{text: s})
			}
			hits[i].score += 1 / float64(61+rank)
		}
	}
	slices.SortStableFunc(hits, func(a, b trialHit) int { return cmp.Compare(b.score, a.score) })
	res := make([]string, min(4, len(hits)))
	for i := range res {
		res[i] = hits[i].text
	}
	return res
}

func TestSharedRankMath(t *testing.T) {
	vecs := [][]float64{{-1, 0}, {0, 1}, {1, 0}, {0.6, 0.8}, {0.6, -0.8}, {0, -1}}
	var index []trialRow
	for i, v := range vecs {
		index = append(index, encodeTrial(string(rune('a'+i)), v))
	}
	for _, packed := range []bool{false, true} {
		got := searchTrial(index, []float32{1, 0}, packed)
		if !slices.Equal(got, []string{"c", "d", "e", "b"}) {
			t.Error(got)
		}
	}
	if index[0].packed[0] != -127 || index[3].packed[0] != 95 || index[3].packed[1] != 127 ||
		math.Abs(float64(index[3].unit)*math.Hypot(95, 127)-1) > 1e-6 {
		t.Fatal("row scaling")
	}
	x := fuseTrial([]string{"a", "b", "x", "e"}, []string{"c", "d", "x", "f"})
	if !slices.Equal(x, []string{"x", "c", "a", "d"}) {
		t.Error(x)
	}
	if !slices.Equal(fuseTrial([]string{"B", "A"}, []string{"A", "B"}), []string{"A", "B"}) {
		t.Fatal("dense tie")
	}
}
