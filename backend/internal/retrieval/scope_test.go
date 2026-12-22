package retrieval

import (
	"slices"
	"strconv"
	"testing"
)

// These consistency checks concern textual claims only. They do not supply
// any of the manually annotated benchmark answers to the ranking code.
func TestPersonalEvidenceConstraints(t *testing.T) {
	for _, row := range []struct {
		query string
		notes []string
		want  []int
	}{
		{"我的选修课在哪上？", []string{"我同事的选修课在二楼。", "我报名的在一楼。"}, []int{1}},
		{"爸爸的外套放在哪？", []string{"妈妈的放在阳台。", "父亲的外套在卧室。", "我的外套在书房。"}, []int{1}},
		{"北林运动中心的游泳票多少钱？", []string{"北林运动中心成人票二十八元。", "北林运动中心游泳要预约。", "南林运动中心游泳票30元。"}, []int{0}},
		{"入场费用多少？", []string{"一层免费。", "二层收取押金。", "三层每位80元。"}, []int{0, 2}},
		{"北湾的店营业到几点？", []string{"早上9点开门。", "十点半打烊。", "营业时间 09:00-22:30。"}, []int{1, 2}},
		{"课程下次在哪天？", []string{"日期还没定。", "要等通知。"}, []int{1}},
		{"南站和北站分别在哪个方向？", []string{"南站在东侧。", "北站在西侧。"}, []int{0, 1}},
		{"蓝湾文化馆本月的专题是什么？", []string{"蓝湾文化馆本月两场活动。", "蓝湾文化馆本月改为下午入场。", "蓝湾文化馆这月讲书法。", "蓝湾体育馆主题是排球。"}, []int{0, 1, 2}},
		{"紫藤岛散步需要穿什么？", []string{"紫藤岛散步要预约。", "紫藤岛散步免票。", "紫藤岛漫步时穿跑鞋。", "紫藤湾散步要穿正装。"}, []int{0, 1, 2}},
	} {
		var ranked []Hit
		req := Request{Query: row.query, Personal: true}
		for j, s := range row.notes {
			req.Passages = append(req.Passages, Passage{Source: strconv.Itoa(j), Text: s})
			ranked = append(ranked, Hit{Index: j})
		}
		got := consistent(req, ranked)
		var refs []int
		for _, h := range got {
			refs = append(refs, h.Index)
		}
		if !slices.Equal(row.want, refs) {
			t.Errorf("%s: got %v, want %v", row.query, refs, row.want)
		}
	}
}

func TestWeakButDistinctAndAmbiguousPairs(t *testing.T) {
	r := Request{Query: "外出过夜照明怎么办？", Passages: []Passage{{Source: "0", Text: "备用灯"}, {Source: "1", Text: "雨伞"}}, Limit: 4}
	for _, test := range []struct {
		scores []float64
		count  int
	}{
		{[]float64{-.4, -6}, 1}, {[]float64{-.4, -.5}, 0}, {[]float64{-3, -10}, 0}, {[]float64{.8}, 0}, {[]float64{4, 3.5}, 2},
	} {
		var hits []Hit
		for i, score := range test.scores {
			hits = append(hits, Hit{Index: i, PairScore: score})
		}
		if got := Select(r, hits, true, true); len(got) != test.count {
			t.Fatal(test, got)
		}
	}
}

func TestEitherLaneSurvivesCandidateCrowding(t *testing.T) {
	var passages []Passage
	var ranked []Hit
	for i := range 12 {
		id := strconv.Itoa(i)
		passages = append(passages, Passage{Source: id, Text: "不同笔记" + id})
		ranked = append(ranked, Hit{Index: i, Score: 1 - float64(i)/12})
	}
	ranked[11].WordRank = 1
	ranked[11].Coverage = .6
	ranked[11].Terms = 3
	ranked[10].VectorRank = 1
	got := Shortlist(ranked, passages)
	if len(got) != PairLimit || got[0].Index != 0 || got[PairLimit-1].Index != 11 || got[PairLimit-2].Index != 10 {
		t.Fatal("lost one independent candidate", got)
	}
}
