package retrieval

import (
	"slices"
	"strconv"
	"strings"
	"testing"
)

func TestNamedQuestionRequiresComplementaryEvidence(t *testing.T) {
	const query = "菱角合唱团在哪里排练，几点开始？"
	const first = "菱角合唱团周六下午两点开始排练。"
	const second = "菱角合唱团在书院小礼堂集合。"
	for _, test := range []struct {
		name, q, a, b, extra string
		want                 bool
	}{
		{"one time and one place", query, first, second, "", true},
		{"price", "菱角合唱团在哪里排练，费用多少？", second, "菱角合唱团每人收取四十元。", "", true},
		{"duration", "菱角合唱团几点开始，需要多长时间？", first, "菱角合唱团排练两小时。", "", true},
		{"date and person", "菱角合唱团哪天排练，谁主持？", "菱角合唱团周六排练。", "菱角合唱团由小孙主持。", "", true},
		{"item", "菱角合唱团排练在哪，带什么？", second, "菱角合唱团要带宽谱架。", "", true},
		{"single", "打扰一下，菱角合唱团几点开始？", first, second, "", false},
		{"three fields", "菱角合唱团几点开始，在哪里，老师叫什么？", first, second, "", false},
		{"comparison", "菱角合唱团两组分别在哪里排练、几点开始？", first, second, "", false},
		{"satisfied", query, "菱角合唱团在东门集合，上午八点开始。", second, "", false},
		{"duplicate field", query, first, "菱角合唱团上午八点入场。", "", false},
		{"ambiguous", query, first, second, "菱角合唱团在旧校区集合。", false},
		{"different entity", query, first, "菱角舞蹈团在书院礼堂集合。", "", false},
		{"different person", query, first, "菱角合唱团妈妈在南门集合。", "", false},
		{"unconfirmed", query, first, "菱角合唱团集合地点待定。", "", false},
		{"incidental cost", "菱角合唱团在哪里排练，费用多少？", second, "菱角合唱团收取押金四十元。", "", false},
		{"unrelated sentence", query, first, second + "我还要去南门。", "", false},
		{"long excerpt", query, first, "菱角合唱团" + strings.Repeat("风", 78) + "在书院礼堂集合。", "", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			r := Request{Query: test.q, Personal: true, OnePerSource: true, Limit: 4}
			var batch []Hit
			for i, text := range []string{test.a, test.b, test.extra} {
				if text == "" {
					continue
				}
				r.Passages = append(r.Passages, Passage{Text: text, Source: strconv.Itoa(i)})
				batch = append(batch, Hit{Index: i, WordRank: i + 1, VectorRank: i + 1, PairScore: []float64{7, .8, .5}[i]})
			}
			got := Select(r, batch, true, true)
			want := batch[:1]
			if test.want {
				want = batch[:2]
			}
			if !slices.Equal(got, want) {
				t.Fatalf("wrong set of complementary notes: %+v", got)
			}
		})
	}
}

func TestNoCoverageExpansionOutsideStrongPersonalPair(t *testing.T) {
	for _, test := range []string{"no-answer", "compare", "public", "same-note", "late-window", "weak", "unknown-code", "negative", "single-slot", "no-vector", "no-word", "no-reranker"} {
		t.Run(test, func(t *testing.T) {
			r := Request{Query: "西瓜电影节几点开始，地点在哪？", Personal: true, OnePerSource: true, Limit: 4, Passages: []Passage{
				{Text: "西瓜电影节早上九点开始。", Source: "a"},
				{Text: "西瓜电影节在小岛剧场举行。", Source: "b"},
			}}
			a := Hit{Index: 0, PairScore: 6, VectorRank: 1, WordRank: 1, Score: 1, Cosine: .90}
			b := Hit{Index: 1, PairScore: .6, VectorRank: 2, WordRank: 2, Score: .3, Cosine: .55}
			paired := true
			want := 1
			switch test {
			case "no-answer":
				a.PairScore = 1
				want = 0
			case "compare":
				r.Query = "比较西瓜电影节的各场次，几点开始，地点在哪？"
			case "public":
				r.Personal = false
			case "same-note":
				r.Passages[1].Source = "a"
			case "late-window":
				r.Passages[1].Part = 2
			case "weak":
				a.PairScore = 1
				b.PairScore = -6
			case "unknown-code":
				b.CodeRequired = true
			case "negative":
				b.PairScore = -.1
			case "single-slot":
				r.Limit = 1
			case "no-vector":
				b.VectorRank = 0
			case "no-word":
				b.WordRank = 0
			case "no-reranker":
				paired = false
			}
			if len(Select(r, []Hit{a, b}, true, paired)) != want {
				t.Fatal("widened evidence")
			}
		})
	}
}

func TestCoverageKeepsFusedOrderAndRemovesOnlyUnaskedConflict(t *testing.T) {
	r := Request{Query: "西瓜电影节几点开始，地点在哪？", Personal: true, OnePerSource: true, Limit: 4, Passages: []Passage{
		{Text: "西瓜电影节九点开始。", Source: "a"},
		{Text: "西瓜音乐节在旧剧场举行。", Source: "b"},
		{Text: "西瓜电影节在礼堂举行。", Source: "c"},
	}}
	batch := []Hit{{Index: 0, PairScore: 6}, {Index: 1, PairScore: 5}, {Index: 2, PairScore: 4}}
	got := Select(r, batch, true, true)
	if !slices.Equal(got, []Hit{batch[0], batch[2]}) {
		t.Fatalf("wrong namesake: %+v", got)
	}
	r.Query = "西瓜电影节和西瓜音乐节，几点开始，地点在哪？"
	if !slices.Equal(Select(r, batch, true, true), batch) {
		t.Fatal("removed an explicit subject")
	}
	r.Query = "西瓜电影节几点开始，地点在哪？"
	r.Passages[2].Text = "西瓜电影节有新海报。"
	if !slices.Equal(Select(r, batch, true, true), batch) {
		t.Fatal("dropped context without complementary coverage")
	}
}
