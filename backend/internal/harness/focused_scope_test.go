package harness

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"phoneassistant/internal/memory"
)

// Literal support, false friends, two independent topics, and history
// controls outside of the original retrieval benchmark.
func TestFocusedScopeRelations(t *testing.T) {
	for _, c := range []struct {
		name, query, previous string
		keep, drop            []string
	}{
		{"spaces and case", "在 Blue River 的报到时间", "",
			[]string{"BLUE   River 的报到时间是周一。"},
			[]string{"Blue Rivers 的报到时间是周六。", "River 项目的报到时间是周二。", "Blue Ridge 的报到时间是周一。"}},
		{"word prefix only", "North Tower 的前台地址", "", nil,
			[]string{"North Towers 前台地址在北门。", "Southnorth Tower 的前台地址在东门。"}},
		{"numbered label", "North Tower 2 的负责人", "",
			[]string{"North Tower 2 的负责人是卢老师。"}, []string{"North Tower 3 的负责人是谢老师。", "North Tower 26 的负责人是安老师。"}},
		{"numbered word", "Aurora Flight2 的集合点", "",
			[]string{"Aurora Flight2 的集合点在西门。"}, []string{"Aurora Flight1 的集合点在南门。"}},
		{"do not fuse separate projects", "Cloud Nine 和 River House 的负责人", "",
			[]string{"Cloud Nine 的负责人姓李。", "River House 的负责人姓郑。"}, nil},
		{"two ordinary fields", "上个月商量的云雀展位地址和电源", "",
			[]string{"云雀展位地址是一号馆北门。", "云雀展位需要另外准备电源。"},
			[]string{"上个月商量的印刷预算已确认。", "另一个展位地址和电源还没确定。"}},
		{"unrelated objects", "录音室价格和钢琴型号", "",
			[]string{"录音室价格按小时计算。", "钢琴型号是P71。"}, nil},
		{"card alias", "坐公交时用的卡放在哪", "",
			[]string{"平常上车刷的乘车卡放在右边口袋。"},
			[]string{"公交末班车在九点。", "借书卡放在抽屉。", "银行卡放在桌面。"}},
		{"card paraphrase", "地铁用的卡在哪里", "",
			[]string{"坐地铁用的卡在棕色钱包里。"},
			[]string{"地铁站在公园对面。", "明信片卡在门缝。"}},
		{"not a transit card", "地铁站旁边的卡片店在哪", "",
			[]string{"地铁站旁边的卡片店在东门。"}, nil},
		{"follow-up", "那家店叫什么", "我们刚才说到装裱字画的画框店。",
			[]string{"画框店的名字叫云木工坊。"},
			[]string{"隔壁那家店主要卖香料。", "下次去滑冰记得带手套。", "我们刚才说到周二要开会。"}},
		{"weekday and weekend", "工作日和周末分别穿什么", "",
			[]string{"上班日我穿衬衫。", "双休日早上穿运动服。"},
			[]string{"工作日我起床很早。", "周末常吃烤鱼。"}},
		{"two meals", "我早餐和晚餐分别喝什么？", "",
			[]string{"早饭喝温水。", "晚饭我喝清汤。"},
			[]string{"早餐吃烤面包。", "晚上我不喝咖啡。"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			calls := 0
			got, err := focusBodyOnly(c.query, c.previous, func(string) ([]string, error) {
				calls++
				return append(slices.Clone(c.keep), c.drop...), nil
			})
			slices.Sort(got)
			slices.Sort(c.keep)
			if err != nil || calls < 1 || calls > 2 || !slices.Equal(got, c.keep) {
				t.Fatalf("queries=%d got=%q want=%q err=%v", calls, got, c.keep, err)
			}
		})
	}
}

func TestFocusedContextGuardAndNegativeControls(t *testing.T) {
	rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
	for _, input := range []struct {
		owner, body string
		private     bool
	}{
		{"b", "我早饭喝果汁。", false},
		{"a", "早饭我会喝酸梅汤。", true},
		{"a", "我午餐喝热汤。", false},
		{"a", "朋友说早餐喝水。", false},
	} {
		_, err := store.Save(input.owner, "", memory.Edit{Text: input.body, Profile: &memory.Profile{Kind: "fact", Certainty: "explicit", Private: input.private}})
		if err != nil {
			t.Fatal(err)
		}
	}
	const query = "我早餐喝什么"
	notes, err := rt.recallFocused(t.Context(), "a", query, nil, false)
	if err != nil || len(notes) != 0 {
		t.Fatal("private data or unrelated term", notes, err)
	}
	positive, err := rt.recallFocused(t.Context(), "a", query, nil, true)
	if err != nil || !slices.Equal(positive, []string{"早饭我会喝酸梅汤。"}) {
		t.Fatal("local control", positive, err)
	}
	item, err := store.Save("a", "", memory.Edit{Text: "平时早饭我会喝热豆奶。"})
	if err != nil {
		t.Fatal(err)
	}
	observed, err := rt.recallFocused(t.Context(), "a", query, nil, false)
	if err != nil || !slices.Equal(observed, []string{item.Text}) {
		t.Fatal("no corroborated fact", observed, err)
	}
	check := rt.memoryGuard(t.Context(), "a", query, nil, false, "focused", observed)
	if !check() {
		t.Fatal("eligible fact blocked")
	}
	item.Profile.Private = true
	if _, err := store.Save("a", item.ID, memory.Edit{Version: item.Version, Text: item.Text, Profile: &item.Profile}); err != nil {
		t.Fatal(err)
	}
	if check() {
		t.Fatal("revoked fact still authorized")
	}
	for _, prompt := range []string{"我早餐喝什么", "午饭和晚餐分别吃什么"} {
		_, err := focusBodyOnly(prompt, "", func(string) ([]string, error) { return nil, context.Canceled })
		if !errors.Is(err, context.Canceled) {
			t.Fatal("cancellation swallowed", err)
		}
	}
}

func TestFocusedHabitExclusions(t *testing.T) {
	for _, fact := range []string{"早餐饮食要均衡。", "我早餐饮水机旁边等车。", "我早餐喝什么还不知道。", "我以前早餐喝牛奶。", "他早餐喜欢喝奶茶。", "我早餐不喝咖啡。", "早餐我喝的饮料是密码提示。", "早餐我喝牛奶，隔壁桌喝茶。", "早餐喝牛奶有助于消化。", "我早餐喝彩。", "我早餐喝" + strings.Repeat("甜", 350)} {
		result, err := focusBodyOnly("我早餐喝什么", "", func(string) ([]string, error) { return []string{fact}, nil })
		if err != nil || len(result) != 0 {
			t.Errorf("accepted unsafe or unhelpful fact, bytes=%d", len(fact))
		}
	}
}

func TestFocusedContextConflicts(t *testing.T) {
	const fact = "早餐我会喝一杯热豆浆。"
	const tea = "早饭我喝红茶。"
	for _, c := range []struct {
		deny  string
		block bool
	}{
		{"早饭我已经不喝热豆浆了。", true},
		{"早餐我不再饮用一杯热豆浆。", true},
		{"我早饭从不喝热豆浆。", true},
		{"早餐我现在不喝豆浆。", true},
		{"我早饭不喝热豆浆了，改喝燕麦奶。", true},
		{"我早饭不喝果汁了，改喝燕麦奶。", false},
		{"以前早饭我不喝热豆浆。", false},
		{"我同事早餐不喝热豆浆。", false},
		{"早饭我不喝果汁。", false},
		{"睡前我不喝热豆浆。", false},
		{"我早饭不吃豆浆饼。", false},
	} {
		for _, rows := range [][]string{{fact, c.deny, tea}, {c.deny, tea, fact}} {
			got, err := focusBodyOnly("我早饭喝什么", "", func(string) ([]string, error) { return rows, nil })
			if err != nil || !slices.Contains(got, tea) || slices.Contains(got, c.deny) || slices.Contains(got, fact) == c.block {
				t.Errorf("denial %q returned %v err=%v", c.deny, got, err)
			}
		}
	}
	// Test a real index and the last dispatch check. A subsequent conflicting
	// memory should prevent sending a previously eligible assertion.
	rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
	if _, err := store.Save("a", "", memory.Edit{Text: fact}); err != nil {
		t.Fatal(err)
	}
	allowed := rt.memoryGuard(t.Context(), "a", "我早餐喝什么", nil, false, "focused", []string{fact})
	if !allowed() {
		t.Fatal("control rejected")
	}
	if _, err := store.Save("a", "", memory.Edit{Text: "我早餐不再喝热豆浆。"}); err != nil {
		t.Fatal(err)
	}
	if allowed() {
		t.Error("stale preference remained dispatchable")
	}
}
