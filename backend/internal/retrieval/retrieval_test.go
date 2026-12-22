package retrieval

import (
	"bytes"
	"context"
	"errors"
	"math"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

func vec(t *testing.T, x, y float64) []byte {
	t.Helper()
	v, err := Pack([]float64{x, y})
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func TestSplitIsBoundedAndTraceable(t *testing.T) {
	for _, text := range []string{"", "  ", "单行", "😀" + strings.Repeat("白鹭", 500) + "尾部", strings.Repeat("字", 220) + "。\n" + strings.Repeat("a", 620), strings.Repeat("a ", 140) + "\n\n" + strings.Repeat(" ", 800) + "结尾"} {
		chunks := Split("doc", text)
		for i, p := range chunks {
			if p.Source != "doc" || p.Part != i || len(p.Text) == 0 || !strings.Contains(text, p.Text) || !utf8.ValidString(p.Text) || utf8.RuneCountInString(p.Text) > MaxRunes {
				t.Fatal("broken source or window", i)
			}
		}
		if strings.TrimSpace(text) != "" && (len(chunks) == 0 || !strings.HasSuffix(text, chunks[len(chunks)-1].Text)) {
			t.Fatal("missing tail")
		}
	}
	parts := Split("src", strings.Repeat("甲", 230)+"重要的横跨边界的检索语句"+strings.Repeat("乙", 12))
	if !slices.ContainsFunc(parts, func(p Passage) bool { return strings.Contains(p.Text, "重要的横跨边界的检索语句") }) {
		t.Fatal("boundary lost")
	}
	p := Passage{Text: "正文", Title: "文档标题", Labels: "私有标签"}
	if p.Input() != "文档标题\n正文" || strings.Contains(DocumentInput("ollama/bge-m3", p), "私有标签") {
		t.Fatal("metadata leaked")
	}
}

func TestPackingAndRejectInvalidSpaces(t *testing.T) {
	for _, v := range [][]float64{nil, {.1}, {0, 0}, {math.NaN(), 1}, {math.Inf(1), 1}, {1e250, 0}, make([]float64, MaxDimensions+1)} {
		if _, err := Pack(v); !errors.Is(err, ErrVector) {
			t.Fatal("invalid vector accepted")
		}
	}
	a := vec(t, 3, 4)
	for _, test := range []struct {
		b     []byte
		value float64
	}{{vec(t, 6, 8), 1}, {vec(t, -3, -4), -1}, {vec(t, 4, -3), 0}} {
		if s, err := Similarity(a, test.b); err != nil || math.Abs(s-test.value) > 1e-6 {
			t.Fatal(s, err)
		}
	}
	for _, v := range [][]byte{nil, {}, a[:7], make([]byte, 8), bytes.Repeat([]byte{255}, 8), append(a, a...)} {
		if _, err := Similarity(a, v); err == nil {
			t.Fatal("bad blob accepted")
		}
	}
}

func TestIndependentRanksAndBM25(t *testing.T) {
	query := "夜里肚子饿了"
	p := []Passage{{Source: "a", Text: "夜里第一场演出", Vector: vec(t, 0, 1)},
		{Source: "b", Text: "加餐通常吃面包", Vector: vec(t, 1, 0)},
		{Source: "c", Text: "明天天气不错", Vector: vec(t, -1, 0)}}
	for _, method := range []Method{Relative, Reciprocal, Lexical, Semantic} {
		got, err := Rank(t.Context(), query, p, vec(t, 1, 0), method)
		if err != nil {
			t.Fatal(err)
		}
		switch method {
		case Lexical:
			if len(got) != 1 || got[0].Index != 0 {
				t.Fatal("lexical", got)
			}
		case Semantic:
			if len(got) != 1 || got[0].Index != 1 {
				t.Fatal("dense", got)
			}
		default:
			if len(got) != 2 || !slices.ContainsFunc(got, func(h Hit) bool { return h.Index == 1 && h.WordRank == 0 && h.VectorRank == 1 }) {
				t.Fatal("missing dense-only hit", got)
			}
		}
	}
	p = []Passage{{Source: "0", Text: "云雾"}, {Source: "1", Text: strings.Repeat("短篇", 100) + "云雾"}, {Source: "2", Text: "大雪"}}
	a, _ := Rank(t.Context(), "云雾", p, nil, Lexical)
	if len(a) != 2 || a[0].Index != 0 || a[0].BM25 <= a[1].BM25 {
		t.Fatal("missing length normalization", a)
	}
	p = append(p, Passage{Source: "3", Text: "云雾", Priority: 4})
	a, _ = Rank(t.Context(), "云雾", p, nil, Lexical)
	if a[0].Index != 3 {
		t.Fatal("priority tiebreak", a)
	}
}

func TestIdentifierAndDuplicates(t *testing.T) {
	p := []Passage{{Source: "0", Text: "RG-541 订单", Vector: vec(t, 1, 0)}, {Source: "1", Text: "rg-514 报告", Vector: vec(t, .2, 1)}, {Source: "2", Text: "RG-514 报告", Vector: vec(t, .2, 1)}}
	a, _ := Rank(t.Context(), "RG-514 订单", p, vec(t, 1, 0), Relative)
	got := Shortlist(a, p)
	if len(got) != 1 || got[0].Index != 1 || !got[0].CodeMatch {
		t.Fatal(got)
	}
	b, _ := Rank(t.Context(), "RG-540 订单", p, vec(t, 1, 0), Relative)
	if len(Shortlist(b, p)) != 0 {
		t.Fatal("another identifier substituted")
	}
}

type stub struct {
	vec           [][]float64
	scores        []float64
	err           error
	calls, checks int
	pair          bool
}

func (s *stub) ModelsForIndex() Models {
	m := Models{Vector: "test"}
	if s.pair {
		m.Reranker = "local"
	}
	return m
}
func (s *stub) Revision(context.Context) (string, error) { return "r", nil }
func (s *stub) Encode(_ context.Context, rev string, texts []string, allowed func() bool) ([][]float64, error) {
	if !allowed() {
		return nil, ErrChanged
	}
	s.calls++
	return s.vec, s.err
}
func (s *stub) ScorePairs(_ context.Context, rev, q string, texts []string, allowed func() bool) ([]float64, error) {
	if !allowed() {
		return nil, ErrChanged
	}
	s.calls++
	return s.scores, s.err
}

func TestSearchModesPrivacyAndFailure(t *testing.T) {
	provider := &stub{vec: [][]float64{{1, 0}}, scores: []float64{.1, 5}, pair: true}
	r := Request{Query: "春天的山谷", Limit: 4, Allowed: func() bool { provider.checks++; return true }, Model: provider, Revision: "r",
		Passages: []Passage{{Source: "a", Text: "春天的山谷", Vector: vec(t, 1, 0)}, {Source: "b", Text: "三月去溪边", Vector: vec(t, .9, .2)}}}
	got, err := Search(t.Context(), r)
	if err != nil || len(got.Hits) != 1 || got.Hits[0].Index != 1 || !got.Paired || provider.calls != 2 || provider.checks != 2 {
		t.Fatal(got, err, provider)
	}
	provider.scores = []float64{.3, -3}
	if got, err = Search(t.Context(), r); err != nil || len(got.Hits) > 0 || !got.Paired {
		t.Fatal("did not abstain", got, err)
	}
	for _, bad := range [][]float64{{1}, {1, math.Inf(-1)}, {math.NaN(), 2}} {
		provider.scores = bad
		got, err = Search(t.Context(), r)
		if err != nil || len(got.Hits) != 1 || got.Hits[0].Index != 0 || got.Dense {
			t.Fatal("did not safely fall back", got, err)
		}
	}
	provider.err = ErrUnavailable
	got, err = Search(t.Context(), r)
	if err != nil || got.Dense || len(got.Hits) != 1 || got.Hits[0].Index != 0 {
		t.Fatal(got, err)
	}
	r.Allowed = func() bool { return false }
	if _, err = Search(t.Context(), r); !errors.Is(err, ErrChanged) {
		t.Fatal("revocation bypassed", err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err = Search(ctx, r); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	if _, err = Rank(ctx, "x", r.Passages, nil, Lexical); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}

func TestNoPartialBatch(t *testing.T) {
	for _, texts := range [][]string{nil, {""}, {"\x00"}, {strings.Repeat("s", MaxInputBytes+1)}, make([]string, MaxBatch+1), strings.Fields(strings.Repeat(strings.Repeat("a", 2400)+" ", 12))} {
		if ValidBatch(texts) {
			t.Fatal("bad inputs")
		}
	}
	for _, vectors := range [][][]float64{nil, {{1, 0}}, {{1, 2}, {1, 2, 3}}, {{1, 0}, {3, math.NaN()}}} {
		p := &stub{vec: vectors}
		if v, err := EncodeBatch(t.Context(), p, "rev", []string{"a", "b"}, func() bool { return true }); err == nil || len(v) != 0 {
			t.Fatal("partial batch")
		}
	}
}
