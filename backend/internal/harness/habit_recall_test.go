package harness

import (
	"slices"
	"testing"

	"phoneassistant/internal/memory"
)

// Fixed independently of M01-M24. Each question is evaluated twice against
// real indexed data. First there are ONLY distractors: same situation,
// same action, or somebody else's preference. Then add one permitted fact.
// An answer plus an unrelated snippet is still a failure.
var habitExamples = []struct {
	label, question, allowed string
	distractors              [3]string
}{
	{"rain-bag", "我下雨天一般带什么？", "雨天我随身携带一件薄雨衣。", [3]string{"下雨天我坐地铁。", "我出门运动带水。", "同事下雨天会带蓝伞。"}},
	{"rain-shoes", "我雨天穿什么", "下雨的时候我会穿防水靴。", [3]string{"雨天我不骑车。", "我跑步时穿运动鞋。", "雨天穿什么要看气温。"}},
	{"train", "我通勤通常坐什么？", "上班路上我一般搭乘城际列车。", [3]string{"我通勤喜欢听播客。", "我周末坐公交。", "爸爸通勤坐大巴。"}},
	{"audio", "我上班路上听什么", "通勤时我喜欢收听有声书。", [3]string{"我上班路上会买早餐。", "我慢跑时会听音乐。", "朋友上班路上听新闻。"}},
	{"trip", "我出差会带什么", "每次公务出行我都会带上折叠键盘。", [3]string{"我出差要提前订票。", "我去图书馆会带电脑。", "我出差时同事会带相机。"}},
	{"packing", "我公务出行习惯携带什么", "我出差时会随身带充电器。", [3]string{"我公务出行乘高铁。", "我出门习惯携带水壶。", "建议公务出行携带凭证。"}},
	{"breakfast", "我早餐通常吃什么", "早饭我爱吃米粉。", [3]string{"我早餐喝牛奶。", "我午饭吃面。", "妹妹早餐通常吃包子。"}},
	{"dinner", "我晚饭喝什么", "晚餐时我会喝一碗汤。", [3]string{"晚饭我吃馄饨。", "我午饭喝冰茶。", "晚饭喝什么还没定。"}},
	{"post-workout", "我运动后喝什么？", "锻炼完我会饮用淡茶。", [3]string{"我运动后一般要拉伸。", "我早上喝酸奶。", "我运动后教练会喝汽水。"}},
	{"post-exercise", "我锻炼完吃什么", "运动后我习惯吃一根香蕉。", [3]string{"我锻炼完会买水果。", "锻炼前我吃饼干。", "锻炼完别忘了吃东西。"}},
	{"sleep", "我临睡前会听什么", "睡前我爱听钢琴曲。", [3]string{"我临睡前会刷牙。", "我平时会听广播。", "奶奶临睡前会听戏曲。"}},
	{"bed-drink", "我睡前一般喝什么", "入睡前我通常饮用温水。", [3]string{"我睡前一般看书。", "我午后喝苏打水。", "我睡前一般不喝浓茶。"}},
	{"awake", "我犯困时喝什么", "我想提神时会喝一杯乌龙。", [3]string{"我犯困时喜欢走一走。", "运动完喝椰汁。", "我犯困时弟弟会喝果汁。"}},
	{"sleepy", "我平时想提神会饮用什么", "打瞌睡时我喜欢喝柠檬水。", [3]string{"我想提神会开窗。", "我平时早餐饮用豆奶。", "有人想提神会饮用浓茶。"}},
	{"lunch", "我午餐都吃什么", "午饭我一般吃杂粮饭。", [3]string{"我午餐都喝汤。", "我晚上吃饺子。", "我以前午餐都吃快餐。"}},
	{"breakfast-drink", "我早饭常喝什么", "我早餐喜欢饮一杯热豆浆。", [3]string{"我早饭只吃鸡蛋。", "我下午常喝水。", "早饭常喝什么？"}},
}

func TestFocusedEverydayContexts(t *testing.T) {
	for _, c := range habitExamples {
		t.Run(c.label, func(t *testing.T) {
			rt, store := evaluationRuntime(t, &focusSpy{}, "deepseek/offline-only")
			save := func(text string) {
				t.Helper()
				if _, err := store.Save("a", "", memory.Edit{Text: text}); err != nil {
					t.Fatal(err)
				}
			}
			for _, other := range c.distractors {
				save(other)
			}
			got, err := rt.recallFocused(t.Context(), "a", c.question, nil, false)
			if err != nil {
				t.Fatal(err)
			}
			if len(got) > 0 {
				t.Errorf("noise-only returned %d unwanted rows", len(got))
			}
			save(c.allowed)
			got, err = rt.recallFocused(t.Context(), "a", c.question, nil, false)
			if err != nil {
				t.Fatal(err)
			}
			if !slices.Equal(got, []string{c.allowed}) {
				t.Errorf("with evidence returned %d rows, wanted the sole matching fact (included=%t)", len(got), slices.Contains(got, c.allowed))
			}
		})
	}
}
