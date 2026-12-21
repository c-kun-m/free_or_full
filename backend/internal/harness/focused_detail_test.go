package harness

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"testing"

	"phoneassistant/internal/memory"
)

// A shared place or activity alone is not enough to answer an attribute
// question. Rotate the relevant fact across every insertion position.
func TestFocusedDetailPermutations(t *testing.T) {
	for _, c := range []struct {
		name, topic, ask, fact string
		noise                  []string
	}{
		{"fee", "落星陶艺馆", "落星陶艺馆上课多少钱？", "落星陶艺馆学费每节八十元。", []string{"位于小河边。", "有三层楼。", "中午开始营业。", "共有25个工位。", "有藏书1000本。", "门牌是74号。"}},
		{"clock", "白兰面包房", "白兰面包房几点开门？", "白兰面包房早晨六点开始营业。", []string{"能点外卖。", "可以自提。", "下周换招牌。", "总店在街角。", "咖啡19元一杯。", "多买点曲奇。"}},
		{"address", "紫云手工课", "紫云手工课在哪里？", "紫云手工课在青竹大厦西楼。", []string{"老师姓路。", "分为两组。", "准备粘土。", "不能迟到。", "每周上两节。", "招收新生。"}},
		{"telephone", "丹枫门诊", "丹枫门诊电话是多少？", "丹枫门诊前台联系方式 010-00001234。", []string{"门牌是十六号。", "周一休息。", "只收现金。", "九点开门。", "排队30分钟。", "附近有地铁。"}},
		{"date", "春风采摘节", "春风采摘节是几月？", "春风采摘节定在十一月举办。", []string{"每人收费25元。", "活动时间两天。", "儿童免票。", "有接驳车。", "记得防晒。", "可以带水。"}},
		{"color", "合奏队", "合奏队的上衣是什么颜色？", "合奏队表演统一用紫色衬衣。", []string{"请了指挥。", "喜欢唱民谣。", "每周二见面。", "会演三首曲子。", "集合要早到。", "演出在室外。"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			for pos := 0; pos <= len(c.noise); pos++ {
				t.Run(fmt.Sprintf("position-%d", pos), func(t *testing.T) {
					rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
					bodies := make([]string, 0, len(c.noise)+1)
					for _, noise := range c.noise {
						bodies = append(bodies, c.topic+noise)
					}
					for _, body := range slices.Insert(bodies, pos, c.fact) {
						if _, err := store.Save("a", "", memory.Edit{Text: body}); err != nil {
							t.Fatal(err)
						}
					}
					got, err := rt.recallFocused(t.Context(), "a", c.ask, nil, false)
					if err != nil || !slices.Equal(got, []string{c.fact}) {
						t.Fatalf("matching=%t sent=%d err=%v", slices.Contains(got, c.fact), len(got), err)
					}
				})
			}
		})
	}
}

func TestFocusedDetailGuards(t *testing.T) {
	rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
	save := func(owner, body string, private bool) memory.Entry {
		t.Helper()
		item, err := store.Save(owner, "", memory.Edit{Text: body, Profile: &memory.Profile{Kind: "fact", Certainty: "explicit", Private: private}})
		if err != nil {
			t.Fatal(err)
		}
		return item
	}
	const q = "远山书社入场多少钱？"
	local := save("a", "远山书社每人十五元。", true)
	save("b", "远山书社入场票价3元。", false)
	save("a", "远山书局门票只要两元。", false)
	for _, s := range []string{"周二开门。", "在路口。", "有30个座位。", "有窗。", "占地50平米。", "门牌12号。"} {
		save("a", "远山书社"+s, false)
	}
	closed, err := rt.recallFocused(t.Context(), "a", q, nil, false)
	if err != nil || len(closed) != 0 {
		t.Fatalf("unexpected external context n=%d err=%v", len(closed), err)
	}
	got, err := rt.recallFocused(t.Context(), "a", q, nil, true)
	if err != nil || !slices.Equal(got, []string{local.Text}) {
		t.Fatal("bad local result", got, err)
	}
	allowed := save("a", "远山书社票价未定。", false)
	check := rt.memoryGuard(t.Context(), "a", q, nil, false, "focused", []string{allowed.Text})
	if !check() {
		t.Fatal("explicit lack of information was lost")
	}
	allowed.Profile.Private = true
	if _, err = store.Save("a", allowed.ID, memory.Edit{Version: allowed.Version, Text: allowed.Text, Profile: &allowed.Profile}); err != nil {
		t.Fatal(err)
	}
	if check() {
		t.Fatal("sent a revoked price")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err = rt.recallFocused(ctx, "a", q, nil, false); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation ignored", err)
	}
}

func TestFocusedDetailOpposites(t *testing.T) {
	for _, c := range []struct {
		label, q   string
		keep, drop []string
	}{
		{"ambiguity in name", "青叶烘焙店的招牌包装是什么颜色？", []string{"青叶烘焙店的包装是玫瑰色。"},
			[]string{"青叶烘焙店用纸袋装。", "青叶烘焙店节日休息。", "青叶烘焙室用白色纸。"}},
		{"similarly named subjects", "春江茶馆入场多少钱？", []string{"春江茶馆票价60元。"},
			[]string{"春江茶馆有茶艺课。", "春江茶室票价40元。", "春江茶馆停车费每小时10元。"}},
		{"price versus capacity", "莲池滑冰场的门票价格是多少？", nil,
			[]string{"莲池滑冰场有500个寄存柜。", "莲池滑冰场停车费5元一小时。", "莲池滑冰场有两座场馆。"}},
		{"morning", "海风码头早上几点开门", []string{"海风码头上午七点开门。"},
			[]string{"海风码头晚上九点关门。", "海风码头早上看日出。", "海风码头下午一点开门。"}},
		{"closing", "桂花图书馆几点闭馆？", []string{"桂花图书馆下午五点关门。"},
			[]string{"桂花图书馆上午九点开门。", "桂花图书馆周日休息。"}},
		{"month", "丝绸工艺展几月举行", []string{"丝绸工艺展定在五月。"},
			[]string{"丝绸工艺展周三搭台。", "丝绸工艺展周日清场。"}},
		{"kinship", "我妈妈喜欢什么花", []string{"我的母亲喜欢铃兰。"},
			[]string{"我弟弟喜欢桂花。", "我爸喜欢栀子花。", "我喜欢紫藤。"}},
		{"sibling", "我姐的包放在哪里", []string{"我姐姐的包在鞋架上。"},
			[]string{"我的包在衣柜里。", "我妹妹的包在大门边。"}},
		{"mine", "我平时听哪种音乐", []string{"我喜欢古典音乐。"},
			[]string{"我同学平时听摇滚音乐。", "爸爸平时听民谣音乐。"}},
		{"two roles", "妈妈和爸爸分别喜欢什么花", []string{"妈妈喜欢百合花。", "爸爸喜欢水仙花。"}, nil},
		{"independent fields", "松山剧社的票价和营业时间", []string{"松山剧社的票价是80元。", "松山剧社上午九点开门。"}, nil},
		{"multiple hours", "城南茶楼几点开门几点关门", []string{"城南茶楼早上八点开门。", "城南茶楼晚上九点关门。"}, nil},
		{"both owners", "我和姐姐去哪家医院", []string{"我去北区医院。", "姐姐去南区医院。"}, nil},
		{"place name contains relationship", "妈妈厨房电话是多少", []string{"妈妈厨房电话010-00000000。"}, []string{"妈妈厨房是粤菜馆。"}},
	} {
		t.Run(c.label, func(t *testing.T) {
			got, err := focusBodyOnly(c.q, "", func(string) ([]string, error) { return append(slices.Clone(c.drop), c.keep...), nil })
			slices.Sort(got)
			slices.Sort(c.keep)
			if err != nil || !slices.Equal(got, c.keep) {
				t.Fatalf("got %q want %q err=%v", got, c.keep, err)
			}
		})
	}
}

func TestFocusedWidePoolIsBounded(t *testing.T) {
	rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
	const q = "我早饭喝什么"
	// A stale habit is among the highest lexical matches. The denial is
	// still in the bounded pool but outside the old four-row window.
	for i := 0; i < 19; i++ {
		if i == 11 {
			if _, err := store.Save("a", "", memory.Edit{Text: "我早饭不再喝麦茶。"}); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := store.Save("a", "", memory.Edit{Text: fmt.Sprintf("我早饭看第%d集纪录片。", i)}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := store.Save("a", "", memory.Edit{Text: "我早饭喝麦茶。"}); err != nil {
		t.Fatal(err)
	}
	wide, err := memory.FocusedCandidates(t.Context(), store.DB, "a", q, false)
	if err != nil || len(wide) != 16 {
		t.Fatal("candidate count", len(wide), err)
	}
	current, err := rt.recallFocused(t.Context(), "a", q, nil, false)
	if err != nil || len(current) != 0 {
		t.Fatal("ignored denial", current, err)
	}
	for i := range 8 {
		if _, err := store.Save("a", "", memory.Edit{Text: fmt.Sprintf("我早饭喝第%d号配方的花茶。", i)}); err != nil {
			t.Fatal(err)
		}
	}
	selected, err := rt.recallFocused(t.Context(), "a", q, nil, false)
	if err != nil || len(selected) != 4 {
		t.Fatal("dispatch cap", len(selected), err)
	}
}
